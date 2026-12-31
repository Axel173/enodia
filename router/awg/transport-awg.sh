#!/bin/sh
# transport-awg.sh — ПЛАГИН транспорта AmneziaWG (несущая awg0).
#
# Часть плана «транспорт-агностичное ядро + плагины».
# Это ЗЕРКАЛО xray-transport.sh для AmneziaWG: одинаковый контракт up|down|health|
# failover|status, чтобы оркестратор (heal/watchdog/меню) дёргал любой протокол
# единообразно, не зная, awg внутри или xray.
#
# РАЗДЕЛЕНИЕ СЛОЁВ (ключевая идея красивого варианта):
#   * mark-core (ОБЩЕЕ, не зависит от протокола): ipset enodia_list/iplist_set, маркировка
#     mangle -m set -> MARK 0x1, ip rule fwmark 0x1 -> table 1000, цепочки VPN_EXCLUDE/
#     VPN_FORCE, домены. Его строит установщик/heal ОДИН раз и не трогает при смене
#     транспорта. Этот плагин mark-core НЕ касается.
#   * НЕСУЩАЯ (пер-транспорт, забота плагина): что стоит в default table 1000 (тут awg0),
#     FORWARD на неё, MASQUERADE (awg — нужен, у xtun/tun2socks — нет), DNS-схема
#     (awg — внутренний 172.29.x через awg0; xray — публичный, маркированный в туннель).
#
# БЕЗОПАСНОСТЬ. Всё держится на ip rule fwmark -> table 1000 (mark-core). Если awg0
# умирает или несущую сняли (down) — table 1000 теряет default, fwmark-трафик падает
# в main -> НАПРЯМУЮ (fail-open, не блэкхол). Снять привязку к ДОХЛОМУ awg0 полностью
# (вместе с mark-core) — это switch-vpn.sh safety_off; здесь down лишь РЕЛИНКВИТ
# несущей (mark-core остаётся, повторная активация дешевле). Управление/SSH (br-lan,
# main) от транспорта не зависят.
#
# ВЫЗОВ — как подпроцесс (НЕ source), симметрично xray-transport.sh:
#   transport-awg.sh up        — сделать AmneziaWG активной несущей (весь дом)
#   transport-awg.sh down      — снять awg-несущую (awg0 -> тёплый резерв, трафик прямой)
#   transport-awg.sh status    — показать состояние
#   transport-awg.sh health    — здоровье awg-несущей (для watchdog):
#                                код 0 = здорова / активен не awg; 1 = awg нездоров
#   transport-awg.sh failover  — перебор awg-резервов (делегат в switch-vpn.sh failover,
#                                единый источник правды по перебору; см. ниже)

ENODIA_DIR=${ENODIA_DIR:-/data/usr/app/enodia}
ENODIA_STATE=${ENODIA_STATE:-/data/usr/app/enodia-state}
ENODIA_BIN=${ENODIA_BIN:-/data/usr/app/enodia-bin}
# Сброс УЖЕ УСТАНОВЛЕННЫХ соединений — только через ct-lib.sh: на ядре 4.4 (AX3600/BE3600)
# утилиты conntrack в прошивке НЕТ ВООБЩЕ, и прежний `conntrack -F || true` был тихим no-op —
# правило стояло, а поток шёл по-старому через NSS/ECM. Шим = прежнее поведение (частичный
# apply-scripts не должен падать), полноценный сброс живёт в самой библиотеке.
if [ -f "$ENODIA_DIR/ct-lib.sh" ]; then . "$ENODIA_DIR/ct-lib.sh"; fi
if ! command -v slot_map >/dev/null 2>&1 && [ -f "$ENODIA_DIR/ip-lib.sh" ]; then
    _pbr_only=1; . "$ENODIA_DIR/ip-lib.sh"; unset _pbr_only
fi
# Ожидание xtables-лока: ipt-lib.sh подменяет команду `iptables` и добавляет `-w`. Лок занят
# чужим кроном ⇒ без ожидания правило МОЛЧА не встаёт. Нет файла — прежний путь байт-в-байт.
if [ -f "$ENODIA_DIR/ipt-lib.sh" ]; then . "$ENODIA_DIR/ipt-lib.sh"; fi
# Нет ipt-lib.sh с `ipt_top` (частичное обновление) ⇒ прежнее «первым в цепочку», байт-в-байт.
command -v ipt_top >/dev/null 2>&1 || ipt_top() { _itc=$1; shift; iptables -C "$_itc" "$@" 2>/dev/null || iptables -I "$_itc" 1 "$@"; }
# No ipt-lib.sh with `mss_clamp` (a partial update) ⇒ the old path: no clamp.
command -v mss_clamp >/dev/null 2>&1 || { mss_clamp() { :; }; mss_unclamp() { :; }; }
command -v ct_flush >/dev/null 2>&1 || ct_flush()      { conntrack -F >/dev/null 2>&1 || true; }
command -v ct_flush_slot >/dev/null 2>&1 || ct_flush_slot() { :; }
TABLE=1000
IFACE=awg0
FWMARK=0x1
TRANSPORT_FLAG="$ENODIA_STATE/.transport"
ACTIVE_CONF="${ENODIA_SELECTION_INPUT:-$ENODIA_STATE}/awg.conf"
SWITCH="$ENODIA_DIR/switch-vpn.sh"
AWG_SETUP="$ENODIA_DIR/awg_setup.sh"
NOTIFY_EVENT="$ENODIA_DIR/events.sh"
APPLY_BYPASS="$ENODIA_DIR/apply-bypass.sh"
HS_MAX=180            # порог возраста handshake (сек) — как в watchdog.sh
PUB_DNS1=1.1.1.1
PUB_DNS2=8.8.8.8

# Слой шифрованного DNS (doh-lib.sh): при включённом DoH перехватывает установку upstream
# (dnsmasq→127.0.0.1#5053 + :443 резолвера в туннель). ВЫКЛ (дефолт) → doh_apply_dns даёт 1,
# работает прежний путь байт-в-байт. Шим на случай установки без lib (DoH просто недоступен).
# Форма `if [ -f ]; then . ; fi` — инвариант проекта: провалившийся `.` в ash фатален и
# МОЛЧАЛИВ (шелл выходит на месте, rc=2), а `[ -f x ] && . x` под set -e ещё и пробрасывает 1.
if [ -f "$ENODIA_DIR/dns-lib.sh" ]; then . "$ENODIA_DIR/dns-lib.sh"; fi
if [ -f "$ENODIA_DIR/doh-lib.sh" ]; then . "$ENODIA_DIR/doh-lib.sh"; fi
command -v doh_apply_dns >/dev/null 2>&1 || doh_apply_dns() { return 1; }
# dns-lib: общий резолв Endpoint-домена (is_ipv4/resolve_ipv4) для awg-СЛОТА (Ф2) — тот же
# приём подстановки IP в Endpoint, что у awg_setup.sh для awg0 (setconf не резолвит через
# запертый dnsmasq, [[awg-config-format-footguns]]). Библиотеки нет — НЕ падаем (основная
# несущая awg0 её не требует, конфиг ей генерит awg_setup.sh), но слот об этом честно скажет:
# см. slot_gen_conf, где молчаливый пропуск подстановки означал бы отвергнутый setconf'ом
# конфиг слота и НИ СЛОВА в логе.
# The resolver a config names — dns-lib.sh::conf_dns (the first value that IS an address). A library older than the function
# (a partial update) — the old line: the first comma part as it is.
command -v conf_dns >/dev/null 2>&1 || conf_dns() { grep -E '^DNS[[:space:]]*=' "$1" 2>/dev/null | head -1 | awk -F'= *' '{print $2}' | awk -F',' '{print $1}' | tr -d ' '; }

# Возраст отметки времени с защитой от скачка часов (clock-lib.sh). Шим = прежнее поведение:
# частичная установка без lib не должна падать, но и защиты там не будет.
if [ -f "$ENODIA_DIR/clock-lib.sh" ]; then . "$ENODIA_DIR/clock-lib.sh"; fi
command -v age_since >/dev/null 2>&1 || age_since() {
    case "$1" in ''|*[!0-9]*) echo 999999; return ;; esac
    [ "$1" -gt 0 ] && echo $(( $(date +%s) - $1 )) || echo 999999
}
command -v uptime_s >/dev/null 2>&1 || uptime_s() { _cl_u=; { read -r _cl_u _cl_r < /proc/uptime || :; } 2>/dev/null; _cl_u=${_cl_u%%.*}; case "$_cl_u" in ''|*[!0-9]*) _cl_u=999999999 ;; esac; echo "$_cl_u"; }
# «VPN выключен вручную — несущую не берёт никто» (daemon-lib.sh: carrier_barred/carrier_run, разбор там). Нет библиотеки —
# шимы дают прежний путь байт-в-байт.
if [ -f "$ENODIA_DIR/daemon-lib.sh" ]; then . "$ENODIA_DIR/daemon-lib.sh"; fi
command -v daemon_exec_nofile >/dev/null 2>&1 || daemon_exec_nofile() { "$@"; }
command -v go_quiet >/dev/null 2>&1 || go_quiet() { "$@"; }   # the shim of a missing library: the launch as it was, with the banner
command -v go_release >/dev/null 2>&1 || go_release() { :; }
command -v carrier_barred >/dev/null 2>&1 || carrier_barred() { return 1; }
command -v carrier_run >/dev/null 2>&1 || carrier_run() { [ "$1" != -s ] || shift 2; shift; "$@"; }
# The config probe's lock (cmd_try) — label-lib.sh's shared lock directory (the holder is judged by daemon-lib.sh's pid_runs). No
# library — the probe refuses in words, everything else works as before.
command -v pid_runs >/dev/null 2>&1 || pid_runs() { [ -n "$1" ] && [ -r "/proc/$1/cmdline" ] && tr '\000' ' ' 2>/dev/null < "/proc/$1/cmdline" | grep -qE "$2"; }
# Owner of AWG daemon PID lookup is daemon-lib.sh::awg_daemon_pids; shim covers missing/older daemon-lib.sh (manifest line 25 < 56).
command -v awg_daemon_pids >/dev/null 2>&1 || awg_daemon_pids() { [ -n "$1" ] || return 0; for _adp_f in $(grep -El '[a]mneziawg-go|[a]mnezia-wg|[w]ireguard-go' /proc/[0-9]*/cmdline 2>/dev/null); do case " $(tr '\0' ' ' 2>/dev/null < "$_adp_f") " in *"/amneziawg-go $1 "*|*" amneziawg-go $1 "*|*"/amnezia-wg $1 "*|*" amnezia-wg $1 "*|*"/wireguard-go $1 "*|*" wireguard-go $1 "*) _adp_p=${_adp_f#/proc/}; echo "${_adp_p%/cmdline}" ;; esac; done; }   # argv0: prefilter; awg-pid-shim: fallback without daemon-lib.sh
if [ -f "$ENODIA_DIR/label-lib.sh" ]; then . "$ENODIA_DIR/label-lib.sh"; fi
command -v lbl_conf_mtu >/dev/null 2>&1 || lbl_conf_mtu() { [ -f "$1" ] || return 0; _lcm=$(grep -E '^[[:space:]]*MTU[[:space:]]*=' "$1" 2>/dev/null | head -n 1 | tr -d '\r' | sed 's/^[^=]*=[[:space:]]*//; s/#.*//; s/[[:space:]]*$//'); case "$_lcm" in ''|0*|*[!0-9]*) return 0 ;; esac; printf '%s\n' "$_lcm" | cut -c1-5; }
# Смерть демона ждём по процессу с шагом 0.1 с (daemon-lib.sh). Нет библиотеки — прежний секундный шаг.
# The short poll's step (daemon-lib.sh). No library — whole seconds.
command -v daemon_step >/dev/null 2>&1 || { daemon_step_init() { DAEMON_STEP_Q=1; }; daemon_step() { sleep 1; }; }
command -v daemon_wait_gone >/dev/null 2>&1 || daemon_wait_gone() { _dwg=0; while [ -d "/proc/$1" ]; do [ "$_dwg" -ge "${2:-5}" ] && return 1; sleep 1; _dwg=$((_dwg+1)); done; return 0; }
# Поколение firewall reload (ipt-lib.sh). Нет библиотеки — «reload был всегда»: каждое чтение даёт новую строку, как раньше.
command -v fw3_gen >/dev/null 2>&1 || fw3_gen() { cat /proc/sys/kernel/random/uuid 2>/dev/null || echo "$$-$RANDOM-$RANDOM"; }
# Наш upstream dnsmasq пишет ОДИН владелец (dns-lib.sh, разбор там). Нет библиотеки — прежняя пара «записать + рестарт».
command -v dns_upstream_put >/dev/null 2>&1 || dns_upstream_put() { mkdir -p /etc/dnsmasq.d; { echo no-resolv; for _dus in "$@"; do echo "server=$_dus"; done; } > /etc/dnsmasq.d/00-upstream.conf; /etc/init.d/dnsmasq restart >/dev/null 2>&1 || killall -HUP dnsmasq 2>/dev/null; }

log() { echo "[transport-awg] $*"; }
notify_event() { [ -f "$NOTIFY_EVENT" ] && sh "$NOTIFY_EVENT" emit "$1" "$2" "$3" "$4" >/dev/null 2>&1; }

# CLI handshake читает awg (amneziawg-tools), НЕ amneziawg-go (тот ДЕМОН и на show
# печатает Usage). Предпочитаем локальный бинарь, иначе из PATH.
wg_bin() {
    if [ -x "$ENODIA_BIN/awg" ]; then echo "$ENODIA_BIN/awg"
    elif command -v awg >/dev/null 2>&1; then echo awg
    else echo ""; fi
}

# Возраст последнего handshake в секундах (999999 = handshake'а не было / нет бинаря).
# Считает age_since (clock-lib.sh): голая разность «now - hs» врёт ровно на величину скачка часов,
# а часы тут без RTC и прыгают вперёд через ~13 мин после загрузки — cmd_health на этом объявлял
# живую несущую мёртвой. [[watchdog-clock-step-false-death]]
hs_age() {
    wg=$(wg_bin); [ -n "$wg" ] || { echo 999999; return; }
    hs=$("$wg" show "$IFACE" latest-handshakes 2>/dev/null | awk 'NR==1{print $2}')
    age_since "$hs"
}

carrier_up() { ip link show "$IFACE" 2>/dev/null | grep -q 'state UP\|UNKNOWN\|LOWER_UP'; }   # not-wan: своя несущая (awg0/awgN), а не аплинк; про аплинк отвечает ip-lib.sh

# ---- анти-петля: endpoint своего VPS мимо маркировки ----------------------
# IP endpoint'а awg-сервера. Сначала у демона (awg show — уже резолвленный пир),
# фолбэк — Endpoint из awg.conf (обычно сразу IP). Только IPv4 (iplist_set = cidr4).
awg_endpoint_ip() {
    wg=$(wg_bin)
    if [ -n "$wg" ]; then
        ep=$("$wg" show "$IFACE" endpoints 2>/dev/null | awk 'NR==1{print $2}' | sed 's/:[0-9]*$//')
        echo "$ep" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' && { echo "$ep"; return 0; }
    fi
    ep=$(grep -E '^Endpoint' "$ACTIVE_CONF" 2>/dev/null | head -1 | awk -F'= *' '{print $2}' | sed 's/:[0-9]*$//; s/[[:space:]]//g')
    echo "$ep" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' && echo "$ep"
}
awg_publish_endpoint() {   # slot ID or empty for main, address, typed config key
    _ape_rc=0
    carrier_endpoint "$@" || _ape_rc=$?
    if [ "$_ape_rc" != 0 ] && [ "$_ape_rc" != 2 ]; then
        _ape_rc=0
        carrier_endpoint "$@" || _ape_rc=$?
    fi
    case "$_ape_rc" in
        0) _ape_state=исключён ;;
        2) sh "$ENODIA_DIR/road.sh" wire >&2; _ape_state=исключён ;;
        *) _ape_state='не исключён' ;;
    esac
    log "${1:+слот №$1: }endpoint $2 $_ape_state из маркировки (анти-петля)"
}

