#!/usr/bin/env bash
# No network access. Model new, interrupted and repeated GitHub releases.
set -euo pipefail
mkdir -p .cache/agent-work/ci
work=$(mktemp -d "$PWD/.cache/agent-work/ci/release-test.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
script="$PWD/tools/ci/release.sh"
cd "$work"
mkdir -p dist/browser/{tests,licenses}
printf '%s\n' 'const ASSETS = ["./","./index.html","./build-info.json","./app.js","./worker.js","./rebraid.wasm","./sqlite3.mjs","./sqlite3.wasm","./LICENSE","./NOTICE.md","./licenses/SQLite-runtime.txt"];' > dist/browser/sw.js
for file in index.html build-info.json app.js worker.js rebraid.wasm sqlite3.mjs sqlite3.wasm LICENSE NOTICE.md licenses/SQLite-runtime.txt tests/suite.js; do
  echo "$file" > "dist/browser/$file"
done

export GH_REPO=local/fixture
export FIXTURE="$work"
export SHA=1111111111111111111111111111111111111111
gh() {
  case "$1 ${2:-}" in
    'api '*) echo "$SHA" ;;
    'release view') [[ -d $FIXTURE/remote ]] || return 1; find "$FIXTURE/remote" -type f -printf '%f\n' ;;
    'release create')
      [[ "$*" == *--verify-tag* && "$*" == *--prerelease* ]] || return 1
      mkdir "$FIXTURE/remote"
      cp -- "${@: -2}" "$FIXTURE/remote/" ;;
    'release upload')
      shift 3
      for file in "$@"; do [[ ! -f $FIXTURE/remote/$file ]] || return 1; cp "$file" "$FIXTURE/remote/"; done ;;
    'release download')
      shift 3
      local files=()
      while [[ $1 == --pattern ]]; do files+=("$FIXTURE/remote/$2"); shift 2; done
      mkdir -p "$2"
      cp "${files[@]}" "$2/" ;;
    *) return 1 ;;
  esac
}
export -f gh
tag=v1.2.3-rc.1
zip="rebraid-$tag-browser.zip"
bash "$script" "$tag" "$SHA"
unzip -Z1 "remote/$zip" > files
grep -Fxq 'licenses/SQLite-runtime.txt' files
if grep -q '^tests/' files; then exit 1; fi
rm "remote/$zip.sha256"
bash "$script" "$tag" "$SHA"
bash "$script" "$tag" "$SHA"
if bash "$script" "$tag" 2222222222222222222222222222222222222222; then exit 1; fi
echo 'different' > dist/browser/app.js
if bash "$script" "$tag" "$SHA"; then exit 1; fi
(cd remote && sha256sum -c "$zip.sha256")
rm dist/browser/rebraid.wasm
if bash "$script" "$tag" "$SHA"; then exit 1; fi
echo 'Release checks passed.'
