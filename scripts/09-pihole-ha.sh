#!/usr/bin/env bash
set -euo pipefail

# 09-pihole-ha.sh - join the Pi-hole HA cluster (DNS-only mode, no VIP).
#
# Uses the upstream project https://github.com/RamSet/pihole-ha-cluster.
# DNS-only mode never touches DHCP (the router keeps doing that); both
# Pi-holes answer DNS simultaneously and config (gravity, custom DNS, FTL
# settings) syncs change-gated over port 8887, GRAHAMICRON (192.168.0.202)
# as the sync primary. A rebuilt node self-heals by rejoining and syncing.
#
# The upstream installer is interactive by design (role, peer list, DNS
# pin). This step therefore needs a terminal; under a non-interactive
# bootstrap it skips with instructions instead of hanging.
#
# Re-run policy: skips when /etc/pihole-ha/nodes.conf exists (already
# joined). To re-join after a wipe, remove that file (and
# /etc/pihole-ha/sync.conf) first.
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

HA_REPO_URL="https://github.com/RamSet/pihole-ha-cluster.git"
HA_DIR=/opt/pihole-ha-cluster
NODES_CONF=/etc/pihole-ha/nodes.conf

print_instructions() {
  cat <<'EOF'
  Answers for this fleet (GRAHAMICRON = sync PRIMARY, DNS-only, no VIP):

    This node's IP / gateway:        accept the detected defaults
    "Enter an existing node's IP
     to join it, or leave blank...": leave BLANK - start a NEW cluster.
                                     THIS HOST MUST BE THE PRIMARY. If the
                                     scan finds 192.168.0.204 already
                                     running pihole-ha, stop it there first
                                     (sudo systemctl stop pihole-ha
                                     pihole-ha-dash) or this node will join
                                     as secondary.
    Node list:                       1) 192.168.0.202  (this node)
                                     2) 192.168.0.204
                                     3) skip (blank)
    Pi-hole web port:                accept the default (80)
    Deployment type (if asked):      2 - DNS-only
    "Enable VIP? (must type 'yes')": press Enter (NO - no VIP on this fleet;
                                     the router lists both Pi-hole IPs)
    "Point Pi-hole's upstream DNS
     at it (127.0.0.1#5335)?":       n/a - no unbound on this fleet
    Proceed with installation?       Y
    Pin system DNS to 127.0.0.1?     Y (default - each node resolves via
                                     its own Pi-hole)
    Pi-hole password prompts:        the shared PIHOLE_WEB_PASSWORD from
                                     config.env (07-pihole.sh sets the same
                                     password on both nodes)

  After the installer: BOYLINOCK runs its own 09 step and JOINS this
  cluster (its scan finds 192.168.0.202 on :8887).
EOF
}

if ! command -v pihole-FTL >/dev/null 2>&1; then
  echo "ERROR: Pi-hole is not installed - run step 07-pihole.sh first." >&2
  exit 1
fi

if [[ -f "${NODES_CONF}" ]]; then
  echo "This node already joined a cluster (${NODES_CONF} exists) - nothing to do."
  echo "Cluster status: curl -s http://127.0.0.1:8887/api/status | python3 -m json.tool"
  exit 0
fi

if [[ ! -t 0 || ! -t 1 ]]; then
  echo "No terminal attached - skipping the interactive HA join."
  print_instructions
  echo
  echo "To join manually:  sudo ${HA_DIR}/setup.sh   (after the clone below)"
  exit 0
fi

# ------------------------------------------------- installer repo clone
# setup.sh is a router that execs install.sh from its own directory, so the
# full checkout is required (not a tarball of one file).
if ! command -v git >/dev/null 2>&1; then
  apt-get update -qq
  apt-get install -y git
fi
if [[ -d "${HA_DIR}/.git" ]]; then
  echo "Using existing checkout ${HA_DIR} ($(git -C "${HA_DIR}" describe --tags --always --dirty 2>/dev/null || echo 'unknown version'))"
  echo "(update deliberately with: sudo pihole-ha update)"
else
  git clone "${HA_REPO_URL}" "${HA_DIR}"
  echo "Cloned ${HA_REPO_URL} -> ${HA_DIR}"
fi

echo
print_instructions
echo
read -rp "Run the Pi-hole HA installer now? [Y/n]: " go
if [[ "${go}" =~ ^[Nn] ]]; then
  echo "Skipped. Re-run: sudo ${HA_DIR}/setup.sh"
  exit 0
fi

cd "${HA_DIR}"
bash setup.sh

# ---------------------------------------------------------------- verify
if [[ ! -f "${NODES_CONF}" ]]; then
  echo "ERROR: installer finished but ${NODES_CONF} is missing." >&2
  exit 1
fi
echo
echo "nodes.conf:"
sed 's/^/  /' "${NODES_CONF}"
for svc in pihole-ha.service pihole-ha-dash.service; do
  if systemctl is-active --quiet "${svc}"; then
    echo "${svc}: active"
  else
    echo "WARNING: ${svc} not active - journalctl -u ${svc} -n 30" >&2
  fi
done
echo
echo "Pi-hole HA deployed (DNS-only, no VIP; primary = 192.168.0.202)."
echo "Cluster status: curl -s http://127.0.0.1:8887/api/status | python3 -m json.tool"
echo "Next: run the same step on BOYLINOCK (192.168.0.204) to join this cluster."