# Исключить endpoint awg-сервера из маркировки (иначе свои же UDP-пакеты к VPS,
# если его IP в iplist_set, заворачиваются обратно в awg0 = петля). Идемпотентно,
# переживает ребут (.endpoint-bypass на /data). Зовём ДО постановки default->awg0.
exclude_endpoint() {
    ep=$(awg_endpoint_ip)
    [ -n "$ep" ] || { log "endpoint awg не определён — пропуск анти-петли"; return 0; }
    _aek=$(head -n1 "$ENODIA_STATE/.active" 2>/dev/null)
    awg_publish_endpoint '' "$ep" "${_aek:+awg/$_aek}"
}

# ---- DNS ------------------------------------------------------------------
# awg-режим: dnsmasq форвардит во ВНУТРЕННИЙ Amnezia-DNS (172.29.172.254 dev awg0).
# ЕДИНСТВЕННАЯ копия возврата туннельного DNS для awg (в switch-vpn.sh жил дубль мимо
# doh_apply_dns — он перетирал 00-upstream.conf после failover'а и молча выключал DoH;
# снят при ревью батча 4). VPN_DNS берём из активного awg.conf.
restore_vpn_dns() {
    # DoH ВКЛ → резолв через локальный прокси в туннель; ВЫКЛ → ниже как было. DOH_APPLY_NOTE — слово
    # библиотеки о том, что резолвер пришлось увести МИМО ещё не везущей несущей (см. doh_apply_dns).
    if doh_apply_dns tunnel; then
        [ -n "${DOH_APPLY_NOTE:-}" ] && log "DoH: $DOH_APPLY_NOTE"
        return 0
    else
        [ "$?" = 1 ] || return 1
    fi
    # conf_dns — the first value of `DNS =` that IS an address: a search domain standing first went into dnsmasq as
    # `server=<word>`, and dnsmasq with a line it refuses means no DNS for the house.
    vpn_dns=$(conf_dns "$ACTIVE_CONF")
    [ -z "$vpn_dns" ] && vpn_dns=172.29.172.254
    ip route replace "$vpn_dns/32" dev "$IFACE" 2>/dev/null || return 1
    dns_upstream_put "$vpn_dns"
}
# Релинквит несущей -> DNS на публичный НАПРЯМУЮ (не маркируем: при снятой несущей
# трафик к 1.1.1.1/8.8.8.8 должен идти мимо туннеля). Зеркало DNS-части safety_off.
set_public_dns() {
    if doh_apply_dns direct; then return 0; else [ "$?" = 1 ] || return 1; fi
    vpn_dns=$(conf_dns "$ACTIVE_CONF")   # the SAME address restore_vpn_dns routed — else its route stays behind in direct mode
    [ -n "$vpn_dns" ] || vpn_dns=172.29.172.254
    ip route del "$vpn_dns/32" dev "$IFACE" 2>/dev/null
    dns_upstream_put "$PUB_DNS1" "$PUB_DNS2"
}

# ---- несущая (carrier) ----------------------------------------------------
# Поднять awg0, если его нет. Зеркало bring_up из switch-vpn.sh (init.d -> вендорный
# awg_setup.sh -> ждём интерфейс). Возврат 0 — awg0 есть.
# `/etc/init.d/firewall reload` из awg_setup.sh СНОСИТ ВСЕ iptables: цепочки apply-bypass,
# ENODIA_ZAPRET+NFQUEUE, FORWARD доп-выходов, PANEL_WAN, «доступ домой». Мы вернём только СВОЮ
# несущую, поэтому просим канонический переигрыш — см. replay_fw3. Флаг ставим ТОЛЬКО если reload
# правда был (сменилось поколение `fw3_gen`): зона `awg` уже стоит ⇒ awg_setup его не делает.
FW3_WIPED=0
# …И «ИНТЕРФЕЙС ЕСТЬ» НЕ ЗНАЧИТ «ОТ ТОГО СЕРВЕРА». awg0 живёт ТЁПЛЫМ РЕЗЕРВОМ: `down` плагина
# снимает маршрутизацию, но интерфейс и демон оставляет — и всё это время конфиг могли сменить.
# ЗАМЕР НА ЖЕЛЕЗЕ (BE7000, 02.09.2026): выключить VPN тумблером → выбрать в панели другой сервер
# (панель обещает «включите VPN, и роутер пойдёт через этот сервер») → включить обратно. `.active`
# и `awg.conf` — новые, а awg0 продолжал ходить на ПРЕЖНИЙ endpoint: `ensure_carrier` выходил на
# первой строке, а `awg setconf` никто не звал. Человек уверен, что сменил страну; трафик идёт
# в старую. Судим ПО ФАКТУ (ключ пира у демона против ключа в конфиге), а не по наличию линка;
# `stage` к этому моменту уже разложил awg.conf/amnezia_for_awg.conf и УДАЛИЛ awg0.conf, поэтому
# пересозданный интерфейс поднимется именно с новым сервером (цикла быть не может).
# КЛЮЧ — base64, и он КОНЧАЕТСЯ «=»: отрезаем префикс `PublicKey =`, а не делим строку по «=». Прежний
# `awk -F'= *'` отдавал 43 знака без хвостового «=» против 44 у демона ⇒ сверка не сходилась НИКОГДА, и
# каждый подъём поверх тёплого резерва пересоздавал awg0 с `awg_setup` и firewall reload (замер на BE7000,
# 27.09.2026: фолбэк «Выкл» на неизменный сервер — «awg0 поднят с ДРУГИМ сервером — пересоздаю»).
carrier_matches_conf() { carrier_keys_match && carrier_endpoint_fresh; }
carrier_keys_match() {
    _cmw=$(wg_bin); [ -n "$_cmw" ] || return 0          # сверять нечем — прежнее поведение
    awg_peers_match "$_cmw" "$IFACE" "$ACTIVE_CONF" || { [ "$?" = 2 ]; return; }
    # Пир тот же — а СВОЙ ключ? Два клиента ОДНОГО сервера (два конфига с одним пиром) отличаются только им: без этой сверки
    # тёплый awg0 на ключе A переживал переход на конфиг B, `.active` = B, а сессию держал A — и выход на A получал отказ
    # «ключ занят основным», которого человек не видит (ревью 27.09.2026). Нет строки в конфиге или демон ключа не назвал —
    # судим по пиру, как раньше: «сверить нечем» ≠ «разошлось», а расхождение стоит awg_setup с firewall reload.
    # СВЕРЯЕМ ПУБЛИЧНЫЕ, А НЕ ПРИВАТНИКИ. Демон хранит приватник «прижатым» (clamping Curve25519: младшие 3 бита первого байта и
    # старший бит последнего), а в конфиге он бывает и сырым — ключ сгенерирован не `wg genkey`. Тогда `show private-key` ≠ строке
    # конфига при ТОМ ЖЕ ключе (замер BE7000 02.10.2026: расходился один знак base64), сверка не сходилась НИКОГДА, и каждый возврат
    # на AmneziaWG поверх тёплого резерва пересоздавал awg0 с firewall reload. Публичный ключ из обоих один — его и сравниваем.
    _cmp=$(sed -n 's/^[[:space:]]*PrivateKey[[:space:]]*=[[:space:]]*//p' "$ACTIVE_CONF" 2>/dev/null | head -1 | sed "s/#.*//" | tr -d ' \t\r')
    [ -n "$_cmp" ] || return 0
    _cmp=$(printf '%s\n' "$_cmp" | "$_cmw" pubkey 2>/dev/null | tr -d ' \t\r')
    [ -n "$_cmp" ] || return 0                          # ключ конфига не читается — сверить нечем
    _cmq=$("$_cmw" show "$IFACE" public-key 2>/dev/null | head -1 | tr -d ' \t\r')
    [ -n "$_cmq" ] || return 0
    [ "$_cmp" = "$_cmq" ]
}
# …AND THE SAME ADDRESS (found 13.10.2026, s.132). The server's keys outlived a move — a subscription moved it to another address with
# the same keys, or the address was edited by hand — and a warm awg0 kept knocking on the old one until the watchdog's ladder
# recreated it. The address is judged only when a layout came AFTER this daemon was set up: awg0.conf is derived, install_config
# removes it on every layout and awg_setup builds it again only when the interface is recreated. It is there — the daemon was built
# from it, and a recreate would not change the address (awg_setup takes the same file: a hand edit of awg.conf without removing it
# is the loop of the project map's rake); it is gone — a recreate builds a new one. And only an IPv4 literal: a name is resolved at
# build time (DDNS — another address without a config change), IPv6 is not our case. The daemon's live address may also move by
# itself (WireGuard roaming: the server answered from another address) — that costs one extra recreate: after it awg0.conf is there.
carrier_endpoint_fresh() {
    [ -f "$ENODIA_STATE/awg0.conf" ] && return 0
    command -v is_ipv4 >/dev/null 2>&1 || return 0      # no dns-lib (a partial update) — not judged
    _cew=$(wg_bin); [ -n "$_cew" ] || return 0
    _cec=$(sed -n 's/^[[:space:]]*Endpoint[[:space:]]*=[[:space:]]*//p' "$ACTIVE_CONF" 2>/dev/null | sed "s/#.*//" | tr -d ' \t\r')
    [ -n "$_cec" ] || return 0
    for _cex in $_cec; do
        case "${_cex##*:}" in ''|*[!0-9]*) return 0 ;; esac   # no port — not judged
        is_ipv4 "${_cex%:*}" || return 0                    # a name or an IPv6 literal — not judged
    done
    _ced=$("$_cew" show "$IFACE" endpoints 2>/dev/null | awk '{print $2}' | tr -d '\r')
    for _cex in $_ced; do
        [ "$_cex" = "(none)" ] && continue
        printf '%s\n' "$_cec" | grep -qxF -e "$_cex" || return 1
    done
    return 0
}
ensure_carrier() {
    [ -s "$ACTIVE_CONF" ] || return 1
    if ip link show "$IFACE" >/dev/null 2>&1; then
        carrier_matches_conf && return 0
        log "awg0 поднят с ДРУГИМ сервером или адресом (конфиг сменили, пока несущая была тёплым резервом) — пересоздаю"
        ip link del "$IFACE" 2>/dev/null
    fi
    for s in /etc/init.d/awg /etc/init.d/amneziawg /etc/init.d/amnezia; do
        [ -z "${ENODIA_SELECTION_INPUT:-}" ] && [ -x "$s" ] && { "$s" start >/dev/null 2>&1; break; }
    done
    if ! ip link show "$IFACE" >/dev/null 2>&1 && [ -f "$AWG_SETUP" ]; then
        _ec_gen=$(fw3_gen)
        ( cd "$ENODIA_DIR" && ENODIA_AWG_RESERVE=$ENODIA_AWG_RESERVE sh ./awg_setup.sh >/tmp/enodia-transport-awg-setup.log 2>&1 ); _ec_rc=$?
        [ "$(fw3_gen)" = "$_ec_gen" ] || FW3_WIPED=1
        # 3 — the shared Go pool deferred the warm reserve (daemon-lib.sh::go_admit): nothing was raised, return distinct rc 7.
        if [ "$_ec_rc" = 3 ]; then log "$(tail -n 1 /tmp/enodia-transport-awg-setup.log 2>/dev/null)"; return 7; fi
        [ "$_ec_rc" = 0 ] || return 1
    fi
    i=0; while [ $i -lt 15 ]; do
        ip link show "$IFACE" >/dev/null 2>&1 && return 0
        sleep 1; i=$((i+1))
    done
    return 1
}

# Переиграть ВСЕ цепочки после нашего же fw3-reload. Канонический переигрыш один —
# `vpn-toggle.sh repair` (он знает про apply-bypass, zapret, доп-выходы и «доступ домой»),
# своей копии списка тут быть не должно. Зовём ТОЛЬКО после записи .transport=awg: repair
# читает этот флаг и иначе поднял бы несущую ПРЕЖНЕГО транспорта. Рекурсии нет — на
# transport=awg repair ставит несущую инлайном, awg_setup.sh не трогает (awg0 уже поднят).
# $1 = repair | rules. awg0 НЕ ПОДНЯЛСЯ, а reload уже случился (awg_setup кончается им и при
# провале) ⇒ `rules` — тот же список без несущей: `repair` отказал бы на гарде «awg0 не поднят», и
# снесённое ждало бы ребута. Владелец переигрыша — тот, кто снёс: так он случается при ЛЮБОМ
# вызывателе `up` (откат `switch`, «Включить VPN», heal, сторож), а не у одного из них (ревью dev233).
replay_fw3() {
    [ "$FW3_WIPED" = 1 ] || return 0
    FW3_WIPED=0
    [ -f "$ENODIA_DIR/vpn-toggle.sh" ] || return 0
    log "awg_setup сделал firewall reload — переигрываю цепочки (vpn-toggle $1)"
    # The caller owns the full replay: a nested repair must not run it a second time or past the watchdog's cap.
    sh "$ENODIA_DIR/vpn-toggle.sh" "$1" --defer-replay >/dev/null 2>&1 || true
}

# Наложить awg-несущую поверх mark-core: default dev awg0 + FORWARD awg0 + MASQUERADE
# awg0 + маршрут к VPN_DNS. Это КАРРИЕР-часть split-route.sh (mark-core/ip rule —
# отдельно, тут не трогаем). Идемпотентно.
apply_awg_routing() {
    ip link set "$IFACE" up 2>/dev/null || return 1
    awg_firewall "$IFACE" || return 1
    # СВАП дефолта в боевой таблице на awg0 (маркировку/ip rule mark-core НЕ трогаем)
    if [ -n "${ENODIA_SELECTION_TOKEN:-}" ]; then
        carrier_trial_track awg 0 "$IFACE" "$(awg_daemon_pids "$IFACE" | head -n1)" amneziawg-go || return 1
    fi
    ip route replace default dev "$IFACE" table "$TABLE"
}

# Снять awg-несущую (релинквит): убрать default/FORWARD/MASQUERADE awg0. mark-core
# (ip rule + ipset MARK) ОСТАЁТСЯ -> table 1000 без default -> fail-open в main (прямой).
# awg0 НЕ удаляем — тёплый резерв для быстрого кросс-возврата.
remove_awg_routing() {
    ip route del default dev "$IFACE" table "$TABLE" 2>/dev/null
    iptables -D FORWARD -o "$IFACE" -j ACCEPT 2>/dev/null
    iptables -D FORWARD -i "$IFACE" -j ACCEPT 2>/dev/null
    iptables -t nat -D POSTROUTING -o "$IFACE" -j MASQUERADE 2>/dev/null
    mss_unclamp "$IFACE"
}

