#!/bin/sh
# apply-bypass.sh — переигрывает «вырезы мимо VPN» после ребута и fw3-reload.
#
# ЗАЧЕМ. Базовое раздельное туннелирование (трафик из списков -> VPN) восстанавливает
# heal.sh/split-route.sh при КАЖДОЙ загрузке. А ИСКЛЮЧЕНИЯ (то, что ты увёл
# НАПРЯМУЮ, мимо VPN) живут только в iptables/ip rule = RAM, и их не восстанавливал
# никто: после ребута/fw3-reload устройство/SSID/гостевая молча возвращались в VPN.
# Этот скрипт хранит исключения в persistent-файлах на /data и переигрывает их.
#
# Что хранит (файлы в $ENODIA_DIR, раздел /data переживает ребут):
#   .bypass-ips      — IP устройств (ИСТОЧНИК, LAN) мимо VPN (по строке на IP).
#                      Зеркало `vpn-toggle.sh exclude` (-s IP -j ACCEPT в VPN_EXCLUDE).
#   .bypass-dst      — IP/подсети НАЗНАЧЕНИЯ (сайты/сервисы) мимо VPN (CIDR на строку).
#                      Правило -d CIDR -j ACCEPT в VPN_EXCLUDE. Надёжно перебивает
#                      iplist_set/enodia_list, т.к. цепочка проверяется ПЕРВОЙ, до меток.
#   .vpn-dst         — ОБРАТНОЕ: IP/подсети назначения ЦЕЛИКОМ в туннель (CIDR на строку).
#                      Наполняет ipset enodia_ip_vpn, его метит mark-core. У адреса, как у
#                      домена, ТРИ состояния: в VPN / мимо VPN / правила нет (см. ниже).
#   .endpoint-bypass — IP endpoint'а АКТИВНОЙ несущей (VPS-сервер), исключённый
#                      из маркировки. АВТО, управляет ТОЛЬКО код несущей
#                      (transport-*.sh up), не пользователь. ЗАЧЕМ: если IP сервера
#                      попадает в iplist_set (opencck), mangle OUTPUT метит СВОИ ЖЕ
#                      зашифрованные пакеты к VPS -> ip rule 99 -> table 1000 ->
#                      default dev awg0/xtun -> пакет к серверу заворачивается ОБРАТНО
#                      в туннель = бесконечная петля (sent растёт, received~0, DNS
#                      мёртв). Отдельно от .bypass-dst, чтобы IP сервера не светился
#                      в пользовательском списке и смена сервера сама снимала старый.
#   .bypass-ifaces   — Wi-Fi СЕТИ мимо VPN: по строке на SSID (правило -m physdev
#                      --physdev-in <все wlN этого SSID>). ХРАНИМ ИМЯ СЕТИ, А НЕ wlN:
#                      сток переклеивает пары ifname↔SSID при правке Wi-Fi, и отметка
#                      уезжала на ЧУЖУЮ сеть (04.08.2026: трёхдиапазонный режим увёл всех
#                      клиентов мимо туннеля). Раскрытие «SSID → живые wlN» — в момент
#                      применения, wifi_resolve из wifi-lib.sh. Legacy-строки `wlN`
#                      (и сети, которых сейчас нет в эфире) продолжают работать как раньше;
#                      apply мигрирует их в SSID, когда сеть удаётся опознать.
#   .bypass-guest    — флаг-файл: есть -> гостевая 192.168.33.0/24 идёт мимо VPN
#                      (ip rule pref 90 -> main). Зеркало пункта 24 меню.
#   .port-rules      — ПРАВИЛА ПО ПОРТАМ (цепочка VPN_PORTS): «у ЭТОГО устройства
#                      вот эти порты идут не туда, куда остальной его трафик».
#                      TSV: src<TAB>proto<TAB>порты<TAB>направление (см. блок ниже).
#
# И ОБРАТНОЕ — «ЦЕЛИКОМ через VPN» (force, цепочка VPN_FORCE, MARK вместо ACCEPT):
#   .fullvpn-ips     — IP устройств (источник) целиком в VPN. Строка: `IP` (основной
#                      туннель) либо `IP<TAB>sN` (доп-выход N, мульти-транспорт).
#                      Миграции НЕТ и не нужно: старые строки без TAB читаются как «основной».
#   .fullvpn-ifaces  — Wi-Fi СЕТЬ целиком в VPN (physdev, по строке на SSID) — зеркало
#                      .bypass-ifaces, включая формат и миграцию legacy-имён.
#   .fullvpn-guest   — флаг: гостевая целиком в VPN (взаимоискл. с .bypass-guest).
#   .full-tunnel     — флаг: ВЕСЬ трафик через VPN (catch-all). Зеркало пункта 23.
#
# БЕЗОПАСНОСТЬ. Все правила тут гонят трафик ТОЛЬКО в прямой путь (провайдер) или в
# main-таблицу — они физически НЕ могут увести трафик в дохлый awg0. Поэтому даже при
# кривом/пустом хранилище «интернет и VPN не упадут»: это лишь карта исключений, а не
# базовая маршрутизация (её держит split-route.sh).
#
# ИДЕМПОТЕНТНОСТЬ. apply можно звать сколько угодно: перед каждым -A стоит -C (а для
# ip rule — grep-проверка), дубли не плодятся. Зовётся из heal.sh (после
# split-route) и из vpn-toggle.sh repair.
#
# busybox-замечания: используем grep -qxF / grep -vxF
# (whole-line, fixed-string) — они есть в busybox; НЕ используем grep -c/--color.
#
# Использование:
#   apply-bypass.sh apply           — переиграть всё из хранилища (идемпотентно)
#   apply-bypass.sh add-ip   <IP>    — занести IP устройства в хранилище и применить
#   apply-bypass.sh del-ip   <IP>    — убрать IP устройства из хранилища и снять
#   apply-bypass.sh add-dst  <CIDR>  — сайт-IP/подсеть назначения мимо VPN (+хранилище)
#   apply-bypass.sh del-dst  <CIDR>  — снять правило «мимо VPN» (адрес снова «как все»)
#   apply-bypass.sh add-vpn-dst <CIDR> — сайт-IP/подсеть ЦЕЛИКОМ в туннель (+хранилище)
#   apply-bypass.sh del-vpn-dst <CIDR> — снять правило «в VPN» (адрес снова «как все»)
#   apply-bypass.sh endpoint-set <IP> — endpoint несущей мимо VPN (авто из transport-*.sh up;
#                                       пусто = снять). Анти-петля (IP VPS в iplist_set).
#   apply-bypass.sh add-if   <IFACE> — занести iface и применить правило
#   apply-bypass.sh del-if   <IFACE> — убрать iface и снять правило
#   apply-bypass.sh guest-on         — гостевая мимо VPN (флаг + ip rule pref 90)
#   apply-bypass.sh guest-off        — гостевая обратно в VPN (снять флаг + правило)
#   apply-bypass.sh force-add-ip <IP>    — устройство ЦЕЛИКОМ через VPN (+хранилище)
#   apply-bypass.sh force-del-ip <IP>    — вернуть устройство в раздельный режим
#   apply-bypass.sh force-add-if <IFACE> — SSID/iface ЦЕЛИКОМ через VPN
#   apply-bypass.sh force-del-if <IFACE> — вернуть SSID/iface в раздельный режим
#   apply-bypass.sh force-guest-on       — гостевая ЦЕЛИКОМ через VPN
#   apply-bypass.sh force-guest-off      — гостевая обратно в раздельный режим
#   apply-bypass.sh forget-if <СТРОКА>   — снять правило сети ПО СТРОКЕ хранилища (из обоих): сеть не в эфире,
#                                          и интерфейса, который прислала бы панель, у неё нет
#   apply-bypass.sh if-states            — для панели: что хранилище говорит о каждом живом интерфейсе
#   apply-bypass.sh full-tunnel on|off   — ВЕСЬ трафик через VPN (глоб. catch-all)
#   apply-bypass.sh port-add <src> <proto> <порты> <куда> — правило по портам
#   apply-bypass.sh port-del <src> <proto> <порты>        — снять его
#   apply-bypass.sh port-list        — показать правила по портам (TSV, для панели)
#   apply-bypass.sh dev-rebind       — переиграть правила устройств по адресам (цепочка VPN_DEV;
#                                      состав правил хранит groups.sh, зовёт он же после сборки)
#   apply-bypass.sh order [CHAIN]    — переиграть порядок цепочек в PREROUTING, подцепив CHAIN
#   apply-bypass.sh list             — показать хранилище

[ "${1:-}:${2:-}" != slot-check-list:--probe ] || exit 0
ENODIA_DIR=${ENODIA_DIR:-/data/usr/app/enodia}
ENODIA_STATE=${ENODIA_STATE:-/data/usr/app/enodia-state}
# «Какая сеть на каком wlN» — только отсюда (см. шапку про .bypass-ifaces).
if [ -f "$ENODIA_DIR/label-lib.sh" ]; then . "$ENODIA_DIR/label-lib.sh"; fi   # lbl_commit_out: a file replaced whole or not at all
command -v lbl_commit_out_as >/dev/null 2>&1 || { lbl_commit_out_as() { _lct=$1; _lcf=$2; shift 2; "$@" > "$_lct" && mv -f "$_lct" "$_lcf" && return 0; rm -f "$_lct"; return 1; }; lbl_commit_out() { _lcf=$1; shift; lbl_commit_out_as "$_lcf.$$.new" "$_lcf" "$@"; }; lbl_grep() { grep "$@" || [ "$?" -le 1 ]; }; lbl_without() { if [ -f "$1" ]; then lbl_grep -v -- "$2" "$1" || return 1; fi; [ -z "${3:-}" ] || printf '%s\n' "$3"; }; }   # write-blind: the shim of a missing library is the old line
if [ -f "$ENODIA_DIR/wifi-lib.sh" ]; then . "$ENODIA_DIR/wifi-lib.sh"; fi
# Шим на случай частичного apply-scripts: правила по сетям продолжают работать, но как до
# 04.08.2026 — строка хранилища трактуется как ИМЯ ИНТЕРФЕЙСА (осознанная деградация, не мёртвый код).
if ! command -v wifi_resolve >/dev/null 2>&1; then
    wifi_resolve()  { [ -n "$1" ] && printf '%s\n' "$1"; }
    wifi_ssid_of()  { return 1; }
fi
# Сброс УЖЕ УСТАНОВЛЕННЫХ соединений — только через ct-lib.sh: на ядре 4.4 (AX3600/BE3600) утилиты
# conntrack в прошивке НЕТ ВООБЩЕ, и прежний `conntrack -F || true` был тихим no-op (правило есть,
# поток идёт по-старому через NSS/ECM). Шим = прежнее поведение, чтобы частичный apply-scripts не падал.
if [ -f "$ENODIA_DIR/ct-lib.sh" ]; then . "$ENODIA_DIR/ct-lib.sh"; fi
# Ожидание xtables-лока: ipt-lib.sh подменяет команду `iptables` и добавляет `-w`. Лок занят
# чужим кроном ⇒ без ожидания правило МОЛЧА не встаёт. Нет файла — прежний путь байт-в-байт.
if [ -f "$ENODIA_DIR/ipt-lib.sh" ]; then . "$ENODIA_DIR/ipt-lib.sh"; fi
# Правила по портам: какая строка хранилища действует и в каком порядке встаёт в цепочку — только
# port-lib.sh (у хранилища три читателя, копии фильтра расходились). Шима нет намеренно: без файла
# rebuild_ports оставляет прежнюю цепочку и говорит об этом, а port-add отказывает.
if [ -f "$ENODIA_DIR/port-lib.sh" ]; then . "$ENODIA_DIR/port-lib.sh"; fi
# «Is this the router's OWN address» — ip-lib.sh::ip_is_self (src_not_self, rule_add_ip). Shim = the old behaviour.
if [ -f "$ENODIA_DIR/ip-lib.sh" ]; then . "$ENODIA_DIR/ip-lib.sh"; fi
command -v ip_is_self >/dev/null 2>&1 || ip_is_self() { return 1; }
if ! command -v ct_flush >/dev/null 2>&1; then
    ct_flush()     { conntrack -F >/dev/null 2>&1 || true; }
    ct_flush_src() { [ -n "$1" ] && conntrack -D --src "$1" >/dev/null 2>&1; return 0; }
    ct_flush_dst() { [ -n "$1" ] && conntrack -D -d    "$1" >/dev/null 2>&1; return 0; }
fi
EXCLUDE_CHAIN=VPN_EXCLUDE
ENDPOINT_CHAIN=VPN_ENDPOINT
STORE_IPS="$ENODIA_STATE/.bypass-ips"
STORE_DST="$ENODIA_STATE/.bypass-dst"
STORE_IFS="$ENODIA_STATE/.bypass-ifaces"
STORE_GUEST="$ENODIA_STATE/.bypass-guest"
STORE_EP="$ENODIA_STATE/.endpoint-bypass"   # IP endpoint'а активной несущей (авто, анти-петля)
GUEST_SUBNET=192.168.33.0/24
GUEST_PREF=90

# --- «ЦЕЛИКОМ через VPN» (force) — зеркало bypass, но наоборот: помечаем -----
# Цепочка VPN_FORCE — обратная к VPN_EXCLUDE: вместо ACCEPT (мимо VPN) ставит
# MARK $FWMARK (= в туннель), игнорируя сплит по enodia_list/iplist_set. Нужна,
# чтобы целую сеть/устройство/гостевую гнать в VPN ПОЛНОСТЬЮ, и для глобального
# full-tunnel («весь трафик через VPN»). Подцепляется в PREROUTING ВТОРОЙ —
# после VPN_EXCLUDE (явный вырез мимо VPN перебивает force) и ДО mark-правил
# split-route. ТОЛЬКО PREROUTING: трафик самого роутера (OUTPUT — handshake к
# endpoint, DNS к VPS) в туннель заворачивать нельзя, будет петля.
# БЕЗОПАСНОСТЬ: как и split-route, всё держится на одном `ip rule fwmark` →
# safety_off (watchdog при смерти VPS) удаляет его, и помеченный трафик уходит
# напрямую. Т.е. full-tunnel не способен «запереть» интернет насмерть.
FORCE_CHAIN=VPN_FORCE
STORE_FORCE_IPS="$ENODIA_STATE/.fullvpn-ips"     # IP устройств (источник) ЦЕЛИКОМ в VPN (`IP` | `IP<TAB>sN`)
STORE_FORCE_IFS="$ENODIA_STATE/.fullvpn-ifaces"  # Wi-Fi iface (SSID) ЦЕЛИКОМ в VPN
STORE_FORCE_GUEST="$ENODIA_STATE/.fullvpn-guest" # флаг: гостевая ЦЕЛИКОМ в VPN
FULLTUNNEL_FLAG="$ENODIA_STATE/.full-tunnel"     # флаг: ВЕСЬ трафик через VPN
FWMARK=0x1
TAB='	'   # разделитель полей в TSV-хранилищах (.port-rules, .fullvpn-ips)
# Частные/служебные подсети, которые НЕ заворачиваем в VPN даже в full-tunnel —
# иначе ляжет связность внутри LAN и доступ к самому роутеру. RETURN (не ACCEPT):
# выходим из VPN_FORCE обратно в PREROUTING, где локалку никто не метит (в
# enodia_list/iplist_set только публичные адреса), а стоковый mangle сохраняется.
LOCAL_NETS="10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 169.254.0.0/16 224.0.0.0/4"
# ipset'ы «мимо VPN», которые наполняются ЧУЖИМИ скриптами и dnsmasq'ом по мере резолва их
# доменов. Правило по сету ставим здесь (хозяин цепочки VPN_EXCLUDE — этот скрипт), а наполнение
# живёт своей жизнью. Имена держим ЗДЕСЬ единожды: сюда смотрят и apply_all, и whitelist
# set-dst-ensure — новый сет добавляется ОДНИМ словом в список.
#   grp_out     — именованные группы «мимо VPN» (groups.sh)
#   enodia_bypass  — одиночные домены «мимо VPN» (domain.sh bypass) — зеркало enodia_list
#   geo_out     — гео-категории «мимо VPN» (geo.sh: страны/сервисы из фетч-CIDR)
BYPASS_SETS="grp_out enodia_bypass geo_out"

