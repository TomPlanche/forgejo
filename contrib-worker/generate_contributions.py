"""Recomputes the real per-day commit heatmap for TARGET_USER, the way GitHub's contribution graph works, instead of Forgejo's own dashboard heatmap.

Forgejo's dashboard heatmap only counts "Action" log events (push/create/etc.) recorded at the time they happened on this instance, so a migrated repo's pre-existing commits never show up there no matter how old or recent they actually are. This walks every repo's real commit history instead. See the README for the full explanation.

Runs forever, sleeping INTERVAL seconds between passes, and writes the result as {timestamp, contributions} pairs (same shape as Forgejo's own heatmap API) to OUTPUT_PATH.

Uses only the standard library, so the stock python:3-alpine image can run it directly: no build step, no pip install.
"""

import json
import os
import sys
import time
import urllib.error
import urllib.request
from datetime import UTC, datetime, timedelta

FORGEJO_URL = os.environ.get("FORGEJO_URL", "http://forgejo:3000").rstrip("/")
TOKEN = os.environ["CONTRIB_TOKEN"]
TARGET_USER = os.environ.get("TARGET_USER", "tom")
OUTPUT_PATH = os.environ.get("OUTPUT_PATH", "/output/contributions.json")
INTERVAL = int(os.environ.get("INTERVAL", "60"))
WINDOW_DAYS = 371  # ~53 weeks, matches the native heatmap's ~12 month window
PAGE_SIZE = 50
MAX_PAGES_PER_REPO = 500  # safety cap: 25k commits/repo before we give up


def api(path):
    """Issues an authenticated GET against the Forgejo API and returns the parsed JSON body.

    Args:
        path: Request path, starting with "/", relative to FORGEJO_URL.

    Returns:
        The decoded JSON response body.
    """
    req = urllib.request.Request(
        f"{FORGEJO_URL}{path}",
        headers={"Authorization": f"token {TOKEN}"},
    )
    with urllib.request.urlopen(req, timeout=30) as resp:
        return json.loads(resp.read())


def get_user_id(username):
    """Returns the numeric account id for username."""
    return api(f"/api/v1/users/{username}")["id"]


def get_repos():
    """Returns every repo the token owner can see (own and collaborator), across all pages."""
    repos = []
    page = 1
    while True:
        batch = api(f"/api/v1/user/repos?limit={PAGE_SIZE}&page={page}")
        if not batch:
            return repos
        repos.extend(batch)
        page += 1


def count_commits(owner, repo, branch, user_id, cutoff):
    """Returns per-day commit counts for one repo, authored by user_id, no older than cutoff.

    Deliberately does not stop paginating on the first commit older than cutoff. The API returns commits in the branch's topological/DAG order, not sorted by author date, so a single backdated or rebased commit can sit between two commits that are actually within the window, and an early exit there silently drops the real ones that follow. Verified by hand: a real repo with one 2020-dated commit pushed on top of otherwise-2026 history reproduced exactly this. Always walking the full history (bounded by MAX_PAGES_PER_REPO) is the only version of this that's actually correct.

    Args:
        owner: Repository owner's username.
        repo: Repository name.
        branch: Branch to walk.
        user_id: Only commits whose resolved author matches this account id are counted.
        cutoff: Timezone-aware datetime; commits authored before this are excluded.

    Returns:
        Dict mapping "YYYY-MM-DD" strings to commit counts.
    """
    counts = {}
    page = 1
    while page <= MAX_PAGES_PER_REPO:
        url = (
            f"/api/v1/repos/{owner}/{repo}/commits"
            f"?sha={branch}&limit={PAGE_SIZE}&page={page}"
            f"&stat=false&verification=false&files=false"
        )
        try:
            batch = api(url)
        except urllib.error.HTTPError as e:
            # 409: empty repo/branch, 404: branch or repo vanished mid-run
            if e.code in (404, 409):
                return counts
            raise

        if not batch:
            return counts

        for commit in batch:
            author = commit.get("author")
            if not author or author.get("id") != user_id:
                continue
            date_str = commit["commit"]["author"]["date"]
            date = datetime.fromisoformat(date_str.replace("Z", "+00:00"))
            if date < cutoff:
                continue
            day = date.strftime("%Y-%m-%d")
            counts[day] = counts.get(day, 0) + 1

        if len(batch) < PAGE_SIZE:
            return counts
        page += 1

    return counts


def run_once(user_id, cutoff):
    """Rebuilds the heatmap cache file from scratch and returns the total contribution count.

    Args:
        user_id: Numeric account id to attribute commits to.
        cutoff: Timezone-aware datetime; commits authored before this are excluded.

    Returns:
        Total number of matching commits across all repos.
    """
    totals = {}
    for repo in get_repos():
        if repo.get("empty"):
            continue
        branch = repo.get("default_branch") or "main"
        owner = repo["owner"]["login"]
        name = repo["name"]
        try:
            counts = count_commits(owner, name, branch, user_id, cutoff)
        except Exception as e:
            print(f"skipping {owner}/{name}: {e}", file=sys.stderr, flush=True)
            continue
        for day, n in counts.items():
            totals[day] = totals.get(day, 0) + n

    heatmap = [
        {
            "timestamp": int(datetime.strptime(day, "%Y-%m-%d").replace(tzinfo=UTC).timestamp()),
            "contributions": n,
        }
        for day, n in sorted(totals.items())
    ]

    os.makedirs(os.path.dirname(OUTPUT_PATH), exist_ok=True)
    tmp_path = OUTPUT_PATH + ".tmp"
    with open(tmp_path, "w") as f:
        json.dump(heatmap, f)
    os.replace(tmp_path, OUTPUT_PATH)  # atomic: readers never see a partial file

    return sum(totals.values())


def main():
    """Resolves the target account once, then regenerates the heatmap cache every INTERVAL seconds forever."""
    # Forgejo may not be ready yet right after container start (or may be mid-restart later, e.g. after a FORGEJO__* env var change), so retry instead of letting an unhandled exception kill the whole worker.
    user_id = None
    while user_id is None:
        try:
            user_id = get_user_id(TARGET_USER)
        except Exception as e:
            print(f"waiting for forgejo: {e}", file=sys.stderr, flush=True)
            time.sleep(INTERVAL)
    print(f"resolved {TARGET_USER} -> user id {user_id}", flush=True)

    while True:
        cutoff = datetime.now(UTC) - timedelta(days=WINDOW_DAYS)
        started = time.monotonic()
        try:
            total = run_once(user_id, cutoff)
            elapsed = time.monotonic() - started
            print(
                f"wrote {OUTPUT_PATH}: {total} contributions in {elapsed:.1f}s",
                flush=True,
            )
        except Exception as e:
            print(f"pass failed: {e}", file=sys.stderr, flush=True)
        time.sleep(INTERVAL)


if __name__ == "__main__":
    main()
