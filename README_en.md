# xray-tproxy-install

> 🇷🇺 [Русская версия этого README](README.md)

Interactive installer for **Xray + TPROXY** on OpenWrt (BusyBox `ash`, package managers `opkg` / `apk`). Installs the Xray core, a transparent proxy configuration via nftables TPROXY, and optionally `dnscrypt-proxy2` and `nfqws2`.

> ⚠️ The script targets **vanilla OpenWrt** and has not been tested on other OpenWrt builds
> (ImmortalWrt, various forks, vendor firmware based on OpenWrt, etc.).

## Requirements

- OpenWrt, SSH access as `root`
- `curl` or `wget`, `jsonfilter`, `unzip` (the script installs anything missing)
- access to GitHub (otherwise offline mode kicks in)

## Installation

```sh
chmod +x xray-tproxy-install.sh
./xray-tproxy-install.sh
```

The script then asks a few questions (you can press Enter everywhere to accept the default):

1. **Install** (item 1) or **remove** (item 2).
2. Xray version: `Stable` or `Pre-release`.
3. IPv4 address of the proxy server to exclude from routing (can be skipped).
4. LAN subnet confirmation: the script detects the subnet from the router configuration (e.g. `192.168.1.0/24`) and asks whether it is correct (default: yes). You can enter the subnet manually if needed.
5. Install `dnscrypt-proxy2` — recommended.
6. Install `nfqws2`.
7. Xray configuration: folder `/etc/xray/confs` or a single file `/etc/xray/config.json`.
8. LuCI integration — the «Xray TProxy» page with per-device policies (default `Y`). Without it, no per-device policies are configured and all device traffic goes through the proxy by the common routing rules.
9. Enable geo file auto-updates (cron, daily at 04:00) — default `Y`.

After installation, edit the connection parameters in `/etc/xray/confs/04_outbounds.json` (it contains a template with `YOUR_UUID`, `YOUR_PBK`, `YOUR_SNI`, `YOUR_SID`, `YOUR_HOST`, `YOUR_HOST_IP`, `YOUR_SPX`) and start the service:

```sh
/etc/init.d/xray-tproxy enable
/etc/init.d/xray-tproxy start
```

Logs: `/var/log/xray/access.log`, `/var/log/xray/error.log`.

## What the script installs

