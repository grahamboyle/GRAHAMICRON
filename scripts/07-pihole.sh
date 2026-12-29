#!/usr/bin/env bash
set -euo pipefail

# 07-pihole.sh - install and configure Pi-hole v6 in DNS-only role.
#
# The Pi-hole payload migrated off BOYLEWAVE (192.168.0.201) to the
# GRAHAMICRON/BOYLINOCK active-active pair. Everything fleet-specific is
# applied DECLARATIVELY below (pihole-FTL --config / pihole-FTL sqlite3),
# so a rebuilt host ends up identical without any backup file:
#
#   - upstreams:  8.8.8.8, 1.1.1.1, 64.43.51.22, 64.43.51.150
#   - custom DNS: oraracalp-scan[.boylertron.com] -> 192.168.0.156/157
#   - query logging off (matches BOYLEWAVE's dns.queryLogging = false)
#   - adlist:     StevenBlack/hosts (the only list BOYLEWAVE ran)
#   - web admin:  password from PIHOLE_WEB_PASSWORD (config.env), if set -
#                 the HA cluster needs the SAME password on both nodes
#                 (the join authenticates with it)
#
# The installer itself is interactive on first run (Pi-hole v6 has no
# supported unattended fresh-install mode); on a rebuild answer its dialogs
# with the defaults - this script overwrites everything that matters
# afterwards. On re-runs with Pi-hole already installed, no dialogs run.
#
# Idempotent: safe to re-run; config is only rewritten when it differs.
#
# Called by bootstrap.sh as root.

REPO_DIR="${REPO_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
CONFIG_FILE="${CONFIG_FILE:-${REPO_DIR}/config.env}"
if [[ -f "${CONFIG_FILE}" ]]; then
  # shellcheck source=/dev/null
  source "${CONFIG_FILE}"
fi

if [[ "${EUID}" -ne 0 ]]; then
  echo "ERROR: Run with sudo (via bootstrap.sh): sudo ./bootstrap.sh" >&2
  exit 1
fi

PIHOLE_ADLIST="https://raw.githubusercontent.com/StevenBlack/hosts/master/hosts"
UPSTREAMS='["8.8.8.8","1.1.1.1","64.43.51.22","64.43.51.150"]'
DNS_HOSTS='["192.168.0.156 oraracalp-scan.boylertron.com","192.168.0.157 oraracalp-scan.boylertron.com","192.168.0.156 oraracalp-scan","192.168.0.157 oraracalp-scan"]'

# ------------------------------------------------------------- install
if ! command -v pihole-FTL >/dev/null 2>&1; then
  if [[ ! -t 0 ]]; then
    echo "ERROR: Pi-hole is not installed and no terminal is attached." >&2
    echo "       Install it interactively first:" >&2
    echo "         curl -sSL https://install.pi-hole.net | bash" >&2
    echo "       (defaults are fine - this script rewrites the fleet" >&2
    echo "       settings afterwards), then re-run bootstrap." >&2
    exit 1
  fi
  command -v curl >/dev/null 2>&1 || { echo "ERROR: curl is required to download the Pi-hole installer" >&2; exit 1; }
  echo "Pi-hole is not installed. Launching the official installer (interactive)."
  echo "  Defaults are fine - this script rewrites every fleet-specific"
  echo "  setting (upstreams, custom DNS, query logging, adlist, password)"
  echo "  declaratively once the installer finishes."
  echo
  curl -fsSL https://install.pi-hole.net | bash
fi
command -v pihole-FTL >/dev/null 2>&1 || { echo "ERROR: pihole-FTL still missing after installer" >&2; exit 1; }

# ------------------------------------------------- declarative config
# Normalise JSON so "comparison" is not fooled by whitespace/quoting.
json_norm() {
  python3 -c 'import json,sys; print(json.dumps(json.load(sys.stdin)))' 2>/dev/null || cat
}