# --- ПРАВИЛА ПО ПОРТАМ (цепочка VPN_PORTS) ---------------------------------------
# ЗАЧЕМ. До этого «куда идёт устройство» решалось ЦЕЛИКОМ: раздельно / мимо VPN /
# в VPN. Но бывает нужно расщепить сам трафик устройства по портам: консоль/ТВ ходит
# напрямую (скорость, латентность), а её голосовой чат или игровые UDP-порты — через
# VPN (или наоборот: устройство в VPN, но один порт напрямую). Правилами по адресу
# назначения это не выражается — dst у p2p-сессии заранее не известен.
#
# ПОЧЕМУ ОТДЕЛЬНАЯ ЦЕПОЧКА И ПОЧЕМУ ОНА ВЫШЕ VPN_EXCLUDE. Порт-правило СПЕЦИФИЧНЕЕ
# правила по устройству, значит обязано его перебивать. А «мимо VPN» у устройства —
# это `-s IP -j ACCEPT` в VPN_EXCLUDE, и ACCEPT обрывает обход ВСЕЙ таблицы mangle:
# любое правило НИЖЕ него для этого устройства не отрабатывает вообще. Ровно на это
# наступают, когда добавляют MARK руками через SSH: правило видно в `iptables -S`,
# эффекта ноль. Поэтому VPN_PORTS подцеплен ВЫШЕ VPN_EXCLUDE (порядок держит
# ensure_prerouting_order — один владелец на все цепочки).
#
# ФОРМАТ строки хранилища (TSV, 4 поля):
#   src    — IPv4 устройства-источника или `any` (правило на всю LAN)
#   proto  — udp | tcp | both
#   ports  — `all` или список через запятую: `7600`, `3478-3480`, `40000-65535`
#   dir    — vpn (в основной туннель) | direct (напрямую) | s2..s13 (в доп-выход)
#            | block (не выпускать вовсе)
#
# КАК ПРЕВРАЩАЕТСЯ В ПРАВИЛА. dir=vpn/sN — MARK+ACCEPT (парой, как в mark-core: ACCEPT
# обрывает mangle ДО miwifi/NFQUEUE, иначе стоковый демон стёр бы метку — грабля
# mipctld). dir=direct — голый ACCEPT (метки нет ⇒ main-таблица ⇒ провайдер).
# Порт задаётся ЧЕРЕЗ `--dport` без multiport-модуля (диапазон `a:b` умеет сам
# iptables) — на стоке модуля может не быть, а список портов мы и так разворачиваем
# в отдельные правила.
#
# ЗАЧЕМ ЧЕТВЁРТОЕ НАПРАВЛЕНИЕ `block` И ПОЧЕМУ DROP, А НЕ REJECT. Главный потребитель —
# QUIC (udp/443): ByeDPI это socks-прокси, то есть ТОЛЬКО TCP, и браузер по QUIC уезжает
# мимо десинка вообще (половина истории «YouTube не берётся ничем»); у zapret дырки нет —
# там QUIC глушится своим фейком. Погасив udp/443, заставляем клиента откатиться на TLS
# поверх TCP, где десинк работает. REJECT сюда не поставить: это target таблицы FILTER,
# в mangle его нет — а заводить ВТОРУЮ цепочку в filter FORWARD значило бы второго
# владельца порядка и вторую копию локалочной преамбулы ниже. Цена DROP: клиент падает на
# TCP не по ICMP-ответу, а по таймауту хендшейка (браузер после первой неудачи помечает
# QUIC сломанным и дальше идёт по TCP сразу) — задержка разовая, на первое соединение.
#
# ЛОКАЛКА. Цепочка начинается тем же RETURN-преамбулом, что и VPN_FORCE: правило вида
# «весь UDP в VPN» иначе утащило бы туда LAN-LAN трафик (SSDP/mDNS/игры по локалке).
# Трафик к САМОМУ роутеру (DNS на 53/udp!) выводит reply-guard — он стоит ещё выше.
#
# FAIL-OPEN. dir=sN при выключенном доп-выходе = марка есть, `ip rule` под неё нет ⇒
# lookup проваливается в main ⇒ напрямую. Хуже прямого пути не становится.
PORTS_CHAIN=VPN_PORTS
STORE_PORTS="$ENODIA_STATE/.port-rules"

# --- ИСКЛЮЧЕНИЯ ИЗ «МИМО VPN» (цепочка VPN_KEEP) ----------------------------------
# ЗАЧЕМ (жалоба тестера A., 02.08.2026: «мимо впн ИГНОРИРУЕТ этот список»). «Мимо VPN» у
# устройства = `-s IP -j ACCEPT` в VPN_EXCLUDE, а ACCEPT обрывает обход ВСЕЙ mangle ⇒ для
# этого устройства мертвы разом `enodia_list`, `enodia_ip_vpn`, `grp_vpn`, `geo_vpn`, `iplist_set`.
# То есть человек уводит ноутбук напрямую и ТЕРЯЕТ свои же ручные правила «этот сайт — в VPN»;
# обойти это можно было только портами (они и так выше выреза) — а тестеру «одних портов
# оказалось недостаточно». Обратная сторона дыры давно закрыта: «устройство целиком в VPN +
# этот адрес мимо» работает, т.к. VPN_EXCLUDE выше VPN_FORCE. Асимметрия была ровно одна.
#
# ЧТО ДЕЛАЕМ. Ещё одна ступень ВЫШЕ выреза: для помеченных устройств метим трафик, чей dst
# лежит в РУЧНЫХ сетах, и ACCEPT'им (парой, как в VPN_PORTS: ACCEPT обрывает mangle до
# miwifi/NFQUEUE, иначе стоковый демон стёр бы метку — грабля mipctld). Итог для устройства:
# «иду напрямую, но МОИ правила действуют».
#
# ПОЧЕМУ ТОЛЬКО ЭТИ ТРИ СЕТА. `enodia_list` (домены, добавленные руками), `enodia_ip_vpn` (адреса
# «в VPN» руками), `grp_vpn` (именованные группы) — это то, что человек завёл САМ. `iplist_set`
# (~3000 подсетей от opencck) и `geo_vpn` (гео-категории) — МАССОВЫЕ пулы: включив их, мы бы
# вернули устройство в VPN почти целиком и обесценили сам тумблер «мимо VPN». Новый ручной сет
# = ОДНО слово в KEEP_SETS.
#
# ПОРЯДОК. reply-guard → VPN_PORTS → VPN_KEEP → VPN_EXCLUDE → VPN_FORCE. Порты остаются САМЫМИ
# специфичными (порт-правило устройства перебивает и это исключение), владелец порядка —
# ensure_prerouting_order, своих `-I PREROUTING <N>` не заводим.
#
# ПОЯВЛЕНИЕ СЕТОВ ПОЗЖЕ НАС. ipset живёт в RAM: на буте heal зовёт apply-bypass РАНЬШЕ, чем
# groups.sh создаст `grp_vpn`. Правило по несуществующему сету iptables не примет, поэтому
# пропускаем молча, а пересборку зовём ещё и из `set-dst-ensure` — его дёргают groups.sh/
# domain.sh/geo.sh сразу после сборки СВОИХ сетов (тот же приём, что у rule_add_set_dst).
KEEP_CHAIN=VPN_KEEP
STORE_KEEP="$ENODIA_STATE/.keep-vpn-ips"   # IP устройств: «мимо VPN, но ручные правила действуют»
KEEP_SETS="enodia_list enodia_ip_vpn grp_vpn"

# --- УСТРОЙСТВО ЦЕЛИКОМ В ДЕСИНК (4-й режим; NFQUEUE по ИСТОЧНИКУ) -----------------
# ЗАЧЕМ. Десинк (zapret/nfqws) до этого умел ровно одно: «эти АДРЕСА НАЗНАЧЕНИЯ пробиваем» —
# ipset-пулы наполняет dnsmasq по ответам резолвера. Значит устройство со СВОИМ DNS (ТВ, приставка,
# всё с зашитым DoH) в пул не попадает НИКОГДА: на ПК и телефоне работает, на телевизоре нет, и
# сделать с этим было нечего. Правило по ИСТОЧНИКУ от резолвера не зависит вообще — это
# единственный способ дать десинк такому устройству. Оно же закрывает второй отказ движка:
# «направить устройство целиком в zapret-выход» (марки у zapret нет, назначение было бы мёртвым).
#
# ИЗ ЧЕГО СОСТОИТ РЕЖИМ (две половины, у каждой свой владелец):
#   1) ПРЯМОЙ ПУТЬ — `-s IP -j ACCEPT` в VPN_EXCLUDE, ровно как «мимо VPN» (тот же кирпич
#      rule_add_ip). Без него десинк был бы ВРЕДЕН: nfqws кромсал бы пакеты УЖЕ ВНУТРИ туннеля.
#   2) ДЕСИНК — POSTROUTING-NFQUEUE по `-s IP`, ставит zapret.sh (`src-wire`/`src-unwire`).
#      Демон, анти-петля и стратегия — ОБЩИЕ с транспортом и доп-выходами (ref-count у него же).
# Хранилище (список устройств) наше, правила NFQUEUE — его: два владельца, каждый у себя. Ровно
# как с VPN_DEV (реестр у groups.sh, цепочка у нас) — иначе один список парсили бы двое.
#
# ВЗАИМОИСКЛЮЧИТЕЛЬНОСТЬ. Режим устройства ОДИН: включение «в десинк» снимает «мимо VPN»,
# «целиком в VPN» и исключения VPN_KEEP; обратные вербы снимают «в десинк» (desync_drop). Держим
# это в ДВИЖКЕ, а не только в CGI: из CLI набор правил обязан быть так же непротиворечив.
#
# ЧЕСТНАЯ ГРАНИЦА. Десинкуется рукопожатие 443 (TCP+QUIC) — как у всех потребителей nfqws;
# остальной трафик устройства просто идёт напрямую. Нет бинаря nfqws ⇒ движок ОТКАЗЫВАЕТ с
# причиной, а не пишет режим, которого на роутере нет.
STORE_DESYNC="$ENODIA_STATE/.desync-ips"   # IP устройств: «напрямую + десинк рукопожатий» (nfqws по src)
ZAPRET_SH="$ENODIA_DIR/zapret.sh"
# Цепочка ПУЛОВ десинка. Правила внутри ставит и снимает zapret.sh (владелец «что десинкать»), а
# ПОЗИЦИЮ среди прочих — только мы (ensure_prerouting_order, см. ниже): имя обязано быть известно
# обеим сторонам, поэтому живёт здесь, рядом с остальными именами цепочек.
ZAPRET_CHAIN=ENODIA_ZAPRET

# --- ПРАВИЛА УСТРОЙСТВА ПО АДРЕСАМ НАЗНАЧЕНИЯ (цепочка VPN_DEV) --------------------
# ЗАЧЕМ. Ступени выше отвечают на вопрос «куда идёт устройство ЦЕЛИКОМ» (и ещё портами — «а эти
# порты?»). Незакрытым оставался самый частый: «этому ТВ ютуб — через выход №3, остальным как
# обычно». Общие списки/группы/гео действуют на ВСЮ сеть, VPN_KEEP включает их для устройства
# ОПТОМ, а нужен ВЫБОР адресов для ОДНОГО источника.
#
# ЧТО ДЕЛАЕМ. `-s <IP устройства> -m set --match-set grp_dev_<gid> dst -j …`. Сами адреса живут в
# сете, который ведёт groups.sh (правило устройства = группа с непустым src, см. его шапку);
# оттуда же приходит машинный список — верб `dev-rules` (src⇥сет⇥dir⇥slot). Реестр читает ОН,
# цепочку держим МЫ: два владельца, каждый у себя, парсить чужой TSV никто не начинает.
#
# НАПРАВЛЕНИЯ. vpn → MARK 0x1 + ACCEPT (пара обязательна: ACCEPT обрывает mangle до miwifi/NFQUEUE,
# иначе стоковый демон стёр бы метку — грабля mipctld) · sN → та же пара с маркой доп-выхода ·
# bypass → голый ACCEPT (мимо туннеля) · block → DROP (родительский контроль; REJECT в mangle
# нет — см. блок PORTS_CHAIN, там же цена: отлуп по таймауту, а не по ICMP).
#
# ПОРЯДОК: reply-guard → VPN_PORTS → VPN_DEV → VPN_KEEP → VPN_EXCLUDE → VPN_FORCE. Выше выреза и
# режима — иначе ACCEPT «мимо VPN» оборвал бы mangle и правило молча не работало бы (ровно та
# асимметрия, ради которой заводили VPN_KEEP). Ниже портов — порт-правило остаётся самым
# специфичным (там указан и протокол, и порт).
#
# ГЕЙТ ВЫХОДА. Тот же, что у «устройства целиком» (rebuild_force): выход выключен/удалён или это
# zapret ⇒ падаем на ОСНОВНОЙ туннель, а не на «марка есть, ip rule нет» = молча НАПРЯМУЮ.
# Zapret-выход движок не принимает ещё на входе (groups.sh dev-add отвечает отказом с причиной):
# он десинкает по адресам НАЗНАЧЕНИЯ и марку не разбирает, так что правило было бы вечно мёртвым.
DEV_CHAIN=VPN_DEV

# --- одиночные IP/подсети «В VPN» (обратное к .bypass-dst) ------------------------
# ЗАЧЕМ. Для домена было три состояния (в VPN / мимо VPN / нет правила, domain.sh), а для
# адреса — только «мимо VPN» (.bypass-dst). Загнать ОДИН адрес в туннель было нечем: только
# «Свой список IP» (менеджер источников, категория tunnel-cidr) — это блоб на много подсетей
# с перекачкой всех источников, а не «добавить 5.6.7.8». Тестер так и написал: «ip через
# впн — не работают». Теперь ось симметрична доменной.
#
# ПОЧЕМУ ipset, А НЕ ПРАВИЛО НА АДРЕС (как .bypass-dst). Маркировка обязана стоять ВЫШЕ
# miwifi/NFQUEUE (грабля mipctld — иначе метку стирают), и эта логика живёт в mark-core.sh.
# Дублировать её здесь = размножать ядро. mark-core уже метит СПИСОК сетов — добавить туда
# ОДНО слово дешевле и честнее, чем свой MARK-хук. Заодно N адресов = 1 правило (bulk не
# раздувает mangle) и OUTPUT-ветка (трафик самого роутера) достаётся даром.
# Обратное направление (.bypass-dst) остаётся правилами на адрес: там ACCEPT в VPN_EXCLUDE,
# цепочка своя, ядро ни при чём — переписывать рабочее ради симметрии смысла нет.
STORE_VPN_DST="$ENODIA_STATE/.vpn-dst"   # IP/подсети назначения ЦЕЛИКОМ в туннель (по строке)
VPN_DST_SET=enodia_ip_vpn              # его метит mark-core.sh тем же циклом, что enodia_list/grp_vpn

# --- ПОРЯДОК ЦЕПОЧЕК в mangle PREROUTING — ОДИН владелец --------------------------
# Раньше каждая ensure_*_chain вставляла СЕБЯ на фиксированную позицию (VPN_EXCLUDE → 1,
# VPN_FORCE → 2, reply-guard → 1). Пока цепочек было две, порядок случайно сходился: он
# зависел от того, кого позвали ПОСЛЕДНИМ (вставка на позицию 1 сдвигает соседей вниз).
# С третьей цепочкой (VPN_PORTS) это перестало работать — порт-правило уезжало ПОД вырез
# устройства, где ACCEPT из VPN_EXCLUDE уже оборвал обход mangle, и правило молча не
# срабатывало. Поэтому позиция задаётся ровно ЗДЕСЬ и только целиком, снизу вверх:
#   1) reply-guard (dst-LOCAL ACCEPT) — обратный трафик к WAN-IP не метим НИКОГДА
#   2) VPN_PORTS   — правило по портам специфичнее правила по устройству
#   3) VPN_DEV     — правила устройства по адресам назначения («этому ТВ ютуб — в выход №3»)
#   4) VPN_KEEP    — исключения из выреза: «мимо VPN, но МОИ правила действуют»
#   5) VPN_EXCLUDE — вырез «мимо VPN» перебивает force и общий список
#   6) VPN_FORCE   — «целиком в VPN»
#   7) ENODIA_ZAPRET  — пулы десинка «напрямую» (владелец правил внутри — zapret.sh)
# Only wired chains and the chain being attached belong in the prefix.
#
# ПОЧЕМУ ДЕСИНК В САМОМ НИЗУ (ревью 04.08.2026). Его ACCEPT'ы жили прямо в PREROUTING на позиции 1
# мимо этой функции, и приоритет «пул десинка против правил устройства» определял тот, кто отработал
# ПОСЛЕДНИМ. Закрепляем обратный порядок: правила КОНКРЕТНОГО устройства (порты, адреса, keep,
# мимо VPN, целиком в VPN) сильнее ГЛОБАЛЬНОГО пула десинка — иначе, например, порт-правило `block`
# (глушилка QUIC под ByeDPI) вечно мертво для любого dst, попавшего в пул. Пулы при этом
# по-прежнему ВЫШЕ базовой маркировки mark-core, ради чего ACCEPT и заводился.
ensure_prerouting_order() {
    _epo_attach=${1:-}
    set -- "+$IPT_REPLY_RULE"
    for _epo_chain in "$PORTS_CHAIN" "$DEV_CHAIN" "$KEEP_CHAIN" "$EXCLUDE_CHAIN" "$FORCE_CHAIN" "$ZAPRET_CHAIN"; do
        if [ "$_epo_chain" = "$_epo_attach" ]; then set -- "$@" "+-j $_epo_chain"
        else set -- "$@" "-j $_epo_chain"; fi
    done
    ipt_mangle_prefix PREROUTING "$@"
}

# chain VPN_EXCLUDE: создать (если нет) и подцепить в PREROUTING+OUTPUT.
# vpn-toggle.sh uses this owner too, for router-local and forwarded traffic.
# Позицию в PREROUTING назначает ensure_prerouting_order (см. выше), а не мы: важно
# лишь то, что исключение проверяется РАНЬШЕ mark-правил enodia_list/iplist_set.
ensure_chain() {
    iptables -t mangle -L "$EXCLUDE_CHAIN" -n >/dev/null 2>&1 || \
        iptables -t mangle -N "$EXCLUDE_CHAIN" || return 1
    ensure_endpoint_chain || return 1
    ipt_mangle_prefix OUTPUT "+-j $EXCLUDE_CHAIN" && ensure_prerouting_order "$EXCLUDE_CHAIN"
}