# ---- awg-СЛОТ (доп-выход, мульти-транспорт Ф2) ----------------------------------
# Дизайн: заметки разработки «мультитранспорт-дизайн». «Выход» слота = (awg, configs/<cfg>.conf):
# СВОЯ несущая awg<id> (id 2..13; awg0 = основной), свой UAPI-сокет, свой IP из конфига, default в
# table 100<id>. Марку 0x<id> и `ip rule fwmark -> table 100<id>` ставит mark-core (transport.sh
# после slot-up его переигрывает) — тут ТОЛЬКО карриер: подъём awgN + FORWARD/MASQUERADE + вывод
# endpoint'а из-под маркировки (анти-петля). БЕЗ DNS (один dnsmasq через основной слот, дизайн §DNS),
# БЕЗ guest/firewall-зоны (это awg0-специфика awg_setup.sh). КЛЮЧЕВОЕ ОТЛИЧИЕ от awg_setup.sh:
# НИКАКОГО `killall amneziawg-go` (убил бы awg0 и другие слоты!) — гасим ТОЛЬКО демон СВОЕГО awgN.
slot_iface()   { slot_map "$1" && echo "$SM_AWG"; }
slot_srcconf() { echo "$ENODIA_STATE/configs/$1.conf"; }   # исходный конфиг страны/сервера
slot_ifconf()  { echo "$ENODIA_BIN/awg$1.conf"; }        # сгенерированный stripped conf для setconf

# Погасить демон ЭТОГО iface (TERM -> добить KILL) + снять его stale UAPI-сокет. Соседей не трогает
# (PID-матч по интерфейсу — один владелец daemon-lib.sh::awg_daemon_pids; killall/pidof запрещён).
# Смерть ждём ПО ПРОЦЕССУ с шагом 0.1 с (daemon_wait_gone), а не секундными обходами /proc — первая проверка после TERM
# застаёт демона живым, и каждое снятие стоило целой секунды. Потолки прежние: 3 с на TERM, затем KILL и ещё до 5 с.
awg_kill_daemon() {   # iface, optional TERM and KILL waits in seconds
    _if="$1"
    _akd=$(awg_daemon_pids "$_if")
    for _pid in $_akd; do kill "$_pid" 2>/dev/null; done
    for _pid in $_akd; do
        daemon_wait_gone "$_pid" "${2:-3}" && continue
        kill -9 "$_pid" 2>/dev/null
        daemon_wait_gone "$_pid" "${3:-5}"
    done
    rm -f "/var/run/amneziawg/$_if.sock" "/var/run/wireguard/$_if.sock" 2>/dev/null
}
# HOW OLD THIS INTERFACE'S DAEMON IS, seconds: its start in /proc/<pid>/stat (field 22, hundredths of a second since boot)
# against the uptime. A kernel fact — no mark of ours to write, to lose, or to outlive the daemon; the clock's jumps do not touch
# it. Nothing printed, code 1 — no daemon, or the line is not the form we know. Asked by the watchdog (`slot-age`) before it
# judges a carrier that has never shaken hands: one that is seconds old has not been asked yet.
awg_daemon_age() {   # $1 = iface
    _dap=$(awg_daemon_pids "$1" | head -n 1)
    [ -n "$_dap" ] || return 1
    # the command's name stands in brackets and may hold spaces: the fields are counted after the LAST bracket (22 − 2 = 20)
    _das=$(sed 's/^.*) //' "/proc/$_dap/stat" 2>/dev/null | awk 'NR == 1 && $20 ~ /^[0-9]+$/ { print int($20 / 100) }')
    case "$_das" in ''|*[!0-9]*) return 1 ;; esac
    _dau=$(uptime_s)
    [ "$_dau" -ge "$_das" ] 2>/dev/null || return 1
    echo $((_dau - _das))
}

# Дефолтный MTU доп-выхода, когда строки MTU= в конфиге нет (у нативных .conf Amnezia её нет
# НИКОГДА). Зеркало AWG_MTU_DEFAULT из awg_setup.sh — полный разбор «почему 1376, а не 1420»
# и замеры с железа там же; правишь одно — правь и второе.
AWG_MTU_DEFAULT=1376

