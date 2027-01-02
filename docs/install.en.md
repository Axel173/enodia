---
title: Installing Enodia on a Xiaomi router — the setup wizard
description: >-
  How to install Enodia on a Xiaomi router with stock firmware: the wizard opens SSH by itself (xmir-patcher) and
  installs the web panel, then the VPN is set up in the browser. Windows, macOS, Linux.
---

# Installation

## What you need

- **A Xiaomi router** with stock firmware — [list of models](routers/index.md).
- **A computer** with Windows, macOS or Linux on the same network as the router (cable or Wi-Fi).
- **A VPN server:** if you want blocked sites to go through a VPN, you need your own VPS with AmneziaWG, Xray,
  Hysteria2 or TrustTunnel, a subscription or an [Amnezia Premium key](faq.md#premium). You can also try [free connections](features.md#free-connections)
  or use [ByeDPI or Zapret](protocols.md#byedpi) without a VPN server.
- **The router's admin password** — the one you use for its stock web interface.

No need to install Python, PuTTY or anything else beforehand: the launcher downloads what the wizard needs by itself
(on Windows 8.1 automatic setup is skipped — install Python 3.11 manually and tick «Add python.exe to PATH»).

## Steps

1. Download `enodia-setup-<version>.zip` from the [Releases](https://github.com/Axel173/enodia/releases) page and
   unpack it.
2. Run the launcher:
    - Windows — `enodia-setup.bat` (double click);
    - macOS — `enodia-setup.command`;
    - Linux — `./enodia-setup.sh` in a terminal.
3. The **setup wizard** opens in the browser. It finds the router, opens SSH access on it by itself (with the built-in
   [xmir-patcher](https://github.com/Axel173/xmir-patcher)), and checks free flash space and connected storage. On a
   fresh install, the wizard shows the **«Installation setup»** step:
    - **«Lite»** or **«Full»**: on routers without a connected drive (or with a USB port and less than 10 MB free), the
      wizard recommends «Lite». It skips extra features and preinstalled protocol programs, leaving more flash for the
      VPN you need and for updates. «Full» installs all modules available on the router (see
      [Features](features.md#components)).
    - **Panel language:** «Russian only» (saves flash space) or «Russian + English».

   On the way it asks for three different passwords: the Xiaomi stock interface one (to open access), a new root
   password (to log into the router itself) and the Enodia web panel password. Write them down — the wizard cannot
   recover a password.
4. Open the panel: `http://192.168.31.1:8088` — your router's address and port 8088. The login is `admin`, the
   password is the one you set in the wizard.

In the panel you add a VPN server (a config file, a link, a QR code or a subscription), choose which sites and devices
go through the VPN, and turn on the protocols or features you need under «Router» → «Components» — the router downloads
them by itself.

!!! note "If the flash is short of space"
    Choose **“Lite”** and **“Russian only”**. You can add the features you need later under “Components”. Before removing
    components, the panel checks how much free space the operation needs. Some firmware keeps a backup copy of its
    own settings (on the BE6500 almost 4 MB of flash): the wizard and the panel offer to turn that copy off and name
    how much space it frees first. Protocols can also live on a USB stick or an SSD in an M.2 slot — if the router has
    one.

## The wizard could not open access { #root }

Enodia needs SSH access as `root`. SSH availability depends on your router model and firmware version.

1. Check the exact model, region and firmware version in the stock web interface. Look for your model’s thread on
   4PDA (links are in the [FAQ](faq.md#ssh-closed)). Search for `model version root SSH`, or use **Copy search query** in the wizard.
   You only need the model and firmware version for that search.
2. Sometimes an older firmware has to be installed first. Use only firmware for your exact model and region: another one can
   brick the router. Then repeat the **Access** step in the wizard.
3. Once you can sign in over SSH as `root`, return to **Access**, choose **Access is already open** and enter the current
   `root` password. Then follow the wizard to continue installing Enodia.

## Updating { #updating }

Updates come to the panel: a new version is downloaded from GitHub as a **signed package** and installed with one
button. The router checks the signature itself — it will not install someone else's package.

Updating from 1.x to 2.0 keeps installed components and settings. The computer setup wizard skips the preset step on
updates. If the router runs on internal flash with less than 6 MB free after moving to 2.0,
«Router» → «Components» offers to switch to «Lite» and shows how much space it frees.

The update shows its progress by stages: the download, the checks, a snapshot for a rollback, the file swap, applying
the settings. You can close the page — the update runs on the router. The new version puts the routing rules in itself;
no router reboot is needed, and restarting the panel no longer drops active home-network connections (when external
access is off).

If power cuts out during an update or a component change, the router can restore the previous version or finish the
change when it starts. See the result under “Router” → “Update”. If the panel does not come back, start the setup
wizard on your computer. It can repair an interrupted update while keeping your settings.

Before going back to an older release, the router checks whether that version can use your settings. If the panel
refuses to roll back, read its message. For example, you may need to switch away from WARP · MASQUE as the main connection.

## Removing

Open «Router» → «Removal» in the panel, or run the setup wizard again and choose «Remove from the router». There are
two options:

- **«Turn the VPN off»** (in the wizard — «Switch VPN off») — removes the routing and the rules; the panel, settings and servers stay, and everything can be
  switched back on;
- **«Delete everything»** (in the wizard — «Remove everything») — removes VPN rules and services first while keeping the panel reachable, and deletes the
  panel and every file only after confirming the panel stopped: the router goes back to stock, and the settings are gone.
  If removal fails before the panel stops, the panel stays working so you can retry.

If the whole system lived on a drive that was lost or formatted, the setup wizard offers a separate confirmed step to
clean up the leftovers on the router (the drive itself is untouched). Before removing everything, back up the settings
in the panel itself («Router» → «Settings backup») — the backup can be applied after a new installation.

## If something went wrong

- The wizard has **«Diagnostics»**: it collects a snapshot of the router's state you can attach to a question.
- Questions — [Telegram](https://t.me/+tfMLMVKG03FhMGYy), bugs — [Issues](https://github.com/Axel173/enodia/issues).
- If the VPN server stops answering, the Enodia watchdog switches the router to a backup server or (unless direct
  fallback is blocked) sends traffic direct so the home does not lose the internet.