# --- хранилище (атомарная правка: tmp + mv, чтобы обрыв записи не побил файл) ---
store_add() {   # $1 файл, $2 значение
    [ -z "$2" ] && return 0
    touch "$1"
    # `--` и printf, а не echo: имя сети с ведущим «-» grep прочёл бы ОПЦИЕЙ (а store_del ниже на ошибке grep
    # переписал бы хранилище ПУСТЫМ), echo — съел бы его как флаг.
    grep -qxF -- "$2" "$1" 2>/dev/null || printf '%s\n' "$2" >> "$1"
}
store_del() {   # $1 файл, $2 значение
    [ -f "$1" ] || return 0
    lbl_commit_out "$1" lbl_grep -vxF -- "$2" "$1" 2>/dev/null   # whole or not at all (label-lib.sh): a grep that failed leaves the store as it was
}
# A HOST ADDRESS HAS TWO SPELLINGS — `X` and `X/32` — ONE rule to the kernel (iptables and ipset alike), two different lines to a
# store. The stores keep what the person typed, and the panel's screens send different spellings: «Что запрашивает» always
# `X/32`, «Маршрутизация» as typed, the device WARP card bare. Removed by the literal line, a rule made on one screen was not
# removed from another: the kernel rule went (or, with the arbiter, stayed), the store line survived and came back at the next
# replay — «снял правило, а оно на месте» (review s.130). So the address stores of BOTH directions are edited through these two:
# a removal takes both spellings, an addition makes no second line for an address that is there. Subnets — as written.
dst_store_del() {   # $1 store, $2 address
    store_del "$1" "$2"
    case "$2" in */32) store_del "$1" "${2%/32}" ;; */*) ;; *) store_del "$1" "$2/32" ;; esac
}
dst_store_add() {   # $1 store, $2 address
    case "$2" in */32) _dsa="${2%/32}" ;; */*) store_add "$1" "$2"; return 0 ;; *) _dsa="$2/32" ;; esac
    grep -qxF -- "$_dsa" "$1" 2>/dev/null || store_add "$1" "$2"
}

# A SOURCE RULE ON THE ROUTER'S OWN ADDRESS (ip-lib.sh::ip_is_self) is refused at entry by every source verb: it is no device,
# so the rule either takes the router's OWN traffic (bypass — VPN_EXCLUDE hangs on OUTPUT; device desync — POSTROUTING) or never
# matches anything (force, keep, ports). It came with a backup of the router this one sits behind (AX3600 30.10.2026). One
# sentence for the panel; nothing is stored.
src_not_self() {
    ip_is_self "$1" || return 0
    echo "$1 — адрес самого роутера, а не устройства в сети: правило на нём не ставлю"
    return 1
}

# --- применение/снятие ОДНОГО правила (идемпотентно) ---
# The router's own address is refused HERE too, not only at entry: this is the one writer of `-s` into VPN_EXCLUDE (add-ip, the
# replay of `.bypass-ips` and the device-desync ACCEPT all come through it), and a stored line on the own address — imported, or
# the WAN address that moved onto it — must not take the router's traffic at the next replay. The line stays in the store: the
# panel shows it with its own badge and removes it.
# Replay is additive: an older version may have ALREADY installed this source rule before the address became our own. Remove
# every duplicate and evict its accelerated flows; merely refusing another add leaves that unsafe rule active through updates.
rule_drop_self_ip() (
    _rsi_removed=0
    while iptables -t mangle -C "$EXCLUDE_CHAIN" -s "$1" -j ACCEPT 2>/dev/null; do
        rule_del_ip "$1" || { echo "[apply-bypass] не удалось снять правило на адресе самого роутера $1" >&2; return 1; }
        _rsi_removed=1
    done
    [ "$_rsi_removed" = 0 ] || ct_flush_src "$1"
    return 0
)
# Legacy `vpn-toggle exclude X/32` accepted a host alias. The panel opens/removes devices by bare IP: preserve this own-address
# entry in that spelling during replay, otherwise the warning would offer removal of a row it cannot open. Other source
# verbs already accept bare IPv4 only. Atomic replacement keeps the old store intact if normalization cannot be saved.
rule_self_store_host() {
    case "$1" in */32)
        [ -f "$STORE_IPS" ] || return 0
        lbl_commit_out "$STORE_IPS" awk -v own="$1" -v host="${1%/32}" '$0==own {$0=host} {print}' "$STORE_IPS" ;;
    esac
}
rule_add_ip() {
    if ip_is_self "$1"; then rule_drop_self_ip "$1" && rule_self_store_host "$1" || return 1; echo "[apply-bypass] $1 — адрес самого роутера: правило «мимо VPN» не ставлю"; return 1; fi
    iptables -t mangle -C "$EXCLUDE_CHAIN" -s "$1" -j ACCEPT 2>/dev/null || \
        bp_changed_by iptables -t mangle -A "$EXCLUDE_CHAIN" -s "$1" -j ACCEPT
}
rule_del_ip() { bp_changed_by iptables -t mangle -D "$EXCLUDE_CHAIN" -s "$1" -j ACCEPT 2>/dev/null; }
# dst: исключаем по АДРЕСУ НАЗНАЧЕНИЯ (-d) — это «сайт мимо VPN». ACCEPT в
# VPN_EXCLUDE (цепочка первая в PREROUTING) обрывает обход mangle раньше, чем
# трафик пометится по enodia_list/iplist_set, поэтому перебивает CIDR-список.
rule_add_dst() {
    iptables -t mangle -C "$EXCLUDE_CHAIN" -d "$1" -j ACCEPT 2>/dev/null || \
        bp_changed_by iptables -t mangle -A "$EXCLUDE_CHAIN" -d "$1" -j ACCEPT
}
rule_del_dst() { iptables -t mangle -D "$EXCLUDE_CHAIN" -d "$1" -j ACCEPT 2>/dev/null; }
# set-dst: то же «мимо VPN» по назначению, но по ЦЕЛОМУ ipset, а не по одному адресу. Нужен
# группам (groups.sh, сет grp_out) и одиночным доменам «мимо VPN» (domain.sh, сет enodia_bypass):
# оба наполняются динамически — статикой из членов-CIDR и dnsmasq'ом по мере резолва доменов
# (`ipset=/дом/<сет>`), поэтому правило одно, а содержимое живёт своей жизнью. Хозяин цепочки
# VPN_EXCLUDE — этот скрипт, значит и правило ставим здесь (а не в groups.sh/domain.sh), и
# переигрываем в apply_all на boot/repair, как всё остальное.
# Сет может ещё не существовать (ipset живёт в RAM, на boot его создаёт groups.sh/domain.sh apply
# позже) — без него iptables правило не примет, поэтому молча пропускаем: appear-later лечит их apply.
rule_add_set_dst() {
    ipset list -n 2>/dev/null | grep -qx "$1" || return 0
    iptables -t mangle -C "$EXCLUDE_CHAIN" -m set --match-set "$1" dst -j ACCEPT 2>/dev/null || \
        bp_changed_by iptables -t mangle -A "$EXCLUDE_CHAIN" -m set --match-set "$1" dst -j ACCEPT
}
# --- «в VPN» по адресу назначения: сет + его маркировка ---------------------------
# hash:net с теми же параметрами, что у groups.sh/domain.sh — сет держит и одиночные адреса,
# и подсети (/32 — частный случай), поэтому add-vpn-dst принимает и то, и другое.
ensure_vpn_dst_set() {
    ipset list -n 2>/dev/null | grep -qx "$VPN_DST_SET" || \
        ipset create "$VPN_DST_SET" hash:net hashsize 1024 maxelem 65536 2>/dev/null
}
# Правило MARK по сету ставит mark-core.sh (там же логика «выше miwifi/NFQUEUE» — дублировать
# её здесь нельзя, это ядро). Но сет создаётся ПОЗЖЕ mark-core: на буте heal зовёт mark-core
# раньше нас, а mark-core ставит правило только для СУЩЕСТВУЮЩЕГО сета. Значит: правила нет →
# зовём mark-core (он идемпотентен). Есть → живой mangle зря не трогаем. Один в один с
# ensure_mark_rule из groups.sh — та же ситуация, то же лечение.
ensure_vpn_dst_mark() {
    iptables -t mangle -C PREROUTING -m set --match-set "$VPN_DST_SET" dst -j MARK --set-mark $FWMARK$PBR_SUFFIX 2>/dev/null \
        || sh "$ENODIA_DIR/mark-core.sh" slot-existing >/dev/null 2>&1 || true
}
vpn_dst_add() { ensure_vpn_dst_set; ipset add "$VPN_DST_SET" "$1" 2>/dev/null; ensure_vpn_dst_mark; }
vpn_dst_del() { bp_changed_by ipset del "$VPN_DST_SET" "$1" 2>/dev/null; }

# Ключ хранилища для интерфейса, пришедшего от панели: имя СЕТИ, а не удалось опознать (сеть
# выключена, чужой ifname) — само имя интерфейса, ровно как до 04.08.2026.
if_store_key() { wifi_ssid_of "$1" || printf '%s\n' "$1"; }
# $1 — строка хранилища (SSID; legacy — имя интерфейса). Раскрываем в ЖИВЫЕ wlN: у одного имени
# сети их бывает несколько (гостевая 2.4+5 ГГц — одна сеть, две VAP).
rule_add_if() {
    _ain=0
    for _ai in $(wifi_resolve "$1"); do
        iptables -t mangle -C "$EXCLUDE_CHAIN" -m physdev --physdev-in "$_ai" -j ACCEPT 2>/dev/null || \
            bp_changed_by iptables -t mangle -A "$EXCLUDE_CHAIN" -m physdev --physdev-in "$_ai" -j ACCEPT || continue
        _ain=$((_ain+1))
    done
    [ "$_ain" -gt 0 ]
}
# Снимаем и по раскрытию, и по САМОЙ строке: строка могла остаться legacy-именем, а сеть —
# переехать на другой wlN (тогда раскрытие даёт новый, а висит правило на старом).
rule_del_if() {
    for _di in $(wifi_resolve "$1") "$1"; do
        case "$_di" in wl[0-9]*) : ;; *) continue ;; esac
        bp_changed_by iptables -t mangle -D "$EXCLUDE_CHAIN" -m physdev --physdev-in "$_di" -j ACCEPT 2>/dev/null
        bp_changed_by iptables -t mangle -D "$EXCLUDE_CHAIN" -i "$_di" -j ACCEPT 2>/dev/null   # legacy-формат (-i)
    done
    return 0
}
# Снять ВСЕ physdev-правила семьи. Владелец у них ровно один — этот скрипт, поэтому на apply
# честнее собрать семью заново, чем дописывать: иначе правило сети, УЕХАВШЕЙ на другой wlN,
# висело бы до ребута (ровно та грабля, от которой лечим), а хранилище перестало бы быть истиной.
purge_if_rules() {
    while IFS= read -r _pi; do
        [ -n "$_pi" ] || continue
        bp_changed_by iptables -t mangle -D "$EXCLUDE_CHAIN" -m physdev --physdev-in "$_pi" -j ACCEPT 2>/dev/null
    done <<EOF
$(iptables -t mangle -S "$EXCLUDE_CHAIN" 2>/dev/null | sed -n 's/^-A [^ ]* -m physdev --physdev-in \([A-Za-z0-9_-][A-Za-z0-9_-]*\) .*/\1/p')
EOF
    return 0
}
# Миграция хранилища «имя интерфейса → имя сети». Идемпотентна: строка, которую удалось опознать
# как ЖИВОЙ wlN, заменяется на его SSID; всё остальное остаётся как есть (сеть выключена — имя
# трогать нельзя, иначе потеряем правило). Дедуп обязателен: две VAP одной сети дают одну строку.
migrate_if_store() {   # $1 = файл хранилища
    [ -s "$1" ] || return 0
    _mch=0
    : > "$1.tmp" || return 0
    while IFS= read -r _ml || [ -n "$_ml" ]; do
        [ -n "$_ml" ] || continue
        _ms=$(wifi_ssid_of "$_ml") && { _ml="$_ms"; _mch=1; }
        grep -qxF -- "$_ml" "$1.tmp" 2>/dev/null || printf '%s\n' "$_ml" >> "$1.tmp"
    done < "$1"
    if [ "$_mch" = 1 ]; then mv "$1.tmp" "$1"; else rm -f "$1.tmp"; fi
    return 0
}
# СЕМЬЯ «СЕТЬ МИМО VPN» ЗАНОВО ПО ХРАНИЛИЩУ: сперва legacy-имена интерфейсов → имена сетей, затем purge + add — хранилище
# тут единственная истина (см. purge_if_rules). Зовут apply и forget-if: снятие строки сети, которой нет в эфире, раскрытием
# по имени не снимет правило, оставшееся на её ПРЕЖНЕМ интерфейсе (сеть переименовали, wlN теперь у соседней) — а пересборка
# снимет, потому что строки в хранилище больше нет (ревью шага 5b, круг 1).
rebuild_if_rules() {
    migrate_if_store "$STORE_IFS"
    purge_if_rules
    n_if=0
    if [ -f "$STORE_IFS" ]; then
        while IFS= read -r iface || [ -n "$iface" ]; do
            [ -n "$iface" ] && rule_add_if "$iface" && n_if=$((n_if+1))
        done < "$STORE_IFS"
    fi
    return 0
}
# Подцеплены ли наши правила вообще (переход PREROUTING → VPN_EXCLUDE ставит ensure_chain/apply). Нет — VPN выключен до ребута,
# транспорт не выбран (heal пропускает apply), fw3 reload снёс всё до repair: правил сетей в ядре нет ни у одной сети.
if_wired() { iptables -t mangle -S PREROUTING 2>/dev/null | grep -q -- "-j $EXCLUDE_CHAIN\$"; }
# Правила обеих семей «сеть мимо / целиком в VPN» одной строкой на правило — для сравнения до и после.
if_chain_rules() { iptables -t mangle -S "$EXCLUDE_CHAIN" 2>/dev/null; iptables -t mangle -S "$FORCE_CHAIN" 2>/dev/null; }
# Изменилось ли то, что НАПРАВЛЯЕТ трафик: правило живого интерфейса (physdev) либо прочая метка/вырез (не `-j RETURN`, не
# `-N`). Код 0 — да. Разница — строки, которые есть только в одном из снимков (`sort | uniq -u`).
if_change_live() {
    _icd=$( { printf '%s\n' "$1"; printf '%s\n' "$2"; } | sort | uniq -u )
    [ -n "$_icd" ] || return 1
    for _ici in $(printf '%s\n' "$_icd" | sed -n 's/.*--physdev-in \([A-Za-z0-9_.-]*\).*/\1/p'); do
        [ -d "/sys/class/net/$_ici" ] && return 0
    done
    printf '%s\n' "$_icd" | grep -v -e '--physdev-in' -e ' -j RETURN' -e '^-N ' -e " -j $ENDPOINT_CHAIN" | grep -q .
}
guest_rule_add() {
    ip rule show | grep -q "from $GUEST_SUBNET lookup main" && return 0
    set -- ip rule add from "$GUEST_SUBNET" lookup main pref "$GUEST_PREF"
    if command -v xrd_route_run >/dev/null 2>&1; then bp_changed_by xrd_route_run guest "$GUEST_SUBNET" "$@"; else bp_changed_by "$@"; fi
}
guest_rule_del() { bp_changed_by ip rule del from "$GUEST_SUBNET" lookup main pref $GUEST_PREF 2>/dev/null; }

# Набор «не блокировать» блокировки по адресам (lists-lib.sh::collect_critical: списки вредоносных адресов и гео-«Блок»)
# держит адреса серверов основного туннеля и выходов. Сменился сервер — набор пересобираем СРАЗУ: прежде новый VPS попадал
# туда только на следующем обновлении списков (сутки-неделя), и сервер, оказавшийся в списке FireHOL, рвал туннель при
# включённой блокировке. Блокировки по адресам нет (набора нет) — пересобирать нечего, и lists-update.sh не зовём вовсе.
allow_sync() {
    ipset list -n 2>/dev/null | grep -qx blocklist_allow || return 0
    [ -f "$ENODIA_DIR/lists-update.sh" ] && sh "$ENODIA_DIR/lists-update.sh" allow-sync >/dev/null 2>&1
    return 0
}

# Road rules («дорога к серверу», road.sh) are DERIVED from the endpoint stores: whoever changes a store rebuilds them, so a
# carrier riding another exit gets its `to <server> lookup 100N` the moment its endpoint is known, and loses it with it.
road_wire() {
    [ -f "$ENODIA_DIR/road.sh" ] || return 0
    sh "$ENODIA_DIR/road.sh" wire >&2
}

