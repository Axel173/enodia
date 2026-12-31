---
title: Enodia features — split tunneling, exits, watchdog, DNS, schedules on a Xiaomi router
description: >-
  What Enodia does on a Xiaomi router: split tunneling by sites, subnets and geo categories, up to 12 additional exits,
  subscriptions and Amnezia Premium, a watchdog, home access, encrypted DNS, ad blocking, schedules and traffic.
---

# Features

## Split tunneling

Only what you choose goes through the VPN, the rest goes direct. Rules are set:

- **by domain** — one site or a list. Cyrillic names are accepted. Subdomains are included automatically.
- **by subnets** — ready-made lists of blocked addresses update every night;
- **by geo categories** — «YouTube», «Telegram», «China» and hundreds more: into the VPN, past the VPN, blocked or
  through Zapret; every active category in a catalog can be cleared in one pass with «Turn all off», and rule imports
  can be rolled back with «Undo import» while keeping anything you edited by hand;
- **by rule groups** — your own sets of sites and addresses, each group with its own direction and its own exit;
- **by device or Wi-Fi network** — for example, send the TV through the VPN and the guest network direct. You can set
  site and geo category rules for an individual device.

The «What the device requests» screen shows where the chosen device goes and which way each address will take — a
rule is created from there with one tap.

## Several exits

Alongside the main VPN, you can configure **up to 12 additional exits** using other servers and protocols. Assign sites,
groups or devices to each exit. If there is too little memory for an exit, the panel gives the reason and the retry time
when it is known. If your ISP blocks a server's address, try connecting to that server via another exit, such as WARP.

If an exit falls, its traffic goes through the main VPN, directly or through another exit — you choose on the exit's
screen. An exit with «Keep running when VPN is off» stays up when the main VPN is off.

## Subscriptions and Amnezia Premium

Xray, Hysteria2, AmneziaWG and WireGuard servers are added from one subscription link (3x-ui included) and updated on a
schedule. You can export a saved server as a link, QR code or file, depending on the protocol. If a provider gives the
subscription only to a particular app (Happ, for example) and counts devices, the router presents itself as that app and sends its
own device ID (HWID) — set per subscription. An Xray profile with several servers and a balancer works whole, as in
the app (unsafe settings like reverse tunnels and scripts are stripped).

Add an **Amnezia Premium** key in the same place. The router contacts Amnezia only when you ask it to. You can choose
up to three connections by country in each subscription (AmneziaWG or VLESS). A new key may stop earlier countries' keys
from working. Requests are spaced out. If Amnezia refuses a request, the panel tells you when you can try again.

## Free connections { #free-connections }

