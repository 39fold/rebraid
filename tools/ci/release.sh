#!/usr/bin/env bash
# Run from the repository root with the verified artifact in dist/browser.
set -euo pipefail
export LC_ALL=C TZ=UTC
tag=$1
commit=$2
[[ $tag =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?$ ]]
[[ $commit =~ ^[0-9a-f]{40}$ ]]

mkdir -p .cache/agent-work/ci
work=$(mktemp -d "$PWD/.cache/agent-work/ci/release.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
zip="rebraid-$tag-browser.zip"
checksum="$zip.sha256"

# Use the offline manifest so the release and the service worker agree.
# Treat the build as data only. Do not source scripts or copy tests and logs.
mkdir "$work/site"
sed -n 's/^const ASSETS = \(.*\);$/\1/p' dist/browser/sw.js |
  jq -ser '
    if length != 1 or (.[0] | type) != "array" then error("Invalid offline manifest") else .[0][] end
    | select(. != "./")
    | if test("^\\./(licenses/)?[A-Za-z0-9][A-Za-z0-9._-]*$") then .[2:] else error("Unsafe asset name") end
  ' > "$work/assets"
echo sw.js >> "$work/assets"
sort -o "$work/assets" "$work/assets"
for file in index.html build-info.json app.js worker.js rebraid.wasm sqlite3.mjs sqlite3.wasm LICENSE NOTICE.md; do
  grep -Fxq "$file" "$work/assets" || { echo "Missing $file" >&2; exit 1; }
done
while IFS= read -r file; do
  source="dist/browser/$file"
  [[ -s $source && -f $source && ! -L $source ]]
  install -Dm644 "$source" "$work/site/$file"
  touch -t 200001010000 "$work/site/$file"
done < "$work/assets"
(
  cd "$work/site"
  zip -Xq9 "$work/$zip" -@ < "$work/assets"
)
cd "$work"
unzip -tq "$zip"
unzip -Z1 "$zip" | diff -u assets -
sha256sum "$zip" > "$checksum"
sha256sum -c "$checksum"

# Fail closed if the tag moved during verification. Never overwrite a published asset.
[[ $(gh api "repos/$GH_REPO/commits/refs/tags/$tag" --jq .sha) == "$commit" ]] || {
  echo "Release tag no longer points at the verified commit." >&2
  exit 1
}
if existing=$(gh release view "$tag" --json assets --jq '.assets[].name'); then
  missing=()
  for file in "$zip" "$checksum"; do
    if grep -Fxq "$file" <<< "$existing"; then
      gh release download "$tag" --pattern "$file" --dir previous
      cmp "previous/$file" "$file" || { echo "Refusing to replace $file" >&2; exit 1; }
    else
      missing+=("$file")
    fi
  done
  if ((${#missing[@]})); then gh release upload "$tag" "${missing[@]}"; fi
else
  flags=(--verify-tag --generate-notes --title "Rebraid $tag")
  if [[ $tag == *-* ]]; then flags+=(--prerelease); fi
  gh release create "$tag" "${flags[@]}" "$zip" "$checksum"
fi
gh release download "$tag" --pattern "$zip" --pattern "$checksum" --dir published
cmp "$checksum" "published/$checksum"
(cd published && sha256sum -c "$checksum")
