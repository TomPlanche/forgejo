#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -f "${script_dir}/.env" ]]; then
  set -a
  # shellcheck disable=SC1091
  source "${script_dir}/.env"
  set +a
fi

: "${FORGEJO_URL:?export FORGEJO_URL, e.g. https://git.tomplanche.com}"
: "${FORGEJO_TOKEN:?export FORGEJO_TOKEN with your Forgejo PAT}"
: "${GITHUB_TOKEN:?export GITHUB_TOKEN with your GitHub PAT}"
: "${GITHUB_USER:?export GITHUB_USER, e.g. tomplanche}"
: "${TARGET_OWNER:?export TARGET_OWNER, target Forgejo user/org}"

AUTO_CONFIRM="${AUTO_CONFIRM:-false}"
MIRROR_INTERVAL="${MIRROR_INTERVAL:-10m}"

# Each repo gets both a pull mirror (from GitHub) and a push mirror (to GitHub), see ensure_push_mirror.

# Reads from /dev/tty: the main loop's stdin is already the piped repo list, not the keyboard.
confirm_import() {
  local fork_full_name="$1"
  local parent_full_name="$2"

  if [[ "$AUTO_CONFIRM" == "true" ]]; then
    return 0
  fi

  local answer
  if ! read -r -p "    Import ${fork_full_name} (upstream: ${parent_full_name:-unknown})? [y/N] " answer < /dev/tty; then
    return 1
  fi

  case "$answer" in
    y|Y|yes|Yes) return 0 ;;
    *) return 1 ;;
  esac
}

# Forgejo does not rewrite github.com/.../blob/... image links to raw content like github.com does, so they render broken.
# Fixed via a local clone + commit (not the Contents API) so the commit is signed with our own key, not GitHub's web-flow key.
fix_readme_blob_images() {
  local full_name="$1"
  local can_push="$2"
  local default_branch="$3"

  if [[ "$can_push" != "true" ]]; then
    return 0
  fi

  local readme_path
  readme_path=$(curl -sf -H "Authorization: token ${GITHUB_TOKEN}" \
    "https://api.github.com/repos/${full_name}/readme" 2>/dev/null | jq -r '.path // empty')

  if [[ -z "$readme_path" ]]; then
    return 0
  fi

  local clone_dir
  clone_dir=$(mktemp -d)

  if ! GIT_LFS_SKIP_SMUDGE=1 git clone --quiet --depth 1 --branch "$default_branch" \
    "https://x-access-token:${GITHUB_TOKEN}@github.com/${full_name}.git" "$clone_dir" 2>/dev/null; then
    echo "    README: could not clone ${full_name} to check it, skipping fix"

    rm -rf "$clone_dir"

    return 0
  fi

  local target_file="${clone_dir}/${readme_path}"
  if [[ ! -f "$target_file" ]]; then
    rm -rf "$clone_dir"

    return 0
  fi

  local before_file
  before_file=$(mktemp)
  cp "$target_file" "$before_file"

  sed -E -i.bak "s#github\.com/([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)/blob/([^)\" ]+\.(png|jpe?g|gif|webp|svg))#raw.githubusercontent.com/\1/\2#g" \
    "$target_file"
  rm -f "${target_file}.bak"

  if diff -q "$before_file" "$target_file" >/dev/null; then
    echo "    README: no broken blob image links found"

    rm -f "$before_file"
    rm -rf "$clone_dir"

    return 0
  fi

  if (
    cd "$clone_dir" &&
    git add "$readme_path" &&
    git commit --quiet -m "fix: rewrite GitHub blob image links to raw.githubusercontent.com" &&
    git push --quiet origin "HEAD:${default_branch}"
  ); then
    echo "    README: fixed broken blob image links, pushed to ${full_name}"
  else
    echo "    README: fix failed to commit/push, see git output above"
  fi

  rm -f "$before_file"
  rm -rf "$clone_dir"
}