# Сгенерировать stripped iface-conf из configs/<cfg>.conf. Зеркало awg_setup.sh (парс Address/MTU,
# вырезание wg-quick-директив, чистка пустых I1..I5 AWG 2.0, подстановка IP в Endpoint-домен). DNS
# слоту не нужен (свой dnsmasq не поднимаем). Печатает "ADDRESS<TAB>MTU".
slot_gen_conf() {   # source, iface-conf, optional probe metadata file
    local _gen_tmp
    _src="$1"; _dst="$2"
    if [ -z "$3" ]; then
        _addr=$(grep -E '^[[:space:]]*Address[[:space:]]*=' "$_src" | head -1 | sed 's/^[^=]*=[[:space:]]*//' | cut -d',' -f1 | tr -d ' \t\r')
        _mtu=$(lbl_conf_mtu "$_src")
    fi
    # ListenPort — тоже вон (в отличие от прочего он setconf'у ВАЛИДЕН): клиенту фиксированный порт не нужен, а у второго
    # демона с тем же портом (основной awg0, другой выход, «доступ домой») порт уже занят — рукопожатия не будет НИКОГДА.
    # Имя ключа — БЕЗ учёта регистра: парсер wg читает `listenport=` так же, как `ListenPort=`, и строчная запись проходила фильтр
    # мимо (ревью 28.09.2026, круг 2). Зеркало — awg_setup.sh (генератор основного).
    _resolved=
    if [ "${TRY_PROTON_NUMERIC:-0}" != 1 ] && command -v awg_endpoint_ips >/dev/null 2>&1; then _resolved=$(awg_endpoint_ips "$_src"); fi
    # The complete result contains a private key. Create it mode 600 and
    # keep the previous file if the output sink fails.
    _gen_tmp=$(mktemp "$_dst.XXXXXX") || return 1
    lbl_commit_out_as "$_gen_tmp" "$_dst" awk -v endpoints="$_resolved" -v meta="$3" '
        BEGIN { split(endpoints, ip, "\n") }
        { t = tolower($0) }
        meta!="" && /^[[:space:]]*Address[[:space:]]*=/ && !a++ {
            addr=$0; sub(/^[^=]*=/,"",addr); sub(/,.*/,"",addr); gsub(/[ \t\r]/,"",addr)
        }
        meta!="" && /^[[:space:]]*MTU[[:space:]]*=/ && !m++ {
            mtu=$0; gsub(/\r/,"",mtu); sub(/^[^=]*=[[:space:]]*/,"",mtu); sub(/#.*/,"",mtu); sub(/[[:space:]]*$/,"",mtu)
            mtu=mtu~/^[1-9][0-9]*$/ ? substr(mtu,1,5) : ""
        }
        t ~ /^[[:space:]]*(address|dns|mtu|table|preup|postup|predown|postdown|saveconfig|listenport)[[:space:]]*=/ { next }
        /^[[:space:]]*I[1-5][[:space:]]*=[[:space:]]*$/ { next }
        t ~ /^[[:space:]]*endpoint[[:space:]]*=/ {
            if (ip[++peer] != "") $0 = "Endpoint = " ip[peer]
            if (meta!="" && peer==1) {
                ep=$0; sub(/^[^=]*=/,"",ep); gsub(/[[:space:]]/,"",ep); sub(/:[0-9]+$/,"",ep)
            }
        }
        meta!="" && /^[[:space:]]*(Jc|Jmin|Jmax|S[1-4]|H[1-4]|I[1-5])[[:space:]]*=/ {
            sig=sig length($0) ":" $0
        }
        { print }
        END {if (meta!="") {printf "%s\t%s\n%s\n%s\n",addr,mtu,ep,sig > meta; if(close(meta)!=0) exit 1}}
    ' "$_src" || return 1
    [ -n "$3" ] || printf '%s\t%s\n' "$_addr" "$_mtu"
}

# KEEPALIVE ВЫХОДУ ОБЯЗАТЕЛЕН — по нему сторож судит, жив ли выход. WireGuard обновляет рукопожатие, лишь когда через туннель
# ИДУТ ПАКЕТЫ, а у выхода без трафика (привязок нет, устройство спит) их нет никогда: возраст рукопожатия растёт линейно, на
# HS_DEAD сторож объявлял ЖИВОЙ выход мёртвым, гасил его и слал письмо «сервер не отвечает» — каждые пару минут по кругу (замер
# на BE3600 тестера 10.09.2026: исправный awg0 вёл себя так же, его не судили лишь потому, что он был резервом). У нативных
# `.conf` Amnezia строки PersistentKeepalive обычно нет вовсе. С keepalive пакет уходит каждые 25 с, ключи обновляются раз в
# ~2 мин, и «рукопожатие старше HS_DEAD» снова значит «сервер не отвечает». Своё значение конфига уважаем, пока оно НЕ ДЛИННЕЕ
# нашего: при keepalive 100–120 с рукопожатие без трафика стареет до 120 + keepalive ≥ HS_DEAD (180), и ложная «смерть»
# возвращалась бы (ревью 27.09.2026) — такое опускаем до 25. amneziawg печатает значение диапазоном («25-35»): судим по
# первому числу. Тот же предикат «keepalive годен» — у сторожа (watchdog.sh slot_health_sweep, SLOT_KA_MAX = это число).
# Ставим В ЖИВОЙ ДЕМОН (`awg set`), а не в текст конфига: так и тёплый выход, поднятый старой версией без keepalive, получает
# его на ближайшем slot-up (сторож зовёт его сам, когда keepalive не годен).
SLOT_KEEPALIVE=25
slot_keepalive() {   # $1 = iface
    [ -x "$ENODIA_BIN/awg" ] || return 0
    "$ENODIA_BIN/awg" show "$1" persistent-keepalive 2>/dev/null | awk -v cap="$SLOT_KEEPALIVE" '$2=="off" || $2+0>cap {print $1}' | while read -r _kp; do
        [ -n "$_kp" ] && "$ENODIA_BIN/awg" set "$1" peer "$_kp" persistent-keepalive "$SLOT_KEEPALIVE" 2>/dev/null
    done
    return 0
}

# Raise the carrier awgN (id, cfg name). 0 = awgN exists AND its server's address is out of the marking. Idempotent: a live iface is
# warm, the config is not rebuilt; absent = build the conf + anti-loop + start the daemon + IP/MTU/up.
# THE ANTI-LOOP GOES IN BEFORE THE FIRST PACKET (BE7000 10.10.2026, an exit to WARP). It used to come AFTER the raise. An exit's
# server may sit in iplist_set (WARP — always: Cloudflare's range), and by the time an exit is raised the main carrier's default is
# already in table 1000 — so the exit's first handshake left with mark 0x1 into the MAIN tunnel, and only then the anti-loop moved
# the flow to the direct path, in the middle of a session that had no handshake of its own there. Measured on a fresh WARP exit:
# handshake present, rx=184 bytes in 20 s, the check of a server through the road just created read «нет ответа»; data came ~15 s
# later, with the next handshake. The return probe (cmd_slot_probe), which has always ordered it this way, carried at once: the
# server riding that road shook hands 2 s after the road was back. The carrier did not come up — the anti-loop is removed: an exit's
# address in the store means «its carrier is up» (road.sh derives its rules from it).
slot_road_wire() {
    [ -f "$ENODIA_DIR/road.sh" ] || return 0
    sh "$ENODIA_DIR/road.sh" wire || sh "$ENODIA_DIR/road.sh" mtu-fix
}
command -v awg_proton_handoff >/dev/null 2>&1 ||
    awg_proton_handoff() { [ "$1" != carrier-setconf ] || "$ENODIA_BIN/awg" setconf "$2" "$3"; }
slot_carrier_up() {   # $1 = id ; $2 = cfg ; SLOT_FRESH=1 — the daemon was started by this call (a warm one is 0)
    _id="$1"; _cfg="$2"; _if=$(slot_iface "$_id"); SLOT_FRESH=0
    if ip link show "$_if" >/dev/null 2>&1 && awg_peers_match "$(wg_bin)" "$_if" "$(slot_srcconf "$_cfg")"; then
        ip link set "$_if" up 2>/dev/null || return 1
        slot_keepalive "$_if"
        slot_exclude_endpoint "$_id" "$_cfg"
        return 0
    fi
    awg_proton_handoff carrier-yield || return 1
    if ip link show "$_if" >/dev/null 2>&1; then
        cmd_slot_down "$_id"
        ip link show "$_if" >/dev/null 2>&1 && return 1
    fi
    awg_go_admit exit "$_id" "слот №$_id" "$_if" || return $?
    _am=$(slot_carrier_conf "$_id" "$_cfg") || { go_release; return 1; }
    slot_exclude_endpoint "$_id" "$_cfg"                # the anti-loop BEFORE the first packet (see the header)
    slot_carrier_start "$_id" "$_am" && { SLOT_FRESH=1; return 0; }
    go_release
    carrier_endpoint "$_id" ""   # withdraw the failed cold publication
    return 1
}
# Собрать ifconf выхода из его конфига: печатает "ADDRESS<TAB>MTU" (вывод slot_gen_conf), 1 — поднимать нечего (причина
# строкой в лог). Отдельно от старта ради ПРОБЫ возврата (cmd_slot_probe): ей анти-петлю ставить МЕЖДУ сборкой и первым пакетом,
# а Endpoint-домен резолвится при сборке — пересобери она конфиг второй раз, исключён был бы один адрес, а стучались бы в другой.
slot_carrier_conf() {   # $1 = id ; $2 = cfg
    # stdout функции — её РЕЗУЛЬТАТ (зовут через `$(…)`), поэтому сообщения строго в stderr — как у slot_gen_conf.
    _src=$(slot_srcconf "$2")
    [ -f "$_src" ] || { log "слот №$1: нет конфига $_src" >&2; return 1; }
    [ -x "$ENODIA_BIN/amneziawg-go" ] && [ -x "$ENODIA_BIN/awg" ] || { log "слот №$1: нет бинарей amneziawg-go/awg" >&2; return 1; }
    _scc=$(slot_gen_conf "$_src" "$(slot_ifconf "$1")") ||
        { log "слот №$1: не удалось записать конфиг интерфейса" >&2; return 1; }
    [ -n "$(printf '%s' "$_scc" | cut -f1)" ] || { log "слот №$1: в $_src нет Address — awgN был бы без IPv4, не поднимаю" >&2; return 1; }
    printf '%s\n' "$_scc"
}
# Стартовать демон awgN на УЖЕ собранном ifconf: $2 — вывод slot_carrier_conf.
slot_carrier_start() {   # $1 = id ; $2 = "ADDRESS<TAB>MTU"
    awg_if_start "$(slot_iface "$1")" "$(slot_ifconf "$1")" "$2" "слот №$1"
}
awg_go_admit() {   # role, id, who, iface -> 0 admitted (or reused), 7 deferred
    command -v go_admit_log >/dev/null 2>&1 || return 0
    go_admit_log awg "$1" "$2" "$3: $4 не поднимаю"
}
# daemon_exec_nofile runs this in its child. Only the disposable daemon inherits the high OOM score.
awg_launch() {
    if command -v go_test_oom_arm >/dev/null 2>&1; then go_test_oom_arm "${GO_RELAXED:-0}" || return 126
    elif [ "${GO_RELAXED:-0}" = 1 ]; then return 126; fi
    env AWG_TEST_ID="$_ais_i" "$@"
}
try_proton_key_free() {
    [ -n "${TRY_PROTON_PUB:-}" ] || return 0
    if [ "$TRY_PROTON_LINK" = 1 ]; then clock_sample || return 4; _tbegin=$CLOCK_SAMPLE; fi
    [ ! -f "${TRY_CANCEL:-}" ] || return 5
    [ ! -f "$ENODIA_DIR/proton.sh" ] || [ ! -e "${ENODIA_PROTON_RAM:-/tmp}/enodia-proton-start.lock" ] || return 5
    awg_probe_client_holder "$ENODIA_BIN/awg" "$TRY_PROTON_PUB" "$TRY_IF" probe >/dev/null
}
# An AmneziaWG daemon on interface $1 from an ALREADY built ifconf $2 ($3 — "ADDRESS<TAB>MTU", $4 — who, for the log). ONE start code
# for an exit (slot_carrier_start) and the config probe (cmd_try): GOMEMLIMIT, the wait for the interface, keepalive before the first
# packet — no second copy.
awg_if_start() {   # $1 = iface ; $2 = ifconf ; $3 = "ADDRESS<TAB>MTU" ; $4 = кто
    _if="$1"; _dst="$2"; _wh="$4"
    if [ -f "$ENODIA_DIR/awg-probe-lib.sh" ] && grep -qxF '# enodia-origin: proton' "$_dst"; then
        . "$ENODIA_DIR/awg-probe-lib.sh"
        awg_probe_guard_origin "$_dst" "$_if" "$ENODIA_BIN/awg" >/dev/null ||
            { log "$_wh: клиентский ключ Proton уже используется или не удалось проверить его"; return 4; }
    fi
    # A job also restarts exits. Only its disposable probe yields to the watchdog.
    case "$_if" in awg[2-9]|awg1[0-3]) _ais_r=exit; _ais_i=${_if#awg} ;; *) _ais_r=test; _ais_i=$_if ;; esac
    _ais_run=env
    if [ "$_ais_i" = awgt0 ] && [ "${ENODIA_GO_RETURN_PROBE:-}" != 1 ]; then
        [ -z "${TRY_CANCEL:-}" ] || ! wd_tick_alive || return 8
        _ais_run=awg_launch; _ais_i=quick-awgt0
        case "${TRY_WARP_PHASE:-}:${TRY_PROTON_SPEED:+speed}" in
            full:*|*:speed) _ais_i=speed-awgt0 ;;
            sample:*) _ais_i=sample-awgt0 ;;
        esac
    fi
    _addr=$(printf '%s' "$3" | cut -f1); _mtu=$(printf '%s' "$3" | cut -f2)
    awg_kill_daemon "$_if"                      # добить возможный stale-демон/сокет ИМЕННО этого интерфейса
    # Compute the address after the old daemon and its interface row are gone,
    # otherwise restarting an exit sees its own /24 and narrows to /32.
    if ! command -v ip_tunnel_addr >/dev/null 2>&1 && [ -f "$ENODIA_DIR/ip-lib.sh" ]; then . "$ENODIA_DIR/ip-lib.sh"; fi
    if command -v ip_tunnel_addr >/dev/null 2>&1; then _addr=$(ip_tunnel_addr "$_addr") || return 1
    else _addr=${_addr%%/*}; fi
    # THE SHARED GO POOL (daemon-lib.sh::go_admit, MOD-1b), asked after the old daemon of this interface is gone: an exit (the main
    # carrier's road — protected, never deferred; any other exit — optional) or the probe's awgt0 (a test, the lowest rank). Deferred —
    # no daemon, rc 7, the words in the log; the exit stays configured and the next tick asks again with the cap recalculated.
    _ais_since=; _ais_tries=0
    while :; do
        [ -z "${TRY_PROBE_CUTOFF:-}" ] || probe_time_left "$TRY_PROBE_CUTOFF" || return 12
        if ! awg_go_admit "$_ais_r" "$_ais_i" "$_wh" "$_if"; then
            # Recount after a panel poll. Never sleep with the pool lock or a lease held.
            # The watchdog's repick passes its PID too, but has no cancel file.
            [ "$_ais_run" = awg_launch ] && [ -n "${TRY_JOB_PID:-}" ] && [ -n "${TRY_CANCEL:-}" ] || return 7
            _ais_now=$(uptime_s)
            # One deadline from the first refusal. Re-evaluate the reason each
            # time so a finished server check never hides a permanent shortage.
            [ -n "$_ais_since" ] || _ais_since=$_ais_now
            _ais_limit=10; _ais_fail=7
            if [ "${GO_POOL_TEST:-0}" = 1 ]; then _ais_limit=30; _ais_fail=10; fi
            [ "$_ais_now" -lt "$((_ais_since + _ais_limit))" ] && [ "$_ais_tries" -lt "$_ais_limit" ] || return "$_ais_fail"
            _ais_tries=$((_ais_tries + 1))
            sleep 1
            [ ! -f "$TRY_CANCEL" ] && [ -d "/proc/$TRY_JOB_PID" ] || return 1
            wd_tick_alive && return 8
            continue
        fi
        # Match both the lease lookup and the child's AWG_TEST_ID to the charge.
        [ "$_ais_run" != awg_launch ] || _ais_i=$GO_JUDGED_ID
        # Older net-tune versions print usage for an unknown verb. Only pass a well-formed cap.
        go_quiet daemon_exec_nofile "$_ais_run" $(sh "$ENODIA_DIR/net-tune.sh" memlimit-env awg "$_ais_r" "$_ais_i" 2>/dev/null | grep -E '^GOMEMLIMIT=[0-9]+MiB$') "$ENODIA_BIN/amneziawg-go" "$_if"; _ais_rc=$?
        _ais_relaxed=${GO_RELAXED:-0}   # go_release clears the grant, including its guard
        go_release
        [ "$_ais_rc:$_ais_relaxed" = 126:1 ] && [ "${GO_NO_RELAX:-0}" != 1 ] || break
        GO_NO_RELAX=1
    done
    [ "$_ais_rc" = 0 ] || { log "$_wh: amneziawg-go $_if не стартовал"; return 1; }
    _i=0; while ! ip link show "$_if" >/dev/null 2>&1 && [ "$_i" -lt 10 ]; do sleep 1; _i=$((_i+1)); done
    ip link show "$_if" >/dev/null 2>&1 || { log "$_wh: $_if не появился"; awg_kill_daemon "$_if"; return 1; }
    # setconf rejects a config WHOLE (wg-quick lines, a name in Endpoint, empty I1..I5) — the interface would stay without a peer: an
    # exit «up» swallowing its groups' traffic, the probe reading «the server is silent». Not accepted — no start (review s.118).
    if [ "$_ais_r" = exit ]; then
        awg_proton_handoff carrier-setconf "$_if" "$_dst"
    else
        try_proton_key_free || return "$?"
        "$ENODIA_BIN/awg" setconf "$_if" "$_dst"
    fi || {
        _ais_rc=$?
        [ "$_ais_rc" = 5 ] || log "$_wh: awg setconf отверг конфиг $_if"
        awg_kill_daemon "$_if"; ip link del "$_if" 2>/dev/null
        return "$_ais_rc"
    }
    slot_keepalive "$_if"
    ip a add "$_addr" dev "$_if" 2>/dev/null
    ip link set dev "$_if" mtu "${_mtu:-$AWG_MTU_DEFAULT}" 2>/dev/null
    ip link set up "$_if" || { awg_kill_daemon "$_if"; ip link del "$_if" 2>/dev/null; return 1; }
}

# The Endpoint host from a GENERATED ifconf (slot_gen_conf already put the IP in place of a name), port cut. Exits and the probe — one
# parse.
ifconf_ep_host() { grep -E '^[[:space:]]*Endpoint' "$1" 2>/dev/null | head -1 | awk -F'= *' '{print $2}' | sed 's/:[0-9]*$//; s/[[:space:]]//g'; }

# Вывести endpoint слота из-под маркировки (анти-петля). Берём IP из СГЕНЕРИРОВАННОГО ifconf (там
# Endpoint уже подставлен как IP). Аддитивно, не затирая основной endpoint-bypass (apply-bypass).
slot_exclude_endpoint() {   # $1 = id, $2 = config
    _id="$1"
    _ep=$(ifconf_ep_host "$(slot_ifconf "$_id")")
    if echo "$_ep" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; then
        awg_publish_endpoint "$_id" "$_ep" "${2:+awg/$2}"
    else
        log "слот №$_id: endpoint не IPv4/не определён — пропуск анти-петли"
    fi
}

awg_firewall() {
    ipt_top FORWARD -o "$1" -j ACCEPT || return 1
    ipt_top FORWARD -i "$1" -j ACCEPT || return 1
    iptables -t nat -C POSTROUTING -o "$1" -j MASQUERADE 2>/dev/null || iptables -t nat -A POSTROUTING -o "$1" -j MASQUERADE || return 1
    mss_clamp "$1"
}

# The carrier installs its route. mark-core owns the fwmark rules.
slot_apply_routing() {   # $1 = id
    _id="$1"; _if=$(slot_iface "$_id"); _tab=$(slot_table "$_id")
    ip link set "$_if" up 2>/dev/null || return 1
    awg_firewall "$_if" || return 1
    slot_install_default "$_if" "$_tab"
}
slot_remove_routing() {   # $1 = id
    _id="$1"; _if=$(slot_iface "$_id"); _tab=$(slot_table "$_id")
    ip route del default dev "$_if" table "$_tab" 2>/dev/null
    iptables -D FORWARD -o "$_if" -j ACCEPT 2>/dev/null
    iptables -D FORWARD -i "$_if" -j ACCEPT 2>/dev/null
    iptables -t nat -D POSTROUTING -o "$_if" -j MASQUERADE 2>/dev/null
    mss_unclamp "$_if"
}

# A FRESH DAEMON SHAKES HANDS BEFORE THE FLUSH (BE7000 10.10.2026). The answer to a carrier's first handshake needs the conntrack
# entry its own request made; `ct_flush` half a second after the start threw that entry away, the answer came as a NEW packet from
# WAN and the firewall dropped it — so every raise cost a handshake retry. Measured three times on a WARP exit: tx=1606, rx=0 until
# +5.6 s, and a count-only rule saw exactly one 120-byte packet from the server in state NEW. The return probe never had it: it waits
# for the handshake before it routes and flushes. Up to SLOT_HS_WAIT seconds by the short poll's step (daemon-lib.sh); a server that
# does not answer in time — the flush goes on as before, the retry is the daemon's.
SLOT_HS_WAIT=3
slot_wait_hs() {   # $1 = iface, [$2 = seconds] -> 0 — the handshake is there
    # Inside an update the screen says it: «сейчас выход №N «имя»: жду рукопожатия с сервером» (prog-lib.sh). A subshell — the library
    # and what it loads stay out of this plugin's names; loaded only under the update's flag.
    if [ "${ENODIA_UPD_PROG:-}" = 1 ] && [ -f "$ENODIA_DIR/prog-lib.sh" ]; then ( . "$ENODIA_DIR/prog-lib.sh"; prog_nowd hs ) 2>/dev/null; fi
    daemon_step_init; _swn=0
    _sw_deadline=
    [ -z "$2" ] || _sw_deadline=$(( $(uptime_s) + $2 ))
    while [ "$_swn" -lt $((${2:-SLOT_HS_WAIT} * DAEMON_STEP_Q)) ]; do
        if [ -n "$_sw_deadline" ]; then
            [ "$(uptime_s)" -lt "$_sw_deadline" ] && ! carrier_barred || return 1
        fi
        _swh=$("$ENODIA_BIN/awg" show "$1" latest-handshakes 2>/dev/null | awk 'NR==1{print $2+0}')
        [ "${_swh:-0}" -gt 0 ] && return 0
        # A provider can swallow ONE flow whole while the server answers the next one at once (BE7000 -> Proton, 31.12.2026: 1 raise of
        # 14, 18 s and 0 bytes, a new source port shook hands in 3 s). The daemon keeps its port for every retry, so one still
        # silent at this very reading moves on, after its own second try at 5 s.
        [ "$_swn" = 0 ] || [ $((_swn % (7 * DAEMON_STEP_Q))) != 0 ] || "$ENODIA_BIN/awg" set "$1" listen-port 0 2>/dev/null
        daemon_step; _swn=$((_swn + 1))
    done
    return 1
}

# A WARP JOB KEEPS THIS CONFIG'S EXITS DOWN ON PURPOSE (warp.sh `repick <cfg> own`: the ports are asked with the config's own
# key, and the server holds ONE session per key) → 0. Every raise of an exit's carrier ends here — the watchdog's sweep and return
# probe, `slots-up` of a saved group or geo rule, of the rule repair, of «Включить VPN», of a component's restart, the panel's
# verbs — so here is where it is refused: an exit raised on the old port in the middle of the pick takes the session from the
# probe, and a port that passes reads «cut» (review s.128). The owner answers (`holds`: the name it wrote AND its job alive);
# the pick brings the exits back itself, having dropped the hold first — its own raise is not refused.
slot_held() {   # $1 = cfg
    [ -f "$ENODIA_DIR/warp.sh" ] || return 1
    sh "$ENODIA_DIR/warp.sh" holds "$1" >/dev/null 2>&1
}
# Контракт слота (transport.sh _slot_dispatch): slot-up <id> <cfg> / slot-down <id>.
cmd_slot_up() {   # $1 = id, $2 = cfg
    _id="$1"; _cfg="$2"
    case "$_id" in [2-9]|1[0-3]) ;; *) log "слот: id = 2..13"; return 1 ;; esac
    [ -n "$_cfg" ] && [ "$_cfg" != '-' ] || { log "слот №$_id: awg-выходу нужен конфиг (configs/<имя>.conf)"; return 1; }
    slot_held "$_cfg" && { log "слот №$_id: не поднимаю — на его конфиге идёт подбор порта WARP, выход вернёт сам подбор"; return 1; }
    # КЛЮЧ ЗАНЯТ — НЕ ПОДНИМАЕМ (последний рубеж; форма отказывает раньше — slots.sh add/set/enable). Сюда доходит то, что мимо
    # формы: импорт бэкапа с чужого роутера, ручная правка `.slots`, перезалитый файл конфига. Поднятый выход на чужом ключе
    # выбивал бы сессию у основного канала или соседа и гас бы сам. Судим по ФАКТУ (`live`: сессию занимает живой awg0, живой
    # сосед или основной-AmneziaWG), а не по намерению: иначе снимался бы и РАБОТАЮЩИЙ выход, чей ключ лишь числится за
    # выключенным соседом или за `awg.conf` при основном VLESS (ревью 27.09.2026). Отказ ПУСТОЙ: живую несущую выхода снимаем,
    # трафик выхода идёт по его запасному пути; причину видит панель (`key_clash` выхода). Гард по наличию `-f` (C27): без
    # slots.sh судить нечем — прежний путь.
    if [ -f "$ENODIA_DIR/slots.sh" ] && _kb=$(sh "$ENODIA_DIR/slots.sh" key-holder "$_cfg" "$_id" live 2>/dev/null); then
        log "слот №$_id: не поднимаю — $_kb"
        ip link show "$(slot_iface "$_id")" >/dev/null 2>&1 && cmd_slot_down "$_id"
        return 1
    fi
    slot_carrier_up "$_id" "$_cfg"; _scu_rc=$?
    [ "$_scu_rc" != 7 ] || return 7
    if [ "$_scu_rc" != 0 ]; then
        log "слот №$_id: несущая awg не поднялась → выход живёт по fallback-политике (mark-core)"
        return 1
    fi
    slot_apply_routing "$_id" || { cmd_slot_down "$_id"; return 1; }
    # The road's MTU ceiling (road.sh): mtu-fix ran at the anti-loop — BEFORE the interface; an exit that itself rides a road would
    # keep its MTU above the road's ceiling. The return probe has the same line.
    slot_road_wire >/dev/null 2>&1
    [ "$SLOT_FRESH" = 1 ] && slot_wait_hs "$(slot_iface "$_id")"
    ct_flush_slot "$_id"   # only this exit's flows (ct-lib.sh): a global flush tore the whole house on every flap
    log "слот №$_id: awg-несущая $(slot_iface "$_id") в table $(slot_table "$_id") (конфиг $_cfg)"
    return 0
}
cmd_slot_down() {   # $1 = id
    _id="$1"
    case "$_id" in [2-9]|1[0-3]) ;; *) log "слот: id = 2..13"; return 1 ;; esac
    _if=$(slot_iface "$_id")
    slot_remove_routing "$_id"
    carrier_endpoint "$_id" ""
    awg_kill_daemon "$_if"                      # гасим демон (владелец TUN) — TUN уходит следом
    ip link del "$_if" 2>/dev/null              # cleanup, если TUN пережил демон
    ct_flush_slot "$_id"
    if [ -e "/sys/class/net/$_if" ] || ip link show "$_if" >/dev/null 2>&1; then
        log "слот №$_id: интерфейс $_if остался после отключения"
        return 1
    fi
    log "слот №$_id: awg-несущая $_if снята"
    return 0
}

# ВОЗВРАТ СНЯТОГО ВЫХОДА — ПРОБА СЕРВЕРА БЕЗ ПЕРЕПРОВОДКИ (тестер 02.10.2026: выход, снятый сторожем, лежал до ручного «выключить
# и включить» или ребута). Пробовать полным slot-up нельзя: он кончается сбросом соединений выхода (до 20.10.2026 — всего дома), — и
# на лежащем сервере сторож платил бы этим на каждой попытке. Проба — свой awgN БЕЗ маршрута в table 100N: mark-core судит выход
# по default в 100N (slots.sh slot_state — так же), значит метки выхода по-прежнему едут запасным путём, а панель видит то же
# состояние. Анти-петля — ДО первого пакета: иначе рукопожатие ушло бы в основной туннель (IP сервера в iplist_set) и «прошло»
# там, где прямой путь к серверу закрыт, — выход вернулся бы, чтобы через три минуты лечь снова. Первый пакет шлёт keepalive на
# подъёме (slot_keepalive до `ip link set up`). Рукопожатие есть — достраиваем выход ровно как slot-up (маршрут + ct_flush_slot), нет —
# снимаем всё поднятое; сброса соединений у неудачной попытки нет. Коды: 0 — выход вернулся · 1 — сервер не ответил · 3 — ключ занят
# живым держателем: сервер ни при чём, причину покажет панель (key_clash) · 4 — несущая не встала (нет конфига, программы AmneziaWG,
# демон не стартовал; причина строкой выше): сервер НЕ СУДИЛИ, и письмо «сервер не отвечает» было бы неправдой · 5 — несущая уже
# есть (её держит кто-то другой — панель, heal) or the Proton handoff refused · 6 — выход выключили или перевели на другой
# конфиг, пока шла проба (verbs панели лока не берут): поднятое снято, вердикта нет (ревью с.93, круг 2 — прежде выключенный выход
# мог остаться с живым awgN и маршрутом до ребута).
# Реестр: выход всё ещё включён, AmneziaWG и на этом конфиге? Без slots.sh судить нечем — считаем «да».
slot_reg_is() {   # $1 = id ; $2 = cfg
    [ -f "$ENODIA_DIR/slots.sh" ] || return 0
    _sri=$(sh "$ENODIA_DIR/slots.sh" show "$1" 2>/dev/null)
    [ "$(printf '%s' "$_sri" | cut -f6)" = on ] && [ "$(printf '%s' "$_sri" | cut -f3)" = awg ] && [ "$(printf '%s' "$_sri" | cut -f4)" = "$2" ]
}
SLOT_PROBE_WAIT=15   # с: живой сервер отвечает за доли секунды; не дошедшую инициацию WireGuard повторяет через 5 с
cmd_slot_probe() {   # $1 = id, $2 = cfg
    _id="$1"; _cfg="$2"
    case "$_id" in [2-9]|1[0-3]) ;; *) log "слот: id = 2..13"; return 4 ;; esac
    [ -n "$_cfg" ] && [ "$_cfg" != '-' ] || { log "слот №$_id: awg-выходу нужен конфиг (configs/<имя>.conf)"; return 4; }
    _if=$(slot_iface "$_id")
    # Несущая уже есть — пробовать нечего: её поднял кто-то другой (heal, панель), судить её будет следующий тик по рукопожатию.
    ip link show "$_if" >/dev/null 2>&1 && return 5
    # A WARP pick holds the config (slot_held): no probe either, and no verdict — the same code as «somebody else has it».
    slot_held "$_cfg" && { log "слот №$_id: пробу возврата не делаю — на его конфиге идёт подбор порта WARP"; return 5; }
    if [ -f "$ENODIA_DIR/slots.sh" ] && _kb=$(sh "$ENODIA_DIR/slots.sh" key-holder "$_cfg" "$_id" live 2>/dev/null); then
        log "слот №$_id: пробу возврата не делаю — $_kb"
        return 3
    fi
    awg_proton_handoff carrier-yield || return 5
    awg_go_admit exit "$_id" "слот №$_id" "$_if" || return $?
    _am=$(slot_carrier_conf "$_id" "$_cfg") || { go_release; return 4; }
    slot_reg_is "$_id" "$_cfg" || { go_release; return 6; }       # выключили/сменили, пока тик шёл к нам — ничего не поднимаем
    slot_exclude_endpoint "$_id" "$_cfg"                # проба: анти-петля ДО первого пакета (см. шапку)
    _spr=4; _spp=""; _spr_route=0
    # Пока собирали конфиг (резолв Endpoint — секунды), выход могла поднять панель: slot_carrier_start первым делом гасит демон на
    # awgN — чужой, — так что ещё раз спрашиваем, прежде чем стартовать (ревью с.96, круг 3).
    if ip link show "$_if" >/dev/null 2>&1; then go_release; log "слот №$_id: пока собирали конфиг, выход поднял кто-то другой — пробу не начинаю"; return 5; fi
    if slot_carrier_start "$_id" "$_am"; then
        _spr=1
        # ДЕМОН ЭТОЙ ПРОБЫ — по пиду (ревью с.93, круг 3). За 15 секунд панель может сменить выходу сервер или выключить и
        # включить его (slots.sh: slot-down гасит наш демон, slot-up рождает НОВЫЙ awgN с маршрутом и анти-петлёй). Интерфейс тот же
        # по имени, и уборка по имени снесла бы выход, поднятый панелью, — а при fallback=main его трафик ушёл бы напрямую.
        _spp=$(awg_daemon_pids "$_if")
        # Демона нет уже сейчас — несущая не встала (сервер не судили): код 4, а не 15 с ожидания и «сервер не отвечает» (ревью с.96).
        [ -n "$_spp" ] || { _spr=4; log "слот №$_id: amneziawg-go $_if умер сразу после старта — несущая не встала"; }
        _w=0
        while [ -n "$_spp" ] && [ "$_w" -lt "$SLOT_PROBE_WAIT" ]; do
            # Демон сменился — выход теперь чужой: судить его будет следующий тик, а наше снимать нечего (код 5, как «несущая уже есть»).
            [ "$(awg_daemon_pids "$_if")" = "$_spp" ] || { _spr=5; break; }
            # Интерфейс новый: любая ненулевая отметка — рукопожатие ЭТОЙ пробы, возраст считать не нужно.
            _hs=$("$ENODIA_BIN/awg" show "$_if" latest-handshakes 2>/dev/null | awk 'NR==1{print $2+0}')
            if [ "${_hs:-0}" -gt 0 ]; then
                # Последняя сверка перед маршрутом: выход выключили или сменили за эти секунды — маршрут не ставим, поднятое снимаем.
                if ! slot_reg_is "$_id" "$_cfg"; then _spr=6; break; fi
                _spr_route=1
                slot_apply_routing "$_id" || { _spr=4; break; }
                # Потолок MTU дороги (road.sh): mtu-fix бежал при анти-петле — ДО интерфейса, и вернувшийся выход ехал бы по WARP 1280
                # со своими 1376 (ревью с.118, круг 2). slot-up does the same: its anti-loop also goes in before the first packet.
                slot_road_wire >/dev/null 2>&1
                ct_flush_slot "$_id"
                log "слот №$_id: сервер ответил за ${_w}с — awg-несущая $_if снова в table $(slot_table "$_id") (конфиг $_cfg)"
                return 0
            fi
            sleep 1; _w=$((_w+1))
        done
        case "$_spr" in
            6) log "слот №$_id: выход выключили или сменили, пока шла проба, — поднятое снимаю, маршрут не ставлю" ;;
            1) log "слот №$_id: сервер не ответил за ${SLOT_PROBE_WAIT}с — выход остаётся на запасном пути" ;;
        esac
    elif [ "$?" = 5 ]; then
        _spr=5
    fi
    # Уборка — ТОЛЬКО своего: демон на интерфейсе уже не наш (панель подняла выход заново) — ни демона, ни интерфейса, ни
    # анти-петли не трогаем. Нашего нет вовсе — его снял чужой slot-down, и, может быть, slot-up той же панели уже ставит
    # анти-петлю нового сервера: снятая нами, она отправила бы рукопожатие выхода в основной туннель. Уборка — за тем, кто снял.
    _spn=$(awg_daemon_pids "$_if")
    if [ -n "$_spp" ] && [ "$_spn" != "$_spp" ]; then
        if [ -n "$_spn" ]; then log "слот №$_id: пока шла проба, выход поднял кто-то другой (панель) — его не трогаю"
        else log "слот №$_id: демон пробы снят кем-то другим (панель) — уборка за ним"; fi
        return 5
    fi
    # Демон тот же, но выход ДОСТРОИЛ кто-то другой: тёплый slot-up (сохранение группы или гео, heal replay) взял наш awgN как есть и
    # положил маршрут в 100N. Уборка снесла бы достроенный выход, а ip rule смотрел бы в пустую таблицу (ревью с.96, круг 2).
    if [ -n "$_spp" ] && ip route show table "$(slot_table "$_id")" 2>/dev/null | grep -q "^default dev $_if"; then   # not-wan: несущая СЛОТА (table 100N)
        log "слот №$_id: пока шла проба, выход достроил кто-то другой (slot-up) — его не трогаю"
        return 5
    fi
    [ "$_spr_route" = 0 ] || slot_remove_routing "$_id"
    awg_kill_daemon "$_if"
    ip link del "$_if" 2>/dev/null
    carrier_endpoint "$_id" ""   # withdraw the failed return probe publication
    return "$_spr"
}

# CONFIG PROBE — DOES THE SERVER CARRY DATA FROM HERE, not «is there a handshake» (`try <config> <URL> [s]`): the ISP lets a WireGuard
# handshake through and cuts the flow right after it (WARP on port 2408: a handshake, 92 bytes of answer, then silence; BE7000
# 10.10.2026, dev notes «сервер-через-WARP-дизайн» §10). A throwaway interface TRY_IF on a copy of the config (slot_gen_conf: the same
# cleaning and Endpoint resolve as an exit's), a request to the URL THROUGH it (`curl --interface`), the body to stdout — the caller
# judges it; the live awg0/awgN/awgs0 are untouched. The packets to the server leave past every mark: `ip rule to <server> lookup
# main` before all of ours (82…99) — a server address in iplist_set would carry the handshake into the main tunnel, and the probe
# would «pass» where the direct path is closed. No routes, no iptables, no ct_flush: only the probe's own request uses the interface,
# and without a route the kernel sends it by the device binding. Cleanup — in the verb process's EXIT trap (rule, daemon, interface,
# key-copy directory, lock). stdout — the answer body only, reasons — stderr. Codes: 0 — an answer · 1 — no answer · 4 — the interface didn't
# come up (no config, no AmneziaWG programs, no address; Endpoint not IPv4 — nothing to take past the marks) · 5 — another probe runs.
# TRY_ROAD=<config name> — the probed config's ROAD (road.sh): its server's address rides another exit, and the probe goes the same
# way. Directly it met the ISP's block (a false «never carried» of an Amnezia Premium standby key), and its pref-51 rule took the LIVE
# carrier's packets to the same address off the road for the probe's seconds (review s.136 r2, M3). The road in effect (road.sh
# mtu-cap answers only for a working one) and its exit carrying (its table has a route) — by that table, the probe's MTU capped as a
# rider's; the road exit down — direct, as the carrier itself then goes (fail-open). A road rule that already stands for the ADDRESS
# (road.sh's pref 82–87 — per address, whichever config) wins over the config's own: a live carrier to that address rides it.
TRY_IF=awgt0
TRY_PREF=51
# The config copy with the private key lives in a PRIVATE directory made by THIS run (mkdir fails on anything already there — a
# planted file or symlink): a fixed path in shared /tmp would be truncated and written in place with ITS owner and mode (review
# s.118). RAM, 700, removed by the cleanup.
TRY_DIR=/tmp/enodia-awg-try.d
TRY_CONF="$TRY_DIR/conf"
TRY_INPUT="$TRY_DIR/input"
try_rule_drop() {
    [ -z "$_tep" ] || ip rule del to "$_tep" iif lo lookup "${_ttab:-main}" pref "$TRY_PREF" 2>/dev/null
}
try_clean() {
    if [ "${TRY_CLEAN_FAST:-0}" = 1 ]; then awg_kill_daemon "$TRY_IF" 0 0
    else awg_kill_daemon "$TRY_IF"; fi
    ip link del "$TRY_IF" 2>/dev/null
    _tc_keep=0
    if ! try_rule_drop || [ "${_treap:-0}" = 1 ]; then
        _tc_rows=$(try_probe_rules) && [ -z "$_tc_rows" ] || _tc_keep=1
    fi
    if [ "$_tc_keep" = 1 ]; then
        # Leave a marker for the next reaper, with the key copy removed before unlocking.
        if [ -d "$TRY_DIR" ]; then rm -f "$TRY_CONF" "$TRY_INPUT" "$TRY_DIR/trace" "$TRY_DIR/parsed" || return 1
        else ( umask 077; mkdir "$TRY_DIR" ) 2>/dev/null || return 1; fi
    elif [ "${_tdir:-0}" = 1 ]; then rm -rf "$TRY_DIR" || return 1; fi
    lbl_lock_drop "$TRY_LOCK"
}
# Purge can run without any trace on disk. Match the probe's selector,
# not an unrelated rule that happens to share its priority.
try_probe_rules() {
    _tpr=$(ip rule show 2>/dev/null) || return 1
    printf '%s\n' "$_tpr" | awk -v p="$TRY_PREF:" '
        $1==p && $2=="from" && $3=="all" && $4=="to" && $5~/^[0-9.]+(\/32)?$/ &&
        ($6=="iif" || $6=="dev") && $7=="lo" && $8=="lookup" && $9~/^(main|254|(100[2-9]|101[0-3]|1103))$/ {
            sub(/\/32$/, "", $5); print $5, $9
        }'
}
try_reap() {
    if [ "$1" = verify ]; then
        if [ -e "$TRY_LOCK" ]; then
            [ -n "${TRY_RESERVED:-}" ] && [ "$(cat "$TRY_LOCK/pid" 2>/dev/null)" = "$TRY_RESERVED" ] || return 1
        fi
        [ ! -e "$TRY_DIR" ] && ! ip link show "$TRY_IF" >/dev/null 2>&1 &&
            _tpr_left=$(try_probe_rules) && [ -z "$_tpr_left" ]
        return
    fi
    # Never clean a successor: stale detection alone does not grant ownership.
    if [ "$1" != purge ]; then
        [ -d "$TRY_LOCK" ] || [ -d "$TRY_DIR" ] || return 0
        [ ! -d "$TRY_LOCK" ] || ! lbl_lock_live "$TRY_LOCK" "$TRY_LOCK_HOLDERS" || return 0
    fi
    _tr_wait=5; [ "${TRY_CLEAN_FAST:-0}" != 1 ] || _tr_wait=0
    lbl_lock_take "$TRY_LOCK" "$TRY_LOCK_HOLDERS" "$$" "" "$_tr_wait" || return 1
    _tep=""; _tdir=1; _treap=1
    trap try_clean EXIT
    trap 'exit 1' INT TERM HUP PIPE
    if [ "$1" = purge ]; then
        _tpr_rows=$(try_probe_rules) || return 1
        while read -r _tep _ttab; do try_rule_drop; done <<EOF
$_tpr_rows
EOF
        _tep=""
    else try_rules_sweep; fi
}
# THE ROAD THIS ADDRESS TAKES NOW wins: road.sh's rule is per ADDRESS (pref 82–87), so a live carrier to it rides that road
# whichever config is probed — a probe going its own way took that carrier off its road for the probe's seconds (review s.136 r3,
# L2). Its table empty (the road exit is down) — the carrier goes direct, and so does the probe. $1 — the address; sets _ttab only
# when such a rule stands.
try_road_tab() {
    [ -f "$ENODIA_DIR/road.sh" ] || return 0
    _trk=$(sh "$ENODIA_DIR/road.sh" installed </dev/null | awk -v a="$1" '$2==a { print $3; exit }')
    case "$_trk" in
        100[2-9]|101[0-3]|1103) if try_road_live "$_trk"; then _ttab=$_trk; else _ttab=main; fi ;;
    esac
}
try_road_live() { ip route show table "$1" 2>/dev/null | grep -q '^default '; }   # not-wan: the road exit's own table
try_direct_path() {
    _ttab=main; try_road_tab "$1"
    [ "$_ttab" = main ] || return 6
    ip route get "$1" 2>/dev/null | awk ' # not-wan: fingerprint of the route to this probe endpoint
    NR==1 {
        for(i=1;i<NF;i++) if($i=="dev") dev=$(i+1); else if($i=="via") gw=$(i+1); else if($i=="src") src=$(i+1)
        if(dev!="" && src!="") print dev ":" gw ":" src; else exit 1
    }'
}
try_road_verified() {
    slot_from_table "$_ttab" && try_road_live "$_ttab" || return 1
    _trv_iface=$(slot_road_iface "$SM_ID") || return 1
    ip route get "$_tep" 2>/dev/null | awk -v dev="$_trv_iface" 'NR==1 { for (i=1; i<NF; i++) if ($i=="dev" && $(i+1)==dev) ok=1 } END { exit !ok }'   # not-wan: the probe's server
}
try_request() {
    # shellcheck disable=SC2086
    curl -s $_tca --interface "$TRY_IF" --connect-timeout 6 --max-time "${2:-10}" "$1" 2>/dev/null
}
# A KILLED probe's traces (`ip rule add` doesn't dedupe): under the lock no other probe lives, so EVERY pref-51 rule is one — by
# whatever address and table (a road's too) — left by SIGKILL or the OOM killer, the EXIT trap never ran. try-each's servers are
# random pool addresses no later probe would name, and the rule sent that Cloudflare address past the tunnel till the reboot (review
# s.173 r3). All of them go, bounded — right after the lock is taken.
try_rules_sweep() { _trs=0; while [ "$_trs" -lt 64 ] && ip rule del pref "$TRY_PREF" 2>/dev/null; do _trs=$((_trs + 1)); done; }
# The probe's rule to its server $_tep by table $_ttab. A refusal clears _tep: the cleanup has no rule of ours to remove.
try_rule_put() {
    # Only the router's probe and its local handshake use this route.
    ip rule add to "$_tep" iif lo lookup "$_ttab" pref "$TRY_PREF" 2>/dev/null || { _tep=""; log >&2 "проба: правило к серверу не встало"; return 1; }
}
cmd_try() {   # $1 = путь конфига ; $2 = URL ; $3 = потолок запроса, с (по умолчанию 10)
    [ -f "$1" ] && [ -n "$2" ] || { log >&2 "проба: нужны конфиг и URL"; return 4; }
    [ -x "$ENODIA_BIN/amneziawg-go" ] && [ -x "$ENODIA_BIN/awg" ] || { log >&2 "проба: нет программ AmneziaWG"; return 4; }
    command -v lbl_lock_take >/dev/null 2>&1 || { log >&2 "проба: нет label-lib.sh — обновите скрипты"; return 4; }
    if [ -n "${TRY_RESERVED:-}" ] && [ "$(cat "$TRY_LOCK/pid" 2>/dev/null)" = "$TRY_RESERVED" ]; then
        # Transfer ownership to this probe so even an interrupted switch cannot
        # strand a live probe behind a dead holder.
        printf '%s\n' "$$" > "$TRY_LOCK/next" && mv "$TRY_LOCK/next" "$TRY_LOCK/pid" || return 5
    else
        if [ -n "${TRY_ROAD:-}" ] && [ -d "$TRY_LOCK" ] && lbl_lock_live "$TRY_LOCK" "$TRY_LOCK_HOLDERS"; then return 5; fi
        lbl_lock_take "$TRY_LOCK" "$TRY_LOCK_HOLDERS" || { log >&2 "проба: идёт другая проба"; return 5; }
    fi
    _tep=""; _tdir=0; _ttab=main; try_rules_sweep
    trap try_clean EXIT
    trap 'exit 1' INT TERM HUP PIPE
    # Under our lock a leftover is a killed probe's (its pid is gone) — removed, then made anew; mkdir refuses a planted name.
    rm -rf "$TRY_DIR" 2>/dev/null
    ( umask 077; mkdir "$TRY_DIR" ) 2>/dev/null || { log >&2 "проба: не создать свой каталог $TRY_DIR"; return 4; }
    _tdir=1
    _tam=$(slot_gen_conf "$1" "$TRY_CONF") ||
        { log >&2 "проба: не удалось записать конфиг интерфейса"; return 4; }
    [ -n "$(printf '%s' "$_tam" | cut -f1)" ] || { log >&2 "проба: в конфиге нет Address"; return 4; }
    _tep=$(ifconf_ep_host "$TRY_CONF")
    printf '%s' "$_tep" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || { _tep=""; log >&2 "проба: Endpoint не IPv4"; return 4; }
    _trv=""; _trc=""
    if [ -n "${TRY_ROAD:-}" ] && [ -f "$ENODIA_DIR/road.sh" ]; then
        _trv=$(sh "$ENODIA_DIR/road.sh" get awg "$TRY_ROAD" 2>/dev/null </dev/null | grep -xE '([2-9]|1[0-3])' | head -n 1)
        _trc=$(sh "$ENODIA_DIR/road.sh" mtu-cap awg "$TRY_ROAD" 2>/dev/null </dev/null | tr -cd '0-9')
        if [ -n "$_trv" ] && [ -n "$_trc" ] && try_road_live "$(slot_table "$_trv")"; then
            _ttab=$(slot_table "$_trv")
        fi
    fi
    if [ "${ENODIA_GO_RETURN_PROBE:-}" = 1 ] && [ -n "${TRY_REQUIRE_ROAD:-}" ]; then
        _ttab=$(slot_table "$TRY_REQUIRE_ROAD")
    else
        try_road_tab "$_tep"
    fi
    _try_road_rc=1
    [ "${ENODIA_GO_RETURN_PROBE:-}" != 1 ] || _try_road_rc=6
    # An automatic return needs a working road. The shared address can still be on the reserve's road until the switch.
    if [ -n "${TRY_REQUIRE_ROAD:-}" ] && [ "$_ttab" = main ]; then
        _tep=""; return "$_try_road_rc"
    fi
    # A rider's MTU ceiling — the config's own road's (road.sh mtu-cap), when that is the road taken.
    if [ "$_ttab" != main ] && [ -n "$_trc" ] && [ "$_ttab" = "$(slot_table "${_trv:-0}")" ]; then
        _tmu=$(printf '%s' "$_tam" | cut -f2); [ -n "$_tmu" ] || _tmu=$AWG_MTU_DEFAULT
        [ "$_tmu" -gt "$_trc" ] 2>/dev/null && _tam=$(printf '%s\t%s' "$(printf '%s' "$_tam" | cut -f1)" "$_trc")
    fi
    try_rule_put || return 4
    [ -z "${TRY_REQUIRE_ROAD:-}" ] || try_road_verified || return "$_try_road_rc"
    try_start || return $?
    _tca=$(curl_ca_opt "$2" --interface "$TRY_IF")   # the CA probe — by the probe's own path, not the default route
    if [ -n "${TRY_REQUIRE_ROAD:-}" ]; then
        _tr_req=0; _trbody=$(try_request "$2" "${3:-}") || _tr_req=$?
        try_road_verified || return "$_try_road_rc"
        [ "$_tr_req" = 0 ] || return 1
        printf '%s\n' "$_trbody"
    else
        try_request "$2" "${3:-}" || return 1
    fi
    # THE TUNNEL'S OWN DELAY (TRY_MS=1 — cgi-bin/ping, an Amnezia Premium server whose relay answers no ping): a TCP connect to the
    # URL's host through the same interface, AFTER the request above — the handshake is done by then, and the number is the path's,
    # not the handshake's. One line `try_ms=<ms>` after the body; nothing when it did not connect.
    if [ "${TRY_MS:-}" = 1 ]; then
        _tmh=$(printf '%s' "$2" | sed 's#^[a-z]*://##; s#[/:].*##')
        _tmc=$(curl -s -o /dev/null --interface "$TRY_IF" --connect-timeout 4 --max-time 6 -w '%{time_connect}' "http://$_tmh:443" 2>/dev/null)
        _tmm=$(awk -v t="$_tmc" 'BEGIN{ if (t + 0 > 0) printf "%.0f", t * 1000 }')
        [ -z "$_tmm" ] || printf '\ntry_ms=%s\n' "$_tmm"
    fi
    return 0
}
# MANY CANDIDATES ON ONE DAEMON (`try-each <URL> <s> <stop-ERE> <list>`) — warp.sh's pick asks dozens of addresses, ports and
# maskings, and `try` costs a daemon start and up to its whole ceiling per candidate (9 ports ≈ 100 s). Measured on AX3600
# 30.10.2026 (dev notes «сервер-через-WARP» §29.1): `awg setconf` on an interface that is already UP replaces the peer, and the
# fresh peer's keepalive starts its handshake at once — 0.09–1.04 s. So: one interface, a setconf per candidate, the request only
# to a candidate that shook hands — and three verdicts instead of two («no packet reaches the server» is not «cut after the
# handshake»: the first is cured by another address, the second by another masking).
# The list — one candidate config path per line, each a whole config of the caller's (key, address, server, masking). A candidate
# whose address/MTU or masking differs from the one before restarts the daemon (an I1 changed under a live daemon is not
# measured). Each candidate's server gets the pref-51 rule for its turn, by the road it takes now (try_road_tab — as `try`).
# Output, as it goes (the caller reports progress): `#<n>` — candidate n starts; `=<n>⇥<hs>⇥<rc>` — its probe verdict: hs 1|0 — a handshake
# within TRY_HS seconds, `-` — NOT ASKED (no IPv4 server, the text refused); rc — curl's code (`-` — no request); the answer →
# `<candidate>.out`; `!waited <s>` — the probe lock was busy that long. Stops after a candidate whose answer matches <stop-ERE> — one ERE per line, EVERY one matching some
# line of the answer (empty — never) — or once TRY_BUDGET seconds (0 — no limit) are spent: `!budget`. Codes: 0 — walked · 4 — the
# interface did not come up · 5 — another probe · 7 — admission deferred (!memory) · 8 — yield and resume after the tick
# · 9 — unreadable probe status · 10 — a server check holds the pool · 11 — a carrier holds the Proton key · 12 — admission deadline.
# WARP acknowledges the verdict before measurement; `+<n>` adds a rate and
# `!retry <n>` allows an interrupted measurement to resume with the same verdict.
TRY_HS=${TRY_HS:-3}
# Proton can finish a handshake several seconds before it carries HTTPS.
# The delay is the TCP connect inside the tunnel = one trip, as TRY_MS: the whole request takes four or five and read as a ping of 300 ms
# where ping says 58 (BE7000 / AX3600, 31.12.2026: connect 35 / 58 / 60 ms = ping).
try_wait_data() {   # URL, per-request cap, stop ERE, answer file
    _tdata_end=$(( $(uptime_s) + TRY_DATA_WAIT ))
    [ "$_tca" != "-" ] || _tca=$(curl_ca_opt)
    _trc=-
    while :; do
        [ ! -f "${TRY_CANCEL:-}" ] || return 1
        [ -z "${TRY_JOB_PID:-}" ] || [ -d "/proc/$TRY_JOB_PID" ] || return 1
        [ -z "${TRY_CANCEL:-}" ] || ! wd_tick_alive || return 8
        _tdata_now=$(uptime_s); _tmax=$((_tdata_end-_tdata_now))
        [ "$_tmax" -gt 0 ] || break
        [ "$_tmax" -le "$2" ] || _tmax=$2
        # shellcheck disable=SC2086
        _tdata_time=$( (ulimit -c 0 && ulimit -f 2 && exec curl -s $_tca --interface "$TRY_IF" --connect-timeout 4 \
            --max-time "$_tmax" -o "$4" -w '%{time_connect}' "$1") </dev/null 2>/dev/null )
        _trc=$?
        if [ "$_trc" = 0 ] && try_stop "$3" "$4"; then
            _tms=$(LC_ALL=C awk -v t="$_tdata_time" 'BEGIN {printf "%.0f",t*1000}')
            break
        fi
        if [ "$_trc" = 60 ] && [ -z "$_tca" ] && [ "$(uptime_s)" -lt "$_tdata_end" ]; then
            _tca=$(curl_ca_opt "$1" --interface "$TRY_IF" --max-time 1)
        fi
        [ "$(uptime_s)" -gt "$_tdata_now" ] || sleep 1
    done
    [ "$_trc" != - ] || return 4
}
# Only the probe's own words cross stdout. Keep the optional loan breakdown in the log.
try_start() {
    awg_if_start "$TRY_IF" "$TRY_CONF" "$_tam" "проба" >&2 </dev/null; _tstart_rc=$?
    case "$_tstart_rc" in 0|5|8|10|11|12) return "$_tstart_rc" ;; 7) ;; *) return 4 ;; esac
    _twhy="не удалось зарезервировать память для проверки"
    case "$GO_WHY" in
        'мало свободной памяти (доступно '*)
            _twhy=${DAEMON_RAM_WHY%%, из них*}
            _twhy="мало свободной памяти ($_twhy МБ)" ;;
        'общий бюджет Go-демонов исчерпан:'*) _twhy=${GO_WHY%% (резерв*} ;;
    esac
    printf '%s%s. Отключите лишний выход или остановите службы в «Роутер → Службы прошивки».\n' "${1:-}" "$_twhy"
    return 7
}
try_stop() {   # $1 = the stop EREs, $2 = the answer → 0 when every ERE matches a line of it
    [ -n "$1" ] || return 1
    printf '%s\n' "$1" | { while IFS= read -r _tse; do [ -z "$_tse" ] || grep -Eq "$_tse" "$2" 2>/dev/null || exit 1; done; exit 0; }
}
try_each_verdict() {
    if [ "${TRY_PROTON_TRACE:-0}" = 1 ]; then
        printf '=%s\t%s\t%s\t%s\t%s\n' "$_tn" "$1" "$2" "$_tstop" "${_tms:-0}" || return 1
    else
        printf '=%s\t%s\t%s\n' "$_tn" "$1" "$2" || return 1
    fi
    [ "${TRY_ACK:-0}" != 1 ] || IFS= read -r _tack <&5
}
try_trace() {
    if [ "${TRY_PROTON_TRACE:-0}" = 1 ]; then (ulimit -c 0 && ulimit -f 2 && exec curl "$@")
    else curl "$@"; fi
}
try_handshake_read() {
    _thl=$("$ENODIA_BIN/awg" show "$TRY_IF" latest-handshakes 2>/dev/null) || return 9
    read -r _thpeer _thl _threst <<EOF
$_thl
EOF
    case "$_thl" in ''|*[!0-9]*) return 9 ;; esac
}
cmd_try_each() {   # $1 = URL ; $2 = потолок запроса, с ; $3 = stop-ERE ; $4 = список кандидатов
    [ -n "$1" ] && [ -f "$4" ] || { log >&2 "проба: нужны URL и список"; return 4; }
    [ -x "$ENODIA_BIN/amneziawg-go" ] && [ -x "$ENODIA_BIN/awg" ] || { log >&2 "проба: нет программ AmneziaWG"; return 4; }
    command -v lbl_lock_take >/dev/null 2>&1 || { log >&2 "проба: нет label-lib.sh — обновите скрипты"; return 4; }
    if [ -n "${TRY_PROTON_SOURCE:-}${TRY_PROTON_PUB:-}" ]; then
        [ -f "$ENODIA_DIR/awg-probe-lib.sh" ] || return 4
        . "$ENODIA_DIR/awg-probe-lib.sh"
    fi
    # THE LOCK IS WAITED FOR, up to TRY_LOCK_WAIT s (lbl_lock_take alone gives up after ~5 s): the other probes are short but come in
    # rows — cgi-bin/ping asks each Amnezia Premium server for up to 6 s, and the WARP screen pings the servers as it opens; «Получить
    # для устройства» clicked right after the screen opened was refused (AX3600 30.10.2026, the panel walk of 1.3.5-dev.2).
    daemon_step_init
    _tlw=$(uptime_s)
    while :; do
        [ -z "${TRY_PROBE_CUTOFF:-}" ] || probe_time_left "$TRY_PROBE_CUTOFF" || return 12
        lbl_lock_take "$TRY_LOCK" "$TRY_LOCK_HOLDERS" "$$" '' "${TRY_LOCK_RETRIES:-5}" && break
        [ ! -f "${TRY_CANCEL:-}" ] || return 1
        [ $(( $(uptime_s) - _tlw )) -lt "${TRY_LOCK_WAIT:-40}" ] 2>/dev/null || { log >&2 "проба: идёт другая проба"; return 5; }
    done
    _tlw=$(( $(uptime_s) - _tlw )); [ "$_tlw" -le 0 ] || echo "!waited $_tlw"   # the caller's own search clock must not count it
    _tep=""; _tdir=0; _ttab=main; try_rules_sweep
    trap try_clean EXIT
    trap 'exit 1' INT TERM HUP PIPE
    rm -rf "$TRY_DIR" 2>/dev/null
    ( umask 077; mkdir "$TRY_DIR" ) 2>/dev/null || { log >&2 "проба: не создать свой каталог $TRY_DIR"; return 4; }
    _tdir=1
    _tt0=$(uptime_s); _tn=0; _tsig=""; _tca="-"
    _tmeta=$TRY_DIR/parsed; _ttab_sep=$(printf '\t')
    if [ -n "${TRY_WARP_PHASE:-}${TRY_PROTON_SPEED:-}" ]; then
        TRY_PROBE_PID=$$; export TRY_PROBE_PID
    fi
    while IFS= read -r _tcf <&3; do
        [ ! -f "${TRY_CANCEL:-}" ] || break
        [ -z "${TRY_JOB_PID:-}" ] || [ -d "/proc/$TRY_JOB_PID" ] || return 1
        [ -n "$_tcf" ] || continue
        _tn=$((_tn+1))
        [ "$_tn" -gt "${TRY_SKIP:-0}" ] || continue
        [ -z "${TRY_CANCEL:-}" ] || ! wd_tick_alive || return 8
        [ -z "${TRY_PROBE_CUTOFF:-}" ] || probe_time_left "$TRY_PROBE_CUTOFF" || return 12
        if [ "${TRY_BUDGET:-0}" -gt 0 ] 2>/dev/null && [ $(( $(uptime_s) - _tt0 )) -ge "$TRY_BUDGET" ]; then echo '!budget'; break; fi
        echo "#$_tn"
        _tstop=0; _tms=0; _tinput=$_tcf; _ttrace=$_tcf.out
        if [ "${TRY_PROTON_TRACE:-0}" = 1 ]; then _ttrace=$TRY_DIR/trace; fi
        if [ -n "${TRY_PROTON_SOURCE:-}" ]; then
            _tinput=$TRY_INPUT
            ( umask 077; awg_probe_render_plan "$TRY_PROTON_SOURCE" "$TRY_PROTON_PLANS" "$_tcf" > "$_tinput" ) || return 4
        fi
        rm -f "$_ttrace"
        slot_gen_conf "$_tinput" "$TRY_CONF" "$_tmeta" || { try_each_verdict - - || return 1; continue; }
        { IFS= read -r _tam && IFS= read -r _tnep && IFS= read -r _tmask; } < "$_tmeta" || return 4
        _taddr=${_tam%%"$_ttab_sep"*}
        if [ -z "$_taddr" ] || ! printf '%s' "$_tnep" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; then
            try_each_verdict - - || return 1; continue      # no Address or IPv4 server: not asked
        fi
        if [ "$_tnep" != "$_tep" ]; then
            try_rule_drop || return 4
            _tep=$_tnep; _ttab=main; try_road_tab "$_tep"
            if [ -n "${TRY_REQUIRE_ROAD:-}" ]; then
                _trequested=$(slot_table "$TRY_REQUIRE_ROAD") || return 6
                [ "$_ttab" = main ] || [ "$_ttab" = "$_trequested" ] || return 6
                _ttab=$_trequested
            elif [ "${TRY_DIRECT_ONLY:-0}" = 1 ] && [ "$_ttab" != main ]; then
                return 6
            fi
            try_rule_put || return 4
        fi
        if [ -n "${TRY_REQUIRE_ROAD:-}" ]; then
            try_road_verified || return 6
            _tmtu=${_tam#*"$_ttab_sep"}; _tmtu=${_tmtu:-$AWG_MTU_DEFAULT}
            if [ -n "${TRY_ROAD_CAP:-}" ] && [ "$_tmtu" -gt "$TRY_ROAD_CAP" ] 2>/dev/null; then
                _tam=$_taddr$_ttab_sep$TRY_ROAD_CAP
            fi
        fi
        _tns="$_tam|$_tmask"
        if [ "$_tns" != "$_tsig" ] || ! ip link show "$TRY_IF" >/dev/null 2>&1; then
            # Fresh interface: awg_if_start already ran setconf + keepalive + link up (same single-init path as slot-up/slot-probe);
            # a second setconf right after would fire a 2nd initiation on the same socket and false-green Jc = 4 under a pkt 1..7 DPI.
            try_start '!memory ' || return $?
            _tsig=$_tns
        else
            try_proton_key_free || return "$?"
            if ! "$ENODIA_BIN/awg" setconf "$TRY_IF" "$TRY_CONF" 2>/dev/null; then
                "$ENODIA_BIN/awg" show "$TRY_IF" latest-handshakes >/dev/null 2>&1 || return 9
                try_each_verdict - - || return 1; continue
            fi
            slot_keepalive "$TRY_IF"
        fi
        # TRY_HS_FIRST — handshakes the FIRST candidate gets (a re-pick asks its config's own port there: one lost packet must not
        # move a working config); each retry restarts a fresh daemon/socket so a flow cut on pkts 1..7 cannot pass on the same 5-tuple.
        _ths=0; _thn=1; [ "$_tn" = 1 ] && _thn=${TRY_HS_FIRST:-1}
        while :; do
            _thw=0
            while [ "$_thw" -lt $(( TRY_HS * ${DAEMON_STEP_Q:-1} )) ]; do
                [ -z "${TRY_CANCEL:-}" ] || ! wd_tick_alive || return 8
                try_handshake_read || return 9
                case "$_thl" in
                    0) ;;
                    *) _ths=1; break ;;
                esac
                daemon_step; _thw=$((_thw+1))
            done
            [ "$_ths" = 0 ] || break
            _thn=$((_thn - 1)); [ "$_thn" -gt 0 ] 2>/dev/null || break
            try_start '!memory ' || return $?
        done
        [ -z "${TRY_CANCEL:-}" ] || ! wd_tick_alive || return 8
        _trc=-
        if [ "$_ths" = 0 ]; then :
        elif [ "$TRY_PROTON_LINK" = 1 ]; then
            clock_sample || return 4
            _tms=$(LC_ALL=C awk -v a="$_tbegin" -v b="$CLOCK_SAMPLE" 'BEGIN {printf "%.0f",(b-a)*1000}')
        elif [ "${TRY_DATA_WAIT:-0}" -gt 0 ] 2>/dev/null; then
            try_wait_data "$1" "${2:-10}" "$3" "${_ttrace:-$_tcf.out}" || return "$?"
        else
            [ "$_tca" != "-" ] || _tca=$(curl_ca_opt "$1" --interface "$TRY_IF")   # once: the CA probe by the probe's own path
            # shellcheck disable=SC2086
            try_trace -s $_tca --interface "$TRY_IF" --connect-timeout 4 --max-time "${2:-10}" "$1" </dev/null > "$_ttrace" 2>/dev/null; _trc=$?
            # 60 — the certificate, not the path: the CA probe ran on a candidate whose flow was cut and learnt nothing, and a build that
            # needs --cacert (C144) then read every carrying candidate as «cut» (review s.173 r1) — asked again by THIS path, then once more
            if [ "$_trc" = 60 ] && [ -z "$_tca" ]; then
                _tca=$(curl_ca_opt "$1" --interface "$TRY_IF")
                # shellcheck disable=SC2086
                [ -z "$_tca" ] || { try_trace -s $_tca --interface "$TRY_IF" --connect-timeout 4 --max-time "${2:-10}" "$1" </dev/null > "$_ttrace" 2>/dev/null; _trc=$?; }
            fi
        fi
        _tstop=0
        if [ -n "${TRY_REQUIRE_ROAD:-}" ] && ! try_road_verified; then return 6; fi
        if [ "${TRY_DIRECT_ONLY:-0}" = 1 ]; then
            _ttab=main; try_road_tab "$_tep"
            [ "$_ttab" = main ] || { _ttab=main; return 6; }
        fi
        [ "$_ths" = 1 ] || { try_each_verdict 0 - || return 1; continue; }
        _tpass=0
        if [ "$_trc" = 0 ] && try_stop "$3" "$_ttrace"; then _tpass=1; fi
        [ "$_tpass" = 1 ] || [ "$_trc" = - ] || try_handshake_read || return 9
        # WARP acknowledges the trace before a tick can take the probe.
        if [ "${TRY_WARP_REPORT:-0}" = 1 ]; then
            try_each_verdict 1 "$_trc" || return 1
            if [ "$_tpass" = 1 ] && [ -z "$TRY_WARP_PHASE" ]; then break; fi
        fi
        if [ -n "${TRY_CANCEL:-}" ] && wd_tick_alive; then
            if [ -n "$TRY_WARP_PHASE" ] && [ "$_tpass" = 1 ]; then echo "!retry $_tn"; fi
            return 8
        fi
        # Measure through this session before setconf changes the peer.
        if [ "$_tpass" = 1 ]; then
            if [ -n "$TRY_WARP_PHASE" ] && [ -f "$ENODIA_DIR/warp.sh" ]; then
                [ ! -f "${TRY_CANCEL:-}" ] || break
                sh "$ENODIA_DIR/warp.sh" measure "$TRY_IF" "$_tcf" "$_tca" </dev/null >/dev/null
                case "$?" in
                    0) if [ "${TRY_WARP_REPORT:-0}" = 1 ]; then
                           printf '+%s\n' "$_tn" && IFS= read -r _tack <&5 || return 1
                       fi ;;
                    5) return 5 ;;
                    7) echo '!lanes' ;;
                    8) echo "!retry $_tn"; return 8 ;;
                esac
            else
                if [ -n "${TRY_PROTON_SPEED:-}" ]; then
                    awg_probe_measure "$TRY_IF" "$TRY_PROTON_SPEED" "$_tca" "$_ttrace"
                    _tmeasure_rc=$?
                    case "$_tmeasure_rc" in 5|7|8|16) return "$_tmeasure_rc" ;; esac
                    if [ -n "${TRY_REQUIRE_ROAD:-}" ]; then try_road_verified || return 6
                    else try_road_tab "$_tep"; [ "$_ttab" = main ] || { _ttab=main; return 6; }; fi
                fi
                _tstop=1
            fi
        fi
        [ "${TRY_WARP_REPORT:-0}" = 1 ] || try_each_verdict 1 "$_trc" || return 1
        [ "$_tstop" = 0 ] || [ "${TRY_PROTON_RUN:-0}" = 1 ] || break
    done 3< "$4"
    return 0
}

# ---- команды контракта ----------------------------------------------------
cmd_up() {
    # ЧАСЫ — ДО НЕСУЩЕЙ, и именно ЗДЕСЬ, а не только в heal: несущую поднимают и мимо него —
    # панель (switch-vpn apply_routing), `vpn-toggle repair`, reup сторожа. С часами «на прошлом
    # буте» сервер отбрасывает наше рукопожатие как повтор (clock-lib.sh, замер 05.09.2026); после
    # первой удачи это один тест `[ -f ]` (отметка 1×/boot). Нет библиотеки — no-op.
    if command -v clock_boot_sync >/dev/null 2>&1 && clock_boot_sync; then log "$CLOCK_MSG"; fi
    if ! ensure_carrier; then
        log "awg0 не поднялся — несущую не активирую"
        replay_fw3 rules
        return 1
    fi
    exclude_endpoint        # анти-петля: endpoint мимо маркировки ДО постановки default->awg0
    apply_awg_routing || { cmd_down; replay_fw3 rules; return 1; }
    # The caller owns rollback. Keep the restored upstream while it puts A back.
    restore_vpn_dns || { remove_awg_routing; replay_fw3 rules; return 1; }
    if [ -z "${ENODIA_SELECTION_TOKEN:-}" ] && [ "$(cat "$TRANSPORT_FLAG" 2>/dev/null | tr -d ' \r\n')" != awg ]; then
        echo awg > "$TRANSPORT_FLAG"
    fi
    replay_fw3 repair       # только ПОСЛЕ записи флага: repair поднимает несущую по .transport
    # Ручная/оркестраторная смена транспорта = новый «эпизод» для авто-failover.
    rm -f /tmp/enodia-watchdog.xstate /tmp/enodia-failover-episode 2>/dev/null
    ct_flush
    log "транспорт = AmneziaWG (default table $TABLE -> $IFACE). mark-core сохранён."
    cmd_status
}

cmd_down() {
    remove_awg_routing
    _awd_dns=0
    set_public_dns || _awd_dns=1
    # .transport НЕ переписываем: «кто активен» решает оркестратор (он поднимет
    # следующий транспорт). Снятая несущая = прямой режим до следующего up.
    if reserve_walking; then ct_flush_route "$FWMARK" "$TABLE"
    else
        rm -f /tmp/enodia-watchdog.xstate /tmp/enodia-failover-episode 2>/dev/null
        ct_flush
    fi
    log "AmneziaWG-несущая снята ($IFACE — тёплый резерв, трафик напрямую)."
    return "$_awd_dns"
}

# Release awg0's buffer pool and stop keepalives when the orchestrator no longer needs it.
# Route/NAT/DNS belong to the carrier transaction, which already relinquished AWG via down.
cmd_cold() {
    _cold_link=0
    ip link show "$IFACE" >/dev/null 2>&1 && _cold_link=1
    awg_kill_daemon "$IFACE"
    # Демон — владелец TUN, интерфейс уходит следом. Остался ⇒ это зомби (демон умер раньше, чем
    # мы пришли): нести он всё равно не может — `setconf` применять некому, — а `ensure_carrier`
    # увидит «интерфейс есть» и НЕ пересоздаст его. Тогда `on` поднимет пустую несущую.
    if ip link show "$IFACE" >/dev/null 2>&1; then ip link del "$IFACE" 2>/dev/null; fi
    # Reconcile the per-address winner now that the main AWG rider is gone.
    if [ "$_cold_link" = 1 ] && [ -s "$ENODIA_STATE/.cfg-via" ]; then
        slot_road_wire >/dev/null 2>&1
    fi
    log "AmneziaWG-несущая погашена холодно ($IFACE снят вместе с демоном)."
}

# REWARM — the WARM RESERVE again, on the installed build (Components → «Перезапустить» while ANOTHER transport carries). A restart
# means «the same state on the new file». The orchestrator admits it only for planned return home. Reuse ensure_carrier, with
# routing and DNS left to the active transport. In FAILOPEN the watchdog requests `rules` to keep the main route withdrawn.
# awg carrying (or implied: no flag) — refused: that is the main channel, `transport.sh restart`.
cmd_rewarm() {
    case "$(cat "$TRANSPORT_FLAG" 2>/dev/null | tr -d ' \r\n')" in
        ""|awg) log "rewarm: AmneziaWG сейчас несёт трафик — это основной канал, а не резерв"; return 1 ;;
    esac
    _rewarm_replay=${1:-repair}
    if command -v go_admit_log >/dev/null 2>&1; then
        go_admit_log awg warm '' 'тёплый резерв awg0 отложен' 'awg warm -' || return $?
    fi
    if ip link show "$IFACE" >/dev/null 2>&1 || [ -n "$(awg_daemon_pids "$IFACE")" ]; then
        cmd_cold
    fi
    ENODIA_AWG_RESERVE=1; ensure_carrier; _rw_rc=$?; ENODIA_AWG_RESERVE=
    go_release
    if [ "$_rw_rc" = 0 ]; then
        replay_fw3 "$_rewarm_replay"
        # THE ROADS AFTER THE RESERVE IS UP (review s.152 r2/r3): road.sh derives the main rule from `.active`'s Endpoint, and a
        # NAME there is read off awg0.conf — which install_config removed and ensure_carrier's awg_setup has just rebuilt. Wired
        # before (in `stage`), a road config by name lost its rule; not wired at all, a reserve raised on a config that rides a road
        # knocked straight at its blocked address, and the home return never came. bring_up wires after awg_setup for the same
        # reason; wire also lowers the road's MTU. No `.cfg-via` — nothing to do.
        [ -f "$ENODIA_DIR/road.sh" ] && [ -s "$ENODIA_STATE/.cfg-via" ] && sh "$ENODIA_DIR/road.sh" wire >/dev/null 2>&1
        log "тёплый резерв AmneziaWG поднят заново ($IFACE)"; return 0
    fi
    replay_fw3 "$_rewarm_replay"
    [ "$_rw_rc" = 7 ] && return 7
    log "rewarm: $IFACE не поднялся"
    return 1
}

cmd_health() {
    t=awg; [ -f "$TRANSPORT_FLAG" ] && t=$(cat "$TRANSPORT_FLAG" 2>/dev/null | tr -d ' \r\n')
    [ "$t" = awg ] || return 0          # активен не awg — судить не нам
    carrier_up || { log "health: $IFACE не поднят"; return 1; }
    age=$(hs_age)
    if [ "$age" = 999999 ] && [ -n "${AWG_HEALTH_WAIT_FIRST:-}" ]; then
        # Give the first exchange time for retries. Use the same 25 s as a
        # server switch, extended to the daemon wait ceiling on a slow store.
        _ah_wait=25
        if command -v daemon_wait_secs >/dev/null 2>&1; then
            _ah_wait=$(daemon_wait_secs awg "$_ah_wait")
            _ah_wait=$(daemon_wait_secs amneziawg-go "$_ah_wait")
        fi
        _ah_age=$(awg_daemon_age "$IFACE") || _ah_age=$_ah_wait
        if [ "$AWG_HEALTH_WAIT_FIRST" = cold ] || [ "$_ah_age" -lt "$_ah_wait" ]; then
            log "health: жду первое рукопожатие $IFACE (до ${_ah_wait}с)"
            slot_wait_hs "$IFACE" "$_ah_wait"
            age=$(hs_age)
        fi
    fi
    if [ "$age" -ge "$HS_MAX" ]; then
        log "health: handshake устарел (${age}с >= ${HS_MAX}с)"
        return 1
    fi
    [ "${ENODIA_CLIENT_CHECK:-0}" != 1 ] || probe_client_path "$IFACE" "$TABLE" "$FWMARK"
}

# Перебор awg-резервов делегируем в switch-vpn.sh failover — ЕДИНЫЙ источник правды
# (там safety_off -> перебор configs/*.conf -> apply_routing -> письма; DNS возвращаем мы,
# apply_routing зовёт `transport-awg.sh up`).
# Дублировать do_failover здесь нельзя (два источника правды по перебору, дрейф).
cmd_failover() {
    [ -f "$SWITCH" ] || { log "нет $SWITCH"; return 1; }
    sh "$SWITCH" failover
}

cmd_status() {
    # ФАКТ ФЛАГА, а не догадка. Прежнее `${t:-awg}` печатало «awg» на установке «только панель»,
    # где транспорт не выбирали НИ РАЗУ, — и печатало это в ДАМП, вчетвером с остальными плагинами.
    # Читатель разбора получал четыре независимых подтверждения того, чего нет. Что означает пустой
    # флаг (старый роутер или «только панель»), знает ОДИН верб — `transport.sh configured`; его и
    # спрашивает дамп в своей секции. Плагину положено сообщать факт: флаг пуст. Формулировка —
    # ОБЩАЯ с тремя остальными плагинами и БЕЗ ссылки на секцию дампа: срез читают и из SSH, где
    # никакой «секции выше» нет, а четыре разных текста про одно состояние читаются как четыре
    # разных состояния.
    t=; [ -f "$TRANSPORT_FLAG" ] && t=$(cat "$TRANSPORT_FLAG" 2>/dev/null | tr -d ' \r\n')
    echo "--- transport-awg status ---"
    echo "активный транспорт (.transport): ${t:-(флаг пуст — транспорт не выбран)}"
    echo "--- default в table $TABLE ---"; ip route show table "$TABLE" 2>/dev/null | grep default || echo "(нет default — прямой режим)"   # raw-print: сырой вывод человеку в `status`, вердикта тут нет
    echo "--- $IFACE ---"; ip link show "$IFACE" >/dev/null 2>&1 && echo "поднят (handshake $(hs_age)с назад)" || echo "нет"
    echo "--- FORWARD $IFACE ---"; iptables -C FORWARD -o "$IFACE" -j ACCEPT 2>/dev/null && echo "ACCEPT есть" || echo "нет"
}

# СНЯТИЕ ПОДНЯТОГО, если VPN выключили по ходу подъёма (carrier_run): то же, что делает `vpn-toggle off` с этим транспортом, —
# отпустить маршрут и DNS и погасить демон (тёплый резерв при выключенном VPN не нужен).
carrier_undo() { cmd_down; cmd_cold; }

# ПОКОЛЕНИЕ ПРОТОКОЛА КОНФИГА — ЕДИНСТВЕННЫЙ ответ (бейдж «Серверов» через cgi-bin/list, строка status.sh): «имя⇥поколение» на
# файл, поколение — wg · 1.0 · 1.5 · 2.0 · 3.0 · 3.1. Номера версии в файле нет, судим по ПОЛЯМ, и решает самое старшее: 3.1 —
# RandomTrailers/DisableCookies (3.0 такой конфиг отвергает целиком); 3.0 — HeaderProtectionKey, ContentPaddingAddition, свои
# тайминги; 2.0 — S3/S4 или H1–H4 ДИАПАЗОНОМ; 1.5 — I1–I5 (пустые не в счёт: awg_setup.sh их вычищает), J1–J3, Itime; 1.0 —
# Jc/Jmin/Jmax/S1/S2/H1–H4; ни одного — обычный WireGuard. Все файлы — ОДНИМ проходом awk (список «Серверов» спрашивает разом);
# пустой файл строки не получает. Функций у busybox-awk нет — итог собираем в массив и печатаем в END.
cmd_conf_gen() {
    [ $# -gt 0 ] || return 0
    awk '
        FNR == 1 { n++; nm = FILENAME; sub(/^.*\//, "", nm); sub(/\.conf$/, "", nm); N[n] = nm; G[n] = 0 }
        { sub(/\r$/, "") }
        !/=/ { next }
        {
            k = $0; sub(/[ \t]*=.*$/, "", k); sub(/^[ \t]+/, "", k)
            v = $0; sub(/^[^=]*=[ \t]*/, "", v); sub(/[ \t]+$/, "", v)
            if (v == "") next
            r = 0
            if (k == "RandomTrailers" || k == "DisableCookies") r = 31
            else if (k == "HeaderProtectionKey" || k == "ContentPaddingAddition" || k == "RekeyAfterTime" || k == "RejectAfterTime" || k == "KeepaliveTimeout" || k == "MaxHandshakeAttempts") r = 30
            else if (k == "S3" || k == "S4") r = 20
            else if (k ~ /^H[1-4]$/ && v ~ /^[0-9]+[ \t]*-[ \t]*[0-9]+$/) r = 20
            else if (k ~ /^(I[1-5]|J[1-3]|Itime)$/) r = 15
            else if (k ~ /^(Jc|Jmin|Jmax|S1|S2|H[1-4])$/) r = 10
            if (r > G[n]) G[n] = r
        }
        END {
            for (i = 1; i <= n; i++) {
                g = "wg"
                if (G[i] == 31) g = "3.1"; else if (G[i] == 30) g = "3.0"; else if (G[i] == 20) g = "2.0"; else if (G[i] == 15) g = "1.5"; else if (G[i] == 10) g = "1.0"
                printf "%s\t%s\n", N[i], g
            }
        }' "$@" 2>/dev/null
}

