#!/usr/bin/env bash
# Adds the harness to a Flutter release bundle as harness/: the built harness (harness/packages/coding-agent's
# dist/bundle, run by the app with its own Node) and the terminal helper (native/term-helper) inside it, where the app
# looks for them (lib/harness/harness_setup.dart). Linux and Windows (Git Bash); needs Node with npm and Rust's cargo.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PLATFORM="" ARCH_NAME=""
while [ $# -gt 0 ]; do
  case "$1" in
    --platform) PLATFORM="$2"; shift 2 ;;
    --arch) ARCH_NAME="$2"; shift 2 ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
done
case "$PLATFORM" in
  linux) BUNDLE="$REPO_DIR/build/linux/$ARCH_NAME/release/bundle"; EXE=runmyai; HELPER=term-helper ;;
  windows) BUNDLE="$REPO_DIR/build/windows/$ARCH_NAME/runner/Release"; EXE=runmyai.exe; HELPER=term-helper.exe ;;
  *) echo "Usage: $0 --platform linux|windows --arch x64|arm64" >&2; exit 2 ;;
esac
if [ ! -f "$BUNDLE/$EXE" ]; then
  echo "Missing release bundle at: $BUNDLE (run flutter build $PLATFORM --release first)" >&2
  exit 1
fi

# (no install steps: only packages of the tests and examples have any, and they need a compiler where no ready-made file is)
(cd "$REPO_DIR/harness" && npm ci --ignore-scripts && npm run build)
DIST="$REPO_DIR/harness/packages/coding-agent/dist/bundle"
[ -f "$DIST/cli.js" ] || { echo "The harness build made no $DIST/cli.js" >&2; exit 1; }
rm -rf "$BUNDLE/harness"
cp -a "$DIST" "$BUNDLE/harness"
# the packages the bundle leaves out on purpose and loads at run time: photon-node resizes images, quickjs-wasi runs
# code-mode scripts; neither has dependencies of its own (tool/packaging/smoke_harness.mjs checks nothing else is missing)
for pkg in @silvia-odwyer/photon-node quickjs-wasi; do
  mkdir -p "$BUNDLE/harness/node_modules/$(dirname "$pkg")"
  cp -a "$REPO_DIR/harness/node_modules/$pkg" "$BUNDLE/harness/node_modules/$pkg"
done

# (rustup takes the toolchain native/term-helper/rust-toolchain.toml pins)
(cd "$REPO_DIR/native/term-helper" && cargo build --release --locked)
cp "$REPO_DIR/native/term-helper/target/release/$HELPER" "$BUNDLE/harness/$HELPER"

[ -s "$BUNDLE/harness/$HELPER" ] && echo "Added the harness and $HELPER to $BUNDLE/harness"
