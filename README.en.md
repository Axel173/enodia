[![Version](https://img.shields.io/github/v/release/Axel173/enodia?include_prereleases&sort=semver&label=version)](https://github.com/Axel173/enodia/releases)
[![Release date](https://img.shields.io/github/release-date-pre/Axel173/enodia?label=release)](https://github.com/Axel173/enodia/releases)
[![Total downloads](https://img.shields.io/github/downloads/Axel173/enodia/total?label=downloads)](https://github.com/Axel173/enodia/releases)
[![Latest release downloads](https://img.shields.io/github/downloads-pre/Axel173/enodia/latest/total?label=latest%20release)](https://github.com/Axel173/enodia/releases)
[![Telegram](https://img.shields.io/badge/Telegram-news-26A5E4?logo=telegram&logoColor=white)](https://t.me/+tfMLMVKG03FhMGYy)
[![Support the author](https://img.shields.io/badge/support_the_author-ea4aaa?logo=githubsponsors&logoColor=white)](#donate)

<img src="assets/banner-enodia-no-vpn.png" alt="Enodia — VPN and split routing for Xiaomi routers" width="100%">

### [Русский](README.md) | English

Enodia is an open-source project for Xiaomi routers on stock firmware (BE3600, BE6500, BE7000, BE10000 / PRO, AX3600),
without OpenWrt. Selected sites can go through a VPN (AmneziaWG, Xray, Hysteria2, TrustTunnel or Cloudflare WARP) or
use ByeDPI or Zapret without a VPN server. Other traffic goes direct. To start, download the archive from
[Releases](https://github.com/Axel173/enodia/releases), run `enodia-setup` on Windows, macOS or Linux, and follow the
browser wizard (see [Installation](#installation)).

<img src="assets/panel-overview.jpg" alt="The Enodia web panel on a tablet and a phone: VPN status, traffic and where it goes" width="100%">

### [Download](https://github.com/Axel173/enodia/releases) | [Installation](#installation) | [Telegram](https://t.me/+tfMLMVKG03FhMGYy) | [Support the author](#donate)

## Features

- Choose “Lite” or “Full” and the panel language in setup. Add or remove features under “Components”.
- Rules by site, subnet and category, separately for devices and Wi-Fi networks.
- Up to 12 additional exits alongside the main VPN. Choose a fallback for each one.
- Direct-fallback protection (“Block direct fallback if VPN drops” in “Network settings”): blocks marked IPv4 device
  traffic when the main tunnel drops, with a manual override on Overview.
- Server checks, rankings, favourites and subscriptions with scheduled updates, including 3x-ui.
- Get and refresh Amnezia Premium keys manually. Up to three connections per subscription.
- Cloudflare WARP over AmneziaWG or MASQUE, Proton VPN Free, and server search from public lists.
- “Home access” connects your phone to your home network by QR code over AmneziaWG.
- Encrypted DNS, separate DNS for selected sites, ad blocking, and panel login with 2FA.
- Watchdog: restarts the tunnel, switches to a backup server, and emails you about failures.
- Access schedules, time limits, internet pauses, and breaks for devices.
- Traffic statistics by exit and device. A separate “Wi-Fi & subnets” screen.
- Updates from the panel with power-cut recovery and repair through the computer wizard.
- Move protocols or the whole system to a supported drive.
- Russian panel built in (English optional during setup or in “Components”), plus light and dark themes.

## Routers

The project has been run and worked on Xiaomi BE3600, BE6500, BE7000, BE10000, BE10000 PRO and AX3600
routers with stock firmware. The setup wizard opens root SSH access by itself with the built-in
[xmir-patcher](https://github.com/Axel173/xmir-patcher). If space is tight, the wizard suggests “Lite”.

## <a id="protocols"></a>Protocols

[![AmneziaWG](https://img.shields.io/badge/AmneziaWG-2dd4bf)](https://github.com/amnezia-vpn/amneziawg-go)
[![Xray](https://img.shields.io/badge/Xray-a371f7)](https://github.com/XTLS/Xray-core)
[![Hysteria2](https://img.shields.io/badge/Hysteria2-3fb950)](https://github.com/apernet/hysteria)
[![TrustTunnel](https://img.shields.io/badge/TrustTunnel-0ea5e9)](https://github.com/TrustTunnel/TrustTunnelClient)
[![ByeDPI](https://img.shields.io/badge/ByeDPI-d29922)](https://github.com/hufrea/byedpi)
[![Zapret](https://img.shields.io/badge/Zapret-db6d28)](https://github.com/bol-van/zapret)

## Installation

1. Download `enodia-setup-<version>.zip` from the
   [Releases](https://github.com/Axel173/enodia/releases) page and unpack it.
2. Run `enodia-setup.bat` (Windows), `enodia-setup.command` (macOS) or `./enodia-setup.sh` (Linux).
3. Go through the setup wizard in the browser: open access, choose the preset (“Lite” or “Full”) and panel language, and set a password.
4. Open the panel: `http://192.168.31.1:8088` (your router's IP, port 8088). The login is `admin`, the password is the
   one you set in the wizard.

See the [documentation site](https://axel173.github.io/enodia/en/) for setup details and the full list of features.
You can ask questions on [Telegram](https://t.me/+tfMLMVKG03FhMGYy).

## Projects used

- [AmneziaWG](https://github.com/amnezia-vpn/amneziawg-go), [amneziawg-tools](https://github.com/amnezia-vpn/amneziawg-tools)
- [Xray-core](https://github.com/XTLS/Xray-core)
- [Hysteria](https://github.com/apernet/hysteria)
- [TrustTunnel](https://github.com/TrustTunnel/TrustTunnelClient)
- [ByeDPI](https://github.com/hufrea/byedpi)
- [zapret](https://github.com/bol-van/zapret)
- [hev-socks5-tunnel](https://github.com/heiher/hev-socks5-tunnel)
- [https_dns_proxy](https://github.com/aarond10/https_dns_proxy)
- [xmir-patcher](https://github.com/openwrt-xiaomi/xmir-patcher)
- [amneziawg-be7000](https://github.com/alexandershalin/amneziawg-be7000) — AmneziaWG installation script (`awg_setup.sh`)
- lists: [opencck / iplist](https://iplist.opencck.org) (based on [rekryt/iplist](https://github.com/rekryt/iplist)),
  [ITDog allow-domains](https://github.com/itdoginfo/allow-domains)

Thanks to the [@xiaomi_be7000](https://t.me/xiaomi_be7000) community for their experience with these routers.

## License

The project code is [GPL-3.0](LICENSE). The protocol programs in `bin/` are built from the sources of the projects above and
are distributed under their own licenses.

## <a id="donate"></a>Support the author

The project is **free and open-source**, and there's a lot of manual work behind it: debugging on
live hardware, maintaining the lists and scripts, documentation.

If it saved you **time and nerves** or was simply useful — here's how to say thanks:

**One-time or recurring donation via Telegram:**
- 💬 **Telegram (Tribute)** — [web.tribute.tg/d/LtA](https://web.tribute.tg/d/LtA) (by card)
- 💎 **Telegram (Tribute, crypto)** — [t.me/tribute](https://t.me/tribute/app?startapp=dLtA) (crypto, right inside Telegram)

**With cryptocurrency** (several networks to choose from — the donor picks the convenient one):
<!-- One address per network, the network's tokens share it:
       ETH + USDT-ERC20      → one Ethereum address (0x…)
       TRX + USDT-TRC20      → one TRON address (T…)
       Toncoin + USDT-TON    → one TON address (UQ…)
     Cheap for the donor: TON and USDT-TON (~a cent), SOL (fractions of a cent), TRX. Pricier: BTC, ETH, USDT-ERC20. Addresses verified by checksum. -->
- ₿ **Bitcoin (BTC)** — `bc1q5wdv30gdnsc95dkju6zkenjjcsnfs0z77wxhsh`
- Ξ **Ethereum (ETH)** — `0x6558410D16A2937c7B7eF7E447013ddEadf11e4e`
- ₮ **USDT** — **TON** network — `UQDkGR4JuzMN1cUg_5ehYf5RFRSbvs7ynjeOdPCyC72F8r3a`
- ₮ **USDT** — **TRC-20** (TRON) network — `TKPAFNRJUx6zcYTeCrAEBjFoWhuPUDyBG8`
- ₮ **USDT** — **ERC-20** (Ethereum) network — `0x6558410D16A2937c7B7eF7E447013ddEadf11e4e`
- 💎 **Toncoin (TON)** — `UQDkGR4JuzMN1cUg_5ehYf5RFRSbvs7ynjeOdPCyC72F8r3a`
- 🔺 **TRON (TRX)** — `TKPAFNRJUx6zcYTeCrAEBjFoWhuPUDyBG8`
- ◎ **Solana (SOL)** — `Eq48vnUcJn8yxmAtmyZJ4wmGW3TJaMhRdZkRJi1VULYx`

**Getting a VPS for the project? Use a referral link:**
you need a server anyway (see [Protocols](#protocols)) — if you sign up through a
link below, the author gets a small bonus, **and the price stays the same for you** (with VDSina — even at a discount).
- 🖥️ **[MegaHost](https://megahost.kz/?from=16375)** (referral link) — VPS and hosting in Kazakhstan (own data centers, a registrar since 2009)
- 🖥️ **[JustHost](https://justhost.asia/?ref=232764)** (referral link) — VPS in many locations worldwide (you can pick the server's country)
- 🖥️ **[VDSina](https://www.vdsina.com/?partner=x8rv7m67wj)** (referral link) — affordable VPS with hourly billing; this link gives **you a 10% discount**. _(No discount but a bigger bonus to the author — [alternative link](https://www.vdsina.com/?partner=7i8wuiy8x5).)_
- 🖥️ **[HostVDS](https://hostvds.com/?affiliate_uuid=f47d06d6-4bbf-420a-844b-4bee4e98886a)** (referral link) — affordable NVMe VPS, locations worldwide

Thank you!