# --- endpoint активной несущей мимо VPN (анти-петля, см. шапку про .endpoint-bypass) ---
# Replace-семантика: храним IP endpoints активной несущей. Зовётся из
# transport-*.sh up (а switch-vpn делегирует в transport-awg up -> покрыты и смена
# страны/конфига, и failover, и кросс-смена транспорта). Пустой $1 = снять исключение.
# Stores are the only endpoint truth. A separate chain avoids shared kernel-rule
# ownership with user destinations. Every writer and replay uses one mutex and
# rebuilds the union; SIGKILL needs no remembered old set or compensation log.
ensure_endpoint_chain() {
    iptables -t mangle -L "$ENDPOINT_CHAIN" -n >/dev/null 2>&1 || iptables -t mangle -N "$ENDPOINT_CHAIN" || return 1
    ipt_mangle_prefix "$EXCLUDE_CHAIN" "+-j $ENDPOINT_CHAIN"
}
endpoint_union() {
    _epu_all=''
    for _epu_file in "$STORE_EP" "${STORE_EP_SLOT_PREFIX}"[2-9] "${STORE_EP_SLOT_PREFIX}"1[0-3]; do
        [ -f "$_epu_file" ] && [ ! -L "$_epu_file" ] || continue
        _epu_part=$(cat "$_epu_file") || return 1
        _epu_all="$_epu_all
$_epu_part"
    done
    printf '%s\n' "$_epu_all" | lbl_endpoint_ips | sed '/^$/d' | sort -u
}
endpoint_lock_run() {
    (
        # Reuse the project's dead-holder admission, including death before pid
        # publication. A live writer serializes store rename AND kernel rebuild.
        command -v lbl_lock_take >/dev/null 2>&1 || return 1
        if ! command -v pid_runs >/dev/null 2>&1; then
            [ -f "$ENODIA_DIR/daemon-lib.sh" ] || return 1
            . "$ENODIA_DIR/daemon-lib.sh"
        fi
        _epl_lock="$ENODIA_STATE/.endpoint-reconcile.lock"
        lbl_lock_take "$_epl_lock" 'apply-bypass.sh' || return 1
        trap 'lbl_lock_drop "$_epl_lock"' EXIT
        trap 'exit 1' HUP INT TERM
        "$@"
    )
}
endpoint_rebuild() {
    endpoint_cleanup
    _epb_union=$(endpoint_union) || return 1
    # Reset route bits before accepting the packet. Publish both rules for
    # each endpoint together so no packet can fall through to tunnel marking.
    _epb_want=$(printf '%s\n' "$_epb_union" | awk -v chain="$ENDPOINT_CHAIN" -v mark="0x0$PBR_SUFFIX" '
        NF {
            if ($0 !~ /^[0-9][0-9]?[0-9]?\.[0-9][0-9]?[0-9]?\.[0-9][0-9]?[0-9]?\.[0-9][0-9]?[0-9]?$/) exit 1
            print "-A " chain " -d " $0 "/32 -j MARK --set-xmark " mark
            print "-A " chain " -d " $0 "/32 -j ACCEPT"
        }') || return 1
    ensure_chain || return 1
    _epb_rows=$(iptables -t mangle -S "$ENDPOINT_CHAIN" 2>/dev/null) || return 1
    _epb_live=$(printf '%s\n' "$_epb_rows" | sed -n '/^-A /p')
    if [ "$_epb_live" != "$_epb_want" ]; then
        bp_changed_by ipt_mangle_commit "-F $ENDPOINT_CHAIN
$_epb_want" || return 1
    fi
    # Migration from the former shared inline rules is itself repeatable after
    # interruption. Preserve user-owned hosts (/32 alias included) and subnets.
    _epb_legacy=$(iptables -t mangle -S "$EXCLUDE_CHAIN" 2>/dev/null | sed -n "s/^-A $EXCLUDE_CHAIN -d \([0-9.]*\)\(\/32\)\{0,1\} -j ACCEPT$/\1/p")
    for _epb_ip in $_epb_legacy; do
        grep -qxF "$_epb_ip" "$STORE_DST" 2>/dev/null && continue
        grep -qxF "$_epb_ip/32" "$STORE_DST" 2>/dev/null && continue
        bp_changed_by iptables -t mangle -D "$EXCLUDE_CHAIN" -d "$_epb_ip" -j ACCEPT || return 1
    done
    return 0
}
endpoint_reconcile() { endpoint_lock_run endpoint_rebuild; }
endpoint_replay() {
    endpoint_reconcile && road_wire
}
endpoint_write() {
    _epw_store=$1; _epw_new=$2
    [ -z "${3:-}" ] || lbl_cfg_key "$3" || return 1
    for _epw_ip in $_epw_new ${4:-}; do
        echo "$_epw_ip" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || return 1
    done
    _epw_new=$(printf '%s\n' "$_epw_new" | tr ' \t\r' '\n\n\n' | sed '/^$/d' | sort -u)
    _epw_hold=
    [ -z "${4:-}" ] || _epw_hold=$(printf '%s\n' "$4" | tr ' \t\r' '\n\n\n' | awk -v ips="$_epw_new" '
        BEGIN {n=split(ips,a,"\n"); for(i=1;i<=n;i++) seen[a[i]]=1} NF && !seen[$0]++')
    lbl_commit_out_as "$ENODIA_STATE/.endpoint-write-${_epw_store##*/}.$$.new" "$_epw_store" endpoint_text "$_epw_new" "${3:-}" "$_epw_hold" "${5:-}" || return 1
    endpoint_rebuild || return 1
    for _epw_ip in $_epw_new $_epw_hold; do ct_flush_dst "$_epw_ip"; done
    allow_sync
    road_wire || return 2   # Exemption is live. A retry only needs to wire the road.
    echo "[apply-bypass] endpoint set updated"
}
endpoint_replace() { endpoint_lock_run endpoint_write "$@"; }
endpoint_cleanup() {
    # Reap only this owner's abandoned write names, including the old format.
    # A live writer (or an unrecognized name/link) is never cleanup input.
    for _epc_file in "$ENODIA_STATE"/.endpoint-write-.endpoint-bypass.*.new "$ENODIA_STATE"/.endpoint-write-.endpoint-bypass-s[2-9].*.new "$ENODIA_STATE"/.endpoint-write-.endpoint-bypass-s1[0-3].*.new "$STORE_EP".*.new "${STORE_EP_SLOT_PREFIX}"[2-9].*.new "${STORE_EP_SLOT_PREFIX}"1[0-3].*.new; do
        [ -f "$_epc_file" ] && [ ! -L "$_epc_file" ] || continue
        _epc_base=${_epc_file%.new}; _epc_pid=${_epc_base##*.}
        case "$_epc_pid" in ''|*[!0-9]*|0) continue ;; esac
        case "${_epc_base%.*}" in
            "$ENODIA_STATE/.endpoint-write-.endpoint-bypass"|"$ENODIA_STATE/".endpoint-write-.endpoint-bypass-s[2-9]|"$ENODIA_STATE/".endpoint-write-.endpoint-bypass-s1[0-3]|"$STORE_EP"|"${STORE_EP_SLOT_PREFIX}"[2-9]|"${STORE_EP_SLOT_PREFIX}"1[0-3]) ;;
            *) continue ;;
        esac
        kill -0 "$_epc_pid" 2>/dev/null || rm -f "$_epc_file"
    done
}
endpoint_text() {   # current IPv4 rows, owner key, held exclusions during startup, dial names
    [ -n "$1$3" ] || return 0
    [ -z "$1" ] || printf '%s\n' "$1" || return 1
    [ -z "$2" ] || printf 'key=%s\n' "$2" || return 1
    [ -z "$3" ] || printf '%s\n' "$3" || return 1
    while IFS= read -r _ept_host; do
        case "$_ept_host" in ''|*[!A-Za-z0-9._-]*) continue ;; esac
        case "$_ept_host" in *[!0-9.]*) ;; *) continue ;; esac
        printf 'host=%s\n' "$_ept_host" || return 1
    done <<EOF
$4
EOF
}
endpoint_set() { endpoint_replace "$STORE_EP" "$@"; }

# Slots publish through the same store transaction and derived chain as main.
STORE_EP_SLOT_PREFIX="$ENODIA_STATE/.endpoint-bypass-s"
# User destination rules have their own ownership; endpoint rules cannot be
# removed by a user edit, even when their address is the same.
dst_user_gone() { rule_del_dst "$1"; }

endpoint_slot_set() {
    case "$1" in [2-9]|1[0-3]) ;; *) return 1 ;; esac
    _ep_slot=$1; shift
    endpoint_replace "${STORE_EP_SLOT_PREFIX}$_ep_slot" "$@"
}

endpoint_mv() {   # metadata only; the rename caller moves road intent separately
    lbl_cfg_key "$1" && lbl_cfg_key "$2" || return 1
    for _epm in "$STORE_EP" "${STORE_EP_SLOT_PREFIX}"[2-9] "${STORE_EP_SLOT_PREFIX}"1[0-3]; do
        grep -qxF "key=$1" "$_epm" 2>/dev/null || continue
        lbl_commit_out_as "$ENODIA_STATE/.endpoint-write-${_epm##*/}.$$.new" "$_epm" \
            sed "s|^key=.*|key=$2|" "$_epm" || return 1
    done
    return 0
}

# --- VPN_FORCE: «целиком через VPN» (см. шапку про force) -------------------
# chain VPN_FORCE: создать (если нет) и подцепить в PREROUTING. Только PREROUTING:
# трафик самого роутера (OUTPUT — handshake к endpoint, DNS к VPS) в туннель заворачивать
# нельзя, будет петля. Позицию (ниже VPN_EXCLUDE) назначает ensure_prerouting_order.
ensure_force_chain() {
    iptables -t mangle -L "$FORCE_CHAIN" -n >/dev/null 2>&1 || \
        iptables -t mangle -N "$FORCE_CHAIN" || return 1
    ensure_prerouting_order "$FORCE_CHAIN"
}

# Есть ли вообще что форсить в VPN? Если нет — VPN_FORCE не вешаем вовсе, чтобы
# у тех, кто полным туннелем не пользуется, набор правил остался прежним (split).
force_active() {
    [ -f "$FULLTUNNEL_FLAG" ]   && return 0
    [ -s "$STORE_FORCE_IPS" ]   && return 0
    [ -s "$STORE_FORCE_IFS" ]   && return 0
    [ -f "$STORE_FORCE_GUEST" ] && return 0
    return 1
}

# Доп-выходы, чья МАРКА реально работает: включённые и НЕ zapret (тот десинкает по адресам
# НАЗНАЧЕНИЯ и марку не разбирает — `ip rule` под 0xN для него не создаётся). Печатает « 2 3 »,
# рамочные пробелы — чтобы проверять принадлежность через case.
# ОДИН источник на обе семьи правил по источнику: «устройство целиком» (rebuild_force) и «адреса
# устройства» (rebuild_dev). Разъехавшись, эти два списка дали бы «здесь выход учли, а здесь
# молча напрямую» — самый дорогой вид расхождения, он не виден в панели вообще.
main_vpn_off() { [ -f "$ENODIA_STATE/.vpn-off" ]; }

# The same selector pair serves publication and the read-only keeper wiring check.
vpn_policy_check() {
    if [ "${IPT_REPORT_TABLE:-}" = mangle ]; then ipt_have mangle "$@"
    else iptables -t mangle -C "$@" 2>/dev/null; fi
}
vpn_mark_pair() {
    _vmp_chain=$1 _vmp_mark=$2; shift 2
    if [ "$VPN_POLICY_OP" = -C ]; then
        { [ "${_vmp_jump_later:-}" = apply ] || vpn_policy_check PREROUTING -j "$_vmp_chain"; } &&
            vpn_policy_check "$_vmp_chain" "$@" -j MARK --set-mark "$_vmp_mark$PBR_SUFFIX" &&
            vpn_policy_check "$_vmp_chain" "$@" -j ACCEPT
        return $?
    fi
    bp_changed_by iptables -t mangle "$VPN_POLICY_OP" "$_vmp_chain" "$@" -j MARK --set-mark "$_vmp_mark$PBR_SUFFIX" 2>/dev/null &&
        bp_changed_by iptables -t mangle "$VPN_POLICY_OP" "$_vmp_chain" "$@" -j ACCEPT 2>/dev/null
}
VPN_POLICY_OP=-A
mark_slots() {
    [ -f "$ENODIA_DIR/slots.sh" ] || { printf ' '; return 0; }
    printf ' %s' "$(sh "$ENODIA_DIR/slots.sh" list-admitted 2>/dev/null | awk -F"$TAB" '$2!="zapret"{print $1}' | tr '\n' ' ')"
}
slot_check_list() {
    command -v ipt_report_input >/dev/null && ipt_report_input mangle || return 3
    VPN_POLICY_OP=-C
    _bp_slots=$1; shift
    _bp_sets=$(tr '\n' ' ' <&3) || return 3
    _bp_ports=$(port_rules_in_order "$STORE_PORTS") || _bp_ports=$(port_rules_in_order "$STORE_PORTS") || return 3
    _bp_devices=
    if [ -f "$ENODIA_DIR/groups.sh" ]; then
        _bp_devices=$(sh "$ENODIA_DIR/groups.sh" dev-rules) || _bp_devices=$(sh "$ENODIA_DIR/groups.sh" dev-rules) || return 3
    fi
    for _bp_id do
        case "$_bp_id" in [2-9]|1[0-3]) ;; *) continue ;; esac
        _bp_rc=0
        { rebuild_force "$_bp_id" && rebuild_ports "$_bp_id" && rebuild_dev "$_bp_id"; } >/dev/null || _bp_rc=1
        printf '%s %s\n' "$_bp_id" "$_bp_rc"
    done
}

# Пересобрать VPN_FORCE из хранилища (идемпотентно: flush + заново в нужном
# порядке). Порядок ВНУТРИ цепочки важен: сперва вывести локалку (RETURN), затем
# точечный force (устройства/iface/guest), и в самом конце — глобальный catch-all.
#
# КАЖДЫЙ MARK здесь идёт В ПАРЕ С ACCEPT — ровно как в rebuild_dev/rebuild_keep/port_rule_add
# (ревью 04.08.2026: эта цепочка была ЕДИНСТВЕННОЙ с голым MARK). Две причины, обе молчаливые:
#   * VPN_FORCE стоит ПОСЛЕДНЕЙ в порядке цепочек, а ниже неё идёт базовый цикл mark-core
#     (`enodia_list iplist_set grp_vpn enodia_ip_vpn geo_vpn` → MARK 0x1). Без ACCEPT марка ДОП-ВЫХОДА
#     (0x2..0xd) переписывается на 0x1 ровно для тех адресов, ради которых выход и заводили
#     (iplist_set = тысячи подсетей заблок-сервисов) ⇒ «устройство целиком в выход №N» едет
#     ОСНОВНЫМ туннелем: правило в цепочке есть, счётчики растут, эффекта нет;
#   * на роутерах с mipctld/ipt_compiler метку стирает стоковый NFQUEUE (грабля mipctld, от
#     которой ядро закрыто парой MARK+ACCEPT выше инспекции, а эта цепочка не была).
# ЦЕНА ACCEPT, честно: он обрывает обход mangle ⇒ трафик выходит из-под стоковых цепочек Xiaomi
# (родконтроль/QoS/антивирус). Для точечных правил это плевок, для catch-all `full-tunnel` — весь
# форвард дома. Пару ставим и там СОЗНАТЕЛЬНО: (1) четыре соседние цепочки (PORTS/DEV/KEEP/EXCLUDE)
# уже так работают — исключение только запутывало бы; (2) при «весь дом в VPN» инспекция Xiaomi
# всё равно смотрит на трафик, который целиком уезжает в туннель; (3) без ACCEPT режим на таких
# роутерах молча вырождается в «в VPN идут только заблокированные» — то есть НЕ делает обещанного.
rebuild_force() {
    if [ "$VPN_POLICY_OP" = -C ]; then :
    elif ! force_active; then
        # ничего не форсим — снять jump и очистить, вернуть чистый split
        bp_changed_by iptables -t mangle -D PREROUTING -j "$FORCE_CHAIN" 2>/dev/null
        bp_flush_chain "$FORCE_CHAIN" 2>/dev/null
        echo "[apply-bypass] force(в VPN): выключено (раздельный режим)"
        return 0
    else
        ensure_force_chain || return 1
        bp_flush_chain "$FORCE_CHAIN" || return 1
    # 1) локалку/служебное — наружу из цепочки (остаётся в прямом/локальном пути)
    for net in $LOCAL_NETS; do
        bp_changed_by iptables -t mangle -A "$FORCE_CHAIN" -d "$net" -j RETURN || return 1
    done
        bp_changed_by iptables -t mangle -A "$FORCE_CHAIN" -d 255.255.255.255 -j RETURN || return 1
    fi
    n_fip=0; n_fif=0; fg=off; ft=off; _force_status=0
    # 2) устройства (источник) целиком в VPN — основным туннелем (0x1) либо ДОП-ВЫХОДОМ (0xN).
    # Марку слота дальше обслуживает mark-core (`ip rule fwmark 0xN -> table 100N`, fallback-aware) —
    # своего PBR тут не заводим. ГЕЙТ по ВКЛЮЧЁННЫМ выходам — зеркало groups.sh: выход выключен или
    # удалён ⇒ падаем на ОСНОВНОЙ туннель, а не на «марка есть, ip rule нет» = молча НАПРЯМУЮ.
    # Для порт-правила такой fail-open принят сознательно (там правило узкое), но «весь ноутбук
    # незаметно вышел мимо VPN» — совсем другая цена ошибки.
    # ZAPRET-выход в этот список НЕ входит (поймано на железе 03.08): он единственный работает
    # БЕЗ марки — ACCEPT + scoped NFQUEUE по своим сетам, т.е. по адресу НАЗНАЧЕНИЯ. `ip rule`
    # под 0xN для него не создаётся, поэтому «устройство целиком через zapret-выход» уехало бы
    # напрямую и БЕЗ десинка — то есть тише и хуже, чем основной туннель. Гейт держим и здесь,
    # а не только в панели: движок обязан быть безопасен и из CLI.
    [ "$VPN_POLICY_OP" != -C ] || [ -s "$STORE_FORCE_IPS" ] || return 0   # a check looks at devices only: none listed, nothing to ask
    _en_slots=${_bp_slots-$(mark_slots)}
    _fdown=""
    if [ -f "$STORE_FORCE_IPS" ]; then
        while IFS="$TAB" read -r ip fslot; do
            [ -n "$ip" ] || continue
            [ -z "${_bp_slots+x}" ] || [ "$fslot" = "s$1" ] || continue
            # В iptables уходит подстановка (зеркало rebuild_keep/rebuild_dev): битая строка
            # хранилища не должна ни ронять сборку цепочки, ни утаскивать в правило мусор.
            echo "$ip" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || continue
            _fmk=$FWMARK
            case "$fslot" in
                s[2-9]|s1[0-3])
                    case "$_en_slots" in
                        *" ${fslot#s} "*) slot_map "${fslot#s}" || return 1; _fmk=$SM_MARK ;;
                        *) _fdown="$_fdown $ip->$fslot" ;;
                    esac ;;
            esac
            if [ "$_fmk" = "$FWMARK" ] && main_vpn_off; then continue; fi
            if [ "$VPN_POLICY_OP" = -C ] && [ -n "$1" ] && [ "$_fmk" != "$(slot_mark "$1")" ]; then continue; fi
            vpn_mark_pair "$FORCE_CHAIN" "$_fmk" -s "$ip" || {
                [ "$VPN_POLICY_OP" != -C ] || return 1
                _force_status=1
                continue
            }
            n_fip=$((n_fip+1))
        done < "$STORE_FORCE_IPS"
    fi
    # 3) Wi-Fi iface (SSID) целиком в VPN — physdev (wlN живёт в bridge, см.
    #    комментарий про physdev в шапке про bypass-ifaces / vpn-toggle.sh)
    # Строка — имя СЕТИ (см. шапку): раскрываем в живые wlN. Цепочка тут пересобирается с нуля
    # (-F выше), поэтому своего purge не нужно — достаточно миграции хранилища.
    [ "$VPN_POLICY_OP" != -C ] || return 0
    migrate_if_store "$STORE_FORCE_IFS"
    if ! main_vpn_off && [ -f "$STORE_FORCE_IFS" ]; then
        while IFS= read -r iface || [ -n "$iface" ]; do
            [ -n "$iface" ] || continue
            for _ffi in $(wifi_resolve "$iface"); do
                if vpn_mark_pair "$FORCE_CHAIN" "$FWMARK" -m physdev --physdev-in "$_ffi"; then
                    n_fif=$((n_fif+1))
                else _force_status=1; fi
            done
        done < "$STORE_FORCE_IFS"
    fi
    # 4) гостевая целиком в VPN (по источнику-подсети)
    if ! main_vpn_off && [ -f "$STORE_FORCE_GUEST" ]; then
        if vpn_mark_pair "$FORCE_CHAIN" "$FWMARK" -s "$GUEST_SUBNET"; then fg=on; else _force_status=1; fi
    fi
    # 5) ГЛОБАЛЬНО: весь остальной (нелокальный) форвард — в VPN. Должен идти
    #    ПОСЛЕДНИМ, после локалки-RETURN и точечных правил.
    if ! main_vpn_off && [ -f "$FULLTUNNEL_FLAG" ]; then
        vpn_mark_pair "$FORCE_CHAIN" "$FWMARK" || return 1
        ( VPN_POLICY_OP=-C; _vmp_jump_later=$1; vpn_mark_pair "$FORCE_CHAIN" "$FWMARK" ) || return 1
        ft=on
    fi
    echo "[apply-bypass] force(в VPN): ip=$n_fip, iface=$n_fif, guest=$fg, full-tunnel=$ft${_fdown:+, выход выключен (идут основным):$_fdown}"
    return "$_force_status"
}

