---
title: FAQ — VPN on a Xiaomi router without OpenWrt
description: >-
  Answers to common questions about Enodia on Xiaomi BE3600, BE6500, BE7000, BE10000 and AX3600:
  supported models, SSH, flash and USB storage, default routing, protocols, WARP, DNS, troubleshooting and home access.
---

# FAQ

## Models and firmware { #models }

### Do I need to flash OpenWrt?

No. Enodia runs on Xiaomi **stock firmware** — stock Wi-Fi, hardware offload and standard settings stay intact. The
setup wizard only opens SSH access and installs the scripts and the web panel next to the firmware.

### Which routers are supported?

Tested and supported models are Xiaomi **BE3600**, **BE6500**, **BE7000**, **BE10000 / BE10000 PRO** and **AX3600** —
details for each model are in [Routers](routers/index.md). If you have another OpenWrt-based stock Xiaomi router where
SSH can be opened, Enodia will likely run on it too — a Diagnostics snapshot from the wizard helps check compatibility.

### SSH won't open on the latest firmware — what should I do?

Newer Xiaomi firmware updates often patch the SSH unlock method used by the bundled `xmir-patcher`. If the wizard
cannot open SSH:

- avoid updating the firmware of a new router before installing Enodia;
- try opening SSH with the upstream [xmir-patcher](https://github.com/openwrt-xiaomi/xmir-patcher) or
  [xiaomi-rp01-root](https://github.com/perrywey/xiaomi-rp01-root#1-prerequisites) (useful on newer BE3600/BE6500
  firmwares);
- if that fails, downgrade the firmware to an earlier release (for example via MiWiFi Repair Tool) and run the setup
  wizard again.

### What happens after a Xiaomi firmware update?

A firmware update may close SSH access. Then run the setup wizard again — it opens access anew. Enodia's settings are
kept apart from its code; before a firmware update, back them up in the panel just in case («Router» → «Settings
backup»).

## Installation and panel { #install }

### Do I need my own VPN server, and is it free?

Enodia is free and open-source under GPL-3.0. For **AmneziaWG**, **Xray** and **Hysteria2** you need your own VPS, a
subscription or an Amnezia Premium key. **WARP**, **ByeDPI** and **Zapret** work without a server — they unlock part of
blocked services, not everything. More — [Protocols](protocols.md).

### Why not a VPN app on every device?

A VPN on the router works for every device at once — a TV, a console, a smart speaker — where a VPN app cannot be
installed. Nobody has to toggle it by hand: selected traffic goes through the tunnel automatically, everything else goes
direct.

### The `:8088` panel won't open, or the browser warns about HTTPS

- Check your router's IP address: usually `http://192.168.31.1:8088`, but if the router runs behind another router it
  will be different.
- When HTTPS is enabled, the browser warns about a self-signed certificate — that is expected for a local home panel;
  accept the exception.
- If the page looks broken or stuck after an update, reload bypassing cache (`Ctrl+Shift+R`).

### I forgot the panel password or lost 2FA access

- **Panel password** can be reset without losing any VPN settings: run the setup wizard (or `enodia-setup.bat cli`), or
  run over SSH:
  `sh /data/usr/app/enodia-boot/boot.sh web-ui.sh setpass`
- **Two-factor authentication (2FA):** enter one of the recovery codes shown when enabling 2FA. If you do not have them,
  disable 2FA over SSH:
  `sh /data/usr/app/enodia-boot/boot.sh totp.sh disable --force`

## Memory, flash and storage { #storage }

### Running out of flash space — what should I do?

- In «Router» → «Components», keep only the protocols you actually use installed.
- On tight-flash models (such as [BE6500](routers/be6500.md)), stock firmware keeps a settings backup taking almost
  4 MB — the wizard and «Router» → «Storage & drive» offer to turn it off.
- If your router has a USB port or M.2 slot (BE7000, BE10000 PRO), move protocols or the whole system to external storage
  in «Router» → «Space and drive».

![Router → Space and drive screen: flash usage and offloading to storage](media/faq/disk-en.webp){ .clip loading=lazy }

### What is the difference between storage modes?

In «Router» → «Space and drive» you can offload data only, protocol binaries only (frees most of the flash), or the
entire system including code and update rollback snapshots (leaving only the bootstrap launcher on flash). If the drive
is unplugged, the router keeps working direct without VPN.

- If the drive switches to **«read-only»** (for example after a filesystem error), the panel flags it in the header and
  on «Space and drive» and refuses settings writes and updates instead of silently falling back to the flash copy.
- If the whole system lived on a drive that was lost or formatted, the setup wizard offers a separate confirmed step to
  clean up the leftovers on the router (the drive itself is untouched).

### Will Enodia wear out the router's flash memory?

No. Heavy list processing and temporary logs run in RAM. Enodia's total flash writes are lower than what stock Xiaomi
firmware writes on its own.

### High RAM usage or reboots on low-RAM models

In «Network» → «Network settings», the tunnel memory limit defaults to «Auto» — AmneziaWG, Xray and Hysteria2 processes
share a common memory pool by priority: the main tunnel comes first, while additional exits, «Home access» and server
checks wait when memory is tight so the router does not reboot. You can inspect CPU load (by type and per core), RAM
breakdown and the process table in «Router» → «Memory and processes» (or by clicking the CPU / RAM indicator right in
the panel header), and turn off unused stock services (for example if you do not use Xiaomi smart home) in «Router» →
«Firmware services».

## Routing and common setups { #routing }

### Do I need to configure site lists manually after installation?

**No — the built-in default list covers roughly 99% of everyday needs out of the box.** Once you connect a server, it
updates automatically: popular blocked services route through the VPN while ordinary sites and local services go direct.
Geo categories, rule groups and custom domains are only needed for custom scenarios.

![Routing screen: common list, adding rules and categories](media/faq/routing-en.webp){ .clip loading=lazy }

### How do I route YouTube separately (via WARP, Zapret or ByeDPI) and the rest via VPN?

Raise a second path in «Connection» → «Additional exits», then point the desired category or domain group to that exit
in «Routing» → «Geo lists» or «Rule groups».

<video class="clip" autoplay loop muted playsinline preload="metadata" poster="../../media/faq/clip-exits-en.jpg"
       aria-label="How to configure an additional exit and attach a rule group to it">
  <source src="../../media/faq/clip-exits-en.webm" type="video/webm">
  <source src="../../media/faq/clip-exits-en.mp4" type="video/mp4">
</video>

### How do I route everything via VPN except local sites and banks?

1. Open «Connection» → **«Mode and failover»** (or click «Configure» in the «All other traffic» row on «Routing») and
   choose **«All traffic via VPN»** for the whole router. If you only want this mode for a single device or Wi-Fi
   network, enable it on that device's or network's card instead.
2. Open «Routing» → **«Geo lists»**, switch source to **«Countries»**, and set your country (such as `ru` — the whole
   country address pool, not `ru-blocked`) to **«Bypass»**. Explicit «bypass VPN» rules take priority over the full
   tunnel.

Keep in mind that in this mode all foreign traffic is capped by your VPN server's throughput.

<video class="clip" autoplay loop muted playsinline preload="metadata" poster="../../media/faq/clip-fulltunnel-en.jpg"
       aria-label="How to enable full tunnel and bypass a country via Geo lists">
  <source src="../../media/faq/clip-fulltunnel-en.webm" type="video/webm">
  <source src="../../media/faq/clip-fulltunnel-en.mp4" type="video/mp4">
</video>

### Does Mi Home and Xiaomi smart home work?

Yes. Xiaomi's servers in China are best sent past the VPN — in «Routing» → «Geo lists», set `cn` to «Bypass». If you
turned on extra categories or imported a rule list, **«Turn all off»** in the «Catalogs» card clears every active
category of that catalog in one pass, and imports from «Routing» → «Import rules» can be rolled back with **«Undo
import»** while keeping rules you edited manually afterward.

![Routing → Geo lists screen: picking countries and services to bypass](media/faq/geo-en.webp){ .clip loading=lazy }

### How do I keep torrents outside the VPN so the VPS provider doesn't block it?

Exclude the device running the torrent client in «Routing» → «Devices», or add a port rule for the torrent client port
so its traffic goes direct.

### Can different devices and Wi-Fi networks use different VPNs?

Yes. Rules can be set per device («Routing» → «Devices») and per Wi-Fi network («Network» → «Wi-Fi & subnets»), and you
can raise up to six additional exits — each with its own server and protocol. For instance, a TV entirely via one exit
and guest Wi-Fi direct.

![Routing → Devices screen: LAN devices list and per-device routing modes](media/faq/devices-en.webp){ .clip loading=lazy }

### How do I see why a specific site goes through VPN or direct?

- In «Routing», use **«What wins»**: enter a domain and a device, and the router shows which rule matched and where the
  traffic goes.
- On a device card, open the **«What it requests»** tab to watch its live requests and add a rule in one click.

<video class="clip" autoplay loop muted playsinline preload="metadata" poster="../../media/faq/clip-devwatch-en.jpg"
       aria-label="How to check a domain route in What wins and open a device card">
  <source src="../../media/faq/clip-devwatch-en.webm" type="video/webm">
  <source src="../../media/faq/clip-devwatch-en.mp4" type="video/mp4">
</video>

## Protocols, subscriptions and WARP { #protocols }

### Are 3x-ui subscriptions and Amnezia Premium supported?

Yes. In «Connection» → «Subscriptions» you can add Xray/VLESS, Hysteria2, AmneziaWG subscription URLs (including 3x-ui)
and an **Amnezia Premium** key — the router fetches configs for the countries you pick and updates them on schedule. If
a provider returns a stub page instead of servers, enable client impersonation (such as `Happ`) and HWID in that
subscription's settings.

![Connection → Subscriptions screen: adding a subscription URL and picking Happ](media/faq/subs-en.webp){ .clip loading=lazy }

### What are «Road to server» and WARP subnet selection for?

If your ISP blocked your VPN server's IP address, a «road» routes traffic to that server through another working exit —
usually WARP. Choosing WARP subnets and auto-picking parameters helps when an ISP throttles or blocks specific
Cloudflare address ranges.

![Servers & configs → Cloudflare WARP screen: subnet selection, port pick and road to server](media/faq/warp-en.webp){ .clip loading=lazy }

### Why does WARP say a config is «busy»?

One WARP key can only be active in one place at a time — the same config cannot be used as both the main VPN and an
additional exit. Register a separate WARP config with one button if you need two independent WARP paths.

## Troubleshooting sites, YouTube and speed { #troubleshooting }

### A site opens on my phone, but not on a PC or Smart TV

Most often the device uses **its own DNS past the router**, or traffic goes over **IPv6**:

- browsers (Chrome, Edge, Firefox) often enable «Secure DNS (DoH)», bypassing the router's dnsmasq so domain rules never
  trigger;
- TVs and set-top boxes frequently query `8.8.8.8` directly.

Open «Network» → «Encrypted DNS»: the panel highlights devices querying external DNS directly and warns if DHCP hands
out a foreign DNS. Also test with IPv6 disabled in «Network» → «Network parameters».

### YouTube only loads thumbnails or stalls after a few minutes

When YouTube runs over ByeDPI or Zapret, your ISP may have changed DPI filtering or throttled specific `googlevideo`
nodes. Try another desync strategy (make sure no VPN app is active on your PC or phone while testing strategies, or
results will be false positives), or move YouTube to an exit backed by WARP or your VPN server.

### Will my internet get slower? What if VPN speed is low?

Direct traffic runs at your ISP's full speed. Tunnel speed depends on the server, route and settings:

- AmneziaWG defaults to MTU `1376` (`1420` often collapses throughput); you can check it in «Network» → «Network
  settings»;
- for Xray/VLESS, check «TCP acceleration for Xray (REDIRECT)» in «Network» → «Network settings»;
- if downloads through the VPN are very slow over a wired cable while Wi-Fi is fine (this can happen on models such as
  the BE6500), try turning off «Hardware packet segmentation (TSO)» in the «Wired ports» card under «Network» →
  «Network settings» (the card appears only on models with configurable TSO on wired ports; turning it back on restores
  each port's previous value).

![Network → Network parameters screen: IPv6, tunnel MTU, memory limit and Xray acceleration](media/faq/tune-en.webp){ .clip loading=lazy }

### What if the VPN server stops working?

The watchdog checks the tunnel every two minutes: it restarts it, switches to a backup server, and if no backups remain,
sends traffic direct. The home keeps its internet, and you can get email alerts («Panel» → «Notifications»).

![Connection → Mode and failover screen: backup server failover and direct fallback](media/faq/failover-en.webp){ .clip loading=lazy }

### How do I share logs when asking for help?

Right after the issue happens, click **«Download logs»** on «Overview» (or open «Router» → «Diagnostics» → **«Download
archive»**). **Do not post the archive in the public chat** — send it to the **Direct Messages of the main Enodia
Telegram channel** along with your router model, Enodia version and a short summary. Private keys are excluded, but
redaction is partial (logs may still contain local addresses and device names), so review the archive before sending.

![Router → Diagnostics screen: downloading the diagnostic log archive](media/faq/diag-en.webp){ .clip loading=lazy }

**How to open channel Direct Messages:** open the [main Enodia Telegram channel](https://t.me/+tfMLMVKG03FhMGYy) and tap
the message icon on the bottom bar (bottom-left on desktop, bottom-right on mobile):

![How to open Direct Messages in the main Enodia Telegram channel on desktop and mobile](media/faq/dm-channel-en.webp){ .clip loading=lazy }

## DNS and ad blocking { #dns }

### Why enable encrypted DNS (DoH, DoT, DoQ, ODoH)?

Some ISPs intercept plain DNS (port 53) and spoof responses, breaking sites even when the tunnel is up. In «Network» →
«Encrypted DNS», click **«Check resolvers»** — the router probes them direct and through the tunnel, shows latency, and
enables the chosen one with automatic rollback protection.

![Network → Encrypted DNS screen: protocol choice and resolver check](media/faq/dns-en.webp){ .clip loading=lazy }

### Should I enable ad blocking on the router?

In «Network» → «Blocking» you can enable ad and tracker lists for the whole home network. Keep in mind that large lists
consume RAM and can occasionally block legitimate links — starting with one lightweight source is usually best.

## Home access, updates and removal { #home-and-updates }

### «Home access» is enabled, but I can't connect from mobile data

To reach your home router over AmneziaWG from outside, your home ISP must provide a **public IP address**. Behind
CGNAT (private WAN IP), incoming packets cannot reach the router — the QR screen warns when the WAN address is private.
Also check whether your mobile carrier blocks UDP/WireGuard on the chosen port.

![Connection → Home access screen: AmneziaWG server on the router and endpoint settings](media/faq/home-en.webp){ .clip loading=lazy }

### How do I update Enodia and back up settings?

New releases install with one click in «Router» → «Update» — the router verifies the signed package, keeps all settings
and does not drop active home-network connections when restarting the panel (when external access is off). If a reboot
interrupts an update mid-swap, the router automatically restores the previous version on startup and reports it on
«Update». You can export a backup or migrate settings to another router in «Router» → «Settings backup».

![Router → Settings backup screen: exporting and restoring configuration](media/faq/backup-en.webp){ .clip loading=lazy }

### How do I remove it?

Use «Router» → «Removal» or run the setup wizard and choose «Remove from the router» — you can either turn VPN off while
keeping settings or remove the whole system back to stock. Full removal runs in two stages: VPN rules and services come
down first, and files are deleted only after confirming the panel stopped — if something fails earlier, the panel stays
working so you can retry. Details — [Removing](install.md#removing).

### Where do I ask?

In [Telegram](https://t.me/+tfMLMVKG03FhMGYy) or in [Issues](https://github.com/Axel173/enodia/issues) on GitHub.
