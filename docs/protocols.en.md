---
title: Enodia protocols — AmneziaWG, Xray (VLESS), Hysteria2, TrustTunnel, WARP, ByeDPI, Zapret on a Xiaomi router
description: >-
  Which VPN and block-bypass protocols Enodia supports on Xiaomi routers, which need a server and what to choose:
  AmneziaWG, Xray (VLESS, Reality), Hysteria2, TrustTunnel, WARP, ByeDPI and Zapret.
---

# Protocols

Choose the protocols you need under “Router” → “Components”. The router downloads the programs after you confirm.
You can configure up to 12 additional exits alongside the main VPN. How many can run at once depends on available memory.

| Protocol | Needs your own server | What for |
|---|---|---|
| [AmneziaWG](#amneziawg) | your own server or a ready-made connection | VPN based on WireGuard |
| [Xray](#xray) | yes | VLESS, Reality and others — when AmneziaWG gets cut |
| [Hysteria2](#hysteria2) | yes | A fast protocol over QUIC |
| [TrustTunnel](#trusttunnel) | yes | Your own server over HTTP/2 or HTTP/3 |
| [WARP](#warp) | no | Cloudflare's free exit, the router gets it by itself |
| [WARP over MASQUE](#masque) | no | A separate WARP option over HTTP/2 or HTTP/3 |
| [Proton VPN Free](faq.md#proton) | no | Connect using a WireGuard file from a Proton account |
| [Free servers](faq.md#free-servers) | no | Other people's servers from a public list, over Xray |
| [ByeDPI](#byedpi) | no | Bypassing blocks without a server |
| [Zapret](#zapret) | no | Bypassing blocks without a server, right in the router's kernel |

## AmneziaWG { #amneziawg }

[AmneziaWG](https://github.com/amnezia-vpn/amneziawg-go) is based on WireGuard and changes how its traffic looks.
Use a `.conf` file or `vpn://` link from AmneziaVPN, a subscription (including 3x-ui), or an [Amnezia Premium key](faq.md#premium).

## Xray (VLESS, Reality) { #xray }

[Xray-core](https://github.com/XTLS/Xray-core): VLESS (Reality included), VMess, Trojan, Shadowsocks. Servers are added
by link, subscription or file. Subscriptions update on a schedule. VLESS and Trojan links using XHTTP keep their extra
settings. “Full check” opens a test connection through each server.

## Hysteria2 { #hysteria2 }

[Hysteria2](https://github.com/apernet/hysteria) runs over QUIC (UDP). A
server is added by a `hysteria2://` link or a subscription.

## TrustTunnel { #trusttunnel }

[TrustTunnel](https://github.com/TrustTunnel/TrustTunnelClient) runs over HTTP/2 or HTTP/3. A server is added by a
`tt://` link or an exported configuration file.

## WARP { #warp }

The router registers Cloudflare's free WARP service over AmneziaWG. Use it as a separate exit or connect to your own
AmneziaWG, Xray, Hysteria2 or TrustTunnel server through it.

On the “WARP from Cloudflare” screen, “Fastest” compares the download speeds of available addresses. If the tests find
no clear improvement, the current address stays in place. You can stop the search. The same screen has a field for a
WARP+ licence key.

## WARP over MASQUE { #masque }

“WARP · MASQUE” connects to Cloudflare over HTTP/2 or HTTP/3. Install it under “Router” → “Components” and open
“WARP from Cloudflare” under “Servers & configs”. It can be the main VPN or an additional exit. Making it the main VPN pauses an
extra exit using the same registration.

## ByeDPI { #byedpi }

[ByeDPI](https://github.com/hufrea/byedpi) changes how the router sends the first packets of a connection. You can try
it for individual sites and services without a VPN server.

## Zapret { #zapret }

[Zapret](https://github.com/bol-van/zapret) does what ByeDPI does, but in the router's kernel (NFQUEUE), with more
techniques. Validated on the [BE7000](routers/be7000.md) and on the [AX3600](routers/ax3600.md) with stock firmware
1.1.21 (there the component brings a kernel support package). Other models and firmware need separate validation.

!!! tip "What to choose"
    Have your own server — start with **AmneziaWG**. If it gets cut too, add **Xray (VLESS, Reality)** as a backup.
    No server — try **WARP**, [Proton VPN Free](faq.md#proton) and **ByeDPI**/**Zapret**.
