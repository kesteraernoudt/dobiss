#!/usr/bin/env bash
set -euo pipefail

fail() { echo "::error::$*" >&2; exit 1; }
await_run() {
  local status
  while true; do
    status=$(gh api "repos/$1/actions/runs/$2" --jq '.conclusion // .status')
    case "$status" in
      success) return ;;
      queued|in_progress|waiting|requested|pending) sleep 10 ;;
      *) fail "Workflow ended with $status: https://github.com/$1/actions/runs/$2" ;;
    esac
  done
}
version_pattern='^(0|[1-9][0-9]*)(\.(0|[1-9][0-9]*)){1,2}$'
[[ $VERSION == auto || $VERSION =~ $version_pattern ]] || fail "Invalid integration version"
[[ -z $LIBRARY || $LIBRARY == auto || $LIBRARY =~ $version_pattern ]] || fail "Invalid library version"
repo=$GITHUB_REPOSITORY
lib_repo=${repo%/*}/pydobiss
manifest=custom_components/dobiss/manifest.json
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
gh auth setup-git
git config --global user.name "Dobiss Release"
git config --global user.email "dobiss-release@users.noreply.github.com"
gh repo clone "$repo" integration -- --branch dev --quiet
cd integration
latest=$(gh api "repos/$repo/releases/latest" --jq .tag_name)
next_version() {
  python3 - "$@" <<'PY'
import re, sys
mode, *versions = sys.argv[1:]
parts = []
for version in versions:
    if re.fullmatch(r"v?(0|[1-9][0-9]*)(\.(0|[1-9][0-9]*)){1,2}", version):
        p = list(map(int, version.removeprefix("v").split(".")))
        parts.append(p + [0] * (3 - len(p)))
if not parts:
    raise SystemExit("No numeric version baseline")
major, minor, patch = max(parts)
print(f"{major}.{minor + 1}" if mode == "minor" else f"{major}.{minor}.{patch + 1}")
PY
}
# Resolve automatic versions in preview only. Publish the exact previewed
# numbers to prevent a moving baseline or accidental version bump on retry.
if [[ $PREVIEW == false && ( $VERSION == auto || $LIBRARY == auto ) ]]; then
  fail "Run preview first, then publish with its explicit resolved versions"
fi
if [[ $VERSION == auto ]]; then
  VERSION=$(next_version minor "$latest" $(git tag --list 'v*'))
fi
tag=v$VERSION
newer() {
  python3 - "$1" "$2" <<'PY'
import sys
def key(value):
    parts = list(map(int, value.removeprefix("v").split(".")))
    return parts + [0] * (3 - len(parts))
sys.exit(0 if key(sys.argv[1]) > key(sys.argv[2]) else 1)
PY
}
check_manifest() {
  git show "$1:$manifest" | jq -e --arg v "$VERSION" --arg lib "$LIBRARY" '
    .version == $v and ($lib == "" or (.requirements | index("pydobiss==" + $lib) != null))
  ' >/dev/null
}
if [[ $latest == "$tag" ]]; then
  check_manifest "$tag" || fail "Published release has different versions"
  echo "$tag is already published."
  exit 0
fi
newer "$VERSION" "$latest" || fail "$VERSION must be newer than $latest"
current_pin=$(jq -er '[.requirements[] | select(startswith("pydobiss=="))] | select(length == 1) | .[0] | split("==")[1]' "$manifest")
integration_commits=$(git log --oneline origin/master..HEAD)
printf "%s\n" "$integration_commits"
library_commits=""
title="Release Dobiss $tag"
# A prior run may have merged successfully before publishing its release.
merged_sha=$(gh api --method GET "repos/$repo/pulls" -f state=closed -f head="${repo%/*}:dev" -f base=master --jq ".[] | select(.merged_at and .title == \"$title\") | .merge_commit_sha")
if [[ -n $merged_sha ]]; then
  check_manifest "$merged_sha" || fail "Previously merged release has different versions"
fi
if git rev-parse -q --verify "refs/tags/$tag" >/dev/null; then
  [[ -n $merged_sha && $(git rev-list -1 "$tag") == "$merged_sha" ]] || fail "Tag $tag is already in use"
fi
if [[ -n $LIBRARY ]]; then
  cd "$work"
  gh repo clone "$lib_repo" library -- --branch master --quiet
  cd library
  setup_version() {
    python3 -c 'import ast,sys; m=ast.parse(sys.stdin.read()); print(next(ast.literal_eval(k.value) for n in ast.walk(m) if isinstance(n, ast.Call) and getattr(n.func,"id",None)=="setup" for k in n.keywords if k.arg=="version"))'
  }
  if [[ $LIBRARY == auto ]]; then
    LIBRARY=$(next_version patch "$current_pin" "$(setup_version < setup.py)" $(git tag --list 'v*'))
  fi
  lib_tag=v$LIBRARY
  library_commits=$(git log --oneline -10)
  printf "%s\n" "$library_commits"
  if git rev-parse -q --verify "refs/tags/$lib_tag" >/dev/null; then
    git merge-base --is-ancestor "$lib_tag" HEAD || fail "Library tag is outside master"
    [[ $(git show "$lib_tag:setup.py" | setup_version) == "$LIBRARY" ]] || fail "Library tag/version mismatch"
  else
    old=$(setup_version < setup.py)
    newer "$LIBRARY" "$old" || fail "Library version must exceed $old"
    if [[ $PREVIEW == false ]]; then
      python3 - "$old" "$LIBRARY" <<'PY'
from pathlib import Path
import sys
p = Path("setup.py")
s = p.read_text()
key = f'version="{sys.argv[1]}"'
assert s.count(key) == 1, "Unexpected setup.py version declaration"
p.write_text(s.replace(key, f'version="{sys.argv[2]}"'))
PY
      git commit -am "Release pydobiss $lib_tag"
      git tag "$lib_tag"
      git push --atomic origin HEAD:master "refs/tags/$lib_tag"
    fi
  fi
  if [[ $PREVIEW == false ]]; then
    lib_sha=$(git rev-list -1 "$lib_tag")
    for attempt in {1..60}; do
      run=$(gh run list -R "$lib_repo" --workflow pypi.yml --event push --commit "$lib_sha" \
        --json databaseId,headBranch --jq ".[] | select(.headBranch == \"$lib_tag\") | .databaseId" | head -1)
      [[ -z $run ]] || break
      sleep 5
    done
    [[ -n $run ]] || fail "No PyPI workflow run found for $lib_tag"
    await_run "$lib_repo" "$run"
    python3 -m pip download --quiet --no-cache-dir --no-deps --only-binary=:all: \
      --index-url https://pypi.org/simple "pydobiss==$LIBRARY" -d "$work/wheel" || fail "Wheel unavailable. Retry this release after PyPI indexes it."
  fi
fi
cd "$work/integration"
echo "Dobiss $latest -> $tag, pydobiss $current_pin -> ${LIBRARY:-$current_pin}"
if [[ -n ${GITHUB_STEP_SUMMARY:-} ]]; then
  {
    printf '## Dobiss release plan\n\n'
    printf '| Component | Current | Selected |\n|---|---|---|\n'
    printf '| Dobiss | %s | %s |\n' "$latest" "$tag"
    printf '| pydobiss | %s | %s |\n' "$current_pin" "${LIBRARY:-$current_pin (unchanged)}"
    printf '\n### Dobiss changes\n\n'
    printf '%s\n' "$integration_commits" | sed 's/^/    /'
    if [[ -n $LIBRARY ]]; then
      printf '\n### Recent pydobiss commits (last 10)\n\n'
      printf '%s\n' "$library_commits" | sed 's/^/    /'
    fi
    if [[ $PREVIEW == true ]]; then
      printf '\n**Preview only — nothing published.** Run again on dev with preview unchecked and explicit versions:\n\n'
      printf -- '- Dobiss: `%s`\n- pydobiss: `%s`\n' "$VERSION" "${LIBRARY:-leave empty}"
    else
      printf '\nPublishing requested; see job status for final outcome.\n'
    fi
  } >> "$GITHUB_STEP_SUMMARY"
fi
[[ $PREVIEW == false ]] || { echo "Preview complete."; exit 0; }
if [[ -z $merged_sha ]]; then
  jq --indent 2 --arg v "$VERSION" --arg lib "$LIBRARY" '
    .version = $v | if $lib != "" then
      .requirements |= map(if startswith("pydobiss==") then "pydobiss==" + $lib else . end)
    else . end' "$manifest" > "$work/manifest"
  cp "$work/manifest" "$manifest"
  if ! git diff --quiet; then
    git commit -am "$title"
    git push origin HEAD:dev
  fi
  head_sha=$(git rev-parse HEAD)
  pr=$(gh pr list -R "$repo" --head dev --base master --json number --jq '.[0].number // empty')
  if [[ -z $pr ]]; then
    pr=$(gh pr create -R "$repo" --head dev --base master --title "$title" --body "Publish $tag after integration validation.")
  else
    gh api --method PATCH "repos/$repo/pulls/$pr" -f title="$title" --silent
  fi
  # Wait for the PR validation workflow specifically, including when checks are still registering.
  for attempt in {1..60}; do
    run=$(gh run list -R "$repo" --workflow tests.yaml --event pull_request --commit "$head_sha" \
      --json databaseId,headBranch --jq '.[] | select(.headBranch == "dev") | .databaseId' | head -1)
    [[ -z $run ]] || break
    sleep 5
  done
  [[ -n $run ]] || fail "No integration checks found for $head_sha"
  await_run "$repo" "$run"
  gh pr merge "$pr" -R "$repo" --merge --match-head-commit "$head_sha"
  merged_sha=$(gh pr view "$pr" -R "$repo" --json mergeCommit --jq .mergeCommit.oid)
fi
git fetch origin master
check_manifest "$merged_sha" || fail "Unexpected merged manifest"
gh release create "$tag" -R "$repo" --target "$merged_sha" --title "$tag" --generate-notes \
  --notes-start-tag "$latest" --notes "${LIBRARY:+Updates pydobiss to [$LIBRARY](https://github.com/$lib_repo/commits/v$LIBRARY).}"

if [[ -n ${GITHUB_STEP_SUMMARY:-} ]]; then
  printf '\n**Published [Dobiss %s](https://github.com/%s/releases/tag/%s).**\n' "$tag" "$repo" "$tag" >> "$GITHUB_STEP_SUMMARY"
fi
