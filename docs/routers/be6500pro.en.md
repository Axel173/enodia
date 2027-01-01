---
title: VPN and AmneziaWG on Xiaomi BE6500 Pro without OpenWrt
description: >-
  Enodia on the Xiaomi BE6500 Pro (RD08) with stock firmware: AmneziaWG, Xray (VLESS), Hysteria2, WARP, ByeDPI and
  Zapret, internal /data/other storage for protocols and a web panel.
---

# VPN and AmneziaWG on Xiaomi BE6500 Pro

The **Xiaomi Router BE6500 Pro** (`RD08`) is the higher-spec sibling of the BE6500 with a 64-bit CPU, 1 GB of RAM and
a built-in smart-home hub. Enodia installs on it **on top of stock firmware**: no OpenWrt needed, and the factory
Wi-Fi 7 and smart-home hub stay intact.

## What works on the BE6500 Pro

- **AmneziaWG**, **Xray (VLESS, Reality)**, **Hysteria2**, **TrustTunnel** — through your own server, a subscription
  (including 3x-ui) or an Amnezia Premium key.
- **WARP** — the router obtains it by itself; as a standalone exit or as a «road» to a server whose address is blocked
  by the ISP.
- **ByeDPI** and **Zapret** — bypassing blocks without a server of your own (the kernel supports `NFQUEUE`).
- Split routing by site, device and Wi-Fi network, a watchdog with backup servers, encrypted DNS, ad blocking, access
  schedules, home access.

## About this model

- **ARM64 architecture** — the same protocol programs as on the BE7000 (unlike the non-Pro BE6500, which is ARMv7).
  With ~1 GB of RAM, there is room for multiple protocols and extra exits.
- **No USB port, but a large internal volume.** The `/data/usr` volume where Enodia's base lands is tight (~9.4 MB),
  while the firmware mounts an internal `/data/other` volume (~190 MB). Enodia can offload protocol binaries or the
  whole system onto it just like a USB stick («Router» → «Space and drive»).

## How to install

1. Download the setup wizard from the [Releases](https://github.com/Axel173/enodia/releases) page.
2. Run it on a computer on the router's network — it opens SSH on the BE6500 Pro and installs the web panel.
3. In the panel at `http://192.168.31.1:8088`, move storage to the internal volume under «Router» → «Space and drive»,
   then install the protocols you need and add a server.

Details — [Installation](../install.md).

Other models — [Routers](index.md).
