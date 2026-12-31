[![Версия](https://img.shields.io/github/v/release/Axel173/enodia?include_prereleases&sort=semver&label=версия)](https://github.com/Axel173/enodia/releases)
[![Дата релиза](https://img.shields.io/github/release-date-pre/Axel173/enodia?label=релиз)](https://github.com/Axel173/enodia/releases)
[![Скачиваний всего](https://img.shields.io/github/downloads/Axel173/enodia/total?label=скачиваний)](https://github.com/Axel173/enodia/releases)
[![Скачиваний последнего релиза](https://img.shields.io/github/downloads-pre/Axel173/enodia/latest/total?label=последний%20релиз)](https://github.com/Axel173/enodia/releases)
[![Telegram](https://img.shields.io/badge/Telegram-новости-26A5E4?logo=telegram&logoColor=white)](https://t.me/+tfMLMVKG03FhMGYy)
[![Поддержать автора](https://img.shields.io/badge/поддержать_автора-ea4aaa?logo=githubsponsors&logoColor=white)](#donate)

<img src="assets/banner-enodia-no-vpn.png" alt="Enodia — VPN и раздельная маршрутизация для роутеров Xiaomi" width="100%">

### Русский | [English](README.en.md)

Enodia — открытый проект для роутеров Xiaomi на стоковой прошивке (BE3600, BE6500, BE7000, BE10000 / PRO, AX3600),
без OpenWrt. Выбранные сайты идут через VPN (AmneziaWG, Xray, Hysteria2, TrustTunnel или Cloudflare WARP) либо
обрабатываются без VPN-сервера (ByeDPI, Zapret). Остальной трафик идёт напрямую. Чтобы начать, скачайте архив из
[Releases](https://github.com/Axel173/enodia/releases), запустите `enodia-setup` на Windows, macOS или Linux и пройдите
мастер в браузере (см. [Установка](#установка)).

<img src="assets/panel-overview.jpg" alt="Веб-панель Enodia на планшете и телефоне: состояние VPN, трафик и куда он идёт" width="100%">

### [Скачать](https://github.com/Axel173/enodia/releases) | [Установка](#установка) | [Telegram](https://t.me/+tfMLMVKG03FhMGYy) | [Поддержать автора](#donate)

## Возможности

- В мастере выберите «Лёгкий» или «Полный» состав и язык панели. Функции можно добавить или снять в «Компонентах».
- Правила по сайтам, подсетям и категориям, отдельно для устройств и Wi-Fi-сетей.
- До 12 дополнительных выходов помимо основного VPN. Для каждого можно выбрать запасной путь.
- Защита от выхода напрямую при падении VPN («Не пускать напрямую, если VPN упал» в «Параметрах сети»): блокирует
  помеченный IPv4-трафик устройств, с ручным снятием на «Обзоре».
- Проверка серверов, рейтинг, избранное и подписки с обновлением по расписанию, в том числе от 3x-ui.
- Ключи Amnezia Premium запрашиваются и обновляются вручную. До трёх подключений на подписку.
- Cloudflare WARP через AmneziaWG или MASQUE, Proton VPN Free и поиск серверов из открытых списков.
- «Доступ домой» подключает телефон к домашней сети по QR-коду через AmneziaWG.
- Шифрованный DNS, отдельный DNS для выбранных сайтов, блокировка рекламы и вход в панель с 2FA.
- Сторож: переподнимает туннель, переключает на запасной сервер, присылает письма о сбоях.
- Расписания доступа, лимит времени, пауза интернета и перерывы для устройств.
- Статистика трафика по выходам и устройствам. Отдельный экран «Wi-Fi и подсети».
- Обновления из панели с восстановлением после сбоя питания и ремонтом через мастер на компьютере.
- Протоколы или всю систему можно перенести на поддерживаемый накопитель.
- Панель на русском (английский ставится по желанию при установке или в «Компонентах»), светлая и тёмная тема.

## Роутеры

Проект запускался и работал на роутерах Xiaomi BE3600, BE6500, BE7000, BE10000, BE10000 PRO и AX3600
со стоковой прошивкой. Root-доступ по SSH мастер установки открывает сам через встроенный
[xmir-patcher](https://github.com/Axel173/xmir-patcher). Если места мало, мастер предложит «Лёгкий» состав.

## <a id="protocols"></a>Протоколы

[![AmneziaWG](https://img.shields.io/badge/AmneziaWG-2dd4bf)](https://github.com/amnezia-vpn/amneziawg-go)
[![Xray](https://img.shields.io/badge/Xray-a371f7)](https://github.com/XTLS/Xray-core)
[![Hysteria2](https://img.shields.io/badge/Hysteria2-3fb950)](https://github.com/apernet/hysteria)
[![TrustTunnel](https://img.shields.io/badge/TrustTunnel-0ea5e9)](https://github.com/TrustTunnel/TrustTunnelClient)
[![ByeDPI](https://img.shields.io/badge/ByeDPI-d29922)](https://github.com/hufrea/byedpi)
[![Zapret](https://img.shields.io/badge/Zapret-db6d28)](https://github.com/bol-van/zapret)

## Установка

1. Скачайте `enodia-setup-<версия>.zip` со страницы
   [Releases](https://github.com/Axel173/enodia/releases) и распакуйте.
2. Запустите `enodia-setup.bat` (Windows), `enodia-setup.command` (macOS) или `./enodia-setup.sh` (Linux).
3. Пройдите мастер установки в браузере: откройте доступ, выберите состав («Лёгкий» или «Полный») и язык панели и задайте пароль.
4. Откройте панель: `http://192.168.31.1:8088` (IP вашего роутера, порт 8088). Логин — `admin`, пароль — тот, что
   задали в мастере.

Подробности установки и список возможностей есть на [сайте документации](https://axel173.github.io/enodia/).
Вопросы можно задать в [Telegram](https://t.me/+tfMLMVKG03FhMGYy).

## Используемые проекты

- [AmneziaWG](https://github.com/amnezia-vpn/amneziawg-go), [amneziawg-tools](https://github.com/amnezia-vpn/amneziawg-tools)
- [Xray-core](https://github.com/XTLS/Xray-core)
- [Hysteria](https://github.com/apernet/hysteria)
- [TrustTunnel](https://github.com/TrustTunnel/TrustTunnelClient)
- [ByeDPI](https://github.com/hufrea/byedpi)
- [zapret](https://github.com/bol-van/zapret)
- [hev-socks5-tunnel](https://github.com/heiher/hev-socks5-tunnel)
- [https_dns_proxy](https://github.com/aarond10/https_dns_proxy)
- [xmir-patcher](https://github.com/openwrt-xiaomi/xmir-patcher)
- [amneziawg-be7000](https://github.com/alexandershalin/amneziawg-be7000) — скрипт установки AmneziaWG (`awg_setup.sh`)
- списки: [opencck / iplist](https://iplist.opencck.org) (на базе [rekryt/iplist](https://github.com/rekryt/iplist)),
  [ITDog allow-domains](https://github.com/itdoginfo/allow-domains)

Спасибо сообществу [@xiaomi_be7000](https://t.me/xiaomi_be7000) за опыт по этим роутерам.

## Лицензия

Код проекта — [GPL-3.0](LICENSE). Программы протоколов в `bin/` собраны из исходников проектов выше и распространяются
под их собственными лицензиями.

## <a id="donate"></a>Поддержать автора

Проект **бесплатный и с открытым кодом**, и за ним стоит много ручной работы: отладка на живом
железе, поддержка списков и скриптов, документация.

Если он сэкономил вам **время и нервы** или просто оказался полезным — можно сказать спасибо:

**Разовый донат или периодичный через Telegram:**
- 💬 **Telegram (Tribute)** — [web.tribute.tg/d/LtA](https://web.tribute.tg/d/LtA) (картой)
- 💎 **Telegram (Tribute, крипта)** — [t.me/tribute](https://t.me/tribute/app?startapp=dLtA) (можно криптой, прямо в Telegram)

**Криптовалютой** (несколько сетей на выбор — донор берёт удобную):
<!-- Один адрес на сеть, токены сети делят его:
       ETH + USDT-ERC20      → один Ethereum-адрес (0x…)
       TRX + USDT-TRC20      → один TRON-адрес (T…)
       Toncoin + USDT-TON    → один TON-адрес (UQ…)
     Дёшево донору: TON и USDT-TON (~цент), SOL (доли цента), TRX. Дороже: BTC, ETH, USDT-ERC20. Адреса проверены по контрольным суммам. -->
- ₿ **Bitcoin (BTC)** — `bc1q5wdv30gdnsc95dkju6zkenjjcsnfs0z77wxhsh`
- Ξ **Ethereum (ETH)** — `0x6558410D16A2937c7B7eF7E447013ddEadf11e4e`
- ₮ **USDT** — сеть **TON** — `UQDkGR4JuzMN1cUg_5ehYf5RFRSbvs7ynjeOdPCyC72F8r3a`
- ₮ **USDT** — сеть **TRC-20** (TRON) — `TKPAFNRJUx6zcYTeCrAEBjFoWhuPUDyBG8`
- ₮ **USDT** — сеть **ERC-20** (Ethereum) — `0x6558410D16A2937c7B7eF7E447013ddEadf11e4e`
- 💎 **Toncoin (TON)** — `UQDkGR4JuzMN1cUg_5ehYf5RFRSbvs7ynjeOdPCyC72F8r3a`
- 🔺 **TRON (TRX)** — `TKPAFNRJUx6zcYTeCrAEBjFoWhuPUDyBG8`
- ◎ **Solana (SOL)** — `Eq48vnUcJn8yxmAtmyZJ4wmGW3TJaMhRdZkRJi1VULYx`

**Берёте VPS для проекта? Возьмите по реферальной ссылке:**
вам всё равно нужен сервер (см. [Протоколы](#protocols)) — если оформите по ссылке ниже,
автору начислится небольшой бонус, **а для вас цена та же** (а по VDSina — даже со скидкой).
- 🖥️ **[MegaHost](https://megahost.kz/?from=16375)** (реферальная ссылка) — VPS и хостинг в Казахстане (свои дата-центры, регистратор с 2009 г.)
- 🖥️ **[JustHost](https://justhost.asia/?ref=232764)** (реферальная ссылка) — VPS во множестве локаций по миру (можно выбрать страну сервера)
- 🖥️ **[VDSina](https://www.vdsina.com/?partner=x8rv7m67wj)** (реферальная ссылка) — недорогие VPS с почасовой оплатой; по этой ссылке **вам скидка 10%**. _(Без скидки, но с бо́льшим бонусом автору — [альтернативная ссылка](https://www.vdsina.com/?partner=7i8wuiy8x5).)_
- 🖥️ **[HostVDS](https://hostvds.com/?affiliate_uuid=f47d06d6-4bbf-420a-844b-4bee4e98886a)** (реферальная ссылка) — недорогие VPS на NVMe, локации по всему миру

Спасибо!
