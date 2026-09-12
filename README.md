# forgejo-tomplanche

Version-controlled customizations (theme, templates, compose files) for the Forgejo instance at `git.tomplanche.com`. No fork, no image build: everything under `custom/` is mounted into the stock `codeberg.org/forgejo/forgejo` container over the data volume, using Forgejo's `custom/` override mechanism.

## Layout

```
compose.yml          # Pi / production
compose.local.yml    # Mac / development
custom/
  public/assets/     # theme CSS, logo
  templates/         # home.tmpl and base/footer_content.tmpl full overrides, custom/*.tmpl additive hooks
```

## Development (Mac)

```bash
docker compose -f compose.local.yml up -d
```

Then edit files under `custom/` and just reload the browser, no restart of any kind. `compose.local.yml` sets `FORGEJO____RUN_MODE: dev` (note the four underscores: `FORGEJO__` + an empty section name + `__RUN_MODE`, the encoding `environment-to-ini` uses for a root-level `app.ini` key with no `[section]`), which changes two things versus the Pi's `prod` mode:

- Templates (`custom/templates/**`) are recompiled on every request instead of once at startup.
- Static assets (`custom/public/**`) are served with `Cache-Control: max-age=0, must-revalidate` instead of a 6-hour cache, so even a plain reload picks up changes, no hard-reload needed.

`docker compose watch` still can't help here (it refuses to monitor a path that's already an active bind-mount source, which both `custom/templates` and `custom/public` are), but with dev mode there's nothing left for it to do anyway: every edit is already live.

`FORGEJO__*` variables are the one thing that still needs `docker compose -f compose.local.yml up -d` (not just `restart`): the entrypoint's `environment-to-ini` step only runs at container creation, so a changed env var has no effect until the container is recreated. `up -d` reuses the existing image and just recreates the one container, so it's still fast; there's no `--build` step to run since this project has no Dockerfile, `compose.local.yml` only references the upstream `codeberg.org/forgejo/forgejo` image directly.

Create a local admin account (the web installer is disabled by `INSTALL_LOCK`, so this is the only way in):

```bash
docker compose -f compose.local.yml exec -u git forgejo \
  forgejo admin user create --admin --username tom --email tom@localhost --random-password
```

The random password is printed once, to stdout.

## Deployment (Pi)

```bash
ssh -J deploy@116.203.43.199 admin@10.10.0.2
cd ~/forgejo-tomplanche && git pull && docker compose restart forgejo
```

`restart` is enough to pick up template and asset changes. If you change any `FORGEJO__*` environment variable in `compose.yml`, use `docker compose up -d` instead: the entrypoint regenerates `app.ini` from the environment at container creation, not at restart.

## Verification

Run after any deployment; none of these commands should be trusted to fail loudly on their own.

```bash
# On the Pi
docker compose ps
curl -sI localhost:3000 | head -1
sudo caddy reload --config /etc/caddy/Caddyfile   # prints errors to stdout
systemctl is-active caddy

# From the Mac
curl -sI https://git.tomplanche.com | head -1
```

## Notes on this version (Forgejo 16.0.4 / gitea-1.22.0)

