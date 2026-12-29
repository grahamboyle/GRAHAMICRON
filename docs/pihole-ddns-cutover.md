# Pi-hole + DDNS cutover runbook (BOYLEWAVE -> GRAHAMICRON/BOYLINOCK)

Retires the original Raspberry Pi's DNS role (BOYLEWAVE, 192.168.0.201)
by standing up the Pi-hole/DDNS payload on the GRAHAMICRON (192.168.0.202,
HA primary) / BOYLINOCK (192.168.0.204, standby) active-active pair.

Everything the new hosts need is declarative in this repo - no Teleporter
zip, no BOYLEWAVE backup files. BOYLEWAVE stays up as a fallback during
the soak, then is retired.

## 0. Prerequisites (both hosts)

`config.env` must contain, beyond the usual healthmob settings:

| Key | Value |
|---|---|
| `PIHOLE_WEB_PASSWORD` | the SAME shared password on both hosts |
| `DDNS_ZONE_ID` | Cloudflare zone ID for boylertron.com |
| `DDNS_API_TOKEN` | token with Zone/DNS/Edit on that zone only |

## 1. GRAHAMICRON first (it becomes the cluster primary)

```sh
git pull && sudo ./bootstrap.sh
```

- Step `07-pihole.sh` launches the official Pi-hole installer on first
  run: answer its dialogs with the defaults (DNS-only; the router keeps
  DHCP). The step then rewrites upstreams, custom DNS records, query
  logging, the adlist and the web password declaratively.
- Step `08-ddns.sh` installs the DDNS updater + 5-minute cron and runs
  one cycle.
- Step `09-pihole-ha.sh` clones RamSet/pihole-ha-cluster and runs its
  installer. Print the on-screen answer sheet: **start a NEW cluster**
  (leave the "existing node" prompt blank), nodes
  `192.168.0.202, 192.168.0.204`, deployment **2 (DNS-only)**, VIP
  **no**, system-DNS pin **yes**, password = `PIHOLE_WEB_PASSWORD`.
  If the scan finds BOYLINOCK already running pihole-ha, stop it there
  first - this host must come up as the primary.

## 2. BOYLINOCK second (joins GRAHAMICRON)

```sh
git pull && sudo ./bootstrap.sh
```

Same steps; in `09-pihole-ha.sh` the scan finds 192.168.0.202 on :8887
and the node **joins** it. Node list: `.202` + `.204`. Everything else
identical (DNS-only, no VIP, pin yes, `PIHOLE_WEB_PASSWORD` at both
password prompts).

## 3. Verify the pair

On each host:

```sh
sudo ./audit.sh                                          # all green
dig +short +time=2 @127.0.0.1 oraracalp-scan             # -> 192.168.0.156/157
dig +short +time=2 @127.0.0.1 boylertron.com             # upstream path works
curl -s http://127.0.0.1:8887/api/status | python3 -m json.tool   # HA node up
sudo tail -20 /var/log/cloudflare-ddns.log               # DDNS cycle OK
```

Cross-check from a third host: `dig @192.168.0.202 ...` and
`dig @192.168.0.204 ...` both answer.

## 4. Router: repoint DNS

Change the router's DNS server list from the single `192.168.0.201` to
`192.168.0.202` + `192.168.0.204`. One change covers every DHCP client.

## 5. Fix hardcoded DNS on static hosts

- **ALEXIMOUSPRIME** (192.168.0.203) hardcodes `192.168.0.201` in
  NetworkManager:

  ```sh
  nmcli -g NAME connection show --active          # find the wired connection
  sudo nmcli connection mod "<con>" ipv4.dns "192.168.0.202 192.168.0.204"
  sudo nmcli connection up "<con>"
  resolvectl status | grep -A2 'DNS Server'       # confirm
  ```

- **BOYLINOCK** (192.168.0.204) has the same hardcoded `.201`, but the
  HA installer pins its resolver to `127.0.0.1` (its own Pi-hole), which
  takes precedence. Fix the NetworkManager value anyway (correctness if
  the pin is ever removed):

  ```sh
  sudo nmcli connection mod "<con>" ipv4.dns "192.168.0.202 192.168.0.204"
  sudo nmcli connection up "<con>"
  cat /etc/resolv.conf                            # expect 127.0.0.1 (the pin)
  ```

## 6. Soak (a few days)

- BOYLEWAVE keeps answering DNS (router fallback) and its DDNS cron keeps
  running; the new pair's check-before-update makes overlapping DDNS runs
  harmless.
- Watch healthmob: the Pi-hole checks now live on the GRAHAMICRON/
  BOYLINOCK entries and the `ddns` check rides the GRAHAMICRON entry.
  NOTE: the fleet `hosts:` list only reaches a host when its
  `/etc/healthmob/config.yaml` is re-rendered - after the config PR
  merges, on every host: `sudo rm /etc/healthmob/config.yaml && sudo ./bootstrap.sh`
  (bootstrap never overwrites an existing config).

## 7. Retire BOYLEWAVE

1. On BOYLEWAVE: `sudo pihole restartdns reload` is NOT needed - instead
   stop the payload: `sudo systemctl disable --now pihole-FTL` and remove
   its root DDNS crontab (`sudo crontab -l` -> delete the cloudflare-ddns
   line, `sudo crontab -e`).
2. Router: remove `192.168.0.201` from any DNS lists.
3. Fleet: remove BOYLEWAVE's entry from every hostrepo's
   `configs/config.yaml.in` (PR), re-render configs on all hosts.
4. Power down / rebuild the Pi.

## Rollback

Point the router DNS back at `192.168.0.201` - BOYLEWAVE is untouched
until step 7. The new pair can stay up; it simply stops receiving client
traffic.