# Переписать строку устройства в хранилище force: ключ — IP, направление ОДНО (иначе накопились
# бы две строки на один адрес и молча выигрывала бы верхняя). Сравнение по ПЕРВОМУ ПОЛЮ, поэтому
# обе формы строки (`IP` и `IP<TAB>sN`) снимаются одинаково.
force_store_set() {   # $1 = IP, $2 = пусто (основной) | sN
    touch "$STORE_FORCE_IPS"
    lbl_commit_out "$STORE_FORCE_IPS" force_store_text "$1" "$2" 2>/dev/null   # the old line out and the new one in — one write
}
force_store_text() {   # the store without the address's line, then its new line ($2 empty — the main tunnel)
    awk -F"$TAB" -v ip="$1" '$1!=ip' "$STORE_FORCE_IPS" || return 1
    if [ -n "$2" ]; then printf '%s\t%s\n' "$1" "$2"; else printf '%s\n' "$1"; fi
}
force_store_del() {   # $1 = IP (обе формы строки)
    [ -f "$STORE_FORCE_IPS" ] || return 0
    lbl_commit_out "$STORE_FORCE_IPS" awk -F"$TAB" -v ip="$1" '$1!=ip' "$STORE_FORCE_IPS" 2>/dev/null
}

# Сбросить conntrack, чтобы смена режима применилась к УЖЕ установленным
# соединениям сразу (Qualcomm NSS/ECM иначе держит старый маршрут до таймаута).
# Кратко рвёт активные сессии — это норма для
# осознанного переключения режима. Полный flush (не точечный): full-tunnel/iface/
# guest точечно по src не выберешь.
#
# ЗОВУТ ОБЕ СЕМЬИ — и force-*, и вырезы «мимо VPN». Долгое время flush стоял ТОЛЬКО в
# force-* (её писали позже, уже зная про NSS), а add-dst/add-ip/add-if/guest молча его
# не делали → правило в VPN_EXCLUDE появлялось, но трафик к адресу продолжал идти в
# туннель. Доказано на железе 2026-07-15: `add-dst <IP Cloudflare>` → egress остался
# VPS 192.0.2.198; тот же самый набор правил + `conntrack -F` → egress сразу ISP.
# Это и есть жалоба тестера «ip мимо впн — не работают»: пользователь видел правило в
# списке и нулевой эффект. Имя без префикса force_ — функция общая (см. грабли карты проекта:
# после ЛЮБОГО iptables-изменения для УЖЕ установленных соединений conntrack обязателен).
# Сам сброс делает ct-lib.sh (единственный владелец: где-то есть утилита, где-то только ручка
# ускорителя) — здесь остаётся ИМЯ, которым эту причину зовут вырезы и force-семьи.
conntrack_flush() { [ "$defer_peer_flush" = 1 ] || ct_flush; }

# A later refusal must still retire flows affected by successful writes.
bp_changed_by() { "$@" || return; _bp_changed=1; }
bp_flush_chain() {
    [ "${_bp_changed:-0}" = 0 ] || { iptables -t mangle -F "$1"; return; }
    _bpf_rows=$(iptables -t mangle -S "$1" 2>/dev/null)
    iptables -t mangle -F "$1" || return
    case "$_bpf_rows" in *"-A $1 "*) _bp_changed=1 ;; esac
}
bp_flush_changed() {
    [ "${_bp_changed:-0}${_imp_changed:-0}${_ida_changed:-0}" = 000 ] || conntrack_flush
}

# --- правила по портам (VPN_PORTS): разбор хранилища -> iptables --------------------
# Формат строки и семантика — в шапке блока PORTS_CHAIN выше.
ensure_ports_chain() {
    iptables -t mangle -L "$PORTS_CHAIN" -n >/dev/null 2>&1 || \
        iptables -t mangle -N "$PORTS_CHAIN" || return 1
    ensure_prerouting_order "$PORTS_CHAIN"
}

# Поля правила по портам (port_src_ok/port_proto_ok/port_list_ok/port_dir_ok, port_list_norm) — в
# port-lib.sh: их же читают devwatch.sh и cgi-bin/data, копия здесь разошлась бы с ними.
# Адрес НАЗНАЧЕНИЯ правила: одиночный IPv4 либо подсеть. Валидация в ДВИЖКЕ, а не только в CGI
# (зеркало force-add-ip/keep-add-ip/port-add): в iptables и в ipset уходит подстановка, а мусор,
# записанный в хранилище, потом молча выпадал бы из каждой пересборки — правило видно, эффекта нет.
# …и ЗНАЧЕНИЯ: октет ≤ 255, маска 1..32 (/0 ipset не хранит: строка стояла в списке «через VPN» и не делала ничего), БЕЗ ведущего нуля — ipset и iptables читают октет как восьмеричный (`012.0.0.0/8` вставал
# как 10.0.0.0/8, а панель показывала 012…; ревью s.113 — тот же класс, что lists-lib.sh::cidr4_ok)
dst_ok()        { line_fits "$1" '^([0-9]{1,3}\.){3}[0-9]{1,3}(/[0-9]{1,2})?$' &&
                  echo "$1" | awk -F'[./]' '{ for (i = 1; i <= NF; i++) if ($i ~ /^0[0-9]/) exit 1
                                             if ($1 > 255 || $2 > 255 || $3 > 255 || $4 > 255 || (NF > 4 && ($5 < 1 || $5 > 32))) exit 1 }'; }
# Одно правило: $1 src, $2 proto (уже развёрнут в udp|tcp), $3 спецификация порта
# (`all` = без --dport), $4 марка (пусто = только ACCEPT, т.е. напрямую; слово `block` =
# не выпускать вовсе — с шестнадцатеричной маркой `0x…` оно не спутается).
port_rule_add() {
    _s=""; [ "$1" = any ] || _s="-s $1"
    if [ "${IPT_REPORT_TABLE:-}" = mangle ] && [ "${3%-*}" = "${3#*-}" ]; then set -- "$1" "$2" "${3%-*}" "$4"; fi
    _d=""; [ "$3" = all ] || _d="--dport $(echo "$3" | tr '-' ':')"
    # Блокировка — терминальный DROP вместо пары MARK+ACCEPT (почему DROP, а не REJECT —
    # в шапке блока PORTS_CHAIN). Локалка и трафик к самому роутеру сюда не доходят:
    # их выводят RETURN-преамбула цепочки и reply-guard выше неё.
    if [ "$4" = block ]; then
        # shellcheck disable=SC2086 # $_s/$_d намеренно разбиваются на аргументы
        bp_changed_by iptables -t mangle -A "$PORTS_CHAIN" $_s -p "$2" $_d -j DROP 2>/dev/null || return 1
        return 0
    fi
    # dir=vpn/sN: MARK и СРАЗУ ACCEPT — пара обязательна (ACCEPT обрывает mangle до
    # miwifi/NFQUEUE, который иначе стёр бы метку; грабля mipctld, см. mark-core.sh).
    if [ -n "$4" ]; then
        # shellcheck disable=SC2086 # $_s/$_d намеренно разбиваются на аргументы
        vpn_mark_pair "$PORTS_CHAIN" "$4" $_s -p "$2" $_d
        return $?
    fi
    bp_changed_by iptables -t mangle -A "$PORTS_CHAIN" $_s -p "$2" $_d -j ACCEPT 2>/dev/null || return 1
    return 0
}

# Пересобрать VPN_PORTS из хранилища (идемпотентно: flush + заново, как rebuild_force).
rebuild_ports() {
    if [ ! -s "$STORE_PORTS" ]; then
        [ "$VPN_POLICY_OP" != -C ] || return 0
        # нет правил — снять jump и очистить: у тех, кто портами не пользуется,
        # набор правил остаётся ровно прежним (тот же приём, что в rebuild_force)
        bp_changed_by iptables -t mangle -D PREROUTING -j "$PORTS_CHAIN" 2>/dev/null
        bp_flush_chain "$PORTS_CHAIN" 2>/dev/null
        echo "[apply-bypass] порт-правила: нет"
        return 0
    fi
    # Без разборщика строк цепочку НЕ трогаем: сброс с пустой пересборкой снял бы все правила по портам молча.
    if ! command -v port_rules_in_order >/dev/null 2>&1; then
        echo "[apply-bypass] порт-правила: нет port-lib.sh — прежняя цепочка оставлена"
        return 1
    fi
    if [ "$VPN_POLICY_OP" != -C ]; then
        ensure_ports_chain || return 1
        bp_flush_chain "$PORTS_CHAIN" || return 1
    # локалку — наружу из цепочки (иначе «весь UDP в VPN» утащит туда LAN-LAN:
    # SSDP/mDNS/игры по локальной сети). Трафик к самому роутеру (DNS 53/udp)
    # выводит reply-guard, он стоит ВЫШЕ этой цепочки.
    for _net in $LOCAL_NETS; do
        bp_changed_by iptables -t mangle -A "$PORTS_CHAIN" -d "$_net" -j RETURN
    done
        bp_changed_by iptables -t mangle -A "$PORTS_CHAIN" -d 255.255.255.255 -j RETURN
    fi
    _n=0; _tab=$(printf '\t')
    # Строки — в ПОРЯДКЕ ЦЕПОЧКИ и только действующие (port-lib.sh::port_rules_in_order): сперва правила
    # устройств, потом всего роутера. Тот же порядок и тот же фильтр читает devwatch.sh::load_port_rules
    # («что победит» и строки «Что запрашивает») — потому он и живёт в одном месте.
    # Цикл по here-doc (не пайп) — в текущем шелле, счётчик не теряется. Оборотная сторона:
    # переменные цикла ЖИВУТ в шелле вызывающего и на EOF обнуляются последним read. Поэтому
    # имена намеренно СВОИ (_l*): совпади они с $_src/$_dir из ветки port-add — та печатала бы
    # пустое «порт-правило:  udp 443 -> », а точечный conntrack по IP выродился бы в общий flush.
    _lrows=${_bp_ports-$(port_rules_in_order "$STORE_PORTS")}
    _l_slots=''
    if main_vpn_off; then _l_slots=${_bp_slots-$(mark_slots)}; fi
    while IFS="$_tab" read -r _lsrc _lpro _lpts _ldir; do
        [ -n "$_ldir" ] || continue
        case "$_ldir" in
            vpn)      _mk=$FWMARK ;;
            s[2-9]|s1[0-3]) slot_map "${_ldir#s}" || return 1; _mk=$SM_MARK ;;  # марка доп-выхода; ip rule под неё ставит mark-core
            block)    _mk=block ;;           # не выпускать вовсе — DROP вместо MARK+ACCEPT
            *)        _mk="" ;;              # direct — без метки, main-таблица
        esac
        if main_vpn_off; then
            case "$_ldir" in
                vpn) continue ;;
                s[2-9]|s1[0-3]) case "$_l_slots" in *" ${_ldir#s} "*) ;; *) continue ;; esac ;;
            esac
        fi
        if [ "$VPN_POLICY_OP" = -C ]; then
            case "$_ldir" in s[2-9]|s1[0-3]) [ -z "$1" ] || [ "$_ldir" = "s$1" ] || continue ;; *) continue ;; esac
        fi
        case "$_lpro" in both) _prl="udp tcp" ;; *) _prl="$_lpro" ;; esac
        for _pr in $_prl; do
            for _pt in $(echo "$_lpts" | tr ',' ' '); do
                if port_rule_add "$_lsrc" "$_pr" "$_pt" "$_mk"; then _n=$((_n+1))
                elif [ "$VPN_POLICY_OP" = -C ]; then return 1; fi
            done
        done
    done <<EOF_PORTS
$_lrows
EOF_PORTS
    echo "[apply-bypass] порт-правила: $_n"
}

# --- исключения из «мимо VPN» (VPN_KEEP): хранилище -> iptables ---------------------
# Семантика и выбор сетов — в шапке блока KEEP_CHAIN выше.
ensure_keep_chain() {
    iptables -t mangle -L "$KEEP_CHAIN" -n >/dev/null 2>&1 || \
        iptables -t mangle -N "$KEEP_CHAIN" || return 1
    ensure_prerouting_order "$KEEP_CHAIN"
}

# Пересобрать VPN_KEEP из хранилища (идемпотентно: flush + заново, как rebuild_ports).
# Пустое хранилище ⇒ цепочки нет вовсе: у того, кто тумблером не пользуется, набор правил
# остаётся БАЙТ-В-БАЙТ прежним (тот же приём, что в rebuild_force/rebuild_ports).
rebuild_keep() {
    if main_vpn_off; then
        bp_changed_by iptables -t mangle -D PREROUTING -j "$KEEP_CHAIN" 2>/dev/null
        bp_flush_chain "$KEEP_CHAIN" 2>/dev/null
        return 0
    fi
    if [ ! -s "$STORE_KEEP" ]; then
        bp_changed_by iptables -t mangle -D PREROUTING -j "$KEEP_CHAIN" 2>/dev/null
        bp_flush_chain "$KEEP_CHAIN" 2>/dev/null
        echo "[apply-bypass] исключения из «мимо VPN»: нет"
        return 0
    fi
    ensure_keep_chain || return 1
    bp_flush_chain "$KEEP_CHAIN" || return 1
    _kn=0; _kskip=""
    while IFS= read -r _kip; do
        [ -n "$_kip" ] || continue
        echo "$_kip" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || continue   # в iptables уходит подстановка
        # Устройство, снятое с «мимо VPN», в этой цепочке не нужно: там оно и так метится
        # общим ядром, а лишняя пара правил только путала бы диагностику.
        grep -qxF "$_kip" "$STORE_IPS" 2>/dev/null || continue
        for _ks in $KEEP_SETS; do
            ipset list -n 2>/dev/null | grep -qx "$_ks" || { case "$_kskip" in *" $_ks"*) ;; *) _kskip="$_kskip $_ks" ;; esac; continue; }
            bp_changed_by iptables -t mangle -A "$KEEP_CHAIN" -s "$_kip" -m set --match-set "$_ks" dst -j MARK --set-mark $FWMARK$PBR_SUFFIX 2>/dev/null || continue
            bp_changed_by iptables -t mangle -A "$KEEP_CHAIN" -s "$_kip" -m set --match-set "$_ks" dst -j ACCEPT 2>/dev/null
            _kn=$((_kn+1))
        done
    done < "$STORE_KEEP"
    # «Сет ещё не создан» — норма на буте (см. шапку): сообщаем, но не ругаемся.
    echo "[apply-bypass] исключения из «мимо VPN»: правил $_kn${_kskip:+, сетов ещё нет:$_kskip}"
}