- The container is built with the `bindata` tag: there is no `/app/gitea/public` or `/app/gitea/templates` on disk, everything is embedded in the binary. `GITEA_CUSTOM=/data/gitea`, so overrides are mounted at `/data/gitea/templates` and `/data/gitea/public`, exactly as `compose.yml` does.
- Built-in theme CSS files are served at `/assets/css/theme-forgejo-{light,dark,auto}.css`. The custom theme imports `theme-forgejo-dark.css` and overrides only CSS custom properties, so it survives upstream stylesheet changes.
- The `tomplanche` theme identifier comes from the filename `theme-tomplanche.css`.
- The navbar logo is overridden the standard way: `custom/public/assets/img/logo.svg` replaces the built-in `<img id="navbar-logo" src="/assets/img/logo.svg">` directly, no template edits or CSS tricks needed. The file must be a real, self-contained SVG (its own raster artwork embedded inside, via `<image xlink:href="data:image/png;base64,...">` or similar), not a wrapper that references another file by URL: browsers treat an SVG loaded through `<img src>` as an image context that cannot fetch other external resources, so a `<image href="/assets/img/other-file.png">` reference silently fails to load. `logo.png` is kept alongside as the flat raster source.
- `#navbar-logo::after` in `theme-tomplanche.css` adds the "Tom Planche's Forgejo" text next to the logo (hidden below 480px, where it would crowd the mobile menu button). It relies on `.item` already being a flex container in Forgejo's built-in styles, so no extra layout CSS is needed.
- Body/UI text uses `PP Supply Mono`, copied from `tomplanche.com`'s `static/fonts/`. `PP Mondwest`'s `@font-face` rules are still declared but nothing currently selects it (an earlier `h1-h6` rule was removed); it's dead weight in the CSS worth either reviving with a selector or deleting. `PP Mondwest` and `PP Supply Mono` are commercial Pangram Pangram fonts; check that your license covers a second domain before deploying this to the Pi.
- Colors match Codeberg's own theme, not `tomplanche.com`'s. Note the source: `codeberg.org/forgejo/forgejo` is just a mirror of upstream; the actual file Codeberg deploys and themes is `Codeberg-Infrastructure/forgejo` (branch `codeberg-16`), specifically `web_src/css/themes/theme-codeberg-dark.css`. Their whole primary color scale is one hue/chroma pair (`--cb-hue: 245.94deg`, `--cb-chroma: 0.1529`, extracted from their brand blue `#44ADFF`) applied via `oklch(from ...)` to reuse the forgejo-dark theme's existing lightness curve, rather than hand-picked lightness values. `theme-tomplanche.css` copies that formula rather than hardcoding computed output. Everything else (body/box background, text, `--color-accent`, `--color-primary-contrast`) is intentionally left alone: Codeberg doesn't override those either, since they already match the imported `theme-forgejo-dark.css` defaults, and `--color-accent` there is already `var(--color-primary-light-1)`, so it re-derives automatically from the new hue.
- `#navbar` and `.page-footer` use `Monaspace Krypton` instead, copied from `~/Affluences/memoires/MEMOIRE_1A/assets/fonts/Krypton/` (only `Regular` and `Bold`, out of that folder's 42 style/weight/italic variants). It's part of GitHub's open-source Monaspace family (SIL Open Font License), so no license concern there.
- `custom/templates/base/footer_content.tmpl` is a full override (copied verbatim from `templates/base/footer_content.tmpl` at the matching `v16.0.4` tag on Codeberg, then the "© Tom Planche 2026" link added into `.left-links`). A real `<a href>` can't be added through CSS `content` alone, and the only additive footer hook, `custom/extra_links_footer`, sits inside `.right-links`, not `.left-links`, so there's no hook-only way to get a link on the left. Since this overrides a real upstream file instead of just adding to it, an upstream change to this template's Go template logic (not just markup) would need re-syncing by hand; check it against the same file at any future Forgejo version bump.
- Deleting a file under `custom/templates/custom/` is the one case dev mode's live reload doesn't catch: Forgejo's template registry only reloads a hook's *content* when the file still exists, so removing one (as opposed to editing it) still renders its last-known content until the container restarts, even though the bind mount already reflects the deletion.

## Gotchas (Caddy, on the Pi)

- `caddy validate` only checks that the Caddyfile adapts to JSON. It does not touch the filesystem, so it reports "Valid configuration" for configs that will fail to load. Use `sudo caddy reload --config /etc/caddy/Caddyfile`, which prints errors to stdout, instead of `systemctl reload caddy`, which buries them in the journal.
- A failed `reload` leaves the daemon running the old config. The failure stays invisible until the next restart, which then takes every site down at once.
- A stuck `systemctl reload` job queues behind an unstable unit state and never returns. `systemctl list-jobs` shows it; `systemctl cancel <id>` then `restart` clears it.
- Caddy returns HTTP 200 with an empty body when no site block matches the Host header. It looks like a working proxy in `curl -I`. Always check the body too.
- Caddy log files must be writable by the `caddy` user, the file itself, not just the directory. A `git.log` left behind as `root:root 0600` by an earlier failed attempt blocks startup with a permission error that names the file, not the directory.
- On the Pi's Caddyfile, site blocks bind to the WireGuard address via a `(pi_bind)` snippet and are addressed as `http://<hostname>`, never `http://10.10.0.2`. The `http://` prefix is what disables TLS automation on the Pi; without it Caddy tries to obtain a certificate it can never validate, since the VPS owns public :80.

## REVERSE_PROXY_TRUSTED_PROXIES

Forgejo runs in a container behind a host-published port, so connections arrive from the Docker bridge gateway, not `127.0.0.1`. Confirm the real bridge subnet after `docker compose up` and adjust `compose.yml` if it falls outside the configured ranges:

```bash
docker network inspect forgejo-tomplanche_default \
  -f '{{range .IPAM.Config}}{{.Subnet}}{{end}}'
```

## Out of scope

- Backups: `forgejo dump` piped to a file outside the data volume, plus rotation and an off-Pi copy.
- Git over SSH from the public internet: needs a `systemd-socket-proxyd` forward on the VPS (port 2223, since 2222 belongs to the Tangled knot) plus `ufw` and the Hetzner cloud firewall. Not needed if WireGuard tunnel access is sufficient.
