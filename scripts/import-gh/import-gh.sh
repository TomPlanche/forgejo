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

# Pull mirror source is the upstream repo (A), not the fork (B): Forgejo becomes the primary place to work, B stays a passive push-mirror target used only to open PRs against A.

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
  parent_clone_url=$(echo "$detail" | jq -r '.parent.clone_url // empty')
  clone_url=$(echo "$detail" | jq -r '.clone_url')
  pull_source_url="${parent_clone_url:-$clone_url}"

  echo "==> ${fork_full_name} (upstream: ${parent_full_name:-unknown})"

  if ! confirm_import "$fork_full_name" "$parent_full_name"; then
    echo "    skipped"
    continue
  fi

  http_code=$(curl -s -o /tmp/migrate_resp.json -w "%{http_code}" \
    -X POST "${FORGEJO_URL}/api/v1/repos/migrate" \
    -H "Authorization: token ${FORGEJO_TOKEN}" \
    -H "Content-Type: application/json" \
    -d @- <<EOF
{
  "clone_addr": "${pull_source_url}",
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
