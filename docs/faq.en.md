---
title: FAQ — VPN on a Xiaomi router without OpenWrt
description: >-
  Answers to common questions about Enodia on Xiaomi BE3600, BE6500, BE7000, BE10000 and AX3600:
  supported models, SSH, flash and USB storage, default routing, protocols, WARP, Proton VPN, DNS, troubleshooting and home access.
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

### SSH won't open on the latest firmware — what should I do? { #ssh-closed }

Newer Xiaomi firmware updates often patch the SSH unlock method used by the bundled `xmir-patcher`. If the wizard
cannot open SSH:

- avoid updating the firmware of a new router before installing Enodia;
- check the topic for your model on 4PDA (in Russian), where people write which firmware versions still open SSH and how:
  [BE3600](https://4pda.to/forum/index.php?showtopic=1082660),
  [BE3600 Pro](https://4pda.to/forum/index.php?showtopic=1096055),
  [BE5000](https://4pda.to/forum/index.php?showtopic=1088946),
  [BE6500](https://4pda.to/forum/index.php?showtopic=1092730),
  [BE7000](https://4pda.to/forum/index.php?showtopic=1070166),
  [BE10000](https://4pda.to/forum/index.php?showtopic=1059931),
  [BE10000 Pro](https://4pda.to/forum/index.php?showtopic=1111865),
  [AX3600](https://4pda.to/forum/index.php?showtopic=983152);
- try the latest [xmir-patcher](https://github.com/openwrt-xiaomi/xmir-patcher). BE3600 Pro has its own guide,
  [xiaomi-rp01-root](https://github.com/perrywey/xiaomi-rp01-root#1-prerequisites); users report it also worked on a
  BE6500 with firmware 1.0.64;
- for BE7000, users report that SSH opens on 1.1.7, and that the same guide,
  [xiaomi-rp01-root](https://github.com/perrywey/xiaomi-rp01-root#en), worked on 1.1.38 (Chinese version). We do not know
  a working method for 1.1.41 yet — you need an earlier firmware;
- if that fails, install an earlier firmware with Xiaomi's Windows utility
  [MiWiFi Repair Tool](https://bigota.miwifi.com/xiaoqiang/tools/MIWIFIRepairTool.x86.zip). Use a firmware file only for your exact
  model and region: a foreign one can brick the router.

Once the `root` login works, return to the setup wizard, choose “Access is already open” at the Access step and enter
the `root` password.

### What happens after a Xiaomi firmware update?

A firmware update may close SSH access. Then run the setup wizard again — it opens access anew (if it cannot, see [SSH won't open](#ssh-closed)). Enodia's settings are
kept apart from its code; before a firmware update, back them up in the panel just in case («Router» → «Settings
backup»).

## Installation and panel { #install }

### Do I need my own VPN server, and is it free?

Enodia is free and open-source under GPL-3.0. For **AmneziaWG**, **Xray**, **Hysteria2** and **TrustTunnel** you need
your own VPS, a subscription or an Amnezia Premium key.

Without a server of your own, you can start with:

- **WARP** — the router gets it by itself, no account needed;
- **[Proton VPN Free](#proton)** — you need a free Proton account and a file from it;
- **[free servers](#free-servers)** — the router checks a public list and shows the ones that respond from your network;
- **ByeDPI** and **Zapret** — unblocking without a server, for some sites.

Nobody guarantees the speed or uptime of free options: for everyday use, your own server or a subscription is more
reliable. More — [Protocols](protocols.md).

### Why not a VPN app on every device?

A VPN on the router works for every device at once — a TV, a console, a smart speaker — where a VPN app cannot be
installed. Nobody has to toggle it by hand: selected traffic goes through the tunnel automatically, everything else goes
direct.

### Will the VPN work if the router is in access point mode? { #access-point }

No. In access point mode devices reach the internet through the main router, such as your ISP's gateway, and Enodia does
not see their traffic.

Switch the Xiaomi to its normal router mode with automatic addressing (DHCP) and connect its WAN port to the gateway. You
do not need PPPoE on the Xiaomi, and the gateway can stay as it is. Keep the same Wi-Fi name and password and your devices
will reconnect by themselves, but their home network addresses will change.

### How do I install Enodia in a mesh network? { #mesh }

Install it on the main router, the one connected to your ISP. The other nodes pass their traffic through it, so the rules
should apply to devices connected to them too. You do not need Enodia on the nodes. We have not tested individual mesh
sets: if the VPN does not work on a node, tell us in the chat.

### The `:8088` panel won't open, or the browser warns about HTTPS

- Check your router's IP address: usually `http://192.168.31.1:8088`, but if the router runs behind another router it
  will be different.
- When HTTPS is enabled, the browser warns about a self-signed certificate — that is expected for a local home panel;
  accept the exception.
- If the page looks broken or stuck after an update, reload bypassing cache (`Ctrl+Shift+R`).

### The installer stopped at the line about paramiko

This is not an error: the wizard is downloading the library it uses to talk to the router. The computer needs internet
access; a couple of minutes is usually enough.

If the window title starts with **“Select”**, Windows has paused the program because of a mouse click inside the window.
Press `Esc` and the installation continues.

### SSH says “REMOTE HOST IDENTIFICATION HAS CHANGED”

This is not a break-in: the SSH key of a Xiaomi router can change after a reboot, while the computer remembers the old one.
Remove the old record and connect again:

```
ssh-keygen -R 192.168.31.1
ssh root@192.168.31.1
```

If your router has another address, use that one. When asked whether to continue connecting, answer `yes`.

### I forgot the panel password or lost 2FA access

- **Panel password** can be reset without losing any VPN settings: run the setup wizard (or `enodia-setup.bat cli`), or
  run over SSH:
  `sh /data/usr/app/enodia-boot/boot.sh web-ui.sh setpass`
- **Two-factor authentication (2FA):** enter one of the recovery codes shown when enabling 2FA. If you do not have them,
  disable 2FA over SSH:
  `sh /data/usr/app/enodia-boot/boot.sh totp.sh disable --force`

## Memory, flash and storage { #storage }

### Running out of flash space — what should I do?

- In «Router» → «Components», switch to the **«Lite»** preset or remove unused features, protocols, and the English
  panel interface — settings of removed components stay saved, and removing them works even when flash has no spare
  space left.
- On tight-flash models (such as [BE6500](routers/be6500.md)), stock firmware keeps a settings backup taking almost
  4 MB — the wizard and «Router» → «Space and drive» offer to turn it off.
- If your router has a USB port or M.2 slot (BE7000, BE10000 PRO), move protocols or the whole system to external storage
  in «Router» → «Space and drive».

![Router → Space and drive screen: flash usage and offloading to storage](media/faq/disk-en.webp){ .clip loading=lazy }

### “The storage is read-only or full”, although there is free space

If several megabytes of flash are free, the firmware has most likely switched the internal memory to read-only by itself. This
happens when a part of the flash can no longer be read. Check over SSH right after the error, without rebooting the router:

```
mount | grep ' /data '
dmesg | grep -iE 'ecc|ubifs error' | tail
```

- `rw` in the brackets and no errors — the memory is writable and the cause is different: send the output to the chat.
- `ro` in the brackets and lines with `ECC error` or `UBIFS error` — the router's flash memory is failing. A reboot may help,
  but not for long.

What you can do if the memory is failing:

1. Write down your provider's connection details and the Wi-Fi settings: a reset erases them.
2. Reset the router to factory settings and open SSH again.
3. Before installing Enodia, run both commands again. If you now see `rw` and no errors, install it.

A reset does not always help. If the errors come back, the memory is probably worn out or damaged: use the warranty.

### What does «Lite» leave out, and how do I add a component later?

«Lite» includes the Core (Russian panel, basic lists, domain/group/device rules, watchdog, diagnostics, backups,
firmware services), geo lists, rule import, ad blocking, and the encrypted DNS base. It **leaves out** protocols
(AmneziaWG, Xray, Hysteria2, TrustTunnel, ByeDPI, Zapret), additional exits, WARP, MASQUE, Proton VPN, Home access,
subscriptions and Amnezia Premium, server checks and ranking, traffic and memory monitoring, access schedules and speed cap, scheduled
tasks and email alerts, DNS/UDP tools, external and internal storage support, and English UI (if you picked «Russian
only»). See [Features](features.md#components) for the full overview.

To add any component later, open **«Router» → «Components»**, find it via search or category filters, toggle it on (or
click «Add program» if its module is already present), and click «Apply» — the router downloads and wires it in
automatically. You can also switch between «Lite» and «Full» with one click.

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

### A site goes through the VPN because of a ready-made list — how do I exclude it? { #list-exclude }

Add a **“bypass VPN”** rule for the domain in «Routing»: it takes priority over the lists. This is the most reliable way,
because a site can end up in the VPN without being on the list itself. Duolingo, for example, is not in the social networks
group, but it shares some Amazon and Akamai addresses with sites that are.

If the site is on the list and the list comes from `iplist.opencck.org`, you can put the exclusion right in the source link.
Version 2.0 does not accept square brackets there: write `%5B` instead of `[` and `%5D` instead of `]`. For example, social
networks without Facebook:

```
https://iplist.opencck.org/?format=text&data=cidr4&group=socials&exclude%5Bsite%5D=facebook.com
```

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

Yes. On a fresh installation, Chinese IPv4 subnets (`cn`) are already set to «Bypass» by default. If you changed that
rule or upgraded from an older setup, check «Routing» → «Geo lists» to make sure `cn` is set to «Bypass». If you
turned on extra categories or imported a rule list, **«Turn all off»** in the «Catalogs» card clears every active
category of that catalog in one pass, and imports from «Routing» → «Import rules» can be rolled back with **«Undo
import»** while keeping rules you edited manually afterward.

![Routing → Geo lists screen: picking countries and services to bypass](media/faq/geo-en.webp){ .clip loading=lazy }

### How do I keep torrents outside the VPN so the VPS provider doesn't block it?

Exclude the device running the torrent client in «Routing» → «Devices», or add a port rule for the torrent client port
so its traffic goes direct.

### Can different devices and Wi-Fi networks use different VPNs?

Yes. Set rules per device under “Routing” → “Devices” or per Wi-Fi network under “Network” → “Wi-Fi & subnets”. You can
configure up to 12 additional exits alongside the main VPN. For example, send the TV through one exit and guest Wi-Fi
direct. On a device card you can also choose a route for a specific site or geo category.

![Routing → Devices screen: LAN devices list and per-device routing modes](media/faq/devices-en.webp){ .clip loading=lazy }

### How do I pause the internet or set breaks for a child?

- **Pause:** in “Routing” → “Devices”, click “Pause” next to a device in the list or on its card. You can close internet
  access for a while, until the morning or until you resume it. The pause covers Ethernet and Wi-Fi, and the home network stays available.
- **Breaks:** in “Routing” → “Access schedules”, open a schedule and set how many minutes online lead to a break and how
  long it lasts. Access hours and a daily limit are set there too.

Restrictions work only when the router's clock is synced. Until then, access stays open.

### Why is the speed limit unavailable for a device?

The limit has been tested on the **BE7000's 5 GHz Wi-Fi**. On other models, over Ethernet, or with IPv6 or the built-in
QoS turned on it may be unavailable — the “Statistics” tab of the device card gives the reason. Downloads are limited for
all internet traffic at once, uploads only through the VPN: direct uploads stay unlimited. Home traffic is not affected.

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

### Are 3x-ui subscriptions and Amnezia Premium supported? { #premium }

Yes. In «Connection» → «Subscriptions» you can add Xray/VLESS, Hysteria2, AmneziaWG and WireGuard subscription URLs
(including 3x-ui). These subscriptions can update on a schedule. If a provider returns a placeholder instead of servers,
choose an app (such as `Happ`) in that subscription's settings and enable sending the device ID (HWID).

Add an **Amnezia Premium** key in the same place. Click “Refresh” to request account details. Choose up to three
connections by country per subscription. Two protocols for one country count as two connections. Refresh keys one at a
time by hand. The router spaces out requests and shows when you can try again. A new country may stop earlier keys from
working. You can also export a file in the AmneziaVPN app and add it as a regular server.

![Connection → Subscriptions screen: adding a subscription URL and picking Happ](media/faq/subs-en.webp){ .clip loading=lazy }

### A Happ subscription can't be added or updated { #sub-happ }

When the router presents itself as the `Happ` app, the provider may send complex profiles made for that app instead of
plain links, and the router will not accept all of them. One such error says that geo files are needed; you do not have to
add them by hand.

Add the subscription in «Connection» → «Subscriptions» and choose **“Enodia”** under **“Present itself as”**: the provider
may then send plain links. If you get a placeholder instead of servers, choose `Happ`.

### Why connect to a server through WARP?

If your ISP blocks the VPN server's address, try connecting to the server through another exit, such as WARP.
On the “WARP from Cloudflare” screen, “Fastest” compares the download speeds of available addresses. It downloads test
files: around 10 GB on a fast line. The screen shows the estimate before you start.
For other options, see [WARP over MASQUE](protocols.md#masque) and [free connections](features.md#free-connections).

![Servers & configs → Cloudflare WARP screen: subnet selection, port pick and road to server](media/faq/warp-en.webp){ .clip loading=lazy }

### Why does WARP say a config is «busy»?

One WARP key can only be active in one place at a time — the same config cannot be used as both the main VPN and an
additional exit. Register a separate WARP config with one button if you need two independent WARP paths.

### WARP can't be created: Cloudflare did not respond { #warp-register }

The router registers WARP at `api.cloudflareclient.com`, directly first and then through a working VPN. The error means
that the address did not respond. Try these in order:

1. Turn on the VPN with any working server and try again. Only the registration goes through the VPN; the router measures
   the speed of WARP addresses directly.
2. Route `api.cloudflareclient.com` to an additional exit with Zapret or ByeDPI and try again. Users report that this helps.
3. Upload a ready-made WARP config as a regular AmneziaWG server.

### Why won't “Fastest” WARP start on a router with 256 MB of RAM? { #warp-memory }

Comparing speeds needs about 80 MB of free RAM, and models such as the BE3600 usually have less. The router checks its
memory first and refuses so that it does not freeze.

Choose **“First available”**: it needs less, about 60 MB. To free memory, turn off what you do not use in «Router» →
«Firmware services». If there is still not enough, upload a ready-made WARP config.

### Where do I enter a WARP+ key?

Open “Connection” → “Servers & configs” → “WARP from Cloudflare” and find the **“WARP+ licence”** row on the config card.
The field is there only for a WARP config the router got by itself: you cannot add a licence to a file you uploaded.
A licence lifts the limits of a free account, but the speed on your network may stay the same.

### How do I connect Proton VPN for free? { #proton }

A free Proton account is enough. The router needs the AmneziaWG and Proton VPN components (“Router” → “Components”).

1. On the Proton website, open **Downloads**, find **WireGuard configuration**, choose the **Router** platform and
   download the `.conf` file. If the website does not open, connect WARP first.
2. In the panel, open “Connection” → “Servers & configs”, the AmneziaWG tab → **“Proton VPN Free”** and choose the file.
3. The router checks 170 free servers and shows the ones that respond from your network. It finds the masking by itself.
   The search can take more than half an hour. Turn Proton off on your other devices meanwhile.
4. Compare response time and speed, pick a server and save it. Then make it the main connection or a separate exit.

The router looks for a direct path first and then tries your exits, such as WARP. **“Direct only”** skips the second
part. The Proton file and the results stay on the router, so you can recheck the servers any day.

![Servers & configs → Proton VPN Free screen: servers found, response time and speed](media/faq/proton-en.webp){ .clip loading=lazy }

### Why can't I run two Proton servers at once?

A Proton file holds one key, and it works with **one server at a time**. You can save several servers but run only one,
as the main connection or as an additional exit. For the same reason, do not use this file on a phone or a computer:
both connections would keep dropping.
### What are “Free servers”, and can I trust them? { #free-servers }

The router downloads a public list, checks each server through your ISP, outside the VPN, and shows the ones that
respond. Open “Connection” → “Servers & configs” → **“Find servers”**. The Xray and subscriptions components are required. You can also use
your own list. Nothing changes until you save servers and choose the main one yourself.

**Strangers run these servers.** The owner of a server sees your IP address, the addresses of the sites you open and
everything sent without encryption. Each server learns your IP address during the check itself. Avoid opening banking
and government services through them.

The **“certificate not verified”** mark means the server cannot prove its identity: someone on the way could put another
server in its place. If you have a choice, take servers without this mark.

![Free servers screen: servers that responded, with response time and speed](media/faq/free-en.webp){ .clip loading=lazy }

## Troubleshooting sites, YouTube and speed { #troubleshooting }

### A site opens on my phone, but not on a PC or Smart TV

Most often the device uses **its own DNS past the router**, or traffic goes over **IPv6**:

- browsers (Chrome, Edge, Firefox) often enable «Secure DNS (DoH)», bypassing the router's dnsmasq so domain rules never
  trigger;
- TVs and set-top boxes frequently query `8.8.8.8` directly.

Open «Network» → «Encrypted DNS»: the panel highlights devices querying external DNS directly and warns if DHCP hands
out a foreign DNS. Also test with IPv6 disabled in «Network» → «Network settings».

### YouTube only loads thumbnails or stalls after a few minutes

When YouTube runs over ByeDPI or Zapret, your ISP may have changed DPI filtering or throttled specific `googlevideo`
nodes. Try another desync strategy (make sure no VPN app is active on your PC or phone while testing strategies, or
results will be false positives), or move YouTube to an exit backed by WARP or your VPN server.

### Will my internet get slower? What if VPN speed is low?

Direct traffic runs at your ISP's full speed. Tunnel speed depends on the server, route and settings:

- AmneziaWG defaults to MTU `1376` (`1420` often collapses throughput); you can check it in «Network» → «Network
  settings»;
- for Xray/VLESS, check «TCP acceleration for Xray (REDIRECT)» in «Network» → «Network settings»;
- if downloads through the VPN are very slow over a cable while Wi-Fi is fine, try turning off «Wired ports: hardware
  packet segmentation (TSO)» in «Network» → «Network settings». On BE6500, BE3600 and other routers whose LAN ports
  share one interface, the ports themselves are not changed: the router's CPU splits the packets beforehand.

![Network → Network settings screen: IPv6, tunnel MTU, memory limit and Xray acceleration](media/faq/tune-en.webp){ .clip loading=lazy }

### What if the VPN server stops working?

The watchdog checks the tunnel every two minutes: it restarts it, switches to a backup server, and if no backups remain
and direct fallback is not blocked, sends traffic direct. The home keeps its internet, and you can get email alerts
(«Panel» → «Notifications»).

How the router moves to a backup server is set in “Connection” → “Mode & failover”:

- **“Failover”** (default) — the router switches to a working server and stays on it;
- **“Failover + failback”** — the router returns to the main server once it is back.

![Connection → Mode & failover screen: backup server failover and direct fallback](media/faq/failover-en.webp){ .clip loading=lazy }

### Can the router change servers on a schedule, for example every night?

It cannot rotate servers in turn, but it can pick the best one by itself at night:

1. Open “Connection” → **“Server checks”** and find “Scheduled ranking”.
2. Turn on “Check overnight”, then set the time and days.
3. Under “After the check”, choose **“Activate the best”**.

The router switches within the current protocol, and only when the gain is noticeable. This needs the “Auto-check, load balancing and rankings” component
(“Router” → “Components”), which “Lite” does not include.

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

### How do I use a different DNS server for a few sites?

Open “Network” → “DNS for specific sites”. Add a list of names and pick a DNS server for it. You can enter Cyrillic names.
Enter a name in the check field to see which rule applies.

Masks such as `*` and `*.ru` do not work here. To change DNS for all sites, open «Network» → «Encrypted DNS» and choose
another resolver or «Custom resolver». Your own resolver must support encryption: you cannot enter a plain DNS server there.

### Should I enable ad blocking on the router?

In «Network» → «Blocking» you can enable ad and tracker lists for the whole home network. Keep in mind that large lists
consume RAM and can occasionally block legitimate links — starting with one lightweight source is usually best.

## Home access, updates and removal { #home-and-updates }

### «Home access» is enabled, but I can't connect from mobile data

To reach your home router over AmneziaWG from outside, your home ISP must provide a **public IP address**. Behind
CGNAT (private WAN IP), incoming packets cannot reach the router — the QR screen warns when the WAN address is private.
Also check whether your mobile carrier blocks UDP/WireGuard on the chosen port.

![Connection → Home access screen: AmneziaWG server on the router and endpoint settings](media/faq/home-en.webp){ .clip loading=lazy }

### Does an update from 1.x to 2.0 keep everything?

Updating from 1.x to 2.0 preserves your installed components, servers, subscriptions and rules. The computer setup wizard
skips the preset step. Amnezia Premium keys now have to be requested manually. If the router runs on
internal flash with less than 6 MB free after the update, «Router» → «Components» shows a notice offering to switch to
«Lite» and stating how much space it frees — you can switch or stay on «Full».

### How do I update Enodia and back up settings?

New releases install with one click in «Router» → «Update» — the router verifies the signed package, keeps all settings
and does not drop active home-network connections when restarting the panel (when external access is off). After a power
cut, the router can restore the previous version or finish the update on startup. See the result on “Update”. If the panel
does not come back, the computer setup wizard can repair an interrupted update while keeping your settings. You can export a backup or
migrate settings to another router in «Router» → «Settings backup»: import runs in the background on the router and
survives closing the tab, new or changed tasks and Home access devices arrive switched off, and settings for components
not installed on the target router are kept until you install those components.

![Router → Settings backup screen: exporting and restoring configuration](media/faq/backup-en.webp){ .clip loading=lazy }

### How do I remove it?

Use «Router» → «Removal» or run the setup wizard and choose «Remove from the router» — you can either turn VPN off while
keeping settings or remove the whole system back to stock. Full removal runs in two stages: VPN rules and services come
down first, and files are deleted only after confirming the panel stopped — if something fails earlier, the panel stays
working so you can retry. Details — [Removing](install.md#removing).

You do not need to reset the router to factory settings for this.

### Where do I ask?

In [Telegram](https://t.me/+tfMLMVKG03FhMGYy) or in [Issues](https://github.com/Axel173/enodia/issues) on GitHub.
