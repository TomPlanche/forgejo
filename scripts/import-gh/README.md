# import-gh

Bulk-imports your GitHub forks into Forgejo as two-way mirrors, so Forgejo becomes the primary place you work while GitHub stays available for opening pull requests against upstream.

## Architecture

Three repos are involved for each fork:

- **A**: the upstream repo on GitHub (e.g. `zed-industries/zed`).
- **B**: your fork of A on GitHub (e.g. `tomplanche/zed`).
- **C**: the Forgejo mirror of the fork (e.g. `tom/zed`).

```mermaid
flowchart LR
    A["A: zed-industries/zed<br/>upstream, GitHub"]
    B["B: tomplanche/zed<br/>your fork, GitHub"]
    C["C: tom/zed<br/>Forgejo mirror"]
    You(["you"])

    A -->|"pull mirror<br/>every MIRROR_INTERVAL"| C
    C -->|"push mirror<br/>instant, sync_on_commit"| B
    You -->|"clone, push, do all your work here"| C
    B -.->|"open PR against"| A
```

The script sets up two mirrors on C:

- **Pull mirror, A → C**: Forgejo periodically pulls directly from the upstream repo, not from your GitHub fork. This means upstream changes reach Forgejo automatically, without you ever needing to sync B by hand.
- **Push mirror, C → B**: Forgejo pushes every commit on every branch of C back to your GitHub fork, instantly (`sync_on_commit: true`) plus a periodic fallback. B becomes a passive receiver whose only job is to hold code so you can open a PR against A from it: you should never need to push to B directly.

Do your actual work on C (Forgejo). Never commit directly to C's default branch by hand if you also expect the pull mirror to keep it byte-identical to A: treat it like any upstream-tracking branch and do feature work on separate branches instead.

## Setup

Copy `.env.example` to `.env` and fill in:

- `FORGEJO_URL`: your Forgejo instance.
- `FORGEJO_TOKEN`: a Forgejo personal access token with `write:repository` and `read:user` scopes (Settings > Applications).
- `GITHUB_TOKEN`: a classic GitHub PAT with the full `repo` scope. It's used both to read your forks and as the push mirror's credential to push back to GitHub, so it needs write access.
- `GITHUB_USER`: your GitHub username, whose forks get listed and imported.
- `TARGET_OWNER`: the Forgejo user or org that will own the migrated repos.
- `AUTO_CONFIRM`: set to `true` to import every fork found without asking, otherwise the script asks `y/N` per repo.
- `MIRROR_INTERVAL`: periodic resync interval for both mirrors, must be at least your instance's configured minimum (10m is the default on this instance, an interval below that gets rejected by Forgejo with a confusing `%!s(<nil>)` error, a real Forgejo bug, see `routers/api/v1/repo/mirror.go`, `AddPushMirror`).

`.env` is gitignored at the repo root, never commit it.

## Usage

```bash
./scripts/import-gh/import-gh.sh
```

For each of your GitHub forks it will ask whether to import it, then: migrate it into Forgejo as a pull mirror from the upstream repo, and set up a push mirror back to your fork if one doesn't already exist. Safe to re-run: already-migrated repos get a mirror-sync triggered instead of a fresh migration, and an existing push mirror to the same address is left alone rather than duplicated.

## Known limitation: fixing already-migrated repos

Repos migrated before this pull-from-upstream setup existed still have their pull mirror pointing at B (the fork) instead of A (upstream). Re-running the script against them does not fix this, the Forgejo migrate API only sets up the mirror once, at creation time.

```mermaid
flowchart LR
    subgraph old["old imports, still wrong"]
        direction LR
        B1["B: tomplanche/zed"] -->|"pull mirror"| C1["C: tom/zed"]
        C1 -->|"push mirror"| B1
    end

    subgraph new["repos migrated with the current script"]
        direction LR
        A2["A: zed-industries/zed"] -->|"pull mirror"| C2["C: tom/zed"]
        C2 -->|"push mirror"| B2["B: tomplanche/zed"]
    end
```

On the old setup, B and C just echo each other; upstream changes on A never reach C unless you still sync B from A by hand, the exact manual habit this whole setup was meant to remove.

Changing an existing pull mirror's source address is only exposed through Forgejo's web UI (`Repository.UpdateRemoteAddress` is not part of the public REST API), so there's no clean script for this. Two options:

- **Manual, per repo**: on the repo's Settings page, under "Mirrored repository", paste A's clone URL into "Clone from URL" and click "Update mirror settings".
- **Destructive**: delete the Forgejo repo (`DELETE /repos/{owner}/{repo}`) and re-run `import-gh.sh`, which recreates it with the correct pull source. The GitHub-side code is never at risk, but any Forgejo-only state (stars, issues/wiki edits made on Forgejo) is lost. Not automated here on purpose, it needs an explicit, per-repo decision.

## Other Forgejo quirks found while building this

- A push mirror's `sync_on_commit` and `interval` are only visible on the existing entry in the "Pushed repository" table (edit via the pencil icon); the form below it is always for adding another push mirror and always shows blank defaults, not the existing entry's values.
- A pull mirror with "Prune" enabled deletes any branch that exists on Forgejo but not on the mirror source on the next sync. Relevant if you ever want a Forgejo-only branch that the mirror should never touch in either direction.