# The device switch owns this source only. Other KEEP rules need no rebuild.
drop_device_keep() {
    grep -qxF "$1" "$STORE_KEEP" 2>/dev/null || return 0
    _bdk_rows=$(iptables -t mangle -S "$KEEP_CHAIN" 2>/dev/null) || [ "$?" = 1 ] || return 1
    _bdk_delete=$(printf '%s\n' "$_bdk_rows" |
        awk -v ip="$1" '$1=="-A" && $3=="-s" && ($4==ip || $4==ip "/32") {$1="-D"; print}') || return 1
    [ -z "$_bdk_delete" ] || bp_changed_by ipt_mangle_commit "$_bdk_delete" || return 1
    store_del "$STORE_KEEP" "$1"
}

# --- устройство целиком в десинк: хранилище -> ACCEPT + NFQUEUE по источнику ---------
# Семантика и разделение владельцев — в шапке блока STORE_DESYNC выше.
# Идемпотентно и СВЕРКОЙ, а не «снести и налить»: сперва снимаем проводку устройств, которых в
# хранилище больше нет (истина про правила — mangle, `zapret.sh src-list`), потом дописываем свои.
# Перестраивать всё целиком было бы дороже и заметнее: снятие NFQUEUE у живого устройства рвёт
# ему текущие сессии, а на буте нас зовут раньше, чем поднимется несущая.
rebuild_desync() {
    [ ! -f "$ENODIA_STATE/.vpn-deactivated" ] || return 0
    [ -f "$ZAPRET_SH" ] || { [ -s "$STORE_DESYNC" ] && echo "[apply-bypass] десинк устройств: нет zapret.sh — пропуск"; return 0; }
    _dsremove_fail=0
    _wired=$(sh "$ZAPRET_SH" src-list 2>/dev/null)
    for _old in $_wired; do
        # A stored own address is no longer a source-device owner, even if the old wiring still stands after an upgrade.
        if ! ip_is_self "$_old" && grep -qxF "$_old" "$STORE_DESYNC" 2>/dev/null; then continue; fi
        desync_unwire "$_old" || { _dsremove_fail=1; continue; }
        # Снять и ВТОРУЮ половину режима — ACCEPT «идти напрямую». Ловушка (поймана на железе
        # 04.08.2026 первым же прогоном): без этого устройство оставалось выведенным из туннеля,
        # но уже без десинка — то есть тихо получало ХУДШИЙ из режимов, которого никто не просил.
        # Гард по .bypass-ips обязателен: тот же ACCEPT может принадлежать режиму «мимо VPN».
        if ip_is_self "$_old"; then rule_drop_self_ip "$_old" || _dsremove_fail=1
        else grep -qxF "$_old" "$STORE_IPS" 2>/dev/null || rule_del_ip "$_old"; fi
    done
    [ -s "$STORE_DESYNC" ] || { echo "[apply-bypass] десинк устройств: нет зарегистрированных"; return "$_dsremove_fail"; }
    _dsn=0; _dsfail=""; _dsself=""
    while IFS= read -r _dsip; do
        [ -n "$_dsip" ] || continue
        echo "$_dsip" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || continue   # в iptables уходит подстановка
        # The router's own address: neither half (src_not_self above has the why) — and said apart, not as «нет nfqws?».
        if ip_is_self "$_dsip"; then
            rule_drop_self_ip "$_dsip" || _dsremove_fail=1
            _dsself="$_dsself $_dsip"; continue
        fi
        # Прямой путь — тем же кирпичом, что «мимо VPN» (цепочка VPN_EXCLUDE): десинк имеет смысл
        # ТОЛЬКО вне туннеля. Идемпотентен, второй раз ничего не добавит.
        rule_add_ip "$_dsip"
        if ENODIA_BYPASS_DESYNC=1 sh "$ZAPRET_SH" src-wire "$_dsip" >/dev/null 2>&1; then _dsn=$((_dsn+1))
        else _dsfail="$_dsfail $_dsip"; fi
    done < "$STORE_DESYNC"
    # Провал src-wire = нет бинаря nfqws (или ядро не приняло NFQUEUE). Устройство при этом идёт
    # НАПРЯМУЮ, но без десинка — молчать об этом нельзя: в панели режим виден, а эффекта нет.
    echo "[apply-bypass] десинк устройств: $_dsn${_dsfail:+, БЕЗ десинка (нет nfqws?):$_dsfail}${_dsself:+, не ставлю (адрес самого роутера):$_dsself}"
    return "$_dsremove_fail"
}
# Refusal (including a busy source transaction) must precede persist/direct-path edits.
desync_unwire() {
    if [ -f "$ZAPRET_SH" ] && ! sh "$ZAPRET_SH" src-unwire "$1" >/dev/null 2>&1; then
        echo "[apply-bypass] не удалось снять десинк устройства $1 — повторите после завершения текущей операции" >&2
        return 1
    fi
    return 0
}
# Снять «в десинк» с адреса, если он там был (зовут противоположные вербы: режим устройства ОДИН).
desync_drop() {   # $1 = IP
    [ -s "$STORE_DESYNC" ] || return 0
    grep -qxF "$1" "$STORE_DESYNC" 2>/dev/null || return 0
    desync_unwire "$1" || return 1
    store_del "$STORE_DESYNC" "$1"
}

device_mode_refused() {
    bp_flush_changed
    echo "не применено, повторите"
    exit 1
}

# Keep only this device's old rows in memory. Leave the old path in place
# until the replacement is wired, and put the rows back before replaying it.
device_ip_switch() {   # bypass|force, IP, optional force exit
    _dis_force=
    if [ -f "$STORE_FORCE_IPS" ]; then
        _dis_force=$(awk -F"$TAB" -v ip="$2" '$1==ip {print; exit}' "$STORE_FORCE_IPS") || device_mode_refused
    fi
    _dis_bypass=; _dis_desync=; _dis_keep=; _dis_unwire=
    if grep -qxF "$2" "$STORE_IPS" 2>/dev/null; then _dis_bypass=1; fi
    if grep -qxF "$2" "$STORE_DESYNC" 2>/dev/null; then _dis_desync=1; fi
    case "$1" in
        bypass)
            ensure_chain || device_mode_refused
            if rule_add_ip "$2" && store_add "$STORE_IPS" "$2" &&
               { [ -z "$_dis_force" ] || { force_store_del "$2" && rebuild_force >/dev/null; }; } &&
               { _dis_unwire=1; desync_drop "$2"; }; then return 0; fi ;;
        force)
            force_store_set "$2" "$3" || device_mode_refused
            if rebuild_force && store_del "$STORE_IPS" "$2" &&
               ipt_delete_all mangle "$EXCLUDE_CHAIN" -s "$2" -j ACCEPT &&
               { if grep -qxF "$2" "$STORE_KEEP" 2>/dev/null; then _dis_keep=1; fi; drop_device_keep "$2"; } &&
               { _dis_unwire=1; desync_drop "$2"; }; then return 0; fi ;;
    esac

    if [ -n "$_dis_bypass" ]; then store_add "$STORE_IPS" "$2"
    else store_del "$STORE_IPS" "$2"; fi
    # A legacy overlapping row never took precedence over the direct path.
    if [ -n "$_dis_force" ] && [ -z "$_dis_bypass$_dis_desync" ]; then
        _dis_slot=${_dis_force#"$2"}
        force_store_set "$2" "${_dis_slot#"$TAB"}"
    else force_store_del "$2"; fi
    if [ "$1" = force ] || [ -n "$_dis_force" ]; then rebuild_force >/dev/null; fi
    if [ -n "$_dis_bypass$_dis_desync" ]; then rule_add_ip "$2"
    else ipt_delete_all mangle "$EXCLUDE_CHAIN" -s "$2" -j ACCEPT; fi
    if [ -n "$_dis_keep" ]; then store_add "$STORE_KEEP" "$2"; rebuild_keep >/dev/null; fi
    if [ -n "$_dis_unwire" ] && [ -n "$_dis_desync" ] && [ -f "$ZAPRET_SH" ]; then
        ENODIA_BYPASS_DESYNC=1 sh "$ZAPRET_SH" src-wire "$2" >/dev/null 2>&1
    fi
    device_mode_refused
}

# --- правила устройства по адресам назначения (VPN_DEV): groups.sh -> iptables -------
# Семантика, порядок и гейт выхода — в шапке блока DEV_CHAIN выше.
ensure_dev_chain() {
    iptables -t mangle -L "$DEV_CHAIN" -n >/dev/null 2>&1 || \
        iptables -t mangle -N "$DEV_CHAIN" || return 1
    ensure_prerouting_order "$DEV_CHAIN"
}

# Пересобрать VPN_DEV (идемпотентно: flush + заново, как rebuild_ports/rebuild_keep).
# Источник — `groups.sh dev-rules`: реестр правил ведёт ОН, мы держим цепочку. Пусто ⇒ цепочки нет
# вовсе: у того, кто правилами устройства не пользуется, набор правил БАЙТ-В-БАЙТ прежний.
rebuild_dev() {
    _drules=
    if [ "${IPT_REPORT_TABLE:-}" = mangle ]; then _drules=$_bp_devices
    elif [ -f "$ENODIA_DIR/groups.sh" ]; then
        _drules=$(sh "$ENODIA_DIR/groups.sh" dev-rules 2>/dev/null) || return 1
    elif [ "$1" = strict ]; then return 1; fi
    if [ -z "$_drules" ]; then
        [ "$VPN_POLICY_OP" != -C ] || return 0
        bp_changed_by iptables -t mangle -D PREROUTING -j "$DEV_CHAIN" 2>/dev/null
        bp_flush_chain "$DEV_CHAIN" 2>/dev/null || ! iptables -t mangle -L "$DEV_CHAIN" -n >/dev/null 2>&1 || return 1
        echo "[apply-bypass] правила устройств (адреса): нет"
        return 0
    fi
    if [ "$VPN_POLICY_OP" != -C ]; then
        ensure_dev_chain || return 1
        bp_flush_chain "$DEV_CHAIN" || return 1
    # Локалку — наружу из цепочки: правило «эти адреса блокировать» не должно задевать связь
    # внутри LAN, а «в VPN» — утаскивать её в туннель (зеркало преамбулы VPN_PORTS/VPN_FORCE).
    # Трафик к САМОМУ роутеру выводит reply-guard, он стоит выше.
    for _net in $LOCAL_NETS; do
        bp_changed_by iptables -t mangle -A "$DEV_CHAIN" -d "$_net" -j RETURN || return 1
    done
        bp_changed_by iptables -t mangle -A "$DEV_CHAIN" -d 255.255.255.255 -j RETURN || return 1
    fi
    _dn=0; _dskip=""; _ddown=""; _dfail=0
    _dev_sets=" ${_bp_sets-$(ipset list -n 2>/dev/null | tr '\n' ' ')} "
    _dev_own=" "; _dev_clients=" "
    _en_slots=${_bp_slots-$(mark_slots)}
    # `done < файл` (не пайп): цикл в текущем шелле, счётчики не теряются. Имена переменных СВОИ
    # (_d*), чтобы не затирать переменные вызывающей ветки (грабля из rebuild_ports).
    while IFS="$TAB" read -r _dip _dset _ddir _dslot; do
        [ -n "$_dset" ] || continue
        [ -z "${_bp_slots+x}" ] || [ "$_ddir:$_dslot" = "vpn:$1" ] || continue
        echo "$_dip" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || continue   # в iptables уходит подстановка
        # Сет создаёт groups.sh; на буте мы бежим РАНЬШЕ него (ipset живёт в RAM) — тогда молча
        # пропускаем, а полную сборку зовёт он сам сразу после наполнения (dev_wire → dev-rebind).
        case "$_dev_sets" in *" $_dset "*) ;; *)
            if [ -n "${_bp_slots+x}" ] && ! ip_is_self "$_dip"; then return 1; fi
            _dskip="$_dskip $_dset"; continue ;; esac
        # A restore can bring this router's own address. Probe once per source.
        case "$_dev_own" in *" $_dip "*) continue ;; esac
        case "$_dev_clients" in *" $_dip "*) ;; *)
            if ip_is_self "$_dip"; then _dev_own="$_dev_own$_dip "; continue; fi
            _dev_clients="$_dev_clients$_dip " ;;
        esac
        case "$_ddir" in
            vpn)
                # Марка доп-выхода — только если выход включён и не zapret; иначе ОСНОВНОЙ туннель
                # (зеркало rebuild_force: «марка есть, ip rule нет» = молча напрямую — не наш выбор).
                _dmk=$FWMARK
                case "$_dslot" in
                    [2-9]|1[0-3]) case "$_en_slots" in
                               *" $_dslot "*) slot_map "$_dslot" || return 1; _dmk=$SM_MARK ;;
                               *) _ddown="$_ddown $_dip->s$_dslot" ;;
                           esac ;;
                esac
                # MARK и СРАЗУ ACCEPT — пара обязательна (ACCEPT обрывает mangle до miwifi/NFQUEUE,
                # который иначе стёр бы метку; грабля mipctld, см. mark-core.sh).
                if [ "$_dmk" = "$FWMARK" ] && main_vpn_off; then continue; fi
                if [ "$VPN_POLICY_OP" = -C ] && { [ "$_dmk" = "$FWMARK" ] || { [ -n "$1" ] && [ "$_dmk" != "$(slot_mark "$1")" ]; }; }; then continue; fi
                vpn_mark_pair "$DEV_CHAIN" "$_dmk" -s "$_dip" -m set --match-set "$_dset" dst ||
                    { _dfail=1; continue; } ;;
            bypass)
                [ "$VPN_POLICY_OP" != -C ] || continue
                bp_changed_by iptables -t mangle -A "$DEV_CHAIN" -s "$_dip" -m set --match-set "$_dset" dst -j ACCEPT 2>/dev/null || { _dfail=1; continue; } ;;
            block)
                [ "$VPN_POLICY_OP" != -C ] || continue
                bp_changed_by iptables -t mangle -A "$DEV_CHAIN" -s "$_dip" -m set --match-set "$_dset" dst -j DROP 2>/dev/null || { _dfail=1; continue; } ;;
            *)  continue ;;
        esac
        _dn=$((_dn+1))
    done <<EOF_DEV
$_drules
EOF_DEV
    echo "[apply-bypass] правила устройств (адреса): $_dn${_dskip:+, сетов ещё нет:$_dskip}${_ddown:+, выход выключен (идут основным):$_ddown}"
    [ "$_dfail" = 0 ] && { [ "$1" != strict ] || [ -z "$_dskip" ]; }
}

# Сброс conntrack после правки: точечно по источнику (не рвём сессии всей сети),
# для `any` — общий flush. Без этого NSS/ECM держит старый маршрут (см. conntrack_flush).
ports_conntrack() {
    case "$1" in
        ""|any) conntrack_flush ;;
        *)      ct_flush_src "$1" ;;
    esac
}

# Снять строку из хранилища по КЛЮЧУ (src+proto+ports): направление в ключ не входит —
# у одного и того же набора портов оно ровно одно, повторный add его ПЕРЕПИСЫВАЕТ
# (иначе накопились бы два противоположных правила). Порты сверяем НОРМАЛИЗОВАННЫМИ (port-lib.sh):
# строку из бэкапа «443, 80» или «0443» панель показывает и снимает в нормализованной форме — сверка
# фиксированной строкой такую не находила, и строка оставалась навсегда (ревью пачки 3, круг 2).
# Остальное в строке не трогаем: поля сверяются как есть, а мусор снимается тем ключом, каким его показали.
ports_store_del() {   # $1 src, $2 proto, $3 ports (нормализованный)
    [ -f "$STORE_PORTS" ] || return 0
    _dt=$(printf '\t')
    : > "$STORE_PORTS.tmp"
    while IFS= read -r _dl || [ -n "$_dl" ]; do
        # Поля — тем же `IFS=<tab> read`, что у цепочки и CGI (port-lib.sh, cgi-bin/data): табуляция — пробельный символ IFS,
        # двойной и ведущий таб там схлопываются. Позиционная нарезка видела в «any⇥udp⇥⇥443» другой ключ — строку, которую
        # панель показала и снимала, «снятие» оставляло, а повторный add дописывал вторую (ревью пачки 3, круг 3).
        IFS="$_dt" read -r _ds _dp _dx _dd <<EOF_DEL
$_dl
EOF_DEL
        if [ "$_ds" = "$1" ] && [ "$_dp" = "$2" ] && [ "$(port_list_norm "$_dx")" = "$3" ]; then continue; fi
        printf '%s\n' "$_dl" >> "$STORE_PORTS.tmp"
    done < "$STORE_PORTS"
    mv "$STORE_PORTS.tmp" "$STORE_PORTS"
}

