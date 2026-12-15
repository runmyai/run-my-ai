#!/usr/bin/env bash
# Collects the licence of every crate the helper pulls in (Linux + Windows
# targets) into assets/licenses/ (the copies the About page ships) and
# native/term-helper/vendor/<crate>/LICENSE (the in-repo sources the
# about_test compares against), then prints the bundledLicenses rows and
# the test source-map entries to paste into lib/ui/pages/about_page.dart
# and test/about_test.dart.
#
# Regenerate after any dependency change:
#   native/term-helper/scripts/collect-licenses.sh
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$(git rev-parse --show-toplevel)
REG=$(ls -d "$HOME"/.cargo/registry/src/*/ | head -1)

cargo fetch --target x86_64-pc-windows-msvc >/dev/null 2>&1 || true

# Unique "name version" pairs across both targets (normal edges only).
{ cargo tree -e normal --prefix none --format '{p}';
  cargo tree -e normal --target x86_64-pc-windows-msvc --prefix none --format '{p}'; } \
  | grep -E '^[a-zA-Z0-9_-]+ v[0-9]' | sort -u > /tmp/helper-crates.txt

# The helper crate itself is not third-party. One row per crate name
# (several versions of the same crate share its licence text).
grep -v '^term-helper ' /tmp/helper-crates.txt | awk '!seen[$1]++' > /tmp/helper-crates3p.txt

while read -r name ver _rest; do
  ver=${ver#v}
  src="$REG${name}-${ver}"
  lic=""
  for cand in LICENSE-MIT LICENSE-MIT.txt license-mit LICENSE.md LICENSE.txt LICENSE license.txt license; do
    if [ -f "$src/$cand" ]; then lic="$src/$cand"; break; fi
  done
  if [ -z "$lic" ]; then
    lic=$(ls "$src"/[Ll]ICEN[CS]E* 2>/dev/null | head -1 || true)
  fi
  if [ -z "$lic" ] && [ -f "$ROOT/native/term-helper/vendor/$name/LICENSE.md" ]; then
    # Vendored path dep (portable-pty precedent): its in-repo licence is the copy.
    lic="$ROOT/native/term-helper/vendor/$name/LICENSE.md"
  fi
  if [ -z "$lic" ]; then
    echo "NO LICENCE FILE for $name $ver ($src)" >&2
    exit 1
  fi
  mkdir -p "$ROOT/native/term-helper/vendor/$name"
  cp "$lic" "$ROOT/native/term-helper/vendor/$name/LICENSE"
  cp "$lic" "$ROOT/assets/licenses/LICENSE-$name"
done < /tmp/helper-crates3p.txt

echo "// bundledLicenses rows:"
while read -r name _ver; do
  printf "  ('%s', 'assets/licenses/LICENSE-%s'),\n" "$name" "$name"
done < /tmp/helper-crates3p.txt
echo "// about_test sources entries:"
while read -r name _ver; do
  printf "        'assets/licenses/LICENSE-%s': 'native/term-helper/vendor/%s/LICENSE',\n" "$name" "$name"
done < /tmp/helper-crates3p.txt
