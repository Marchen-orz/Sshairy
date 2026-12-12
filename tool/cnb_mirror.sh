#!/usr/bin/env bash
# Copies one published GitHub release to the CNB mirror and refreshes the static feed the app reads when its
# update route is "mirror" or "auto" (docs/DESIGN.md ADR-21). Safe to run again for the same tag.
# usage: bash tool/cnb_mirror.sh <tag>      env: CNB_TOKEN, CNB_REPO (org/repo), GH_REPO, GH_TOKEN
# CNB_API, CNB_SITE and CNB_GIT replace the CNB addresses (used to rehearse the script against a local stand-in).
# Run from a full checkout (fetch-depth: 0) of the repository.
set -euo pipefail

tag=${1:?usage: cnb_mirror.sh <tag>}
: "${CNB_TOKEN:?}" "${CNB_REPO:?}" "${GH_REPO:?}"
api=${CNB_API:-https://api.cnb.cool}
site=${CNB_SITE:-https://cnb.cool}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

cnb() { curl -fsS --retry 3 --retry-delay 5 -H "Authorization: Bearer $CNB_TOKEN" -H 'Accept: application/vnd.cnb.api+json' "$@"; }
json() { cnb -H 'Content-Type: application/json' "$@"; }

echo "Downloading $tag from GitHub"
mkdir "$work/dist"
gh release download "$tag" --dir "$work/dist"
gh release view "$tag" --json name,body,isPrerelease > "$work/meta.json"
[[ -f "$work/dist/SHA256SUMS" ]] || { echo "SHA256SUMS is missing from $tag"; exit 1; }

echo "Pushing the code and tags"
remote=${CNB_GIT:-"https://cnb:${CNB_TOKEN}@cnb.cool/${CNB_REPO}.git"}
git push --force "$remote" "refs/remotes/origin/main:refs/heads/main" "refs/tags/$tag:refs/tags/$tag" "HEAD:refs/tags/feed"

# Finds or creates the release for a tag and prints its id; a found one takes the current title and notes.
release_id() {
  local tag=$1 title=$2 body=$3 prerelease=$4 latest=$5 id
  id=$(cnb "$api/$CNB_REPO/-/releases/tags/$tag" 2>/dev/null | jq -r '.id // empty' || true)
  if [[ -n "$id" ]]; then
    jq -n --arg n "$title" --arg b "$body" '{name:$n,body:$b}' |
      json -X PATCH "$api/$CNB_REPO/-/releases/$id" -d @- -o /dev/null
  else
    id=$(jq -n --arg t "$tag" --arg n "$title" --arg b "$body" --argjson p "$prerelease" --arg l "$latest"       '{tag_name:$t,name:$n,body:$b,draft:false,prerelease:$p,make_latest:$l}' |
      json -X POST "$api/$CNB_REPO/-/releases" -d @- | jq -r '.id // empty')
  fi
  [[ -n "$id" ]] || { echo "Could not get a release id for $tag"; exit 1; }
  printf '%s' "$id"
}

# Uploads one file, replacing a same-named one: ask for a signed address, PUT the bytes, then confirm.
upload() {
  local id=$1 file=$2 name size answer url verify sep=?
  name=$(basename "$file")
  size=$(stat -c %s "$file")
  answer=$(jq -n --arg n "$name" --argjson s "$size" '{asset_name:$n,size:$s,overwrite:true,ttl:0}' |
    json -X POST "$api/$CNB_REPO/-/releases/$id/asset-upload-url" -d @-)
  url=$(jq -r '.upload_url' <<<"$answer")
  verify=$(jq -r '.verify_url' <<<"$answer")
  [[ "$url" == http* ]] || { echo "No upload address for $name"; exit 1; }
  [[ "$verify" == http* ]] || verify="$api$verify"
  [[ "$verify" == *\?* ]] && sep='&'
  curl -fsS --retry 3 --retry-delay 5 -T "$file" "$url" -o /dev/null
  cnb -X POST "${verify}${sep}ttl=0" -o /dev/null
  echo "  uploaded $name ($size bytes)"
}

echo "Creating the release on CNB"
id=$(release_id "$tag" "$(jq -r .name "$work/meta.json")" "$(jq -r .body "$work/meta.json")" "$(jq .isPrerelease "$work/meta.json")" true)
# A rerun keeps files already there with the same name and size, so fixing the notes does not resend every package.
have=$(cnb "$api/$CNB_REPO/-/releases/tags/$tag" | jq -r '.assets[]? | "\(.name) \(.size)"')
mirror() {
  local name size
  name=$(basename "$1")
  size=$(stat -c %s "$1")
  if grep -qxF "$name $size" <<<"$have"; then echo "  kept $name"; else upload "$id" "$1"; fi
}
# Checksums go last: the feed only lists a release once it has them, so a half-uploaded release is never offered.
for file in "$work"/dist/*; do
  [[ "$(basename "$file")" == SHA256SUMS ]] || mirror "$file"
done
mirror "$work/dist/SHA256SUMS"

echo "Refreshing the feed"
cnb "$api/$CNB_REPO/-/releases?page=1&page_size=20" |
  jq --arg page "$site/$CNB_REPO/-/releases" '[.[]
    | select(.draft == false and .prerelease == false and .tag_name != "feed")
    | select(any(.assets[]?; .name == "SHA256SUMS"))
    | {tag_name, name, body, draft: false, prerelease: false, html_url: $page,
       assets: [.assets[] | {name, size, browser_download_url}]}]' > "$work/releases.json"
[[ "$(jq length "$work/releases.json")" -gt 0 ]] || { echo "The feed would be empty"; exit 1; }
feed=$(release_id feed feed "Update feed for the app. Not a release." true false)
upload "$feed" "$work/releases.json"

echo "Checking anonymous access"
curl -fsSL --retry 3 "$site/$CNB_REPO/-/releases/download/feed/releases.json" | jq -e --arg t "$tag" 'any(.[]; .tag_name == $t)' >/dev/null
first=$(jq -r --arg t "$tag" '.[] | select(.tag_name == $t) | .assets[0].browser_download_url' "$work/releases.json")
curl -fsSL --retry 3 -r 0-0 -o /dev/null "$first"
echo "Mirrored $tag to $site/$CNB_REPO"