apply_exclude() {
    ensure_chain || return 1
    if [ -f "$STORE_IPS" ]; then
        # `done < файл` (не пайп) — цикл в текущем шелле, счётчики не теряются
        while IFS= read -r ip; do
            [ -n "$ip" ] && rule_add_ip "$ip" && n_ip=$((n_ip+1))
        done < "$STORE_IPS"
    fi
    if [ -f "$STORE_DST" ]; then
        while IFS= read -r dst; do
            [ -n "$dst" ] && rule_add_dst "$dst" && n_dst=$((n_dst+1))
        done < "$STORE_DST"
    fi
    # Wi-Fi сети: семья правил ЗАНОВО по хранилищу (rebuild_if_rules).
    rebuild_if_rules
    # groups.sh and domain.sh own the sets. This owner only wires their jumps.
    for _s in $BYPASS_SETS; do rule_add_set_dst "$_s"; done
    return 0
}

# --- переиграть ВСЁ хранилище (вызов на boot/repair) ---
apply_all() {
    [ ! -f "$ENODIA_STATE/.vpn-deactivated" ] || return 0
    n_ip=0; n_dst=0; n_if=0; g=off
    _apply_exclude=0
    apply_exclude || _apply_exclude=$?
    _apply_rc=$_apply_exclude
    # Одиночные адреса «в VPN». Сет живёт в RAM → на буте пуст: наполняем из хранилища и
    # пересобираем с нуля (у сета ОДИН хозяин — этот скрипт, значит его содержимое обязано
    # в точности равняться файлу; иначе снятый адрес остался бы в туннеле, ср. domain.sh).
    n_vdst=0
    if [ -s "$STORE_VPN_DST" ]; then
        ensure_vpn_dst_set
        [ ! -f "$ENODIA_DIR/set-lib.sh" ] || . "$ENODIA_DIR/set-lib.sh"
        if command -v ipset_count >/dev/null 2>&1 && [ "$(ipset_count "$VPN_DST_SET")" -gt 0 ]; then
            bp_changed_by ipset flush "$VPN_DST_SET" 2>/dev/null
        else
            ipset flush "$VPN_DST_SET" 2>/dev/null
        fi
        while IFS= read -r vd; do
            [ -n "$vd" ] && bp_changed_by ipset add "$VPN_DST_SET" "$vd" 2>/dev/null && n_vdst=$((n_vdst+1))
        done < "$STORE_VPN_DST"
        ensure_vpn_dst_mark
    fi
    if [ -f "$STORE_GUEST" ]; then
        if guest_rule_add; then g=on; else _apply_rc=1; fi
    fi
    # endpoint активной несущей (анти-петля) — переиграть на boot/repair ДО подъёма
    # несущей (несущая потом сама обновит через transport-*.sh up endpoint-set).
    _apply_endpoint=$_apply_exclude
    [ "$_apply_endpoint" != 0 ] || endpoint_replay || _apply_endpoint=$?
    [ "$_apply_endpoint" = 0 ] || _apply_rc=$_apply_endpoint
    ep=$(lbl_endpoint_ips "$STORE_EP"); eps=""
    [ "$_apply_endpoint" != 0 ] || echo "[apply-bypass] восстановлено: ip=$n_ip, dst=$n_dst, vpn-dst=$n_vdst, iface=$n_if, guest=$g, endpoint=${ep:-нет}${eps:+, слот-endpoint=$eps}"
    # Check the rules now and the jump after the last reorder.
    rebuild_force apply || _apply_rc=$?
    # правила по портам — отдельная цепочка VPN_PORTS, ВЫШЕ вырезов (см. блок PORTS_CHAIN).
    # Отсюда же они переживают ребут и fw3-reload: apply зовут heal (5.x) и vpn-toggle repair.
    rebuild_ports || _apply_rc=$?
    # исключения из «мимо VPN» — цепочка VPN_KEEP между портами и вырезом. Часть сетов на
    # этот момент ещё не создана (groups.sh идёт позже нас) — их доберёт set-dst-ensure.
    rebuild_keep || _apply_rc=$?
    # правила устройства по адресам — цепочка VPN_DEV между портами и исключениями. Их сеты на
    # буте тоже ещё не созданы; полную сборку зовёт groups.sh apply сразу после наполнения.
    rebuild_dev || _apply_rc=$?
    # устройства «целиком в десинк» — обе половины режима: ACCEPT в VPN_EXCLUDE (прямой путь) и
    # NFQUEUE по источнику у zapret.sh. Идут ПОСЛЕ ensure_chain выше — цепочка вырезов уже есть.
    if [ "$_apply_exclude" = 0 ] && { ! main_vpn_off ||
        { [ -f "$ENODIA_DIR/slots.sh" ] && [ -n "$(sh "$ENODIA_DIR/slots.sh" list-admitted 2>/dev/null)" ]; }; }; then
        rebuild_desync || _apply_rc=$?
    fi
    # A later reorder can lose the jump after rebuild_force has verified its rules.
    if force_active && ! main_vpn_off &&
        ! iptables -t mangle -S PREROUTING 2>/dev/null | grep -Fxq -- "-A PREROUTING -j $FORCE_CHAIN"; then
        ensure_prerouting_order "$FORCE_CHAIN" || _apply_rc=1
        if ! iptables -t mangle -S PREROUTING 2>/dev/null | grep -Fxq -- "-A PREROUTING -j $FORCE_CHAIN"; then
            echo "[apply-bypass] не удалось подключить VPN_FORCE к PREROUTING" >&2
            _apply_rc=1
        fi
    fi
    return "$_apply_rc"
}

saved_pending() { [ "${1:-}" = skip-flush ] || bp_flush_changed; echo "правила сохранены, но не применены"; exit 1; }

# The VPN server holds the peer registry lock. It flushes this IP after setconf
# unloads the key. Ordinary routing edits still apply to established flows here.
defer_peer_flush=0
if [ "$1" = --defer-peer-flush ]; then
    shift
    case "$1" in del-ip|force-del-ip|add-ip|force-add-ip) defer_peer_flush=1 ;; *) exit 1 ;; esac