case "$1" in
    # Вербы, которые БЕРУТ несущую, — через carrier_run (daemon-lib.sh): при выключенном вручную VPN отказ, а выключение, пришедшее
    # по ходу, отпускает поднятое. Перебор серверов (failover) проверяет флаг и сам — на каждом кандидате (switch-vpn.sh).
    up)       carrier_run carrier_undo cmd_up ;;
    down)     cmd_down ;;
    selection-release) carrier_trial_down "$(awg_daemon_pids "$IFACE" | head -n1)" amneziawg-go "$TABLE" carrier_undo "$3" ;;
    cold)     cmd_cold ;;                 # «выключили VPN» — гасим демон, тёплый резерв не нужен
    # тёплый резерв на установленной сборке (перезапуск в «Компонентах»); отпускаем поднятое тем же холодным снятием, не `down`:
    # `down` снял бы маршрут и DNS — а они чужие, активного транспорта
    rewarm)   carrier_run cmd_cold cmd_rewarm "$2" ;;
    status)   cmd_status ;;
    health)   cmd_health ;;
    failover) carrier_run carrier_undo cmd_failover ;;
    # DNS активной несущей (DoH toggle/смена резолвера) — через doh_apply_dns. При выключенном VPN туннельного DNS нет: адрес в awg0,
    # которого нет, оставил бы без имён весь дом — ставим прямой, как `down`.
    dns)      if carrier_barred; then set_public_dns; else restore_vpn_dns; fi ;;
    slot-up)   carrier_run -s awg cmd_slot_down cmd_slot_up "$2" "$3" ;;   # доп-выход (Ф2): поднять awgN в table 100N
    slot-down) cmd_slot_down "$2" ;;      # доп-выход: снять awgN (-> fallback-политика mark-core)
    slot-firewall) case "$2" in [2-9]|1[0-3]) awg_firewall "$(slot_iface "$2")" ;; *) exit 2 ;; esac ;;
    slot-probe) carrier_run -s awg cmd_slot_down cmd_slot_probe "$2" "$3" ;;   # снятый выход: проба сервера без перепроводки, жив — вернуть
    # ИМЯ НЕСУЩЕЙ СЛОТА — ТОЛЬКО ОТСЮДА. Спрашивает учёт трафика (traffic-acct.sh через
    # transport.sh slot-iface): «сколько прошло через выход №N» считается по счётчикам ЕГО
    # интерфейса, и третьей копии формулы «id -> awgN» в проекте быть не должно — она уже
    # живёт в двух местах (здесь и slot_tun в slot-tun-lib.sh), и разъехались бы они молча.
    slot-iface) slot_iface "$2" ;;
    slot-age)   awg_daemon_age "$(slot_iface "$2")"; exit $? ;;   # how old the exit's daemon is, s (nothing — no daemon)
    conf-gen)   shift; cmd_conf_gen "$@" ;;   # поколение протокола конфигов (разбор у cmd_conf_gen)
    # The config probe on a throwaway interface takes no carrier (its own awgt0, no route, no marks) — hence no carrier_run.
    try)        cmd_try "$2" "$3" "$4"; exit $? ;;
    try-reap)   try_reap "$2"; exit $? ;;
    try-direct-path) try_direct_path "$2"; exit $? ;;
    try-each)   cmd_try_each "$2" "$3" "$4" "$5"; exit $? ;;
    *) echo "usage: $0 up|down|cold|rewarm|status|health|failover|dns|slot-up <id> <cfg>|slot-down <id>|slot-probe <id> <cfg>|slot-iface <id>|slot-age <id>|conf-gen <файл>…|try <конфиг> <URL> [с]|try-each <URL> <с> <stop-ERE> <список>"; exit 2 ;;
esac