- **[Cloudflare WARP](protocols.md#warp)** works over AmneziaWG or through the separate MASQUE component. For WARP over
  AmneziaWG, “Fastest” compares the download speeds of available addresses.
- **Proton VPN Free.** Under “Connection” → “Servers & configs”, open the AmneziaWG tab and upload a WireGuard file from your
  Proton account. The router checks 170 free servers, finds the masking by itself and shows the ones that respond from your
  network. You can also search over the direct connection only, without additional exits. The file and the results stay on
  the router: recheck servers, filter them by country and compare response time and speed. [How to connect](faq.md#proton).
- **Free servers.** Open “Find servers” under “Servers & configs”. The router checks a public list. You can measure the speed
  of servers that respond and save the ones you choose. Servers whose certificate cannot be verified are marked in the
  list. [Can I trust them](faq.md#free-servers).

## Watchdog

The watchdog checks whether the VPN is working. If the server stops responding, the router tries to reconnect or switch
to a backup server. If no backup server is available, the router can send traffic direct when allowed. You can set up
email alerts about failures and recovery.

**“Block direct fallback if VPN drops”** is in “Network → Network settings”, off by default. While the main tunnel has no
route, the router blocks device IPv4 traffic meant for the VPN, including exits that fall back to the main tunnel. The
Overview lets you allow direct access by hand:
it lasts until you press “Restore protection”, turn killswitch off, or reboot the router. The protection does not cover
the router's own traffic, IPv6 and exits with direct fallback. Right after boot, until the rules are restored, traffic
can go direct.

## Home access

The router becomes an AmneziaWG server: a phone or a laptop connects to the home network with a QR code — while
travelling, over mobile internet. Add up to 20 devices. AmneziaWG 1.0, 1.5, 2.0 and 3.1 are supported.

## Server checks { #server-checks }

Under “Servers & configs”, you can search by country, filter for servers that passed the last check and mark favourites.
“Quick ping (TCP)” checks whether an address is reachable. “Full check” tests internet access through Xray servers in
batches. You can schedule nightly checks and choose whether the router selects a server automatically.

After connecting to the VPN, the router checks whether UDP can get through for calls and games. If the test is
inconclusive, the panel can report an unknown result.

## DNS and ad blocking

- **Encrypted DNS:** DoH, DoT, DoQ and DoH3 (over QUIC) and ODoH — through a relay, so the resolver never learns whose
  questions they are.
- **Resolver check:** on a button press the router checks the listed resolvers directly and through the tunnel, shows
  the reply time or the reason for a failure, and switches to the one you pick with a re-check and a rollback. You can stop the check.
- **DNS for specific sites:** choose a separate DNS server for a list of sites. Other sites continue to use your usual DNS.
  “Check” shows which rule matched a site name.
- **Who asks DNS past the router:** the panel shows the devices that ask another DNS directly, and says when the router
  itself hands them another address over DHCP. Such queries are not encrypted by the router, skip the domain rules and ad
  blocking, and the ISP can substitute their answers.
- **Ad and tracker blocking** — by lists, for the whole home network.
- **Your own DNS records** and addresses pinned to devices.

## Access schedules

Under “Routing” → “Access schedules”, set access hours, a daily limit or required breaks after a set time online.
On a device card you can pause internet access immediately and resume it when you choose. During restricted hours,
you can block selected site categories or allow only approved sites. Safe search is available for Google, Yandex,
Bing, DuckDuckGo and YouTube.

## Device speed limits { #speed-limits }

On the tested 5 GHz Wi-Fi network on the BE7000, open a device and select “Statistics”. You can set separate download
and VPN upload limits. Direct uploads are outside the limit. The panel explains when the limit is unavailable for
the device's connection.

## Traffic

For today, the week, the month and the year: through the tunnel and direct, by exit and by device.

## Components and «Lite» / «Full» presets { #components }

Enodia is split into a core and removable components. The **Core** (Russian web panel, basic routing by lists, domains,
groups, devices and Wi-Fi, watchdog, diagnostics, backups, firmware services and updates) is always installed. Other
features and protocols can be installed or removed under **«Router» → «Components»**:

- **«Lite»** includes the Core, geo lists, rule import, ad blocking, and the base for encrypted DNS (without
  preinstalled protocol programs, leaving maximum flash for the VPN you need and for updates).
- **What «Lite» leaves out:** protocols (AmneziaWG, Xray, Hysteria2, TrustTunnel, ByeDPI, Zapret), additional exits,
  Cloudflare WARP, MASQUE, Proton VPN, Home access, subscriptions and Amnezia Premium, server checks and ranking, traffic/device/RAM
  monitoring, access schedules and speed cap, scheduled tasks and email alerts, DNS and UDP tools, external and internal
  storage support (USB, M.2 or internal partition), the English panel interface (chosen separately during setup), and
  the Wi-Fi network view and optional extras (DoQ/DoH3, panel HTTPS, category filter).
- **«Full»** adds all modules available on your router; in the panel it installs only the modules without downloading
  binaries for every protocol, and «Add program» installs the ones you need.

Add or remove components under “Router” → “Components”. Settings for removed components return when you reinstall them.
Before you apply changes, the panel shows how much space they need and how much they will free. If a component is in use,
the panel explains why you cannot remove it. Screens for features you have yet to install link to “Components”.

## The panel

- Russian is built in, English is optional (chosen during setup or added later under «Components»); light and dark
  themes, comfortable on a phone.
- The panel takes up less space on the router.
- Repeated wrong passwords slow sign-in. Repeated wrong 2FA codes require signing in again. Access from the internet
  requires HTTPS and a second factor.
- **«Memory and processes»** and **«Firmware services»**: CPU load (by type and per core), RAM breakdown, a filterable
  and sortable process table, and turning off unused stock Xiaomi services. The header indicators open the matching
  screens with one click.
- The Overview shows ISP and VPN addresses side by side. If the selected server is missing or the VPN is off, the panel
  tells you and gives the reason when known. Low memory can delay background checks or list updates.
- “Network” → “Wi-Fi & subnets” shows which networks are on or hidden and which one you are connected to. You can name
  a subnet in the panel.
- In «Network → Network settings»: tunnel memory cap (a shared priority pool), MTU, IPv6, TCP
  acceleration for Xray, and toggling hardware packet segmentation (TSO) for wired ports (on BE6500 and other
  routers whose LAN ports share one interface, the ports themselves are not changed).
- Your own scheduled tasks: a script, a file or a command (on a cron schedule, at boot or by a button).
- Backup and restore of all settings: import runs in the background on the router and survives closing the tab, the
  result stays on the backup screen until a reboot and is written to the event log, new or
  changed tasks and Home access devices arrive switched off, settings for uninstalled components are preserved until you
  install them, and a failed restore rolls back cleanly.
- After a power cut, the router can finish the update or restore the previous version when it starts. If the panel does
  not come back, run the [setup wizard](install.md#updating) from your computer.
- Protocols or the whole system on a USB stick, an SSD in an M.2 slot or the router's internal partition, if available;
  if the drive switches to read-only, the panel warns you and does not fall back to the flash copy of the settings.