fi
case "$1" in
    apply)     apply_all ;;
    force-restore) rebuild_force ;;
    slot-check) VPN_POLICY_OP=-C; rebuild_force "$2" && rebuild_ports "$2" && rebuild_dev "$2" ;;
    slot-check-list) shift; slot_check_list "$@" ;;
    # Проводка правила «сет мимо VPN» по требованию — зовут groups.sh apply / domain.sh apply сразу
    # после того, как создали/наполнили свой сет (на боевом роутере сет появляется уже после apply_all).
    set-dst-ensure) [ -z "$2" ] && { echo "нужно имя ipset"; exit 1; }
        _ok=0; for _s in $BYPASS_SETS; do [ "$2" = "$_s" ] && _ok=1; done
        [ "$_ok" = 1 ] || { echo "чужой ipset"; exit 1; }
        # Заодно пересобираем VPN_KEEP: его сеты (grp_vpn и др.) создаёт тот же вызывающий и
        # обычно ПОЗЖЕ нашего apply на буте — иначе исключения молча не встали бы до ребута.
        ensure_chain && rule_add_set_dst "$2" && rebuild_keep >/dev/null || exit 1
        echo "сет $2 -> мимо VPN (правило в $EXCLUDE_CHAIN)" ;;
    # --- вырезы «мимо VPN». conntrack_flush ОБЯЗАТЕЛЕН в каждой ветке, ровно как в force-*
    #     ниже: без него правило есть, а трафик идёт по-старому (NSS/ECM держит маршрут).
    #     Доказано на железе — см. комментарий к conntrack_flush.
    add-ip)    [ -z "$2" ] && { echo "нужен IP";    exit 1; }; src_not_self "$2" || exit 1
        if [ "$3" = --device-mode ]; then
            device_ip_switch bypass "$2"
        else
            desync_drop "$2" && store_add "$STORE_IPS" "$2" || exit 1
            ensure_chain && rule_add_ip "$2" || saved_pending
        fi
        conntrack_flush; echo "IP $2 -> хранилище + применён" ;;
    # Снятие «мимо VPN» уносит и исключение из него: без выреза оно бессмысленно (устройство и так
    # метится ядром), а осиротевшая строка врала бы тумблером в панели. Владелец связи — движок,
    # чтобы CLI и панель не расходились.
    del-ip)    [ -z "$2" ] && { echo "нужен IP";    exit 1; }; desync_drop "$2" || exit 1; store_del "$STORE_IPS" "$2"; rule_del_ip "$2"; store_del "$STORE_KEEP" "$2"; rebuild_keep >/dev/null || saved_pending; conntrack_flush; echo "IP $2 убран из хранилища" ;;
    add-dst)   [ -z "$2" ] && { echo "нужен CIDR";  exit 1; }; dst_ok "$2" || { echo "нужен IPv4 или подсеть от /1 до /32"; exit 1; }
        dst_store_del "$STORE_VPN_DST" "$2"; dst_store_add "$STORE_DST" "$2"
        ensure_chain || saved_pending
        vpn_dst_del "$2"; rule_add_dst "$2" || saved_pending
        conntrack_flush; echo "dst $2 -> хранилище + мимо VPN" ;;
    del-dst)   [ -z "$2" ] && { echo "нужен CIDR";  exit 1; }; dst_store_del "$STORE_DST" "$2"; dst_user_gone "$2"; conntrack_flush; echo "dst $2 убран из хранилища" ;;
    # --- «в VPN» по адресу назначения (обратное к add-dst). Направление у адреса ОДНО:
    #     сперва снимаем противоположное правило, иначе адрес попал бы разом и в ACCEPT
    #     (VPN_EXCLUDE), и в MARK — а цепочка вырезов идёт первой и молча победила бы
    #     («добавил в VPN, ничего не изменилось»). Ровно как domain.sh: add/bypass
    #     начинают со снятия прежней строки.
    add-vpn-dst) [ -z "$2" ] && { echo "нужен CIDR"; exit 1; }; dst_ok "$2" || { echo "нужен IPv4 или подсеть от /1 до /32"; exit 1; }
        dst_store_del "$STORE_DST" "$2"; dst_user_gone "$2"; dst_store_add "$STORE_VPN_DST" "$2"; vpn_dst_add "$2"; conntrack_flush; echo "dst $2 -> хранилище + в VPN" ;;
    del-vpn-dst) [ -z "$2" ] && { echo "нужен CIDR"; exit 1; }; dst_store_del "$STORE_VPN_DST" "$2"; vpn_dst_del "$2"; conntrack_flush; echo "dst $2 убран из хранилища (правила нет)" ;;
    endpoint-reconcile) endpoint_reconcile ;;
    endpoint-set) shift; endpoint_set "$@" ;;   # IP endpoint'а несущей мимо VPN (пусто = снять); зовёт transport-*.sh up
    endpoint-slot-set) shift; endpoint_slot_set "$@" ;;   # <id> <IP|""> endpoint доп-выхода мимо VPN (авто из transport-*.sh slot-up)
    endpoint-mv) endpoint_lock_run endpoint_mv "$2" "$3" ;;
    # Панель шлёт ИМЯ ИНТЕРФЕЙСА (оно у неё под рукой и валидируется в cgi-bin/action), а в
    # хранилище ложится имя СЕТИ — перевод делает эта, единственная владеющая хранилищем сторона.
    # Прежнюю строку-имя-интерфейса снимаем: иначе на одну сеть накопились бы две записи.
    add-if)    [ -z "$2" ] && { echo "нужен iface"; exit 1; }
        _ifk=$(if_store_key "$2"); store_del "$STORE_IFS" "$2"; store_add "$STORE_IFS" "$_ifk"
        ensure_chain || saved_pending
        rule_add_if "$_ifk"; conntrack_flush; echo "сеть «$_ifk» -> хранилище + применена" ;;
    del-if)    [ -z "$2" ] && { echo "нужен iface"; exit 1; }
        _ifk=$(if_store_key "$2"); store_del "$STORE_IFS" "$_ifk"; store_del "$STORE_IFS" "$2"
        rule_del_if "$_ifk"; rule_del_if "$2"; conntrack_flush; echo "сеть «$_ifk» убрана из хранилища" ;;
    guest-on)  touch "$STORE_GUEST" || exit 1; ensure_chain && guest_rule_add || saved_pending; conntrack_flush; echo "гостевая сеть → мимо VPN" ;;
    guest-off) rm -f "$STORE_GUEST"; guest_rule_del; conntrack_flush; echo "гостевая сеть → по правилам" ;;
    # --- «целиком через VPN» (force). Меняем хранилище -> пересобираем VPN_FORCE
    #     -> сбрасываем conntrack, чтобы применилось к текущим соединениям сразу.
    # Третий аргумент — ВЫХОД: пусто/0/main = основной туннель, s2..s13 = доп-выход.
    # Выключенный выход не запрещаем: rebuild_force уводит такое устройство на основной
    # туннель (гейт по list-enabled), а привязка оживёт сама, когда выход включат.
    force-add-ip)  [ -z "$2" ] && { echo "нужен IP";    exit 1; }
        # Формат проверяем ЗДЕСЬ, а не только в CGI (зеркало keep-add-ip и port-add): из CLI движок
        # обязан быть так же безопасен, а мусор в хранилище потом молча выпадал бы из сборки.
        line_fits "$2" '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || { echo "нужен IPv4"; exit 1; }
        src_not_self "$2" || exit 1
        _fs=""; case "$3" in s[2-9]|s1[0-3]) _fs="$3" ;; ''|0|main) _fs="" ;; *) echo "выход: s2..s13 или пусто"; exit 1 ;; esac
        # Явный отказ вместо тихого фолбэка: zapret-выход десинкает по адресу назначения и
        # марку не разбирает — «устройство целиком» через него не выразить (см. rebuild_force).
        if [ -n "$_fs" ] && [ -f "$ENODIA_DIR/slots.sh" ] &&
           sh "$ENODIA_DIR/slots.sh" list 2>/dev/null | awk -F"$TAB" -v i="${_fs#s}" '$1==i && $3=="zapret"{f=1} END{exit !f}'; then
            echo "выход №${_fs#s} — десинк (zapret): он работает по адресам назначения, направить в него устройство целиком нельзя"; exit 1
        fi
        if [ "$4" = --device-mode ]; then
            device_ip_switch force "$2" "$_fs"
        else
            desync_drop "$2" && force_store_set "$2" "$_fs" || exit 1
            rebuild_force || saved_pending
        fi
        conntrack_flush
        echo "IP $2 -> ЦЕЛИКОМ через VPN${_fs:+ (выход №${_fs#s})} (+хранилище)" ;;
    force-del-ip)  [ -z "$2" ] && { echo "нужен IP";    exit 1; }; force_store_del "$2"; rebuild_force || saved_pending; conntrack_flush; echo "IP $2 -> обычный режим (раздельный)" ;;
    # Пересобрать VPN_FORCE под текущее состояние выходов — зовёт slots.sh при enable/disable/del
    # (иначе устройство, привязанное к выходу, узнало бы о его выключении лишь со следующей правкой).
    force-rebind) rebuild_force && conntrack_flush ;;
    force-add-if)  [ -z "$2" ] && { echo "нужен iface"; exit 1; }
        _ifk=$(if_store_key "$2"); store_del "$STORE_FORCE_IFS" "$2"; store_add "$STORE_FORCE_IFS" "$_ifk"
        rebuild_force || saved_pending; conntrack_flush; echo "сеть «$_ifk» -> ЦЕЛИКОМ через VPN" ;;
    force-del-if)  [ -z "$2" ] && { echo "нужен iface"; exit 1; }
        _ifk=$(if_store_key "$2"); store_del "$STORE_FORCE_IFS" "$_ifk"; store_del "$STORE_FORCE_IFS" "$2"
        rebuild_force || saved_pending; conntrack_flush; echo "сеть «$_ifk» -> обычный режим" ;;
    # ПРАВИЛО СЕТИ, КОТОРОЙ НЕТ В ЭФИРЕ (выключена в родной панели, переименована, legacy-имя интерфейса): у неё нет
    # живого интерфейса, и del-if/force-del-if позвать не с чем — панель знает только СТРОКУ хранилища. Снимаем строку
    # ТОЧНО (grep -x -F: в имени сети законны пробелы, в том числе ведущие, и символы регулярок) из обоих хранилищ, правила
    # по её раскрытию — тем же rule_del_if и сборкой VPN_FORCE. Строки нет ни в одном — отказ: снимать нечего.
    forget-if) [ -n "$2" ] || { echo "нужно имя сети"; exit 1; }
        _fk=0
        grep -qxF -- "$2" "$STORE_IFS" 2>/dev/null && _fk=1
        grep -qxF -- "$2" "$STORE_FORCE_IFS" 2>/dev/null && _fk=1
        [ "$_fk" = 1 ] || { echo "такого правила сети нет"; exit 1; }
        store_del "$STORE_IFS" "$2"; store_del "$STORE_FORCE_IFS" "$2"
        # Цепочки НЕ подцеплены (VPN выключен тумблером до ребута, транспорта нет — heal пропустил apply) — меняем только хранилище:
        # пересборка VPN_FORCE завела бы наши цепочки в mangle роутера, который «работает как сток», и рвала бы соединения дома
        # (ревью шага 5b, круг 3). Правила встанут вместе с остальными, когда их применят.
        if if_wired; then
            _fb=$(if_chain_rules)
            _frc=0
            { ensure_chain && rebuild_if_rules; } || _frc=1
            rebuild_force || _frc=1
            # Сброс соединений ВСЕГО роутера — только если правило действительно что-то направляло: снятие строки сети, которой нет
            # в эфире, меняет правила МЁРТВОГО интерфейса, и рвать ради этого сессии всего дома незачем (ревью шага 5b, круг 2).
            # Меняются правила живого интерфейса (сеть переименовали, правило стояло на её прежнем wlN) или иные метки — сброс
            # обязателен (NSS).
            if_change_live "$_fb" "$(if_chain_rules)" && conntrack_flush
            [ "$_frc" = 0 ] || saved_pending skip-flush
        fi
        echo "правило сети снято" ;;
    # ЧТО ГОВОРИТ ХРАНИЛИЩЕ о каждом ЖИВОМ интерфейсе: «iface<TAB>bypass|force|both|пусто». Ядро (physdev в VPN_EXCLUDE /
    # VPN_FORCE) панель читает сама; расхождение «сохранено ≠ стоит» — сеть переехала на другой wlN, fw3 reload снёс правила до
    # repair, правило встало на одном радио из двух — и экран обязан это сказать, а не показать одно ядро (ревью шага 5b, круг 1).
    # Ключ строки — тот же, которым пишет add-if (`if_store_key`: имя сети, legacy — имя интерфейса).
    if-states)
        # Первая строка — `@wired<TAB>1|0`: подцеплены ли правила вообще. Без этого «сохранено, а в ядре нет» после ребута с
        # выключенным VPN читалось бы расхождением (ревью шага 5b, круг 3): там правил нет у ВСЕХ, и это не поломка.
        if if_wired; then printf '@wired\t1\n'; else printf '@wired\t0\n'; fi
        command -v wifi_live_ifaces >/dev/null 2>&1 || exit 0
        for _si in $(wifi_live_ifaces); do
            _sk=$(if_store_key "$_si"); _sb=""; _sf=""
            { grep -qxF -- "$_sk" "$STORE_IFS" || grep -qxF -- "$_si" "$STORE_IFS"; } 2>/dev/null && _sb=1
            { grep -qxF -- "$_sk" "$STORE_FORCE_IFS" || grep -qxF -- "$_si" "$STORE_FORCE_IFS"; } 2>/dev/null && _sf=1
            if [ -n "$_sb" ] && [ -n "$_sf" ]; then _ss=both; elif [ -n "$_sb" ]; then _ss=bypass; elif [ -n "$_sf" ]; then _ss=force; else _ss=""; fi
            printf '%s\t%s\n' "$_si" "$_ss"
        done ;;
    # guest целиком в VPN взаимоисключим с guest мимо VPN — снимаем bypass-флаг
    force-guest-on)  rm -f "$STORE_GUEST"; guest_rule_del; touch "$STORE_FORCE_GUEST"; rebuild_force || saved_pending; conntrack_flush; echo "гостевая сеть → целиком в VPN" ;;
    force-guest-off) rm -f "$STORE_FORCE_GUEST"; rebuild_force || saved_pending; conntrack_flush; echo "гостевая сеть → по правилам" ;;
    full-tunnel)
        case "$2" in
            on)  touch "$FULLTUNNEL_FLAG" || exit 1; rebuild_force || saved_pending; conntrack_flush && echo "FULL-TUNNEL ON: весь трафик через VPN (кроме локалки и вырезов)" ;;
            off) rm -f "$FULLTUNNEL_FLAG" || exit 1; rebuild_force || saved_pending; conntrack_flush && echo "FULL-TUNNEL OFF: вернулся раздельный режим (split по enodia_list/iplist_set)" ;;
            *)   if [ -f "$FULLTUNNEL_FLAG" ]; then echo "full-tunnel: ON"; else echo "full-tunnel: OFF"; fi ;;
        esac ;;
    # --- правила по портам (VPN_PORTS). Направление у набора портов ОДНО: add сперва
    #     снимает прежнюю строку с тем же ключом (src+proto+ports), иначе в цепочке
    #     оказались бы два правила, и молча выигрывало бы верхнее.
    port-add)
        [ -z "$5" ] && { echo "нужно: port-add <IP|any> <udp|tcp|both> <порты|all> <vpn|direct|block|s2..s13>"; exit 1; }
        command -v port_line_ok >/dev/null 2>&1 || { echo "нет port-lib.sh — обновите скрипты роутера"; exit 1; }
        _src="$2"; _pro="$3"; _pts=$(port_list_norm "$4"); _dir="$5"
        port_src_ok   "$_src" || { echo "src: нужен IPv4 или any"; exit 1; }
        [ "$_src" = any ] || src_not_self "$_src" || exit 1
        port_proto_ok "$_pro" || { echo "proto: udp|tcp|both"; exit 1; }
        port_list_ok  "$_pts" || { echo "порты: all или список 80,443,40000-65535"; exit 1; }
        port_dir_ok   "$_dir" || { echo "куда: vpn|direct|block|s2..s13"; exit 1; }
        # Зеркало гейта force-add-ip: zapret-выход единственный работает БЕЗ марки (ACCEPT +
        # scoped NFQUEUE по адресам НАЗНАЧЕНИЯ), `ip rule` под 0xN для него не создаётся ⇒
        # правило встало бы, а порты молча уехали бы напрямую и БЕЗ десинка. Fail-open
        # ВЫКЛЮЧЕННОГО выхода тут по-прежнему принят (правило узкое), а этот — не fail-open,
        # а вечно мёртвое правило: отказываем с причиной.
        case "$_dir" in
            s[2-9]|s1[0-3])
                if [ -f "$ENODIA_DIR/slots.sh" ] && \
                   sh "$ENODIA_DIR/slots.sh" list 2>/dev/null | awk -F"$TAB" -v i="${_dir#s}" '$1==i && $3=="zapret"{f=1} END{exit !f}'; then
                    echo "выход №${_dir#s} — десинк (zapret): он работает по адресам назначения, направить в него порты нельзя"; exit 1
                fi ;;
        esac
        ports_store_del "$_src" "$_pro" "$_pts"
        printf '%s\t%s\t%s\t%s\n' "$_src" "$_pro" "$_pts" "$_dir" >> "$STORE_PORTS"
        rebuild_ports || saved_pending; ports_conntrack "$_src"
        echo "порт-правило: $_src $_pro $_pts -> $_dir" ;;
    port-del)
        [ -z "$4" ] && { echo "нужно: port-del <IP|any> <udp|tcp|both> <порты|all>"; exit 1; }
        command -v port_list_norm >/dev/null 2>&1 || { echo "нет port-lib.sh — обновите скрипты роутера"; exit 1; }
        _pts=$(port_list_norm "$4") || { echo "порты: all или список 80,443,40000-65535"; exit 1; }
        case "$2$3" in *"$LBL_NL"*|*$'\r'*) echo "недопустимое правило"; exit 1 ;; esac
        ports_store_del "$2" "$3" "$_pts"
        rebuild_ports || saved_pending; ports_conntrack "$2"
        echo "порт-правило снято: $2 $3 $4" ;;
    port-list)   # TSV as-is — читает панель (человеческий текст парсить нельзя)
        if [ -s "$STORE_PORTS" ]; then cat "$STORE_PORTS"; fi ;;
    # --- исключения из «мимо VPN» (VPN_KEEP): «устройство идёт напрямую, но МОИ правила
    #     действуют». Гейт «устройство реально в вырезе» — здесь, а не только в панели:
    #     иначе тумблер молча ничего не делал бы (правил-то нет), а строка в хранилище жила.
    keep-add-ip)
        [ -z "$2" ] && { echo "нужен IP"; exit 1; }
        line_fits "$2" '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || { echo "нужен IPv4"; exit 1; }
        src_not_self "$2" || exit 1
        grep -qxF "$2" "$STORE_IPS" 2>/dev/null || { echo "IP $2 не в списке «мимо VPN» — исключать не из чего"; exit 1; }
        store_add "$STORE_KEEP" "$2"; rebuild_keep || saved_pending; ct_flush_src "$2"
        echo "IP $2 -> мимо VPN, но ручные правила (домены/адреса/группы «в VPN») действуют" ;;
    keep-del-ip)
        [ -z "$2" ] && { echo "нужен IP"; exit 1; }
        store_del "$STORE_KEEP" "$2"; rebuild_keep || saved_pending; ct_flush_src "$2"
        echo "IP $2 -> мимо VPN целиком (исключения сняты)" ;;
    keep-list)   # по строке на IP — читает панель
        if [ -s "$STORE_KEEP" ]; then cat "$STORE_KEEP"; fi ;;
    # --- устройство ЦЕЛИКОМ В ДЕСИНК (напрямую + nfqws по источнику). Режим устройства ОДИН,
    #     поэтому снимаем противоположные: «целиком в VPN», «мимо VPN» и исключения VPN_KEEP.
    #     ACCEPT «мимо VPN» при этом ОСТАЁТСЯ (это и есть прямой путь режима) — снимаем только
    #     строку хранилища, иначе устройство числилось бы разом в двух режимах.
    desync-add-ip)
        [ -z "$2" ] && { echo "нужен IP"; exit 1; }
        line_fits "$2" '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || { echo "нужен IPv4"; exit 1; }
        src_not_self "$2" || exit 1
        [ -f "$ZAPRET_SH" ] || { echo "нет zapret.sh — обновите скрипты"; exit 1; }
        # Гейт «есть чем десинкать» — В ДВИЖКЕ: без бинаря режим означал бы «просто мимо VPN»,
        # а панель показывала бы «в десинк». Отказываем с причиной ДО записи в хранилище.
        # Вывод движка десинка глушим: свою причину печатаем сами, а дублировать её в одной
        # строке ответа панели («…НЕТ бинаря… десинк недоступен…») незачем.
        # …but a refusal names ITS cause: a busy device operation or the kernel package's owner were reported as «нет nfqws»
        # with Zapret installed (review s.147). The engine's last own line; none — the old text.
        _dsw=$(ENODIA_BYPASS_DESYNC=1 sh "$ZAPRET_SH" src-wire "$2" 2>&1) || {
            _dsy=$(printf '%s\n' "$_dsw" | grep -E '^\[(zapret|nfq-platform)\] ' | tail -n 1 | sed 's/^\[[a-z-]*\] //; s/^src-wire: //')
            echo "десинк недоступен: ${_dsy:-нет nfqws (поставьте Zapret в «Роутер → Компоненты»)}"; exit 1; }
        # The new mode is stored only over a live direct path. A refusal leaves the old mode alone.
        { ensure_chain && rule_add_ip "$2" && store_add "$STORE_DESYNC" "$2"; } || {
            if ! grep -qxF "$2" "$STORE_DESYNC" 2>/dev/null; then
                desync_unwire "$2"
                grep -qxF "$2" "$STORE_IPS" 2>/dev/null || rule_del_ip "$2"
            fi
            device_mode_refused; }
        force_store_del "$2" && store_del "$STORE_IPS" "$2" || saved_pending
        _ds_apply=0
        rebuild_force >/dev/null || _ds_apply=1
        drop_device_keep "$2" || _ds_apply=1
        [ "$_ds_apply" = 0 ] || saved_pending
        ct_flush_src "$2"
        echo "IP $2 -> напрямую + десинк рукопожатий (nfqws по источнику)" ;;
    desync-del-ip)
        [ -z "$2" ] && { echo "нужен IP"; exit 1; }
        desync_unwire "$2" || exit 1
        store_del "$STORE_DESYNC" "$2"
        # ACCEPT «идти напрямую» снимаем ТОЛЬКО если он наш: тот же самый кирпич принадлежит режиму
        # «мимо VPN», и без гарда снятие десинка молча возвращало бы устройство в туннель (гард-
        # зеркало уже стоит в rebuild_desync — здесь его просто забыли).
        grep -qxF "$2" "$STORE_IPS" 2>/dev/null || rule_del_ip "$2"
        ct_flush_src "$2"
        echo "IP $2 -> обычный режим (раздельный)" ;;
    desync-list)   # по строке на IP — читает панель
        if [ -s "$STORE_DESYNC" ]; then cat "$STORE_DESYNC"; fi ;;
    # Переиграть проводку десинка устройств: зовёт zapret.sh после install/remove бинаря и
    # repair — иначе режим, записанный без nfqws, ожил бы только со следующей правкой.
    desync-rebind) [ -f "$ENODIA_STATE/.vpn-deactivated" ] || { ensure_chain && rebuild_desync; } ;;
    # --- правила устройства по адресам назначения (VPN_DEV). Хранилище чужое (groups.sh: группа
    #     с непустым src), поэтому здесь только ПРОВОДКА: состав изменился → переиграть цепочку.
    #     Зовёт groups.sh do_apply (dev_wire) после пересборки сетов и apply_all на boot/repair.
    dev-rebind)  rebuild_dev strict ;;
    order)       ensure_prerouting_order "${2:-}" && echo "порядок цепочек в mangle PREROUTING переигран" ;;
    wire-exclude) ensure_chain ;;
    list)
        echo "== .bypass-ips (устройства/источник мимо VPN) =="
        if [ -s "$STORE_IPS" ]; then cat "$STORE_IPS"; else echo "(пусто)"; fi
        echo "== .bypass-dst (сайты-IP/назначение мимо VPN) =="
        if [ -s "$STORE_DST" ]; then cat "$STORE_DST"; else echo "(пусто)"; fi
        echo "== .vpn-dst (сайты-IP/назначение ЦЕЛИКОМ в VPN) =="
        if [ -s "$STORE_VPN_DST" ]; then cat "$STORE_VPN_DST"; else echo "(пусто)"; fi
        echo "== .endpoint-bypass (endpoint несущей мимо VPN — авто, анти-петля) =="
        if [ -s "$STORE_EP" ]; then cat "$STORE_EP"; else echo "(пусто)"; fi
        echo "== .bypass-ifaces (SSID/iface мимо VPN) =="
        if [ -s "$STORE_IFS" ]; then cat "$STORE_IFS"; else echo "(пусто)"; fi
        echo "== ЦЕЛИКОМ через VPN (force) =="
        if [ -f "$FULLTUNNEL_FLAG" ]; then echo "FULL-TUNNEL: ВЕСЬ трафик через VPN (кроме локалки и вырезов выше)"; fi
        echo "-- .fullvpn-ips (устройства целиком в VPN; 2-я колонка = доп-выход) --"
        if [ -s "$STORE_FORCE_IPS" ]; then cat "$STORE_FORCE_IPS"; else echo "(пусто)"; fi
        echo "-- .fullvpn-ifaces (SSID/iface целиком в VPN) --"
        if [ -s "$STORE_FORCE_IFS" ]; then cat "$STORE_FORCE_IFS"; else echo "(пусто)"; fi
        echo "== .port-rules (правила по портам: src / proto / порты / куда) =="
        if [ -s "$STORE_PORTS" ]; then cat "$STORE_PORTS"; else echo "(пусто)"; fi
        echo "== .keep-vpn-ips (мимо VPN, но ручные правила действуют: $KEEP_SETS) =="
        if [ -s "$STORE_KEEP" ]; then cat "$STORE_KEEP"; else echo "(пусто)"; fi
        echo "== .desync-ips (устройства ЦЕЛИКОМ в десинк: напрямую + nfqws по источнику) =="
        if [ -s "$STORE_DESYNC" ]; then cat "$STORE_DESYNC"; else echo "(пусто)"; fi
        echo "-- проводнено в mangle (факт, zapret.sh src-list) --"
        _sl=$([ -f "$ZAPRET_SH" ] && sh "$ZAPRET_SH" src-list 2>/dev/null)
        if [ -n "$_sl" ]; then printf '%s\n' "$_sl"; else echo "(пусто)"; fi
        echo "== правила устройств по адресам (VPN_DEV; хранит groups.sh: ip / значение / куда / выход) =="
        _dl=$(sh "$ENODIA_DIR/groups.sh" dev-list 2>/dev/null)
        if [ -n "$_dl" ]; then printf '%s\n' "$_dl"; else echo "(пусто)"; fi
        echo "== guest =="
        if   [ -f "$STORE_FORCE_GUEST" ]; then echo "ЦЕЛИКОМ через VPN (force)"
        elif [ -f "$STORE_GUEST" ];       then echo "мимо VPN (pref $GUEST_PREF)"
        else echo "раздельный режим (split)"; fi
        ;;
    *)
        echo "Использование: $0 {apply|dev-rebind|desync-add-ip IP|desync-del-ip IP|desync-list|desync-rebind|add-ip IP|del-ip IP|add-dst CIDR|del-dst CIDR|add-vpn-dst CIDR|del-vpn-dst CIDR|endpoint-set IP|endpoint-slot-set ID IP|add-if IFACE|del-if IFACE|guest-on|guest-off|force-add-ip IP [s2..s13]|force-del-ip IP|force-rebind|force-add-if IFACE|force-del-if IFACE|force-guest-on|force-guest-off|forget-if СТРОКА|if-states|full-tunnel on|off|port-add SRC PROTO PORTS vpn|direct|block|sN|port-del SRC PROTO PORTS|port-list|keep-add-ip IP|keep-del-ip IP|keep-list|order|list}"
        exit 1
        ;;
esac
