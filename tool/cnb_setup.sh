#!/usr/bin/env bash
# One-time setup of the CNB mirror (docs/DESIGN.md ADR-21): creates the organization and public repository on CNB,
# then stores the repository name and token in GitHub so the mirror-cnb workflow can run.
# usage: CNB_TOKEN_FILE=<file holding the token> bash tool/cnb_setup.sh [org] [repo]
# Token scopes needed: group-manage:rw, group-resource:rw, repo-contents:rw, repo-release:rw.
# The app's mirror address (mirrorFeedUrl in updates.dart) must name the same org/repo.
set -euo pipefail

org=${1:-sshairy}
repo=${2:-sshairy}
token=$(tr -d '\r\n' < "${CNB_TOKEN_FILE:?set CNB_TOKEN_FILE}")
api=https://api.cnb.cool
call() { curl -sS -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $token" -H 'Accept: application/vnd.cnb.api+json' \
  -H 'Content-Type: application/json' "$@"; }

echo "Organization $org: HTTP $(jq -n --arg p "$org" '{path:$p,description:"Sshairy"}' | call -X POST "$api/groups" -d @-)"
echo "Repository $org/$repo: HTTP $(jq -n --arg n "$repo" '{name:$n,description:"Sshairy release mirror",visibility:"public"}' | call -X POST "$api/$org/-/repos" -d @-)"
code=$(call "$api/$org/$repo/-/releases?page_size=1")
[[ "$code" == 200 ]] || { echo "Cannot read $org/$repo (HTTP $code): check the names and token scopes"; exit 1; }

printf '%s' "$token" | gh secret set CNB_TOKEN
gh variable set CNB_REPO --body "$org/$repo"
echo "Done. Mirror an existing release with: gh workflow run mirror-cnb.yml -f tag=<tag>"