# Apply one setting only when it differs. Returns 1 when unchanged (so
# callers can track "anything changed?" without tripping set -e).
set_cfg() { # <key> <json-or-scalar value>
  local key="$1" want="$2" cur
  cur="$(pihole-FTL --config "${key}" 2>/dev/null || true)"
  if [[ "$(printf '%s' "${cur}" | json_norm)" == "$(printf '%s' "${want}" | json_norm)" ]]; then
    echo "${key}: unchanged"
    return 1
  fi
  pihole-FTL --config "${key}" "${want}" >/dev/null
  echo "${key}: set"
  return 0
}

changed=0
if set_cfg dns.upstreams "${UPSTREAMS}"; then changed=1; fi
if set_cfg dns.hosts "${DNS_HOSTS}"; then changed=1; fi
if set_cfg dns.queryLogging "false"; then changed=1; fi

# ------------------------------------------------------------- adlist
# BOYLEWAVE ran exactly one list. pihole-FTL's bundled sqlite3 talks to the
# live gravity.db without stopping FTL (same approach the Pi-hole HA
# installer uses).
if [[ -n "$(pihole-FTL sqlite3 /etc/pihole/gravity.db "SELECT id FROM adlist WHERE address='${PIHOLE_ADLIST}'" 2>/dev/null)" ]]; then
  echo "adlist: StevenBlack/hosts already present"
else
  pihole-FTL sqlite3 /etc/pihole/gravity.db \
    "INSERT INTO adlist (address, enabled) VALUES ('${PIHOLE_ADLIST}', 1);"
  echo "adlist: added StevenBlack/hosts"
  changed=1
fi

# gravity: regenerate when the list set changed or the table is empty
gravity_rows="$(pihole-FTL sqlite3 /etc/pihole/gravity.db 'SELECT COUNT(*) FROM gravity' 2>/dev/null || echo 0)"
if [[ "${changed}" == "1" || "${gravity_rows}" == "0" ]]; then
  echo "Regenerating gravity (pihole -g) - this takes a few minutes..."
  pihole -g
else
  echo "gravity: up to date (${gravity_rows} blocked domains)"
fi

# ---------------------------------------------------------- web admin
# Same call the Pi-hole installer itself uses; no restart needed (FTL
# re-reads the auth config). Skipped when config.env leaves it empty -
# then the installer's random password stays in force.
if [[ -n "${PIHOLE_WEB_PASSWORD:-}" ]]; then
  pihole setpassword "${PIHOLE_WEB_PASSWORD}" >/dev/null
  echo "web admin: password set from PIHOLE_WEB_PASSWORD"
else
  echo "web admin: PIHOLE_WEB_PASSWORD not set - keeping the current password"
  echo "           (set it in config.env and re-run, or: sudo pihole setpassword)"
fi

# ------------------------------------------------------------ restart
if [[ "${changed}" == "1" ]]; then
  systemctl restart pihole-FTL
  echo "pihole-FTL restarted to apply config"
fi

# --------------------------------------------------------------- verify
echo -n "Waiting for pihole-FTL on 127.0.0.1:53 (udp)"
up=0
for _ in $(seq 1 15); do
  if ss -Hlu "sport = :53" 2>/dev/null | grep -q .; then
    echo " ... up."
    up=1
    break
  fi
  echo -n "."
  sleep 1
done
if [[ "${up}" != "1" ]]; then
  echo >&2
  echo "ERROR: pihole-FTL did not open UDP 53 within 15s. Last log lines:" >&2
  journalctl -u pihole-FTL -n 15 --no-pager >&2 || true
  exit 1
fi

if command -v dig >/dev/null 2>&1; then
  got="$(dig +short +time=2 +tries=1 @127.0.0.1 oraracalp-scan 2>/dev/null | head -n1)"
  if [[ "${got}" == "192.168.0.156" || "${got}" == "192.168.0.157" ]]; then
    echo "custom DNS: oraracalp-scan -> ${got}"
  else
    echo "WARNING: custom DNS lookup returned '${got:-no answer}' (expected 192.168.0.156/157)" >&2
  fi
else
  echo "(dig not installed - custom DNS lookup check skipped)"
fi

echo
echo "Pi-hole deployed:"
echo "  admin:   http://<this-host>/admin"
echo "  DNS:     this host now answers on :53 (tcp+udp)"
echo "  logs:    journalctl -u pihole-FTL -f"