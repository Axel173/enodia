[![Версия](https://img.shields.io/github/v/release/Axel173/enodia?include_prereleases&sort=semver&label=версия)](https://github.com/Axel173/enodia/releases)
[![Дата релиза](https://img.shields.io/github/release-date-pre/Axel173/enodia?label=релиз)](https://github.com/Axel173/enodia/releases)
[![Скачиваний всего](https://img.shields.io/github/downloads/Axel173/enodia/total?label=скачиваний)](https://github.com/Axel173/enodia/releases)
[![Скачиваний последнего релиза](https://img.shields.io/github/downloads-pre/Axel173/enodia/latest/total?label=последний%20релиз)](https://github.com/Axel173/enodia/releases)
[![Telegram](https://img.shields.io/badge/Telegram-новости-26A5E4?logo=telegram&logoColor=white)](https://t.me/+tfMLMVKG03FhMGYy)
[![Поддержать автора](https://img.shields.io/badge/поддержать_автора-ea4aaa?logo=githubsponsors&logoColor=white)](#donate)

<img src="assets/banner-enodia-no-vpn.png" alt="Enodia — VPN и раздельная маршрутизация для роутеров Xiaomi" width="100%">

### Русский | [English](README.en.md)

Enodia — открытый проект для роутеров Xiaomi на стоковой прошивке (BE3600, BE6500, BE7000, BE10000, AX3600),
без OpenWrt. Заблокированные сайты идут через ваш VPN-сервер (AmneziaWG, Xray, Hysteria2, TrustTunnel, WARP) или открываются
без сервера (ByeDPI, Zapret), остальной трафик — напрямую. Настраивается всё в веб-панели на самом роутере.

<img src="assets/panel-overview.jpg" alt="Веб-панель Enodia на планшете и телефоне: состояние VPN, трафик и куда он идёт" width="100%">

### [Скачать](https://github.com/Axel173/enodia/releases) | [Telegram](https://t.me/+tfMLMVKG03FhMGYy) | [Поддержать автора](#donate)

## Возможности

- Установка с компьютера: мастер сам открывает SSH на роутере и ставит панель, дальше всё в браузере.
- «Роутер → Службы прошивки» показывает текущее потребление ОЗУ службами Xiaomi и позволяет остановить или вернуть выбранные службы.
- Раздельная маршрутизация по доменам, подсетям, гео-категориям и группам правил, отдельно для
  устройств и Wi-Fi-сетей.
- Несколько VPN-протоколов и до шести дополнительных выходов через другие серверы. Упавший выход может уйти через
  другой выход, а отмеченный выход продолжает работать при выключенном VPN.
- «Не пускать напрямую, если VPN упал» в параметрах сети (по умолчанию выключено). Если у основного туннеля нет маршрута, роутер блокирует помеченный для него IPv4-трафик устройств, включая выходы с резервом через основной. На «Обзоре» можно вручную разрешить прямой выход до нажатия «Вернуть защиту», выключения защиты или перезагрузки роутера. Сразу после загрузки, пока правила маркировки не восстановлены, возможен прямой выход. Защита не распространяется на сам роутер, IPv6 и выходы с прямым резервом.
- В «Серверах» можно искать по стране, отбирать рабочие по последней проверке и отмечать избранное. Резерв сначала проверяет избранные серверы.
- «Полная проверка» проверяет выход через серверы Xray партиями. «Быстрый пинг (TCP)» показывает доступность адреса без проверки выхода и не предлагает удалить серверы.
- На новой установке IPv4-сети Китая идут напрямую. Выбор можно изменить в «Гео-списках» → «Страны» → `cn`. Обновление сохраняет существующий реестр гео-правил.
- Подписки: серверы Xray, Hysteria2, AmneziaWG и WireGuard из одной ссылки (в том числе от 3x-ui), обновление по
  расписанию. Xray-профили сохраняют выходы, их порядок, маршрутизацию и балансировщики провайдера.
  Панель показывает причину отказа для отдельного профиля и продолжает импорт. Проверка пула ждёт рабочего выхода в интернет.
  Профили пулов экспортируются целиком в JSON; отдельные серверы — ссылкой, QR-кодом или файлом.
  Прокси SOCKS и HTTP(S) добавляются ссылкой как серверы Xray.
- Ключ Amnezia Premium вставляется туда же, где ссылка подписки: роутер сам берёт у Amnezia конфиги отмеченных стран
  (AmneziaWG или VLESS) и занимает одно место подписки на все страны. Новый ключ встаёт на место, только когда повёз;
  замолчавший сервер сторож уводит на резерв и в фоне берёт ему новый ключ.
- Обход блокировок без своего сервера: ByeDPI и Zapret.
  Для AX3600 со штатной прошивкой 1.1.21 компонент Zapret включает пакет поддержки ядра;
  совместимость проверяется перед загрузкой модулей. Другие прошивки и BE3600 требуют отдельной проверки.
- Сервер, чей адрес заблокировал провайдер: панель так и пишет («адрес заблокирован»), а не «не отвечает», и пускает
  его через дорогу — другой выход, например свой WARP от Cloudflare, который роутер получает сам одной кнопкой; если
  провайдер начнёт резать порт WARP, сторож сам подберёт другой.
- Доступ домой: роутер работает как сервер AmneziaWG (выбор версии протокола 1.0 / 1.5 / 2.0 / 3.1, до 20 устройств), телефон подключается по QR-коду.
- Шифрованный DNS (DoH, DoT, DoQ и DoH3 по QUIC и ODoH — через посредника: резолвер не видит, чьи вопросы), блокировка рекламы, вход в панель с двухфакторной аутентификацией.
- Если установлен `stun-probe`, после подключения к VPN роутер проверяет UDP для звонков и игр через публичные STUN-серверы Cloudflare и Google. Если оба не ответили, а TCP через тот же VPN работает, возможна фильтрация UDP. Результат хранится в оперативной памяти.
- Проверка DNS из каталога по DoH, DoT, DoQ и DoH3: напрямую и через текущий туннель, с задержкой и причиной сбоя.
  Проверка не меняет DNS; при включённом шифровании «Использовать» применяет ваш выбор с повторной проверкой
  и откатом при неудаче. Активный авто-DNS также применяет выбор сразу, с той же проверкой и откатом.
  Если шифрование и авто-DNS неактивны, выбор сохраняется до включения шифрования.
- Сторож: переподнимает туннель, переключает на запасной сервер, присылает письма о сбоях.
- Расписания доступа для детей и приставок: когда устройству можно в интернет, лимит минут в день и окна
  «ограничено» — закрыты выбранные категории (соцсети, мессенджеры, видео, игры, любой пул каталога гео, свои сайты и
  адреса), остальное работает; или наоборот — открыто только разрешённое; безопасный поиск Google, Яндекса, Bing,
  DuckDuckGo и YouTube.
- Свои задачи по расписанию: скрипт, файл или команда — по cron, при загрузке или кнопкой, с историей запусков
  и письмом при ошибке; весь crontab роутера виден и правится в панели.
- Трафик за сегодня, неделю, месяц и год: через туннель и напрямую, по выходам и по устройствам.
- Обновления из панели подписанным пакетом с GitHub.
- Протоколы или всю систему можно перенести на USB, NVMe или на «Внутренний раздел роутера» (`/data/other`),
  если такой раздел смонтировала прошивка. Прошивка шифрует раздел, делит его со штатным Docker (если он включён)
  и стирает его содержимое при сбросе к заводским настройкам.
- Панель на русском и английском, светлая и тёмная тема.

## Роутеры

Проект запускался и работал на роутерах Xiaomi BE3600, BE6500, BE7000, BE10000, BE10000 PRO и AX3600
со стоковой прошивкой. Root-доступ по SSH мастер установки открывает сам через встроенный
[xmir-patcher](https://github.com/Axel173/xmir-patcher). Если прошивка держит резервную копию своих настроек (на BE6500
она занимает почти 4 МБ флеша), мастер и панель предлагают выключить копию — и заранее называют цену.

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
3. Пройдите мастер установки в браузере.
4. Откройте панель: `http://192.168.31.1:8088` (IP вашего роутера, порт 8088). Логин — `admin`, пароль — тот, что
   задали в мастере.

Python ставить не нужно: если его нет, лаунчер скачает сам. Подробно — на
[сайте документации](https://axel173.github.io/enodia/), вопросы — в [Telegram](https://t.me/+tfMLMVKG03FhMGYy).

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
