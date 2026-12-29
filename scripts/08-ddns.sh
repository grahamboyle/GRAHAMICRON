#!/usr/bin/env bash
set -euo pipefail

# 08-ddns.sh - install the Cloudflare DDNS updater (check-before-update).
#
# Migrated from BOYLEWAVE's /home/gboyle/cloudflare-ddns.sh + root crontab.
# The rewritten script (files/cloudflare-ddns.sh) reads each record's
# current content and only PUTs when it differs from the public IP, so the
# common no-change run costs two GETs and zero writes (the original wrote
# unconditionally every 5 minutes - five sequential API round-trips, ~7-14s).
#
# Runs on BOTH GRAHAMICRON and BOYLINOCK; the flock in the script makes
# overlapping runs on the same host harmless, and check-before-update makes
# the second host's run a no-op when the first already updated.
#
# Credentials never live in git: config.env's DDNS_ZONE_ID / DDNS_API_TOKEN
# are rendered into /etc/ddns/cloudflare.env (0600 root) here. An existing
# env file is NEVER overwritten (same policy as /etc/healthmob/config.yaml).
#
# Idempotent: safe to re-run.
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

DDNS_BIN=/usr/local/sbin/cloudflare-ddns.sh
DDNS_DIR=/etc/ddns
DDNS_ENV="${DDNS_DIR}/cloudflare.env"
CRON_FILE=/etc/cron.d/cloudflare-ddns

# ------------------------------------------------------------- script
install -m 0755 "${REPO_DIR}/files/cloudflare-ddns.sh" "${DDNS_BIN}"
echo "Installed ${DDNS_BIN}"

# ---------------------------------------------------------- credentials
: "${DDNS_ZONE_ID:=}"
: "${DDNS_API_TOKEN:=}"
if [[ -f "${DDNS_ENV}" ]]; then
  echo "Keeping existing ${DDNS_ENV} (edit it directly to change credentials)."
elif [[ -n "${DDNS_ZONE_ID}" && -n "${DDNS_API_TOKEN}" ]]; then
  mkdir -p "${DDNS_DIR}"
  chown root:root "${DDNS_DIR}"
  chmod 0755 "${DDNS_DIR}"
  tmp="$(mktemp)"
  {
    echo "# Rendered by scripts/08-ddns.sh from config.env - never committed."
    echo "DDNS_ZONE_ID=\"${DDNS_ZONE_ID}\""
    echo "DDNS_API_TOKEN=\"${DDNS_API_TOKEN}\""
  } > "${tmp}"
  install -m 0600 -o root -g root "${tmp}" "${DDNS_ENV}"
  rm -f "${tmp}"
  echo "Rendered ${DDNS_ENV} (0600 root)"
else
  echo "WARNING: DDNS_ZONE_ID / DDNS_API_TOKEN are empty in config.env and" >&2
  echo "         ${DDNS_ENV} does not exist - the cron job will fail until" >&2
  echo "         credentials are provided (config.env, then re-run, or write" >&2
  echo "         ${DDNS_ENV} by hand)." >&2
fi

# ---------------------------------------------------------------- cron
# cron is not guaranteed on a minimal Debian install.
if ! dpkg -s cron >/dev/null 2>&1; then
  echo "Installing cron package..."
  apt-get update -qq
  apt-get install -y cron
fi
systemctl enable --now cron >/dev/null 2>&1 || true

tmp="$(mktemp)"
cat > "${tmp}" <<'EOF'
# Cloudflare DDNS updater - installed by scripts/08-ddns.sh (healthmob
# bootstrap). Points minecraft./factorio.boylertron.com at the current
# public IP; check-before-update, so an unchanged IP costs no writes.
# Runs on GRAHAMICRON and BOYLINOCK; the script self-logs (trimming) to
# /var/log/cloudflare-ddns.log.
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
*/5 * * * * root /usr/local/sbin/cloudflare-ddns.sh >/dev/null 2>&1
EOF
if [[ ! -f "${CRON_FILE}" ]] || ! cmp -s "${tmp}" "${CRON_FILE}"; then
  install -m 0644 "${tmp}" "${CRON_FILE}"
  echo "Installed ${CRON_FILE} (every 5 minutes)"
else
  echo "${CRON_FILE} unchanged"
fi
rm -f "${tmp}"

# --------------------------------------------------------------- smoke
if [[ -r "${DDNS_ENV}" ]]; then
  echo "Running one DDNS cycle now..."
  if "${DDNS_BIN}"; then
    echo "DDNS cycle OK"
  else
    echo "WARNING: DDNS cycle failed - check /var/log/cloudflare-ddns.log" >&2
  fi
else
  echo "Skipping the smoke run (${DDNS_ENV} missing)."
fi