| Path | Purpose |
|---|---|
| `/usr/bin/xray` | Xray core (downloaded from GitHub Releases for the router's architecture) |
| `/etc/init.d/xray-tproxy` | procd init script: config check, modules, policy routing, nft rules, Xray start |
| `/etc/xray/tproxy.nft` | nftables rules: TPROXY TCP+UDP on port `12345` for the detected LAN subnet and interface (default `br-lan` / `192.168.1.0/24`), exclusions for private subnets, mark handling |
| `/etc/config/xray` | UCI config: `confdir` / `conffiles`, `datadir`, format |
| `/etc/xray/confs/0{1..6}_*.json` | Xray configuration: logs, DNS (`127.0.0.53`), `dokodemo-door` inbounds with TPROXY (main `:12345`, force-proxy `:12346`, block `:12348`), VLESS+REALITY+xHTTP outbound, routing, policy |
| `/usr/share/xray/` | geo files: `geoip_v2fly.dat`, `geosite_v2fly.dat`, `geoip_zkeenip.dat`, `geosite_zkeen.dat` |
| `/var/log/xray/` | access and error logs |
| `/var/log/xray-geoupdate.log` | log of automatic geo file updates (cron job) |
| `/etc/dnscrypt-proxy2/dnscrypt-proxy.toml` | dnscrypt-proxy2 config (DoH: Google/Cloudflare, listens on `127.0.0.53:53`) |
| `/etc/config/dhcp` | configured via `uci` when `dnscrypt-proxy2` is enabled: `noresolv=1`, `server 127.0.0.53`, `cachesize=0` — but only if dnscrypt-proxy2 actually started and listens on `127.0.0.53:53` (otherwise the network DNS server is not switched and plain dnsmasq stays in place). If dnscrypt is not used, it is left unchanged, dnsmasq listens and sends DNS requests itself |
| `/etc/xray/config.json` | assembled automatically from the `/etc/xray/confs/*.json` templates (only when the "single file" mode is chosen, not the folder mode) |
| `/usr/sbin/xray-tproxy-apply` | rebuilds nftables rules from the per-device policies in UCI (reloads nft without restarting Xray). Validates device IPs and the new rules (`nft -c`) before replacing the working ones; on error the old rules are kept |
| `/www/cgi-bin/xray-tproxy-apply` | CGI endpoint for the «Save & apply» button on the LuCI page |
| `/etc/hotplug.d/dhcp/99-xray-tproxy` | auto-adds new DHCP clients to the xray policy (the `auto_add` flag); also updates the IP/name of known devices when their lease changes |
| `/usr/share/luci/menu.d/xray-tproxy.json`, `/usr/share/rpcd/acl.d/xray-tproxy.json`, `/www/luci-static/resources/view/xray-tproxy/overview.js` | the LuCI «Xray TProxy» page: device list, policies, auto-add flag |

Routing in the config: ads and analytics → `block`, RU/YouTube and torrent → `direct`, everything else → `proxy`.

In addition, the config contains static rules for the device policies: traffic from `block-in` (`:12348`) always goes to `block`; traffic from devices with the «proxy» policy (`force-proxy-in`, `:12346`) goes through the same routing rules as devices without a policy (ads → `block`, RU/YouTube and torrent → `direct`, everything else → `proxy` on the VPS).

## LuCI: device policies

During installation (default: yes) the LuCI page **«Xray TProxy»** is installed (an analog of the Keenetic/XKeen «policies»):

- a list of all devices that received a DHCP address (MAC, IP, name);
- a policy for each device: **via proxy (VPS)**, **direct** or **block** — stored in UCI (`xray device`);
- the mechanism is the same as in XKeen: the Xray config (`05_routing.json` / `config.json`) is **not modified** when a policy changes. The policy is implemented with nftables rules that steer the device's traffic to the right inbound:
  - **via proxy** → `force-proxy-in` (`:12346`) — through the Xray core with the full set of routing rules: ads → `block`, RU/YouTube and torrent → `direct`, everything else → `proxy` (VPS);
  - **direct** → traffic bypasses tproxy and follows the normal routing;
  - **block** → `block-in` (`:12348`) — blackhole;
  - no policy → the main inbound `:12345` with the same routing rules;
- the «Save & apply» button only reloads the nftables rules (`/usr/sbin/xray-tproxy-apply`) — applied instantly, without restarting Xray; the new rules are validated before being applied, and if they are invalid the old ones are kept and an error is reported;
- **auto-add flag**: new devices are automatically added to the policy with the chosen default policy (implemented via a dhcp hotplug script; works with both current and legacy OpenWrt hotplug variable names). When a known device's lease changes (e.g. it gets a new IP), its entry is updated automatically. The flag is stored in `/etc/config/xray` (`option auto_add '1'` / `'0'`, default policy — `option auto_add_policy`) and can be disabled on the same LuCI page.

Devices without an individual policy follow the common routing rules (ads → `block`, RU/YouTube/torrent → `direct`, everything else → `proxy`).

You can rebuild the rules manually:

```sh
/usr/sbin/xray-tproxy-apply
```

## Automatic geodat file updates

On installation the geodat files are downloaded from the latest GitHub releases:

- `geoip_v2fly.dat` — [v2fly/geoip](https://github.com/v2fly/geoip)
- `geosite_v2fly.dat` — [v2fly/domain-list-community](https://github.com/v2fly/domain-list-community)
- `geoip_zkeenip.dat` — [jameszeroX/zkeen-ip](https://github.com/jameszeroX/zkeen-ip)
- `geosite_zkeen.dat` — [jameszeroX/zkeen-domains](https://github.com/jameszeroX/zkeen-domains)

The script automatically creates a **cron** job that, every day at **04:00 local time**, checks the releases and updates all geo files to their latest versions, then restarts the `xray-tproxy` service so the new databases take effect. During installation you are asked whether to enable auto-updates (default: yes). If you answer `n`, no job is created.

The cron job is stored in the init script `/etc/init.d/xray-tproxy` (written to `/etc/crontabs/root`), so after a router reboot the auto-update is restored automatically together with `xray` and the tproxy rules. The path to the script in the job is taken in quotes:

```sh
0 4 * * * "<path to xray-tproxy-install.sh>" --update-geodat >> /var/log/xray-geoupdate.log 2>&1
```

To enable or disable auto-updates manually, edit the `GEODAT_AUTOUPDATE` variable in `/etc/init.d/xray-tproxy` (`1` — enabled, `0` — disabled) and restart the service:

```sh
# GEODAT_AUTOUPDATE="0"
/etc/init.d/xray-tproxy restart
```

Every downloaded `.dat` file is validated (size, no HTML error pages). An invalid file **does not replace** the working one: it is saved with a `.broken` suffix in its name, and an error is logged telling the user to update that file manually.

Logging behaviour:

- all files updated — success is logged;
- some updated, some invalid/failed — the log lists the files that require manual update (normal situation);
- no file updated (e.g. no internet) — the log reports that all geo files could not be updated.

You can also update the geo files manually at any time:

```sh
./xray-tproxy-install.sh --update-geodat
```

Cron requires the `cron` package (`crond`) installed and running — the script tries to enable and start it by itself during installation. If the script is run via `curl | sh` and its path cannot be determined, the cron job is not created (the init script also won't create a job pointing at a non-existent path) — add it to `/etc/crontabs/root` manually using the example above.

On removal (menu item 2) the cron job is removed automatically.

## Removal

Menu item 2 stops and disables the service, removes the nftables table `xray_tproxy` and the policy routing rules (fwmark `0x100`, table `100`), and deletes the binary, init script, geo files, logs and nft config. It does **not** touch `dnscrypt-proxy2`, `nfqws2` or your configs (`/etc/xray/confs`, `/etc/xray/config.json`) — clean them up manually:

```sh
rm -rf /etc/xray/confs /etc/xray/config.json
```

## Notes

- The LAN subnet and interface are detected automatically from the router configuration (`uci network.lan`) and confirmed during installation; you can enter the subnet manually if needed.
- The script targets vanilla OpenWrt; other OpenWrt builds (forks, vendor firmware) are not guaranteed to work.
- Re-running the installer does not silently overwrite your data: the existing `/etc/config/xray` is saved as `/etc/config/xray.bak` and the per-device policies from it are carried over into the new config automatically; existing `/etc/xray/confs/*.json` templates are saved next to themselves as `*.bak`, and in single-file mode `/etc/xray/config.json` is saved as `/etc/xray/config.json.bak`.
- All components report errors: the installer prints them to the console during installation, and the background parts (init script, `xray-tproxy-apply`, dhcp-hotplug) additionally write to the system journal — on the router view them with `logread | grep xray-tproxy`.
- TPROXY port is `12345`, the proxy traffic mark is `0x100`, outgoing Xray sockets are marked `255`.

## Changelog

### 2027-01-01

Bug-fix release after a full code audit (targeted at current OpenWrt, backward compatible with older releases):

- **DHCP auto-add never worked**: OpenWrt passes `ACTION`/`MACADDR`/`IPADDR`/`HOSTNAME` to hotplug scripts (procd hotplug-dispatch), while the script checked `$MAC`/`$IP`. Both naming variants are now supported; the IP/name of known devices is updated on lease renewal.
- **Per-device policies were never applied**: anonymous UCI sections are named `cfgXXXXXX`, but the code looked for sections with the `device...` prefix. Device sections are now detected by the presence of the `mac` option.
- **The LuCI page crashed** (TypeError): `uci.load()` resolves to an array of config names, not a uci object. Switched to `uci.sections('xray', 'device')`; the «Delete» button no longer re-creates the section on save.
- **Xray core installation failed**: BusyBox on OpenWrt has no `install` applet. Replaced with `cp` + `chmod`.
- **Data loss on reinstall**: the installer now backs up `/etc/config/xray` (`*.bak`), carries the device policies over into the new config, and backs up the existing conf templates and `config.json`.
- **`xray-tproxy-apply` could kill TPROXY**: the old code removed the working nft table before loading new rules. Now device IPs are validated and the new rules are checked with `nft -c` first; on error the old rules are kept.
- **DNS broke right after installation**: `dnscrypt-proxy2` was only enabled, not started, while dnsmasq was already pointed at `127.0.0.53`. Now dnscrypt is started and verified (actually listening on `127.0.0.53:53`) before dnsmasq is switched; otherwise DNS stays on dnsmasq and the error is reported.
- **Cron entries could wipe other jobs**: `/etc/crontabs/root` is rewritten only if the filter succeeded; no cron job is written for a non-existent installer path.
- **Error reporting**: background components (init script, `xray-tproxy-apply`, dhcp-hotplug) now log errors to syslog (`logger -t xray-tproxy`); the installer reports failures of directory/file creation, `uci commit` and service restarts.
- Minor: `stop_service` removes the table-100 route; the apk repository is added via `repositories.d/` or the single `repositories` file depending on the OpenWrt version; clearer message for an invalid proxy IPv4.
