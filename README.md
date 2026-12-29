# GRAHAMICRON healthmob bootstrap

Per-host bootstrap for deploying the [healthmob](https://github.com/grahamboyle/healthmob)
fleet monitoring daemon on **GRAHAMICRON** (192.168.0.202 - Desktop (aarch64), Debian 13).
This host also carries the fleet's **Pi-hole DNS (HA primary)** and
**Cloudflare DDNS** role, migrated off BOYLEWAVE - see
[docs/pihole-ddns-cutover.md](docs/pihole-ddns-cutover.md).

The daemon is a single Python process (`runner.py`): every 30s it runs the
checks declared in a shared fleet config, serves a JSON `/status` on port
8899, participates in an alphabetical leader election, and the elected
leader emails alerts (with blackout + throttle suppression).

## What bootstrap deploys

| Path | Contents |
|---|---|
| user `healthmob` | nologin service user (regular UID >= 1000 so ping works unprivileged) |
| `/opt/healthmob/src` | clone of `grahamboyle/healthmob` (root-owned, read-only for the service) |
| `/opt/healthmob/venv` | venv with **PyYAML + psutil only** (pg/plugin checks are stubs; no requests/psycopg2) |
| `/etc/healthmob/config.yaml` | fleet config, 0640 root:healthmob - **never overwritten** by re-runs |
| `/opt/healthmob/src/config.yaml` | symlink to the system config (runner loads config from its own dir) |
| `healthmob.service` | systemd unit, `Restart=always`, waits for `network-online.target` |
| user `node-exporter` | system user running the Prometheus node exporter |
| `/usr/local/bin/node_exporter` | pinned v1.13.1 binary, sha256-verified, arch-mapped at install time (step `06-node-exporter`) |
| `node_exporter.service` | systemd unit - host metrics on :9100 for boylerod's Prometheus |
| `pihole-FTL` | Pi-hole v6 (step `07-pihole`) - DNS on :53, admin on :80; fleet settings applied declaratively |
| `/usr/local/sbin/cloudflare-ddns.sh` | rewritten DDNS updater (step `08-ddns`) - check-before-update, runs every 5 min from cron on **both** Pi-hole hosts |
| `/etc/ddns/cloudflare.env` | DDNS credentials, 0600 root - rendered from `config.env`, **never overwritten** |
| `/etc/cron.d/cloudflare-ddns` | `*/5 * * * *` root cron entry |
| pihole-ha (step `09-pihole-ha`) | [RamSet/pihole-ha-cluster](https://github.com/RamSet/pihole-ha-cluster) DNS-only HA pair with BOYLINOCK, no VIP; this host is the sync **primary**; interactive - skipped with instructions when no TTY |

Bootstrap steps (idempotent): `01-user` -> `02-code` -> `03-venv` ->
`04-config` -> `05-service` -> `06-node-exporter` -> `07-pihole` ->
`08-ddns` -> `09-pihole-ha`.

## Fleet

| Host | IP | Role | Reboot blackout |
|---|---|---|---|
| BOYLERTRON | 192.168.0.151 | Windows host (postgres01 VM host) - monitored read-only (no healthmob daemon) | Fri 08:00-08:30 |
| postgres01 | 192.168.0.160 | PostgreSQL 18 VM | Fri 08:00-08:30 |
| GRAHAMVATRON | 192.168.0.200 | Raspberry Pi (armv7l) | Mon 05:00-05:30 |
| BOYLEWAVE | 192.168.0.201 | Raspberry Pi (armv6l) - retiring; Pi-hole/DDNS role moved to GRAHAMICRON/BOYLINOCK | Tue 05:00-05:30 |
| GRAHAMICRON | 192.168.0.202 | Desktop (aarch64), Pi-hole HA **primary** + DDNS | Wed 05:00-05:30 |
| ALEXIMOUSPRIME | 192.168.0.203 | Desktop (aarch64) | Tue 05:30-06:00 |
| BOYLINOCK | 192.168.0.204 | Desktop (aarch64), Pi-hole HA standby + DDNS | Mon 05:30-06:00 |
| boylerod | 192.168.0.205 | AI inference node (Radiance) - deployed via the `boylerod` repo (step 12) | Mon 04:00-04:30 |

Leader election is alphabetical by `node_id` (self included):
`aleximousprime` -> `boylerod` -> `boylinock` -> `boylewave` ->
`grahamicron` -> `grahamvatron` -> `postgres01`. If ALEXIMOUSPRIME is down
or rebooting, **boylerod** takes over as leader.

Blackout windows suppress alerts during scheduled reboots (confirmed from
each host's crontab). BOYLERTRON runs no healthmob daemon: the fleet
monitors it read-only via ping, TCP 445 (SMB), TCP 25566/25567
(Minecraft) and UDP 34197 (Factorio).

## Prometheus node_exporter

Step `06-node-exporter.sh` additionally installs the Prometheus
[node_exporter](https://github.com/prometheus/node_exporter) - pinned
v1.13.1, sha256-verified, arch-mapped at install time (armv6l/armv7l/
aarch64/x86_64) - as a systemd service serving host metrics on **:9100**:
CPU, memory, disk capacity + I/O, network, filesystems, temperatures.

boylerod's Prometheus (192.168.0.205:9090, `boylerod` repo step 11)
scrapes it as part of the `node-fleet` job together with every other fleet
node, and the provisioned "Node Exporter Full" Grafana dashboard (#1860)
visualises it per host.

The exporter listens on all interfaces and is unauthenticated - same
exposure class as healthmob's own :8899 and the fleet's Grafana/Prometheus
UIs. Verify: `curl -s http://127.0.0.1:9100/metrics | head`.

## Pi-hole DNS + Cloudflare DDNS role

Steps `07`-`09` carry the payload migrated off BOYLEWAVE (192.168.0.201):

- **`07-pihole.sh`** installs Pi-hole v6 (official installer, interactive
  on first run - defaults are fine) and then applies BOYLEWAVE's exact
  config **declaratively**: upstreams `8.8.8.8, 1.1.1.1, 64.43.51.22,
  64.43.51.150`; custom DNS `oraracalp-scan[.boylertron.com]` ->
  `192.168.0.156/157`; query logging off; adlist StevenBlack/hosts; web
  password from `PIHOLE_WEB_PASSWORD`. A rebuilt host ends up identical
  without any backup file.
- **`08-ddns.sh`** installs the rewritten DDNS updater
  (`files/cloudflare-ddns.sh`): it reads each Cloudflare record's current
  content and only PUTs when it differs from the public IP, so the common
  no-change run costs two GETs and zero writes (the BOYLEWAVE original
  wrote unconditionally - five sequential API round-trips, ~7-14s per
  run). Credentials live in `/etc/ddns/cloudflare.env` (0600 root),
  rendered from `config.env`, never committed. Runs on **both** Pi-hole
  hosts every 5 minutes.
- **`09-pihole-ha.sh`** joins the [RamSet/pihole-ha-cluster](https://github.com/RamSet/pihole-ha-cluster)
  HA pair in **DNS-only mode, no VIP**: both Pi-holes answer DNS
  simultaneously (the router lists both IPs), gravity/custom-DNS/FTL
  settings sync change-gated over :8887, and **GRAHAMICRON is the sync
  primary**. The upstream installer is interactive; the step prints the
  fleet's answer sheet and skips with instructions when no TTY is
  attached. Full procedure: [docs/pihole-ddns-cutover.md](docs/pihole-ddns-cutover.md).

## Deploy

```sh
# 1. as gboyle: get this repo + the healthmob source
git clone https://github.com/grahamboyle/GRAHAMICRON.git
cd GRAHAMICRON
git clone https://github.com/grahamboyle/healthmob.git ~/healthmob-src   # needs your GitHub creds

# 2. configure
install -m 600 config.env.example config.env   # 600 = owner-only; it holds secrets
${EDITOR:-vi} config.env        # set HEALTHMOB_SMTP_PASSWORD (Resend key)
                                # set HEALTHMOB_SRC=/home/gboyle/healthmob-src
                                # (only needed if root has no GitHub credential)
                                # set PIHOLE_WEB_PASSWORD (SAME value on
                                # GRAHAMICRON and BOYLINOCK) and DDNS_ZONE_ID
                                # / DDNS_API_TOKEN (Cloudflare, boylertron.com)

# 3. deploy + verify
sudo ./bootstrap.sh
sudo ./audit.sh
```

Notes:
- If root on this host *does* have a GitHub credential (or a deploy key),
  skip the `~/healthmob-src` clone and `HEALTHMOB_SRC` - bootstrap clones
  directly.
- The SMTP key is rendered only into `/etc/healthmob/config.yaml`
  (0640 root:healthmob); `config.env` is gitignored. Never commit it. Keep it
  mode 600 - bootstrap re-locks a loose mode and audit fails on one.
- On a **fresh/rebuilt host** steps 07 and 09 are interactive (Pi-hole
  installer, HA join): run `sudo ./bootstrap.sh` in a terminal and follow
  the on-screen answer sheets. On an already-configured host the whole
  bootstrap is non-interactive.

## Update / config rotation

```sh
git pull && sudo ./bootstrap.sh        # code + venv + unit refreshed; config kept
```

To rotate the SMTP key or change config: edit `config.env`, then
`sudo rm /etc/healthmob/config.yaml && sudo ./bootstrap.sh` (or edit
`/etc/healthmob/config.yaml` directly - bootstrap never touches it).

## Troubleshooting

- **`ping` fails as healthmob** (bootstrap prints a warning): fix with
  `setcap cap_net_raw=ep /usr/bin/ping`, or widen
  `net.ipv4.ping_group_range` (see `scripts/01-user.sh`).
- **Port 8899 in use**: bootstrap warns; `/status` will not bind and peers
  cannot poll this node. Find the holder: `sudo ss -tlnp 'sport = :8899'`.
- **No alert emails**: check `HEALTHMOB_SMTP_PASSWORD` in config.env and in
  `/etc/healthmob/config.yaml`; only the *leader* sends mail.
- **Logs / status**: `journalctl -u healthmob.service -f`,
  `curl -s http://127.0.0.1:8899/status | python3 -m json.tool`.
- **Armv6/armv7 pip failures**: `03-venv.sh` automatically falls back to
  `python3-psutil`/`python3-yaml` system packages in a
  `--system-site-packages` venv.
- **Pi-hole not answering**: `journalctl -u pihole-FTL -n 30`; config
  drift is fixed by re-running `sudo ./bootstrap.sh` (step 07 is
  declarative). Web password: `sudo pihole setpassword`.
- **DDNS records stale**: `sudo tail -50 /var/log/cloudflare-ddns.log`;
  credentials: `/etc/ddns/cloudflare.env` (edit directly - bootstrap
  never overwrites it). Manual cycle: `sudo /usr/local/sbin/cloudflare-ddns.sh`.
- **HA cluster split / not syncing**: `curl -s http://127.0.0.1:8887/api/status`,
  `journalctl -u pihole-ha-sync -n 30`; re-join after a wipe: remove
  `/etc/pihole-ha/nodes.conf` and re-run step 09 (GRAHAMICRON first,
  BOYLINOCK joins it).
