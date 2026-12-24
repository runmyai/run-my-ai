#!/usr/bin/env bash
# Adds Run My AI's command line (bin/runmyai.dart) to a Flutter release bundle (Linux, or Windows from Git Bash) as its
# cli folder. The app makes the `runmyai` terminal command from it at each start (lib/cli/terminal_command.dart); in the
# AppImage, AppRun runs it when the AppImage is started by that name (build_appimage.sh).
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
ARCH_NAME=""
while [ $# -gt 0 ]; do
  case "$1" in
    --arch) ARCH_NAME="$2"; shift 2 ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
done
if [ -z "$ARCH_NAME" ]; then
  case "$(uname -m)" in
    x86_64|amd64) ARCH_NAME="x64" ;;
    aarch64|arm64) ARCH_NAME="arm64" ;;
    *) echo "Unsupported host architecture: $(uname -m)" >&2; exit 2 ;;
  esac
fi

case "$(uname -s)" in
  MINGW*|MSYS*) SYSTEM=windows EXE=.exe BUNDLE="$REPO_DIR/build/windows/$ARCH_NAME/runner/Release" ;;
  *) SYSTEM=linux EXE= BUNDLE="$REPO_DIR/build/linux/$ARCH_NAME/release/bundle" ;;
esac
if [ ! -x "$BUNDLE/runmyai$EXE" ]; then
  echo "Missing release bundle at: $BUNDLE (run flutter build $SYSTEM --release first)" >&2
  exit 1
fi

OUT="$REPO_DIR/build/cli"
rm -rf "$OUT" "$BUNDLE/cli"
(cd "$REPO_DIR" && "${DART:-dart}" build cli -t bin/runmyai.dart -o "$OUT")
mkdir -p "$BUNDLE/cli"
cp -a "$OUT/bundle/bin" "$OUT/bundle/lib" "$BUNDLE/cli/"
# the command line uses none of the window's libraries (PDF pages, the chat index)
rm -f "$BUNDLE"/cli/lib/{lib,}{pdfium,pdfrx_pdfium_gate,sqlite3}.{so,dll}

"$BUNDLE/cli/bin/runmyai$EXE" version
