#!/usr/bin/env bash
# cloudflare-ddns.sh - keep the boylertron.com A records pointed at the
# current public IPv4.
#
# Rewritten from BOYLEWAVE's original for the GRAHAMICRON/BOYLINOCK pair:
#   - check-before-update: each record's current content is read in the
#     same GET that fetches its id, and a PUT is issued only when it
#     differs from the public IP. A no-change run costs 1 IP lookup + 2
#     GETs and zero writes (the original wrote unconditionally, every run -
#     5 sequential API round-trips, ~7-14s on a Pi).
#   - credentials live in /etc/ddns/cloudflare.env (0600 root), never in
#     this file or in git.
#   - every HTTP call has a timeout; the public IP has fallback sources
#     (the same list healthmob's ddns check uses).
#
# Runs every 5 minutes from /etc/cron.d/cloudflare-ddns as root (installed
# by scripts/08-ddns.sh). Logs to /var/log/cloudflare-ddns.log (self-
# trimming) and to stdout.
set -euo pipefail

ENV_FILE="${DDNS_ENV_FILE:-/etc/ddns/cloudflare.env}"
LOG_FILE=/var/log/cloudflare-ddns.log
HTTP_TIMEOUT=10

DOMAINS=("minecraft.boylertron.com" "factorio.boylertron.com")

log() {
  local line
  line="$(date '+%Y-%m-%dT%H:%M:%S%z') cloudflare-ddns: $*"
  printf '%s\n' "${line}"
  printf '%s\n' "${line}" >> "${LOG_FILE}" 2>/dev/null || true
  # Keep the log small: past 256 KB, trim to the last 500 lines.
  if [[ -f "${LOG_FILE}" ]] &&
     (( $(stat -c%s "${LOG_FILE}" 2>/dev/null || echo 0) > 262144 )); then
    tail -n 500 "${LOG_FILE}" > "${LOG_FILE}.tmp" 2>/dev/null \
      && mv "${LOG_FILE}.tmp" "${LOG_FILE}" 2>/dev/null || true
  fi
}

die() {
  log "ERROR: $*" >&2
  exit 1
}

[[ -r "${ENV_FILE}" ]] || die "credential file ${ENV_FILE} not found or unreadable"
# Provides DDNS_ZONE_ID and DDNS_API_TOKEN (rendered by scripts/08-ddns.sh
# from config.env - never committed).
# shellcheck source=/dev/null
. "${ENV_FILE}"
[[ -n "${DDNS_ZONE_ID:-}" && -n "${DDNS_API_TOKEN:-}" ]] \
  || die "DDNS_ZONE_ID / DDNS_API_TOKEN not set in ${ENV_FILE}"

API="https://api.cloudflare.com/client/v4/zones/${DDNS_ZONE_ID}/dns_records"

# One lockfile so overlapping cron runs (a hung API call + the next tick)
# cannot race each other into duplicate writes.
mkdir -p /run/lock 2>/dev/null || true
exec 9>/run/lock/cloudflare-ddns.lock
flock -n 9 || { log "another run holds the lock - exiting"; exit 0; }

# Current public IPv4, first source that answers. cdn-cgi/trace answers
# key=value lines; the IPv4 grep picks the address out of any of them.
get_public_ip() {
  local url ip
  for url in "https://api.ipify.org" "https://checkip.amazonaws.com" "https://1.1.1.1/cdn-cgi/trace"; do
    ip="$(curl -fsS --max-time "${HTTP_TIMEOUT}" "${url}" 2>/dev/null \
           | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' | head -n1)" || true
    [[ -n "${ip}" ]] && { printf '%s' "${ip}"; return 0; }
  done
  return 1
}

IP="$(get_public_ip)" || die "no public-IP source reachable"
log "public IP: ${IP}"

rc=0
for name in "${DOMAINS[@]}"; do
  resp="$(curl -fsS --max-time "${HTTP_TIMEOUT}" \
            -H "Authorization: Bearer ${DDNS_API_TOKEN}" \
            -H "Content-Type: application/json" \
            "${API}?type=A&name=${name}" 2>/dev/null)" \
      || { log "${name}: record GET failed (network or token)"; rc=1; continue; }

  # Parse id + current content in one pass. python3 is on every fleet host
  # (healthmob runs on it); grep-on-JSON would be brittle.
  parsed="$(printf '%s' "${resp}" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except ValueError:
    sys.exit(1)
if not d.get("success"):
    errs = "; ".join(e.get("message", "?") for e in d.get("errors", []))
    print("ERR:" + errs)
    sys.exit(0)
results = d.get("result") or []
if results:
    print(results[0]["id"], results[0].get("content", ""))
else:
    print("MISSING")
' 2>/dev/null)" || { log "${name}: could not parse API response"; rc=1; continue; }

  case "${parsed}" in
    ERR:*)
      log "${name}: API error: ${parsed#ERR:}"
      rc=1
      continue
      ;;
    MISSING)
      # Record absent - create it so DDNS self-heals a deleted record.
      if curl -fsS --max-time "${HTTP_TIMEOUT}" -X POST "${API}" \
           -H "Authorization: Bearer ${DDNS_API_TOKEN}" \
           -H "Content-Type: application/json" \
           --data "{\"type\":\"A\",\"name\":\"${name}\",\"content\":\"${IP}\",\"ttl\":1,\"proxied\":false}" \
           >/dev/null 2>&1; then
        log "${name}: record missing - created at ${IP}"
      else
        log "${name}: record create (POST) failed"
        rc=1
      fi
      continue
      ;;
  esac

  rec_id="${parsed%% *}"
  content="${parsed#* }"

  if [[ "${content}" == "${IP}" ]]; then
    log "${name}: already ${IP} - no update needed"
    continue
  fi

  if curl -fsS --max-time "${HTTP_TIMEOUT}" -X PUT "${API}/${rec_id}" \
       -H "Authorization: Bearer ${DDNS_API_TOKEN}" \
       -H "Content-Type: application/json" \
       --data "{\"type\":\"A\",\"name\":\"${name}\",\"content\":\"${IP}\",\"ttl\":1,\"proxied\":false}" \
       >/dev/null 2>&1; then
    log "${name}: ${content:-<empty>} -> ${IP} (updated)"
  else
    log "${name}: update (PUT) failed"
    rc=1
  fi
done

exit "${rc}"