# Adds a push mirror back to the same GitHub fork if one isn't already configured.
ensure_push_mirror() {
  local owner="$1"
  local repo="$2"
  local remote_url="$3"

  local existing
  existing=$(curl -sf -H "Authorization: token ${FORGEJO_TOKEN}" \
    "${FORGEJO_URL}/api/v1/repos/${owner}/${repo}/push_mirrors" 2>/dev/null) || existing='[]'

  if echo "$existing" | jq -e --arg url "$remote_url" \
    '(. // [])[] | select(.remote_address == $url)' >/dev/null 2>&1; then

    echo "    push mirror: already configured"

    return 0
  fi

  local http_code
  http_code=$(curl -s -o /tmp/push_mirror_resp.json -w "%{http_code}" \
    -X POST "${FORGEJO_URL}/api/v1/repos/${owner}/${repo}/push_mirrors" \
    -H "Authorization: token ${FORGEJO_TOKEN}" \
    -H "Content-Type: application/json" \
    -d @- <<EOF
{
  "remote_address": "${remote_url}",
  "remote_username": "${GITHUB_USER}",
  "remote_password": "${GITHUB_TOKEN}",
  "interval": "${MIRROR_INTERVAL}",
  "sync_on_commit": true
}
EOF
  )

  case "$http_code" in
    200|201) echo "    push mirror: configured -> ${remote_url}" ;;
    *)
      echo "    push mirror: setup failed (HTTP $http_code):"
      jq -r '.message // .' /tmp/push_mirror_resp.json
      ;;
  esac
}

uid=$(curl -sf -H "Authorization: token ${FORGEJO_TOKEN}" \
  "${FORGEJO_URL}/api/v1/users/${TARGET_OWNER}" | jq '.id')

# List all your GitHub forks (paginate if you have more than 100)
forks_json=$(curl -sf -H "Authorization: token ${GITHUB_TOKEN}" \
  "https://api.github.com/users/${GITHUB_USER}/repos?type=forks&per_page=100")

echo "${forks_json}" | jq -c '.[]' | while read -r repo_json; do
  fork_full_name=$(echo "$repo_json" | jq -r '.full_name')
  name=$(echo "$repo_json" | jq -r '.name')

  # The list endpoint doesn't always include .parent, so fetch the detail
  detail=$(curl -sf -H "Authorization: token ${GITHUB_TOKEN}" \
    "https://api.github.com/repos/${fork_full_name}")

  parent_full_name=$(echo "$detail" | jq -r '.parent.full_name // empty')
  clone_url=$(echo "$detail" | jq -r '.clone_url')
  can_push=$(echo "$detail" | jq -r '.permissions.push // false')
  default_branch=$(echo "$detail" | jq -r '.default_branch')

  echo "==> ${fork_full_name} (upstream: ${parent_full_name:-unknown})"

  if ! confirm_import "$fork_full_name" "$parent_full_name"; then
    echo "    skipped"
    continue
  fi

  fix_readme_blob_images "$fork_full_name" "$can_push" "$default_branch"

  http_code=$(curl -s -o /tmp/migrate_resp.json -w "%{http_code}" \
    -X POST "${FORGEJO_URL}/api/v1/repos/migrate" \
    -H "Authorization: token ${FORGEJO_TOKEN}" \
    -H "Content-Type: application/json" \
    -d @- <<EOF
{
  "clone_addr": "${clone_url}",
  "service": "github",
  "auth_token": "${GITHUB_TOKEN}",
  "uid": ${uid},
  "repo_name": "${name}",
  "mirror": true,
  "mirror_interval": "${MIRROR_INTERVAL}",
  "private": false,
  "description": "Fork of ${parent_full_name:-github.com/${fork_full_name}}",
  "wiki": true,
  "labels": true,
  "issues": true,
  "milestones": true,
  "pull_requests": true,
  "releases": true,
  "lfs": true
}
EOF
  )

  case "$http_code" in
    201) echo "    migration: OK (pull mirror active)" ;;
    409)
      echo "    migration: already exists on Forgejo"
      echo "    triggering mirror sync to pull the latest changes"
      curl -s -o /dev/null -X POST \
        -H "Authorization: token ${FORGEJO_TOKEN}" \
        "${FORGEJO_URL}/api/v1/repos/${TARGET_OWNER}/${name}/mirror-sync"
      ;;
    *) echo "    migration: failed (HTTP $http_code):"; jq -r '.message // .' /tmp/migrate_resp.json ;;
  esac

  if [[ "$http_code" == "201" || "$http_code" == "409" ]]; then
    ensure_push_mirror "$TARGET_OWNER" "$name" "$clone_url"
  fi

  sleep 2
done
