#!/usr/bin/env python3
"""The signed list of the tools Run My AI installs for itself: Node, uv, ripgrep, Python and, on Windows, Git.

    python3 tools_list.py <out> [--platform linux-x64 ...] [--store URL] [--key PEM] [--upload <hf repo>] [--check]

versions.json beside this script says which version of each tool the app uses, with each official archive's address and
checksum. To change a tool, change it there; to go back, put the old version back. Its `sets` are in order, the newest first:
an app takes the first set whose `needsApp` is not newer than itself, so a set for a newer app never reaches an older one.
`gitAtLeast` is the oldest Git the app works with (null: any); Git is the PC's own, and the list's only for a Windows PC
without one.

Downloads every archive once into <out>/files, named by its SHA-256, and refuses one whose checksum is not the one written
down. Writes <out>/tools.json (what the app reads) and, with --key, <out>/tools.json.sig (Ed25519, base64). With --check the
tools of this PC's platform are unpacked and started. With --upload the archives the Hugging Face repo does not have yet are
uploaded, then the list and its signature in one commit (needs huggingface_hub and HF_TOKEN).
"""

import argparse
import base64
import hashlib
import json
import os
import platform
import shutil
import subprocess
import sys
import tempfile
import urllib.parse
import urllib.request

TOOLS = ("node", "uv", "ripgrep", "python", "git")
PLATFORMS = ("linux-x64", "linux-arm64", "windows-x64", "windows-arm64")


def sha256(path):
    with open(path, "rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def fetch(url, digest, folder):
    path = os.path.join(folder, digest)
    if os.path.exists(path) and sha256(path) == digest:
        return path
    print(f"downloading {url}", flush=True)
    with urllib.request.urlopen(url, timeout=60) as r, open(path + ".part", "wb") as f:
        shutil.copyfileobj(r, f)
    got = sha256(path + ".part")
    if got != digest:
        os.remove(path + ".part")
        sys.exit(f"{url}: the checksum is {got}, not {digest}")
    os.replace(path + ".part", path)
    return path


def make(sets, platforms, files_folder, store):
    out = []
    for s in sets:
        tools = {}
        for name in TOOLS:
            t = s["tools"][name]
            files = {}
            for p in platforms:
                if name == "git" and p not in t["files"]:
                    continue
                url, digest = t["files"][p]
                path = fetch(url, digest, files_folder)
                files[p] = {
                    "name": urllib.parse.unquote(url.rsplit("/", 1)[1]),
                    "sha256": digest,
                    "size": os.path.getsize(path),
                }
            tools[name] = {k: t[k] for k in ("version", "build") if k in t} | {"files": files}
        entry = {"needsApp": s["needsApp"], "notes": s["notes"], "tools": tools}
        if s.get("gitAtLeast"):
            entry["gitAtLeast"] = s["gitAtLeast"]
        out.append(entry)
    return {"format": 1, "store": store, "sets": out}


def sign(path, key):
    with tempfile.TemporaryDirectory() as tmp:
        sig = os.path.join(tmp, "sig.bin")
        subprocess.run(["openssl", "pkeyutl", "-sign", "-inkey", key, "-rawin", "-in", path, "-out", sig], check=True)
        with open(sig, "rb") as f, open(path + ".sig", "w") as out:
            out.write(base64.b64encode(f.read()).decode())


def here():
    arm = platform.machine().lower() in ("arm64", "aarch64")
    return f"{'windows' if os.name == 'nt' else 'linux'}-{'arm64' if arm else 'x64'}"


def check(tools_list, files_folder):
    """Unpacks the newest set's archives for this PC and starts each program."""
    p = here()
    win = p.startswith("windows")
    for name in TOOLS:
        t = tools_list["sets"][0]["tools"][name]
        f = t["files"].get(p)
        if f is None:
            continue
        with tempfile.TemporaryDirectory() as tmp:
            archive = os.path.join(tmp, f["name"])
            shutil.copy(os.path.join(files_folder, f["sha256"]), archive)
            top = os.path.join(tmp, "in")
            if archive.endswith(".7z.exe"):
                subprocess.run([archive, "-y", f"-o{top}"], check=True)   # (shows a window; the app takes the files out itself)
            else:
                shutil.unpack_archive(archive, top)
            inside = os.listdir(top)
            if len(inside) == 1 and os.path.isdir(os.path.join(top, inside[0])):
                top = os.path.join(top, inside[0])
            node = [os.path.join(top, "node.exe" if win else "bin/node")]
            npm = os.path.join(top, "node_modules" if win else "lib/node_modules", "npm", "bin", "npm-cli.js")
            programs = {
                "node": [node, node + [npm]],
                "uv": [[os.path.join(top, "uv.exe" if win else "uv")]],
                "ripgrep": [[os.path.join(top, "rg.exe" if win else "rg")]],
                "python": [[os.path.join(top, "python.exe" if win else "bin/python3.14")]],
                "git": [[os.path.join(top, "cmd", "git.exe")], [os.path.join(top, "bin", "bash.exe")]],
            }[name]
            for i, program in enumerate(programs):
                said = subprocess.run(program + ["--version"], check=True, capture_output=True, text=True).stdout
                print(f"{p} {name}: {said.splitlines()[0]}")
                # (Git says 2.56.1.windows.2 for 2.56.1.2)
                if i == 0 and t["version"] not in said.replace(".windows.", "."):
                    sys.exit(f"{name} says {said!r}, versions.json says {t['version']}")


def upload(out, repo, tools_list):
    from huggingface_hub import CommitOperationAdd, HfApi

    api = HfApi()
    there = set(api.list_repo_files(repo))
    names = {f["sha256"] for s in tools_list["sets"] for t in s["tools"].values() for f in t["files"].values()}
    if missing := sorted(names - there):
        api.create_commit(
            repo,
            [CommitOperationAdd(n, os.path.join(out, "files", n)) for n in missing],
            commit_message="tools of Run My AI",
        )
    if still := names - set(api.list_repo_files(repo)):
        sys.exit(f"{repo}: {len(still)} files are still missing after the upload")
    # the list last: whoever reads it finds every file it names
    api.create_commit(
        repo,
        [CommitOperationAdd(n, os.path.join(out, n)) for n in ("tools.json", "tools.json.sig")],
        commit_message="the tools list of Run My AI",
    )
    print(f"{repo}: {len(missing)} files uploaded, the list is published")


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("out")
    ap.add_argument("--platform", action="append", choices=PLATFORMS)
    ap.add_argument("--versions", default=os.path.join(os.path.dirname(os.path.abspath(__file__)), "versions.json"))
    ap.add_argument("--store", default="https://huggingface.co/runmyai/tokenwing-files/resolve/main/")
    ap.add_argument("--key")
    ap.add_argument("--upload")
    ap.add_argument("--check", action="store_true")
    args = ap.parse_args()
    if args.upload and (args.platform or not args.key):
        sys.exit("--upload needs every platform and --key")
    files = os.path.join(args.out, "files")
    os.makedirs(files, exist_ok=True)
    with open(args.versions) as f:
        sets = json.load(f)["sets"]
    tools_list = make(sets, args.platform or PLATFORMS, files, args.store)
    path = os.path.join(args.out, "tools.json")
    with open(path, "w", newline="\n") as f:
        json.dump(tools_list, f, indent=1)
        f.write("\n")
    if args.check:
        check(tools_list, files)
    if args.key:
        sign(path, args.key)
    if args.upload:
        upload(args.out, args.upload, tools_list)
    print(f"{path}: {len(sets)} set(s)")


if __name__ == "__main__":
    main()
