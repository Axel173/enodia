#!/bin/sh
#
# switch-vpn.sh v3 — переключение страны/конфига AmneziaWG с правильной
# заменой ВСЕХ файлов конфигурации, без гонок с heal.sh и с safety net
# на случай полного фейла.
#
# v3 (май 2026) — лечит «при смене страны интернет на роутере пропадает,
# падает awg, помогает только перезагрузка»:
#
#   1) вендорный awg_setup.sh читает не awg.conf, а amnezia_for_awg.conf.
#      Из него генерирует awg0.conf для amneziawg-go. v2 копировал ТОЛЬКО
#      awg.conf — поэтому на самом деле awg продолжал использовать СТАРЫЕ
#      ключи/endpoint. v3 синхронно обновляет все три файла.
#
#   2) Новый конфиг от приложения AmneziaVPN 4.8.12.9+ часто содержит
#      пустые I1..I5 — старые awg-tools валятся на них. Перед запуском
#      вендорного скрипта v3 их вычищает.
#
#   3) Между bring_down и bring_up могут параллельно сработать heal.sh
#      (cron каждую минуту) и сломать состояние. v3 берёт лок
#      /tmp/enodia-switching.lock — heal.sh с него же читает и выходит,
#      пока идёт переключение.
#
#   4) Если awg0 в итоге не поднялся ни на новом, ни на старом конфиге —
#      v2 ОСТАВЛЯЛ висеть `ip rule fwmark 0x1 → table 1000 → dev awg0`
#      и mangle-правила по iplist_set (~3100 CIDR — Cloudflare/Google/
#      OpenAI/Discord). В результате весь трафик роутера к этим адресам
#      уходил в несуществующий awg0 → «интернет вовсе пропал, помогает
#      только ребут». v3 в этой ситуации флашит правила (safety_off),
#      роутер сохраняет доступ в интернет, а heal.sh при следующем
#      запуске всё восстановит.
#
#   5) Принудительно убиваем зависшие amneziawg-go процессы перед
#      bring_up (иногда init.d stop их не убирает, особенно если запуск
#      был не через init.d).
#
# Использование:
#   switch-vpn.sh                — список конфигов
#   switch-vpn.sh <имя>          — переключиться на configs/<имя>.conf (код 0 — встал; 4 — не встал, прежний сервер AmneziaWG возвращён; 1 — иное)
#   switch-vpn.sh status         — текущий статус
#   switch-vpn.sh rollback       — вручную откатиться на .last.bak
#   switch-vpn.sh failover       — перебрать резервы и встать на первый рабочий
#                                  (зовётся watchdog'ом при смерти активного VPS)
#   switch-vpn.sh stage <имя>    — разложить конфиг, не трогая несущую
#   switch-vpn.sh refresh <имя>  — the ACTIVE config's text changed on disk (a subscription): lay it out again and, when
#                                  AmneziaWG carries, re-raise with the usual return to the previous copy; «home» is not moved

ENODIA_DIR=${ENODIA_DIR:-/data/usr/app/enodia}
ENODIA_STATE=${ENODIA_STATE:-/data/usr/app/enodia-state}
ENODIA_BOOT=${ENODIA_BOOT:-/data/usr/app/enodia-boot}   # для ПОДСКАЗОК в письмах: команду человеку даём только через запускатель
ENODIA_BIN=${ENODIA_BIN:-/data/usr/app/enodia-bin}
# Сброс УЖЕ УСТАНОВЛЕННЫХ соединений — только через ct-lib.sh: на ядре 4.4 (AX3600/BE3600)
# утилиты conntrack в прошивке НЕТ ВООБЩЕ, и прежний `conntrack -F || true` был тихим no-op —
# правило стояло, а поток шёл по-старому через NSS/ECM. Шим = прежнее поведение (частичный
# apply-scripts не должен падать), полноценный сброс живёт в самой библиотеке.
if [ -f "$ENODIA_DIR/ct-lib.sh" ]; then . "$ENODIA_DIR/ct-lib.sh"; fi
# Ожидание xtables-лока: ipt-lib.sh подменяет команду `iptables` и добавляет `-w`. Лок занят
# чужим кроном ⇒ без ожидания правило МОЛЧА не встаёт. Нет файла — прежний путь байт-в-байт.
if [ -f "$ENODIA_DIR/ipt-lib.sh" ]; then . "$ENODIA_DIR/ipt-lib.sh"; fi
# No ipt-lib.sh with `mss_clamp` (a partial update) ⇒ the old path: no clamp.
command -v mss_clamp >/dev/null 2>&1 || { mss_clamp() { :; }; mss_unclamp() { :; }; }
command -v ct_flush >/dev/null 2>&1 || ct_flush()      { conntrack -F >/dev/null 2>&1 || true; }
CONFIGS_DIR="$ENODIA_STATE/configs"
ACTIVE_CONF="$ENODIA_STATE/awg.conf"
SHALIN_CONF="$ENODIA_STATE/amnezia_for_awg.conf"
AWG0_CONF="$ENODIA_STATE/awg0.conf"
ACTIVE_NAME="$ENODIA_STATE/.active"
BACKUP_CONF="$ENODIA_STATE/.last.bak.conf"
BACKUP_NAME="$ENODIA_STATE/.last.bak.name"
SWITCH_LOCK="/tmp/enodia-switching.lock"
NOTIFY_EVENT="$ENODIA_DIR/events.sh"   # обёртка событийных писем (throttle)
WD_STATE="/tmp/enodia-watchdog.state"   # состояние watchdog (NORMAL/FAILOPEN) — держим синхронным (см. safety_off/apply_routing)
HS_WAIT=25                       # сколько секунд ждать handshake

# Возраст отметки времени (clock-lib.sh). Критично именно здесь: wait_for_handshake судит «пришло
# ли рукопожатие», и при скачке часов (роутер без RTC, реальный случай 10.08.2026) РУЧНАЯ смена
# сервера из панели «не поднялась» и откатилась, хотя туннель встал. Шим = прежнее поведение.
if [ -f "$ENODIA_DIR/clock-lib.sh" ]; then . "$ENODIA_DIR/clock-lib.sh"; fi
command -v age_since >/dev/null 2>&1 || age_since() {
    case "$1" in ''|*[!0-9]*) echo 999999; return ;; esac
    [ "$1" -gt 0 ] && echo $(( $(date +%s) - $1 )) || echo 999999
}

# Общий примитив «внешний IPv4» (ip-lib.sh): IP-литерал-проба, DNS-free — чинит пустой egress на
# ядре 4.4 (hostname api.ipify.org там молча пустел). Шим на случай частичной установки без lib.
if [ -f "$ENODIA_DIR/ip-lib.sh" ]; then . "$ENODIA_DIR/ip-lib.sh"; fi
command -v probe_ext_ip >/dev/null 2>&1 || probe_ext_ip() { curl -s $1 --max-time "${2:-7}" https://api.ipify.org 2>/dev/null; }

# Язык событийных писем (rollback/failover/failopen) — панельный pref lang (деф. ru).
# Русские ветки сообщений ниже — байт-в-байт прежние; en — параллельный перевод.
if [ -f "$ENODIA_DIR/nf-i18n.sh" ]; then . "$ENODIA_DIR/nf-i18n.sh"; fi
command -v nf_lang >/dev/null 2>&1 || nf_lang() { echo ru; }
NF_LANG=$(nf_lang)

# Слой шифрованного DNS (doh-lib.sh) — тот же приём, что в плагинах транспорта: DoH ВЫКЛ
# (дефолт) → doh_apply_dns даёт 1, и аварийная DNS-ветка safety_off работает прежним путём
# байт-в-байт. DoH ВКЛ → слой сам переводит dnsmasq на локальный прокси МИМО туннеля, и
# затирать 00-upstream.conf публичными серверами нельзя: это молча выключило бы шифрованный
# DNS до следующего repair. Шим — на случай установки без lib.
if [ -f "$ENODIA_DIR/dns-lib.sh" ]; then . "$ENODIA_DIR/dns-lib.sh"; fi
if [ -f "$ENODIA_DIR/doh-lib.sh" ]; then . "$ENODIA_DIR/doh-lib.sh"; fi
command -v doh_apply_dns >/dev/null 2>&1 || doh_apply_dns() { return 1; }
# The resolver a config names — dns-lib.sh::conf_dns, the SAME reader the carrier plugin asks: safety_off removes the route the
# plugin laid to that resolver, and two readers naming different values of one `DNS =` line would leave it behind. No library
# or an older one — the old line.
if ! command -v lbl_commit_out >/dev/null 2>&1 && [ -f "$ENODIA_DIR/label-lib.sh" ]; then . "$ENODIA_DIR/label-lib.sh"; fi
command -v conf_dns >/dev/null 2>&1 || conf_dns() { grep -E '^DNS[[:space:]]*=' "$1" 2>/dev/null | head -1 | awk -F'= *' '{print $2}' | awk -F',' '{print $1}' | tr -d ' '; }
# «VPN выключен вручную — несущую не берёт никто» (daemon-lib.sh::carrier_barred, разбор там): смена и перебор серверов идут минутами,
# и выключение, нажатое посреди них, обязано их остановить (ревью ветки, круг 2). Нет библиотеки — прежний путь.
if [ -f "$ENODIA_DIR/daemon-lib.sh" ]; then . "$ENODIA_DIR/daemon-lib.sh"; fi
command -v carrier_barred >/dev/null 2>&1 || carrier_barred() { return 1; }
# Смерть демона ждём по процессу с шагом 0.1 с (daemon-lib.sh). Нет библиотеки — прежний секундный шаг.
command -v daemon_wait_gone >/dev/null 2>&1 || daemon_wait_gone() { _dwg=0; while [ -d "/proc/$1" ]; do [ "$_dwg" -ge "${2:-5}" ] && return 1; sleep 1; _dwg=$((_dwg+1)); done; return 0; }
command -v awg_daemon_pids >/dev/null 2>&1 || awg_daemon_pids() { [ -n "$1" ] || return 0; for _adp_f in $(grep -El '[a]mneziawg-go|[a]mnezia-wg|[w]ireguard-go' /proc/[0-9]*/cmdline 2>/dev/null); do case " $(tr '\0' ' ' 2>/dev/null < "$_adp_f") " in *"/amneziawg-go $1 "*|*" amneziawg-go $1 "*|*"/amnezia-wg $1 "*|*" amnezia-wg $1 "*|*"/wireguard-go $1 "*|*" wireguard-go $1 "*) _adp_p=${_adp_f#/proc/}; echo "${_adp_p%/cmdline}" ;; esac; done; }   # argv0: prefilter; awg-pid-shim: fallback without daemon-lib.sh
# Поколение firewall reload (ipt-lib.sh). Нет библиотеки — «reload был всегда»: каждое чтение даёт новую строку, как раньше.
command -v fw3_gen >/dev/null 2>&1 || fw3_gen() { cat /proc/sys/kernel/random/uuid 2>/dev/null || echo "$$-$RANDOM-$RANDOM"; }

# `/etc/init.d/firewall reload` из awg_setup.sh СНОСИТ ВСЕ iptables: цепочки apply-bypass
# (VPN_EXCLUDE/KEEP/DEV/PORTS/FORCE, режим «целиком в десинк»), ENODIA_ZAPRET + NFQUEUE, FORWARD
# доп-выходов, PANEL_WAN и цепочки «доступа домой». Полный переигрыш после этого делает ТОЛЬКО
# heal.sh (на буте), а смена страны из панели шла мимо него — правила оставались снесёнными до
# ребута, и сторож этого не видел (rule-heal судит по `FORWARD -o awg0 ACCEPT`, который тут же
# возвращает сам awg_setup). Флаг ставит bring_up — ТОЛЬКО если reload правда был (поколение
# `fw3_gen` сменилось: зона `awg` уже стоит ⇒ reload не нужен, см. awg_setup.sh), гасят его
# replay_* — так переигрыш случается РОВНО после нашего же fw3-reload.
FW3_WIPED=0

# Событийное письмо: $1 key, $2 throttle_sec, $3 тема, $4 текст.
# Тихо ничего не делает, если обёртки нет или почта не настроена
# (notify-event.sh сам уважает .notify-off и тихо выходит без notify.conf).
notify_event() {
    [ -f "$NOTIFY_EVENT" ] && sh "$NOTIFY_EVENT" emit "$1" "$2" "$3" "$4" >/dev/null 2>&1
}

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

mkdir -p "$CONFIGS_DIR"

# Бинарь для проверки handshake. Порядок ОБРАТНЫЙ прежнему и совпадает с wg_bin() в
# transport-awg.sh (инвариант «handshake читает awg, НЕ wg»): сперва НАШ awg из $ENODIA_DIR
# (amneziawg-tools известной версии), потом awg из PATH, и только в самом конце wg. На стоке
# wg нет вовсе, но если он появится от чужой установки — читать AWG-интерфейс им не наш выбор.
WG=""
[ -x "$ENODIA_BIN/awg" ] && WG="$ENODIA_BIN/awg"
[ -z "$WG" ] && command -v awg >/dev/null 2>&1 && WG=awg
[ -z "$WG" ] && command -v wg  >/dev/null 2>&1 && WG=wg

# ============================================================
# Локи против гонок с heal.sh
# ============================================================
SWITCH_LOCK_MINE=0
acquire_lock() {
    # Сигнал — ВЫХОД (C121): ловушка без `exit` снимала лок, а смена страны шла дальше уже без него.
    trap 'release_lock' EXIT
    trap 'exit 1' INT TERM HUP PIPE
    # The panel and watchdog mark nested work. A direct CLI switch takes the
    # same lock before raising a candidate or relinquishing another carrier.
    _sw_owner=$(cat "$SWITCH_LOCK" 2>/dev/null)
    case "$_sw_owner" in
        ''|*[!0-9]*|0) ;;
        *)
            if [ "${ENODIA_SWITCH_HOLDER:-}" = "$_sw_owner" ]; then awg_selection_gate; return; fi
            if [ ! -d "/proc/$_sw_owner" ] && command -v switch_lock_reap >/dev/null 2>&1 &&
               ! switch_work_alive "$_sw_owner"; then
                switch_lock_reap "$_sw_owner"
            fi ;;
    esac
    if ! ( set -C; echo $$ > "$SWITCH_LOCK" ) 2>/dev/null; then
        echo "Идёт смена транспорта или сервера — повторите попытку."
        return 1
    fi
    SWITCH_LOCK_MINE=1
    ENODIA_SWITCH_HOLDER=$$; export ENODIA_SWITCH_HOLDER
    awg_selection_gate
}
awg_selection_gate() {
    [ -f "$ENODIA_DIR/selection-journal.sh" ] || return 0
    sh "$ENODIA_DIR/transport.sh" select-recover
}
release_lock() {
    # Сохраняем код возврата: failover отдаёт его watchdog'у (0=встал на резерв /
    # 1=прямой режим), а этот хендлер висит на EXIT-trap и не должен его затереть.
    _rc=$?
    [ "$SWITCH_LOCK_MINE" = 1 ] && rm -f "$SWITCH_LOCK" 2>/dev/null
    return $_rc
}

# ============================================================
# Утилиты
# ============================================================
list_configs() {
    printf "${BLUE}Доступные конфиги в $CONFIGS_DIR:${NC}\n"
    found=0
    for f in "$CONFIGS_DIR"/*.conf; do
        [ -f "$f" ] || continue
        name=$(basename "$f" .conf)
        endpoint=$(grep -E "^Endpoint" "$f" | head -1 | awk -F'= *' '{print $2}')
        active=""
        if [ -f "$ACTIVE_NAME" ] && [ "$(cat "$ACTIVE_NAME")" = "$name" ]; then
            active="${GREEN} ← АКТИВНЫЙ${NC}"
        fi
        printf "  ${YELLOW}%-20s${NC} (Endpoint: %s)%s\n" "$name" "$endpoint" "$active"
        found=$((found+1))
    done
    [ $found -eq 0 ] && printf "  ${RED}Конфигов нет.${NC} Положите .conf в %s\n" "$CONFIGS_DIR"
}

show_status() {
    printf "${BLUE}Статус AmneziaWG:${NC}\n"
    if [ -f "$ACTIVE_NAME" ]; then
        # ПУСТОЙ ФАЙЛ = «имя неизвестно» (см. install_config): печатаем `?`, как соседи
        # (`status.sh`, `dump.sh`, boot-письмо heal) — один факт обязан называться одним словом.
        _ss_act=$(cat "$ACTIVE_NAME" 2>/dev/null | tr -d '\r')
        printf "  Активный конфиг: ${GREEN}%s${NC}\n" "${_ss_act:-?}"
    fi
    if ip link show awg0 >/dev/null 2>&1; then
        printf "  Интерфейс awg0: ${GREEN}поднят${NC}\n"
        if [ -n "$WG" ]; then
            hs=$($WG show awg0 latest-handshakes 2>/dev/null | awk 'NR==1{print $2}')
            case "$hs" in
                ''|*[!0-9]*) hs=0 ;;
            esac
            if [ "$hs" -gt 0 ]; then
                ago=$(age_since "$hs")
                printf "  Handshake: ${GREEN}%d сек назад${NC}\n" "$ago"
            else
                printf "  Handshake: ${RED}нет${NC}\n"
            fi
        fi
        # Внешний IP — только по просьбе (`status`): это запрос наружу с потолком 5 с, а смена сервера и откат ждали
        # его ради строки в тосте, хотя панель сама перечитывает IP после любого действия (`loadIp`).
        if [ "$1" = ip ]; then
            ip_vpn=$(probe_ext_ip "--interface awg0" 5)
            [ -n "$ip_vpn" ] && printf "  Внешний IP через VPN: ${GREEN}%s${NC}\n" "$ip_vpn"
        fi
    else
        printf "  Интерфейс awg0: ${RED}не поднят${NC}\n"
    fi
}

# Ждать handshake до HS_WAIT секунд. Шаг — четверть секунды (`usleep`; дробного `sleep` в этом busybox нет):
# рукопожатие приходит за доли секунды после setconf, а секундный шаг добавлял к смене сервера почти целую
# секунду ожидания уже пришедшего ответа. Нет `usleep` — прежний секундный шаг; точка — раз в секунду, как раньше.
wait_for_handshake() {
    [ -z "$WG" ] && return 1
    _whq=1; command -v usleep >/dev/null 2>&1 && _whq=4
    _whi=0
    while [ "$_whi" -lt $((${1:-$HS_WAIT} * _whq)) ]; do
        hs=$($WG show awg0 latest-handshakes 2>/dev/null | awk 'NR==1{print $2}')
        case "$hs" in
            ''|*[!0-9]*) hs=0 ;;
        esac
        if [ "$hs" -gt 0 ]; then
            ago=$(age_since "$hs")
            [ "$ago" -lt 300 ] && return 0
        fi
        if [ "$_whq" = 4 ]; then usleep 250000; else sleep 1; fi
        _whi=$((_whi+1))
        [ $((_whi % _whq)) = 0 ] && printf "."
    done
    return 1
}

# ЧУЖУЮ НЕСУЩУЮ ВОЗВРАЩАЕМ МЫ ЖЕ. Смена awg-сервера СНАЧАЛА отпускает активный xray/hy2/byedpi/
# zapret (см. `cur_t` в switch_to) — потому что человек выбрал awg-сервер. Не состоялось —
# «прежним» для него остаётся ИМЕННО ТА несущая: подними мы вместо неё awg0, несостоявшаяся смена
# СЕРВЕРА молча сменила бы ТРАНСПОРТ. Ветка нужна на ВСЕХ путях отказа, а не только там, где не
# разложился конфиг (ревью 4, 08.09.2026): не поднялся awg0 и не пришло рукопожатие — то же самое.
# Возврат: 0 — случай наш и обработан (несущая вернулась ИЛИ мы честно ушли в прямой режим),
#          1 — чужой несущей не было, вызыватель идёт прежним путём (откат на снимок).
# Restore the previous registered carrier by ID, including self-hosted TrustTunnel.
# Both CLI and panel publish through the same recoverable set owner.
install_config() {
    if [ "${3:-}" = trial ]; then sel_trial awg "$2" "$1"; return; fi
    sh "$ENODIA_DIR/transport.sh" select-stage awg "$2" "$1"
    _ic_rc=$?
    case "$_ic_rc" in
        1) printf 'AmneziaWG: конфиг %s не разложен.\n' "$2" >&2 ;;
        2) printf 'AmneziaWG: не удалось восстановить полный набор.\n' >&2 ;;
    esac
    return "$_ic_rc"
}
# Use a private same-volume snapshot so an active-name write failure leaves the
# prior manual rollback pair usable.
awg_save_backup() (
    umask 077
    _ab_name=$(mktemp /tmp/enodia-awg-name.XXXXXX) || return 1
    trap 'rm -f "$_ab_name"' EXIT
    cat "$ACTIVE_NAME" > "$_ab_name" 2>/dev/null || [ ! -e "$ACTIVE_NAME" ] || return 1
    sh "$ENODIA_DIR/transport.sh" select-edit .last.bak.conf "$ACTIVE_CONF" .last.bak.name "$_ab_name"
)


# Kill only the awg0 daemon via daemon-lib.sh::awg_daemon_pids (never killall: awgN exits and awgs0 coexist).
# Смерть ждём ПО ПРОЦЕССУ с шагом 0.1 с (daemon_wait_gone), а не секундными шагами обхода /proc: демон уходит за
# доли секунды, а первая же проверка после TERM застаёт его живым — и смена сервера платила целую секунду дважды
# (bring_down + bring_up). Потолки прежние: 3 с на TERM, затем KILL и ещё до 5 с.
kill_awg_processes() {
    _kap=$(awg_daemon_pids awg0)
    for _pid in $_kap; do kill -TERM "$_pid" 2>/dev/null; done
    for _pid in $_kap; do
        daemon_wait_gone "$_pid" 3 && continue
        kill -KILL "$_pid" 2>/dev/null
        daemon_wait_gone "$_pid" 5
    done
}

# AmneziaWG реально установлен? Нужны ОБА бинаря: amneziawg-go (демон несущей awg0) И
# awg (CLI amneziawg-tools — bring_up/awg_setup.sh делают им `awg setconf awg0`). На
# hy2/xray-only установке их НЕТ (awg = опциональная база транспорт-агностичного ядра),
# либо awg стоит наполовину (демон докачался, CLI — нет). Тогда switch_to/do_failover НЕ
# должны рвать рабочую несущую и звать safety_off ради awg-конфига, который некому поднять
# (orphaned awg.conf + bring_down + bring_up-fail + safety_off). Симметрично transport_ready awg.
awg_installed() { [ -x "$ENODIA_BIN/amneziawg-go" ] && [ -x "$ENODIA_BIN/awg" ]; }

# КЛЮЧ КОНФИГА ЗАНЯТ ВЫХОДОМ? Сервер AmneziaWG опознаёт клиента по ключу, и сессия у ключа одна: основной awg0 на ключе
# выхода выбивал бы его сессию (и наоборот), а человек видел бы «выход не работает» при живом сервере (замер 10.09.2026).
# Ответ — у ОДНОГО владельца, `slots.sh key-holder` (сверка по ключу, а не по имени: копия файла под другим именем — та же
# беда). 0 = занят, причина словами в $KEY_BUSY. Нет slots.sh — судить нечем, не мешаем (прежний путь).
key_busy() {
    KEY_BUSY=""
    [ -f "$ENODIA_DIR/slots.sh" ] || return 1
    KEY_BUSY=$(sh "$ENODIA_DIR/slots.sh" key-holder "$1" main 2>/dev/null) && return 0
    KEY_BUSY=""
    return 1
}

# --- переигрыш ВСЕХ наших цепочек после fw3-reload внутри awg_setup.sh (см. FW3_WIPED) -----
# Канонический переигрыш один — `vpn-toggle.sh repair`: он заведён ровно под fw3-reload и уже
# знает про apply-bypass, zapret, доп-выходы и «доступ домой». Своей копии этого списка тут
# быть не должно (она отстанет с первой же новой подсистемой). Рекурсии нет: repair при
# transport=awg ставит несущую ИНЛАЙНОМ (awg0 к этому моменту уже поднят), awg_setup.sh не зовёт.
replay_after_fw3() {
    [ "$FW3_WIPED" = 1 ] || return 0
    FW3_WIPED=0
    [ -f "$ENODIA_DIR/vpn-toggle.sh" ] || return 0
    printf "${BLUE}[правила]${NC} переигрываю цепочки после firewall reload...\n"
    sh "$ENODIA_DIR/vpn-toggle.sh" repair --defer-replay >/dev/null 2>&1 || true
}
# АВАРИЙНЫЙ вариант того же: туннель мёртв и мы уже в прямом режиме (safety_off). Полный repair
# звать НЕЛЬЗЯ — он вернёт default в дохлый awg0, т.е. ровно тот кирпич, от которого safety_off и
# спасает. Зовём `rules` — тот же канонический список БЕЗ несущей: вырезы, zapret, доп-выходы,
# блокировки, IPv6-запрет и «доступ домой» (телефон снаружи иначе молча отваливался бы до ребута).
# Маршрута в туннель он не ставит, а ядро маркировки без `default` в table 1000 ведёт в main —
# прямой режим остаётся прямым. Прежде здесь поднимался ТОЛЬКО «доступ домой», остальное ждало
# ребута (ревью dev233). Панельные PANEL_WAN/DNAT переигрывает свой cron (`web-ui.sh start` раз в 5 мин).
replay_rules_only() {
    [ "$FW3_WIPED" = 1 ] || return 0
    FW3_WIPED=0
    # -f + `sh` (класс Б5-9): при снятом бите аварийная ветка молча не переигрывала бы ничего
    # — а зовут её как раз после safety_off, когда «доступ домой» и есть единственный путь домой.
    [ -f "$ENODIA_DIR/vpn-toggle.sh" ] && sh "$ENODIA_DIR/vpn-toggle.sh" rules >/dev/null 2>&1
    return 0
}

# Поднять туннель из текущего awg.conf
bring_up() {
    ip link del awg0 2>/dev/null
    kill_awg_processes      # ждёт смерти демона сам — отдельной паузы после него не нужно

    started=0
    for s in /etc/init.d/awg /etc/init.d/amneziawg /etc/init.d/amnezia; do
        if [ -z "${ENODIA_SELECTION_TOKEN:-}" ] && [ -x "$s" ]; then
            "$s" start >/dev/null 2>&1
            started=1
            break
        fi
    done

    # Если init.d не справился или его нет — зовём вендорный awg_setup.sh.
    # /etc/init.d/awg в проекте никто не создаёт ⇒ ветка init.d выше промахивается ВСЕГДА, и
    # эта строка бежит на КАЖДОЙ смене страны. Внутри бывает `/etc/init.d/firewall reload`, который
    # сносит все iptables: случился (сменилось поколение) — помечаем флагом, переигрыш сделают
    # replay_* (см. FW3_WIPED). Не случился — переигрывать нечего, правила на месте.
    if ! ip link show awg0 >/dev/null 2>&1 && [ -f "$ENODIA_DIR/awg_setup.sh" ]; then
        _bu_gen=$(fw3_gen)
        ( cd "$ENODIA_DIR" && sh ./awg_setup.sh >"/tmp/enodia-switch-vpn-setup.log" 2>&1 ); _bu_rc=$?
        [ "$(fw3_gen)" = "$_bu_gen" ] || FW3_WIPED=1
        [ "$_bu_rc" = 0 ] || return 1
    fi

    # Ждём появления интерфейса
    for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
        ip link show awg0 >/dev/null 2>&1 && { road_rewire; return 0; }
        sleep 1
    done
    return 1
}
# ДОРОГА К СЕРВЕРУ (road.sh) — ДО ожидания рукопожатия. Правило «пакеты к серверу — через выход» `wire` строит по `.active` (его уже
# записал install_config) и адресу из конфига или awg0.conf (его только что сгенерировал awg_setup); прежде оно вставало лишь в
# apply_routing — ПОСЛЕ ожидания, и рукопожатие сервера на дороге 25 с шло напрямую к заблокированному адресу: смена, перебор и
# возврат на такой сервер откатывались «не подключается» (ревью с.118, круг 2). Нет дорог — ни одного лишнего запуска.
road_rewire() {
    [ -f "$ENODIA_DIR/road.sh" ] && [ -s "$ENODIA_STATE/.cfg-via" ] && sh "$ENODIA_DIR/road.sh" wire >/dev/null 2>&1
    return 0
}

bring_down() {
    for s in /etc/init.d/awg /etc/init.d/amneziawg /etc/init.d/amnezia; do
        [ -x "$s" ] && "$s" stop >/dev/null 2>&1 && break
    done
    ip link set awg0 down 2>/dev/null
    ip link del awg0 2>/dev/null
    kill_awg_processes
}

# VPN ВЫКЛЮЧИЛИ ВРУЧНУЮ посреди нашей работы: дальше несущую не поднимаем и писем о «прямом режиме» и «откате» не шлём — человек
# выключил VPN сам. Своей копии «как выключить» нет: awg0 гасим своим bring_down (при выключенном VPN его не бывает даже тёплым),
# снесённое нашим же firewall reload возвращает `rules` (правила НЕ про VPN — их `vpn-toggle` при флаге и ставит); маршрут, DNS и
# марки к этому моменту снял сам `off`. Код 0 = остановились (вызыватель выходит отказом), 1 = VPN не выключали.
off_stop() {
    carrier_barred || return 1
    printf "${YELLOW}[стоп]${NC} VPN выключили вручную — %s; несущую не поднимаю (включить: тумблер в панели).\n" "$1"
    bring_down
    replay_rules_only
    return 0
}

# Восстановить нормальную маршрутизацию через awg0: ЯДРО (mark-core: маркировка
# ipset->MARK + ip rule fwmark->table 1000) + awg-НЕСУЩАЯ (transport-awg.sh up:
# default dev awg0 + FORWARD + MASQUERADE + туннельный DNS + .transport=awg).
# Единый источник правды вместо ретайрнутого split-route.sh. awg0 здесь уже поднят
# (bring_up до вызова), поэтому ensure_carrier в плагине — мгновенный no-op
# (awg_setup/fw3-reload НЕ трогаются).
apply_routing() {
    _ar_rc=0
    if [ -f "$ENODIA_DIR/mark-core.sh" ]; then sh "$ENODIA_DIR/mark-core.sh" >/dev/null 2>&1 || _ar_rc=1; fi
    if [ -f "$ENODIA_DIR/transport-awg.sh" ]; then
        if sh "$ENODIA_DIR/transport-awg.sh" up >/dev/null 2>&1; then
            [ ! -f "$ENODIA_DIR/geo.sh" ] || sh "$ENODIA_DIR/geo.sh" start-default >/dev/null 2>&1
        else
            _ar_rc=1
        fi
    fi
    # enodia_list НЕ флашим. Прежний код это делал с мотивировкой «там осели старые IP, привязанные
    # к старому endpoint» — она НЕВЕРНА: в enodia_list лежат адреса САЙТОВ (их кладёт dnsmasq по
    # `ipset=/домен/enodia_list`), от endpoint'а VPS они не зависят вовсе. Цена флаша — ровно та же
    # авария, что чинил set-lib.sh [[groups-set-rebuild-wipes-dnsmasq-ips]]: после смены страны
    # доменные правила МЕРТВЫ, пока каждый домен не перерезолвят заново, а `killall -HUP dnsmasq`
    # чистит лишь кэш dnsmasq и заставить клиента переспросить не может (у него свой кэш и живые
    # соединения). HUP оставляем: после смены выхода кэш прежнего сервера стоит сбросить.
    killall -HUP dnsmasq 2>/dev/null
    # Несущая через туннель восстановлена — синхронизируем watchdog в NORMAL (safety_off ставил
    # FAILOPEN). Иначе после успешного ручного failover/rollback STATE залипал бы в FAILOPEN и
    # сторож на следующем тике зря дёргал бы restore_awg_carrier.
    # Несущая жива и правила ядра на месте — самое время вернуть всё, что смёл наш же
    # firewall reload (bypass/порты/устройства/zapret/доп-выходы/«доступ домой»).
    replay_after_fw3
    if [ "$_ar_rc" != 0 ] || ! carrier_route_matches awg0 || ! carrier_rule_present; then
        printf "${RED}[FAIL]${NC} Маршрутизация VPN не подтверждена.\n"
        return 1
    fi
    [ "${1:-}" != verify-dns ] || doh_probe 2 || return 1
    carrier_dns_refresh
    echo NORMAL > "$WD_STATE" 2>/dev/null
}

# SAFETY NET: туннель окончательно мёртв (новый конфиг не поднялся и
# откат тоже не поднялся). Без этого роутер «уходит в кирпич»:
#   1) fwmark+mangle гонят трафик в дохлый awg0 — даже исходящий с
#      самого роутера к Cloudflare/Google/OpenAI (~3100 CIDR в iplist_set)
#   2) КЛЮЧЕВОЕ: dnsmasq настроен на upstream-DNS внутри туннеля
#      (172.29.172.254 от Amnezia). Когда awg0 умирает, dnsmasq шлёт
#      запросы в дохлый интерфейс → НИ ОДИН сайт не резолвится, даже
#      yandex.ru. SSH работает только потому, что заходишь по IP.
# safety_off восстанавливает оба пути: трафик идёт напрямую через
# провайдера, DNS — на 1.1.1.1/8.8.8.8. Это временное состояние;
# heal.sh при следующем срабатывании (раз в минуту) всё восстановит,
# если awg.conf к тому моменту валиден (после rollback он уже OLD).
safety_off() {
    printf "${YELLOW}[safety]${NC} убираю маршрут/марку/DNS-привязку к дохлому awg0\n"
    # Cached REDIRECT bindings may outlive the NAT jump and conntrack flush.
    if command -v xrd_main_absent >/dev/null 2>&1; then
        xrd_main_absent
        case "$?" in
            0) ;;
            1)
                if [ "$(cat "$ENODIA_STATE/.transport" 2>/dev/null)" = xray ]; then
                    sh "$ENODIA_DIR/transport.sh" down xray || return 1
                else
                    sh "$ENODIA_DIR/transport.sh" cold xray || return 1
                fi ;;
            *) return 1 ;;
        esac
    fi

    # 1. КЛЮЧЕВОЕ: убрать сам МАРШРУТ в дохлый туннель. `default dev awg0` в table 1000 —
    #    единственная причина блэкхола, и снять его надо ДО/ВМЕСТО возни с марками:
    #      * awg0 мы СОЗНАТЕЛЬНО не опускаем (сторож продолжает мониторить handshake) ⇒ маршрут
    #        оставался живым, и любой, кто вернёт марку, вернёт и кирпич. А возвращает её сторож
    #        САМ: mipctld-guard (cron */2) видит «нет MARK по iplist_set» и переигрывает
    #        mark-core — вместе с `ip rule fwmark 0x1 -> table 1000`;
    #      * ДОП-ВЫХОДЫ с fallback=main смотрят в ту же table 1000 (mark-core, FALLBACK-AWARE), и
    #        снятие ОДНОЙ марки 0x1 их не спасало: привязанные группы/гео/устройства продолжали
    #        уезжать в мёртвый awg0 — блэкхол вместо fail-open (находка ревью, батч 4).
    #    Пустая table 1000 = lookup проваливается в main = НАПРЯМУЮ, что и обещает fail-open.
    #    Живые доп-выходы со СВОЕЙ несущей (table 100N) при этом продолжают работать — правильно.
    _sfo_rc=0
    ip_routes_absent 1000 || ip route flush table 1000 2>/dev/null || _sfo_rc=1
    ip rule del fwmark 0x1/0x7 table 1000 2>/dev/null; ip rule del fwmark 0x1/0xffffffff table 1000 2>/dev/null; ip rule del fwmark 0x1$PBR_SUFFIX table 1000 2>/dev/null
    # Марки в mangle снимать не нужно и вредно копировать сюда список сетов: их у mark-core
    # ПЯТЬ (+слот-сеты), а здешняя копия отстала на двух и молча не снимала grp_vpn/enodia_ip_vpn/
    # geo_vpn. Без ip rule и без default марка ни на что не влияет, а вернёт её (и правильно)
    # первый же mark-core. Снимаем лишь NAT нашей несущей.
    iptables -t nat -D POSTROUTING -o awg0 -j MASQUERADE 2>/dev/null
    mss_unclamp awg0
    VPN_DNS=$(conf_dns "$ACTIVE_CONF")
    [ -n "$VPN_DNS" ] || VPN_DNS=172.29.172.254
    ip route del "$VPN_DNS/32" dev awg0 2>/dev/null

    # 2. DNS — выключаем upstream через дохлый туннель, ставим публичный.
    #    Это файл в overlay (/etc), он сбросится при ребуте — нам и надо.
    #    При включённом «Шифрованном DNS» решает doh-lib: он переводит dnsmasq на локальный
    #    прокси, ходящий НАПРЯМУЮ через WAN. Затирать конфиг публичными серверами в этом случае
    #    значило бы молча выключить шифрованный DNS до следующего repair.
    _sfo_dns=0
    if doh_apply_dns direct; then
        _dnsmsg="DNS остаётся на шифрованном резолвере (он ходит мимо туннеля, напрямую)"
    else
        _sfo_dns=$?
        if [ "$_sfo_dns" = 1 ]; then
            _sfo_dns=0
            _dnsmsg="DNS не трогали (нет 00-upstream.conf)"
            if [ -f /etc/dnsmasq.d/00-upstream.conf ] || [ -f /tmp/dnsmasq.d/00-upstream.conf ]; then
                _dnsmsg="DNS временно на 1.1.1.1/8.8.8.8"
                # The old daemon can still hold the failed tunnel DNS even when the file is unchanged.
                : >> "$DNS_RELOAD_MARK" && dns_upstream_put 1.1.1.1 8.8.8.8 || _sfo_dns=1
            fi
        fi
    fi
    # NSS/ECM offload: для УЖЕ установленных потоков старый маршрут (в дохлый awg0) залипает
    # до conntrack-таймаута — клиенты висят, хотя fail-open уже включён. Инвариант проекта:
    # после iptables-изменения обязателен conntrack -F (см. transport-*/zapret/apply-bypass).
    ct_flush

    # Пометить watchdog FAILOPEN: мы в прямом режиме. Без этого ALIVE-ветка сторожа (она
    # восстанавливает маркировку ТОЛЬКО из состояния FAILOPEN) не вернёт VPN, если VPS оживёт
    # с живым handshake раньше HS_DEAD — типичный кейс: ручной switch → rollback → safety_off
    # оставлял STATE=NORMAL → VPN молча выключен «навсегда» (heal под boot-локом). apply_routing
    # вернёт NORMAL при успешном подъёме несущей.
    # Если сюда пришли ПОСЛЕ нашего же awg_setup.sh — его firewall reload снёс и цепочки
    # «доступа домой». Полный repair тут запрещён (вернул бы маршрут в дохлый awg0), поднимаем
    # только независимое от туннеля.
    replay_rules_only

    carrier_dns_refresh
    _sfo_vrc=0
    [ "$_sfo_rc" = 0 ] && { direct_verified 0 2 || _sfo_vrc=$?; } && [ "$_sfo_vrc" != 1 ] || return 1
    if [ "$_sfo_dns" != 0 ] || [ "$_sfo_vrc" != 0 ]; then
        printf '%s\n' "Не удалось подтвердить DNS в прямом режиме." >&2
        return 2
    fi
    echo FAILOPEN > "$WD_STATE" 2>/dev/null || return 1

    [ ! -f "$ENODIA_STATE/.killswitch" ] || ks_notice
    printf "${YELLOW}[safety]${NC} %s, ${KS_RU:-трафик весь напрямую}\n" "${_dnsmsg:-DNS не менялся}"
}

failover_safety_off() {
    _fo_direct=0
    safety_off || _fo_direct=$?
    # An empty carrier table lets IP-literal reserves start even if WAN DNS failed.
    case "$_fo_direct" in 0|2) return 0 ;; *) return 4 ;; esac
}

# ВОЗВРАТ ТУННЕЛЬНОГО DNS живёт в ПЛАГИНЕ (transport-awg.sh restore_vpn_dns), сюда его копию
# больше не заводим. Здешняя копия была написана до плагинов и не проходила через doh_apply_dns:
# в do_failover она бежала ПОСЛЕ apply_routing (который уже поставил DNS правильно, через плагин
# и слой DoH) и перетирала 00-upstream.conf туннельным сервером ⇒ при включённом «Шифрованном
# DNS» DoH молча отваливался после КАЖДОГО failover'а. Кому нужно переиграть DNS активного
# транспорта — верб `transport.sh dns`.

# ============================================================
# Главная процедура переключения с автооткатом
# ============================================================
switch_to() {
    target="$1"
    # Гард: без awg-демона активировать awg-конфиг нечем. Выходим ДО bring_down/safety_off,
    # чтобы НЕ уронить уже несущий транспорт (hy2/xray). Это та самая ловушка из логов:
    # «Залить конфиг + активировать» при hy2-only установке.
    if ! awg_installed; then
        # КАТАЛОГ НАЗЫВАЕМ ТОТ, В КОТОРОМ ИСКАЛИ: `awg_installed` смотрит в $ENODIA_BIN, а строка
        # печатала $ENODIA_DIR — в раскладках `bins`/`full` это разные тома, и человек грепал
        # пустой каталог (ревью 5, 06.09.2026).
        printf "${RED}[FAIL]${NC} AmneziaWG не установлен (нет %s/amneziawg-go).\n" "$ENODIA_BIN"
        printf "Активировать awg-конфиг нечем — текущий транспорт НЕ тронут.\n"
        printf "Чтобы получить AmneziaWG: переустановите с ПК (enodia-setup.bat -> Установка),\n"
        printf "выбрав вариант с AmneziaWG (например «AmneziaWG + Hysteria2»).\n"
        exit 1
    fi
    src="$CONFIGS_DIR/${target}.conf"
    if [ ! -f "$src" ]; then
        printf "${RED}[FAIL]${NC} Не найден файл %s\n" "$src"
        printf "Доступные конфиги:\n"
        list_configs
        exit 1
    fi
    # ДО лока и до снятия чего бы то ни было: отказ обязан оставить работающий канал как был.
    if key_busy "$target"; then
        printf "${RED}[FAIL]${NC} %s\n" "$KEY_BUSY"
        printf "Текущий сервер не тронут.\n"
        exit 1
    fi
    acquire_lock || return 1
    if [ "${SW_KEEP_HOME:-0}" = 1 ]; then
        [ "$(cat "$ACTIVE_NAME" 2>/dev/null)" = "$target" ] || return 3
        _sw_mode=refresh
    else
        _sw_mode=switch
    fi
    sh "$ENODIA_DIR/transport.sh" select-awg "$_sw_mode" "$target" "$src" "${2:-}"
    _sw_rc=$?
    case "$_sw_rc" in
        0) awg_record_live; show_status ;;
        4)
            carrier_barred && return 4
            awg_record_live
            if [ "$NF_LANG" = en ]; then
                notify_event "switch-rollback" 3600 "VPN server selection rolled back" "The previous connection was restored."
            else
                notify_event "switch-rollback" 3600 "Смена сервера отменена" "Прежнее подключение восстановлено."
            fi ;;
        5|6) awg_direct_notice "$_sw_rc"; return 1 ;;
    esac
    return "$_sw_rc"
}

awg_record_live() {
    # A successful OFF-stage leaves the watchdog's live verdict alone.
    if ! carrier_barred && [ -n "$(carrier_iface)" ]; then printf 'NORMAL\n' > "$WD_STATE"; fi
}

awg_direct_notice() (
    carrier_barred && return 0
    printf 'FAILOPEN\n' > "$WD_STATE"
    [ ! -f "$ENODIA_STATE/.killswitch" ] || ks_notice
    _ad_prior=$(cat "$ENODIA_STATE/.transport" 2>/dev/null)
    case "$_ad_prior" in awg|xray|hy2|trusttunnel|masque|byedpi|zapret) ;; *) _ad_prior= ;; esac
    if [ "$NF_LANG" = en ]; then
        _ad_reason='The new connection did not pass verification.'
        [ "$1" != 6 ] || _ad_reason='Could not install the new configuration.'
        notify_event "switch-failopen" 3600 "VPN change failed, ${KS_MODE_EN:-direct mode}" \
            "$_ad_reason The previous connection${_ad_prior:+ ($_ad_prior)} could not be restored. ${KS_EN:-Internet access works directly.}"
    else
        _ad_reason='Новое подключение не прошло проверку.'
        [ "$1" != 6 ] || _ad_reason='Не удалось разложить новый конфиг.'
        notify_event "switch-failopen" 3600 "Смена конфигурации VPN не удалась, ${KS_MODE_RU:-прямой режим}" \
            "$_ad_reason Прежнее подключение${_ad_prior:+ ($_ad_prior)} не восстановилось. ${KS_RU:-Интернет работает напрямую.}"
    fi
)

rollback() {
    [ -s "$BACKUP_CONF" ] || { printf 'Нет резервного конфига %s\n' "$BACKUP_CONF"; return 1; }
    _rb_name=$(cat "$BACKUP_NAME" 2>/dev/null)
    case "$_rb_name" in ''|.|..|*[!A-Za-z0-9_.-]*) _rb_name= ;; esac
    sh "$ENODIA_DIR/transport.sh" select-awg rollback "$_rb_name" "$BACKUP_CONF"
    _rb_rc=$?
    case "$_rb_rc" in
        0) ;;
        4) awg_record_live; return 1 ;;
        5|6) awg_direct_notice "$_rb_rc"; return 1 ;;
        *) return 1 ;;
    esac
    printf '\n%s[ОТКАТ OK]%s Восстановлен сохранённый конфиг%s.\n\n' "$GREEN" "$NC" "${_rb_name:+ $_rb_name}"
    if ! carrier_barred; then
        awg_record_live
        show_status
        if [ "$NF_LANG" = en ]; then
            notify_event "switch-rollback" 3600 "VPN rollback${_rb_name:+ to $_rb_name}" "The saved server is active."
        else
            notify_event "switch-rollback" 3600 "Откат VPN${_rb_name:+ на $_rb_name}" "Работает сохранённый сервер."
        fi
    fi
    return 0
}


# ============================================================
# FAILOVER: автоматический перебор резервных конфигов
# ============================================================
# Зовётся watchdog.sh (или вручную: switch-vpn.sh failover), когда активный
# VPS умер. В отличие от switch_to (переключение на КОНКРЕТНУЮ страну) —
# перебирает ВСЕ configs/*.conf по алфавиту (glob в sh сортирован), кроме
# текущего, и встаёт на первый, давший handshake.
#
# Почему safety_off ПЕРВЫМ: перебор несколько раз опускает/поднимает awg0. Если
# оставить fwmark/mangle и туннельный DNS — на время перебора клиенты снова без
# интернета и DNS (ровно та авария, что чиним: трафик к iplist_set/enodia_list
# уходит в дохлый awg0, dnsmasq не резолвит). safety_off сразу пускает трафик/DNS
# напрямую, а VPN-роутинг возвращаем ТОЛЬКО когда резерв реально ответил (apply_routing —
# он же вернёт туннельный DNS через плагин и слой DoH).
#
# Возврат: 0 — встали на резерв (.active обновлён install_config'ом); 1 — ни один
# не встал, остались в прямом режиме (safety_off), awg0 поднят на ИСХОДНОМ конфиге
# для дальнейшего мониторинга watchdog'ом (вернётся, когда исходный оживёт).
do_failover() {
    # Гард: нет awg-демона — awg-перебор невозможен. Возвращаем 1 (watchdog трактует как
    # «прямой режим»), НЕ дёргая safety_off/bring_down. До этой ветки штатно не доходим
    # (cross на awg отсечён transport_ready), но защищаемся от любого вызова.
    if ! awg_installed; then
        printf "${YELLOW}[failover]${NC} AmneziaWG не установлен — awg-перебор невозможен, пропускаю.\n"
        return 1
    fi
    # VPN выключен вручную — перебирать не для кого (сторож при флаге перебор не зовёт; это страховка от прочих вызывателей).
    if carrier_barred; then
        printf "${YELLOW}[failover]${NC} VPN выключен вручную — перебор серверов не начинаю.\n"
        return 1
    fi
    acquire_lock || return 1

    cur_name=""
    [ -f "$ACTIVE_NAME" ] && cur_name=$(cat "$ACTIVE_NAME")

    # Сохраняем текущий (исходный) конфиг — если ни один резерв не встанет,
    # вернём его, чтобы awg0 мониторил именно исходный сервер.
    # ФЛАГ «СНИМОК НАШ, ЭТОГО ПРОГОНА»: сам файл `.last.bak.conf` ПЕРЕЖИВАЕТ сессии (его же читает
    # верб `rollback`, поэтому удалять его нельзя), и гард `[ -f ]` на возврате означал бы «на этом
    # роутере когда-то меняли страну». При пропавшем `awg.conf` мы бы молча подняли конфиг ПРОШЛОЙ
    # смены, записали в `.active` пустое имя (cur_name пуст) и прислали письмо «awg0 поднят на
    # исходном — мониторинг продолжается» про сервер, которого человек не выбирал (ревью 1).
    # An empty working copy can trigger failover, but must not replace the manual rollback pair.
    _fo_bak=0
    if [ -s "$ACTIVE_CONF" ]; then
        if awg_save_backup; then _fo_bak=1; fi
    fi

    printf "${BLUE}[failover]${NC} активный сервер ${YELLOW}%s${NC} не отвечает — перебираю резервы\n" "${cur_name:-?}"

    # 1) Немедленно вернуть интернет/публичный DNS (см. шапку функции).
    failover_safety_off || return 4

    # 2) Favourites first, then the original file order. The first handshake wins.
    tried=""
    _fo_dirty=0
    _fo_off=0; _fo_recheck=0; _fo_left=0
    if command -v server_candidates >/dev/null 2>&1; then
        _fo_files=$(server_candidates awg "$CONFIGS_DIR"/*.conf)
    else
        _fo_files=$(printf '%s\n' "$CONFIGS_DIR"/*.conf)
    fi
    _fo_cursor="$WD_STATE.reserve-cursor"
    _fo_files=$(probe_reserve_order "$_fo_cursor" "$_fo_files")
    reserve_walk_begin "$_fo_cursor" "$_fo_files"
    while IFS= read -r f <&8; do
        reserve_walk_see "$f"
        [ -f "$f" ] || continue
        # ВЫКЛЮЧИЛИ ПОСРЕДИ ПЕРЕБОРА — дальше не пробуем: каждый кандидат = awg_setup с firewall reload и демон к VPS при «выключенном»
        # VPN, и так минутами (ревью ветки, круг 2). Исходный конфиг возвращаем ниже, несущую не поднимаем.
        carrier_barred && { _fo_off=1; break; }
        name=$(basename "$f" .conf)
        [ "$name" = "$cur_name" ] && continue   # текущий (дохлый) пропускаем
        # Конфиг ВЫХОДА — не резерв основного: встав на него, awg0 выбил бы сессию выхода (один ключ — одна сессия). В список
        # «пробовал» не пишем — до подъёма дело не дошло (как и с неразложенным кандидатом ниже).
        if key_busy "$name"; then
            printf "${YELLOW}[failover]${NC} %s пропускаю: ключ занят выходом.\n" "$name"
            continue
        fi

        if ! reserve_walk_room; then
            printf "${YELLOW}[failover]${NC} время перебора вышло — остальные резервы первыми в следующий раз.\n"
            _fo_left=$((1 - RESERVE_ROUND_OVER)); break
        fi
        printf "${BLUE}[failover]${NC} пробую ${YELLOW}%s${NC}...\n" "$name"
        reserve_walk_try "$f"
        # Не разложили — кандидат НЕ ПРОБОВАН (файлы не тронуты): считаем его перебранным и идём
        # дальше, вместо того чтобы поднимать несущую на конфиге ПРЕДЫДУЩЕГО кандидата и звать
        # это «встали на $name».
        install_config "$f" "$name" trial; _fo_ic=$?
        if [ "$_fo_ic" != 0 ]; then
            sel_trial_recover || return 4
            # В СПИСОК «ПРОБОВАЛ» НЕ ПИШЕМ: до подъёма дело не дошло, а письмо этим списком
            # отвечает на вопрос «какие резервы проверены» — приписка сюда врала бы, что сервер
            # проверен и не ответил. Причина видна в логе строкой выше.
            printf "${YELLOW}[failover]${NC} %s пропускаю: конфиг не разложить.\n" "$name"
            # КОД 2 — «ПОЛУПРИМЕНЕНО»: на диске уже лежит конфиг ЭТОГО кандидата, а второго файла
            # нет. Обычно это чинит следующая итерация или возврат исходного, но если ни того ни
            # другого не случится, письмо «возвращаться было не на что» солжёт: файлы-то тронуты.
            [ "$_fo_ic" = 2 ] && _fo_dirty=1
            continue
        fi
        # РАЗЛОЖИЛОСЬ ЧИСТО ⇒ следов полуприменения на диске больше нет: этот кандидат переписал
        # оба файла и имя. Флаг обязан гаснуть, иначе письмо уйдёт с чужой головой («исходный
        # конфиг не удалось разложить») там, где исходного конфига не было вовсе (ревью 6).
        _fo_dirty=0
        bring_down
        if bring_up && wait_for_handshake; then
            carrier_barred && { sel_trial_recover || return 4; _fo_off=1; break; }
            # The clock of the check starts AFTER the rules: laying them out behind a firewall reload took 15 s of the 16 on AX3600, and a
            # live reserve was refused for want of time (24.12.2026; in 1.7.0 the whole walk had these 16 s).
            if ! { apply_routing verify-dns && reserve_attempt_begin && probe_client_path awg0 1000 0x1 && sel_trial_accept; }; then
                printf "${RED}[failover]${NC} Не удалось применить маршрутизацию или DNS.\n"
                tried="$tried $name"
                sel_trial_recover && failover_safety_off || { _fo_recheck=1; break; }
                continue
            fi
            rm -f "$_fo_cursor"; IP_PROBE_END=
            ip=$(probe_ext_ip "--interface awg0" 5)
            printf "\n${GREEN}[failover OK]${NC} встал на ${YELLOW}%s${NC} (внешний IP: %s)\n" "$name" "${ip:-?}"
            if [ "$NF_LANG" = en ]; then
                notify_event "failover-ok" 1800 "BE7000: VPN failover -> $name" \
"Server ${cur_name:-?} stopped responding. The router automatically switched
to a backup config: $name — VPN works again (handshake received).
External IP now: ${ip:-unknown}.

To return to ${cur_name:-the previous one} manually: panel :8088 -> the VPN card."
            else
                notify_event "failover-ok" 1800 "BE7000: VPN-failover -> $name" \
"Сервер ${cur_name:-?} перестал отвечать. Роутер автоматически переключился
на резервный конфиг: $name — VPN снова работает (handshake получен).
Внешний IP сейчас: ${ip:-неизвестен}.

Вернуться на ${cur_name:-прежний} вручную: панель :8088 -> карточка VPN."
            fi
            return 0
        fi
        sel_trial_recover || return 4
        tried="$tried $name"
    done 8<<EOF
$_fo_files
EOF

    # ПЕРЕБОР ПРЕРВАН «Отключить VPN» (или выключили сразу после него) — на диск возвращаем исходный конфиг (снимок ЭТОГО прогона),
    # а awg0 для мониторинга НЕ поднимаем: при выключенном VPN его не бывает даже тёплым. Писем о прямом режиме не шлём.
    carrier_barred && _fo_off=1
    if [ "$_fo_off" = 1 ]; then
        if [ "$_fo_bak" = 1 ] && [ -s "$BACKUP_CONF" ]; then
            install_config "$BACKUP_CONF" "$cur_name" || printf "${RED}[FAIL]${NC} исходный конфиг (%s) на диск не вернулся — его вернёт heal на загрузке.\n" "${cur_name:-?}"
        fi
        off_stop "перебор серверов прерван, на диске исходный конфиг (${cur_name:-?})"
        return 1
    fi
    # 3) Ни один резерв не встал — возвращаем ИСХОДНЫЙ конфиг (чтобы awg0 мониторил
    #    именно его) и остаёмся в прямом режиме: safety_off уже сделан в п.1,
    #    apply_routing НЕ зовём.
    # The ceiling came before the end of the list: neither the log nor the letter may say that every reserve failed.
    _fo_none="ни один резервный конфиг не поднялся" _fo_nonee="no backup config came up"
    if [ "$_fo_left" = 1 ]; then
        _fo_none="проверенные резервные конфиги не поднялись, остальные сторож проверит дальше"
        _fo_nonee="the backup configs tried so far did not come up, the watchdog will go on with the rest"
    fi
    printf "\n${RED}[failover FAIL]${NC} %s (пробовал:%s)\n" "$_fo_none" "${tried:- нет}"
    bring_down
    # КОД ВОЗВРАТА ЗАПОМИНАЕМ: он отвечает на вопрос, которого нет у `ip link` ниже — «интерфейс
    # ПОДНЯЛСЯ и потом исчез» против «не поднялся вовсе». Первое — почти всегда ОЗУ (демона унёс
    # OOM) или занятый флеш, второе — конфиг/ключи/бинарь, и советы тут противоположные.
    # `-` = bring_up не звался вовсе: возвращать было нечего (исходного конфига нет).
    # `s` = снимок ЕСТЬ, но его не разложить (места нет / раздел не пишется): bring_up не звался,
    # как и при `-`, но совет человеку противоположный — там «выбери сервер», тут «освободи место».
    _fo_up=-
    # Свип успел наполовину разложить чей-то конфиг ⇒ «возвращаться было не на что» — ложь: на
    # диске лежит НЕ ТО, что выбирал человек. Но и «исходный конфиг не разложить» (исход `s`) —
    # ложь, если исходного не было вовсе: снимок мы не делали, раскладывать было нечего. Отсюда
    # ШЕСТОЙ исход `d` — «на диске остался конфиг кандидата» (ревью 8).
    # СНИМОК ЕСТЬ ⇒ исход решит блок ниже (он присваивает `_fo_up` во ВСЕХ своих ветках), и своя
    # ветка `s` тут была бы мёртвой. Наш случай — ровно «снимка не было».
    if [ "${_fo_dirty:-0}" = 1 ] && { [ "$_fo_bak" != 1 ] || [ ! -s "$BACKUP_CONF" ]; }; then _fo_up=d; fi
    if [ "$_fo_bak" = 1 ] && [ -s "$BACKUP_CONF" ]; then
        if install_config "$BACKUP_CONF" "$cur_name"; then
            # без ожидания handshake: VPS мёртв, нам нужен лишь awg0 для мониторинга
            if bring_up; then _fo_up=1; else _fo_up=0; fi
        else
            _fo_up=s
        fi
    fi
    # Остаёмся в прямом режиме ⇒ полный repair запрещён (вернул бы маршрут в дохлый awg0),
    # но «доступ домой» после наших firewall reload'ов поднять надо — см. replay_home_only.
    replay_rules_only
    # Выключили, пока возвращали исходный, — письмо «прямой режим» про выключенный вручную VPN не шлём (awg0 гасим).
    off_stop "перебор серверов кончился, на диске исходный конфиг (${cur_name:-?})" && return 1
    [ "$_fo_recheck" = 0 ] || failover_safety_off || return 4
    [ "$_fo_direct" = 0 ] || return 5  # Routing is clear, so the watchdog may try cross-transport recovery.
    # ЧЕМ КОНЧИЛОСЬ — РАЗНОЕ, И ГОВОРИТЬ НАДО РАЗНОЕ. Перебор зовут ДВА повода: «сервер молчит»
    # (awg0 есть, рукопожатия нет) и «awg0 не создаётся вовсе» (битый конфиг/ключи/бинарь; сюда
    # приводит эскалация сторожа). Во втором случае обещание «awg0 поднят на исходном — мониторинг
    # продолжается» ложно: мониторить нечего, оживать нечему.
    # ЗАМЕР — ЗДЕСЬ, А НЕ В НАЧАЛЕ ПЕРЕБОРА (ревью 4, 06.09.2026): письмо утверждает о состоянии
    # ПОСЛЕ свипа, а между началом и этой точкой лежат bring_down на каждого кандидата,
    # install_config исходного (он УДАЛЯЕТ awg0.conf) и bring_up. Оба расхождения реальны:
    # интерфейс был и не вернулся — обещали бы «мониторинг продолжается»; интерфейса не было, а
    # свип его пересоздал — слали бы человека проверять ключи при живом awg0.
    _fo_iface=0; ip link show awg0 >/dev/null 2>&1 && _fo_iface=1
    # ТРИ ИСХОДА, А НЕ ДВА. Факт («интерфейс есть сейчас») отвечает на вопрос «продолжается ли
    # мониторинг», но НЕ отличает «поднять не смогли» от «подняли, а он тут же исчез» — советы у
    # них противоположные: ОЗУ и место против ключей и бинарей (зеркало ветки AWG0_SEEN у
    # сторожа). Второе видно ТОЛЬКО по коду возврата bring_up, первое — только по факту, поэтому
    # судим по обоим: код без факта обещал бы мониторинг мёртвому интерфейсу (демон мог умереть
    # уже после подъёма — replay_home_only между ними), факт без кода валил бы на ключи то, что
    # поднялось и не удержалось.
    if [ "$_fo_iface" = 1 ]; then
        _fo_head="Сервер ${cur_name:-?} не отвечает"
        _fo_heade="Server ${cur_name:-?} is not responding"
        _fo_tail="awg0 поднят на ${cur_name:-исходном} — мониторинг продолжается: когда любой
сервер оживёт, VPN вернётся автоматически (watchdog повторит перебор резервов)."
        _fo_taile="awg0 is up on ${cur_name:-the original} — monitoring continues: when any
server comes back, VPN returns automatically (the watchdog will retry the backups)."
    elif [ "$_fo_up" = 1 ]; then
        _fo_head="Интерфейс awg0 поднялся и тут же исчез"
        _fo_heade="The awg0 interface came up and vanished right away"
        _fo_tail="awg0 создаётся, но не держится — чаще всего это нехватка ОЗУ (демона унёс OOM)
или занятый флеш; конфиг и ключи тут ни при чём. Панель: :8088 -> «О роутере» (клик по чипам в шапке)."
        _fo_taile="awg0 is created but does not stay up — usually that means low RAM (the daemon was
OOM-killed) or a full flash; the config and keys are not the cause.
Panel: :8088 -> About the router (click the header chips)."
    elif [ "$_fo_up" = d ]; then
        _fo_head="На диске остался конфиг, которого никто не выбирал"
        _fo_heade="A config nobody chose is left on the disk"
        _fo_tail="Перебор успел записать файлы одного из резервов лишь наполовину, а исходного конфига
на роутере не было вовсе — возвращать было не к чему. awg0 не поднят. Освободите место и выберите
сервер заново: панель :8088 -> карточка VPN."
        _fo_taile="The sweep half-wrote the files of one of the backups, and there was no original config
on the router at all — nothing to return to. awg0 is down. Free some space and pick a server
again: panel :8088 -> the VPN card."
    elif [ "$_fo_up" = s ]; then
        _fo_head="Исходный конфиг не удалось разложить"
        _fo_heade="The original config could not be written back"
        _fo_tail="awg0 сейчас не поднят: файлы конфигурации не записались — почти всегда это
кончившееся место на разделе. Панель: :8088 -> «О роутере» (место на флеше), затем повторите выбор сервера."
        _fo_taile="awg0 is down: the config files could not be written — almost always a full
partition. Panel: :8088 -> About the router (flash space), then pick the server again."
    elif [ "$_fo_up" = "-" ]; then
        # ВОЗВРАЩАТЬ БЫЛО НЕЧЕГО: исходного конфига на роутере нет, `bring_up` мы не звали вовсе.
        # Общий текст «дело НЕ в том, что сервер молчит» тут ЛОЖЬ: awg0 мог подниматься у каждого
        # кандидата и падать только на рукопожатии, то есть сервер как раз и молчал (ревью 1).
        _fo_head="Возвращаться было не на что: активного конфига нет"
        _fo_heade="There was no active config to return to"
        _fo_tail="awg0 сейчас не поднят: перебор кончился, а исходного сервера на роутере нет.
Выберите сервер в панели: :8088 -> карточка VPN."
        _fo_taile="awg0 is down: the sweep ended and there is no original server on the router.
Pick one in the panel: :8088 -> the VPN card."
    else
        _fo_head="Интерфейс awg0 не удалось создать"
        _fo_heade="The awg0 interface could not be created"
        _fo_tail="awg0 не поднимается вовсе — дело НЕ в том, что сервер молчит: проверьте конфиг
AmneziaWG (ключи, Endpoint), бинари в «Компонентах» и место на флеше."
        _fo_taile="awg0 does not come up at all — the problem is NOT the server being down: check the
AmneziaWG config (keys, Endpoint), the binaries in Components and free flash space."
    fi
    [ ! -f "$ENODIA_STATE/.killswitch" ] || ks_notice
    if [ "$NF_LANG" = en ]; then
        notify_event "failover-fail" 3600 "BE7000: VPN down, backups unavailable — ${KS_MODE_EN:-direct mode}" \
"$_fo_heade, and $_fo_nonee
(tried:${tried:- none}). ${KS_EN:-The router is in DIRECT mode (safety_off): traffic and DNS
go around the VPN — if the ISP link is alive, the internet works; listed sites are
unavailable.}
$_fo_taile"
    else
        notify_event "failover-fail" 3600 "BE7000: VPN упал, резервы недоступны — ${KS_MODE_RU:-прямой режим}" \
"$_fo_head, и $_fo_none
(пробовал:${tried:- нет}). ${KS_RU:-Роутер в ПРЯМОМ режиме (safety_off): трафик и DNS идут
мимо VPN — если связь с провайдером есть, интернет работает; сайты из списка
недоступны.}
$_fo_tail"
    fi
    [ "$_fo_left" = 0 ] || return 6
    return 1
}

# ============================================================
# MAIN
# ============================================================
case "$1" in
    ""|list|ls)
        list_configs
        echo ""
        printf "Использование: %s <имя_конфига>\n" "$0"
        printf "Пример:        %s germany\n" "$0"
        printf "Откат:         %s rollback\n" "$0"
        printf "Текущий:       %s status\n" "$0"
        ;;
    status)
        show_status ip
        ;;
    rollback)
        # ГАРД КОМПОНЕНТА — как у switch_to и do_failover: без бинарей AmneziaWG откат неизбежно
        # провалится на bring_up и уйдёт в safety_off, а тот снимает default из table 1000 и общую
        # маркировку — то есть роняет ЧУЖУЮ живую несущую (xray/hy2) ради awg, которого нет
        # (ревью 4, 06.09.2026).
        if ! awg_installed; then
            printf "${YELLOW}[rollback]${NC} AmneziaWG не установлен — откатывать нечем, ничего не трогаю.\n"
            exit 1
        fi
        acquire_lock || exit 1
        rollback
        ;;
    safety-off|safety_off)
        # Точка входа для watchdog.sh: аварийный fail-open БЕЗ перебора
        # серверов — снять привязку к дохлому awg0 и пустить трафик/DNS
        # напрямую. Туннель НЕ опускаем: handshake продолжит мониториться,
        # и watchdog вернёт VPN, когда VPS оживёт.
        safety_off
        ;;
    failover)
        # Точка входа для watchdog.sh (режимы sticky/home) и ручного запуска:
        # перебрать резервы и встать на первый рабочий. Код возврата (0=встали на
        # резерв / 1=прямой режим / 4=маршруты не сняты / 5=DNS недоступен / 6=прямой режим, список не пройден) читает watchdog.
        do_failover
        ;;
    clear-selection)
        [ -n "$2" ] || exit 2
        acquire_lock || exit 1
        if [ "$(head -n 1 "$ACTIVE_NAME" 2>/dev/null | tr -d ' \r\n')" = "$2" ]; then
            _clt=$(cat "$ENODIA_STATE/.transport" 2>/dev/null | tr -d ' \r\n')
            if [ ! -f "$ENODIA_STATE/.vpn-off" ] && [ "${_clt:-awg}" = awg ]; then
                echo "нельзя удалить активный конфиг ($2) — сначала переключитесь на другой"
                exit 1
            fi
            # The old server may still be warm while another transport carries.
            if ip link show awg0 >/dev/null 2>&1; then
                sh "$ENODIA_DIR/transport.sh" cold awg >/dev/null 2>&1
                if ip link show awg0 >/dev/null 2>&1; then
                    echo "не удалось остановить резерв AmneziaWG — повторите удаление"
                    exit 1
                fi
            fi
            set -- awg.conf - amnezia_for_awg.conf - .active - awg0.conf - ${3:+"$3" -}
            if ! sh "$ENODIA_DIR/transport.sh" select-edit "$@"; then
                echo "не удалось снять выбор AmneziaWG — повторите удаление"
                exit 1
            fi
        fi
        ;;
    stage)
        # РАЗЛОЖИТЬ конфиг БЕЗ переключения — зеркало того, что панель делает для xray/hy2
        # (`set_xray_server`: «просто стейджим конфиг — применится при switch»). Зачем отдельный
        # верб: у AmneziaWG раскладка не сводится к `cp` — это ТРИ файла (awg.conf +
        # amnezia_for_awg.conf, который читает вендорный awg_setup.sh, + удаление awg0.conf,
        # иначе демон возьмёт СТАРЫЕ ключи) плюс вычистка пустых I1..I5. Копия этой логики в CGI
        # разъехалась бы с install_config первой же правкой.
        # ЗАЧЕМ ВООБЩЕ (разбор с тестером 14.08.2026): без awg.conf `transport_ready awg` = false,
        # и панель честно пишет «нужен конфиг» — при том, что конфиг ДОБАВЛЕН и виден в списке.
        # Единственным способом положить awg.conf было полное переключение, а оно СНАЧАЛА роняет
        # текущую несущую: не поднялся awg — откатываться не на что (прежнего awg.conf нет) ⇒
        # safety_off, и человек остаётся вообще без VPN. Ровно это он и получил: «после попытки
        # установить авг теперь даже хистерия не запускается».
        [ -n "$2" ] || { printf "${RED}[FAIL]${NC} укажите имя конфига\n"; exit 1; }
        _st_src="$CONFIGS_DIR/${2}.conf"
        [ -f "$_st_src" ] || { printf "${RED}[FAIL]${NC} Не найден файл %s\n" "$_st_src"; exit 1; }
        if key_busy "$2"; then printf "${RED}[FAIL]${NC} %s\n" "$KEY_BUSY"; exit 1; fi
        acquire_lock || exit 1
        install_config "$_st_src" "$2" || exit 1
        printf "${GREEN}[OK]${NC} конфиг %s разложен (awg.conf + amnezia_for_awg.conf). Несущая НЕ тронута.\n" "$2"
        # THE WARM RESERVE GOES ONTO THE NEW COPY (review s.152 r1 A-M1/B-L1). Another transport carries and awg0 stands by for the
        # return home — the watchdog decides that return by ITS handshake (fo_home_transport_back). Left on the old server, a dead
        # old address never shook hands again and the return never came, though the chosen server answered; ensure_carrier's
        # address check is reached only on that return. The same rule as subs-update.sh::refresh_awg and road.sh's `warm`; the
        # carrier that carries is not touched (rewarm refuses while AmneziaWG carries). No warm awg0 — nothing to re-raise. The road
        # rules follow the reserve inside the rewarm (transport-awg.sh::cmd_rewarm wires them once awg0.conf is rebuilt — an Endpoint
        # by NAME is read off it; wired here, before it, the rule of such a config was dropped — review s.152 r3).
        _st_t=$(cat "$ENODIA_STATE/.transport" 2>/dev/null | tr -d ' \r\n')
        case "$_st_t" in ''|awg) ;; *)
            if [ -e /sys/class/net/awg0 ] && ! carrier_barred && [ -f "$ENODIA_DIR/transport.sh" ]; then
                sh "$ENODIA_DIR/transport.sh" rewarm awg >/dev/null 2>&1 </dev/null
                case "$?" in
                    0) printf "${GREEN}[OK]${NC} тёплый резерв AmneziaWG поднят на нём.\n" ;;
                    3) : ;;
                    *) printf "${YELLOW}[warn]${NC} тёплый резерв AmneziaWG на новом конфиге не поднялся — вернётся с ближайшим переходом на AmneziaWG.\n" ;;
                esac
            fi ;;
        esac
        ;;
    refresh)
        # THE TEXT OF THE ACTIVE CONFIG CHANGED ON DISK (a subscription rewrote configs/<name>.conf): bring the working copies
        # in line with it. Not a switch — the server is the one already chosen — so three things differ from `<name>`:
        #   * a name that is NOT the active one is refused (code 3): between the caller's look and this call the watchdog may
        #     have stepped onto a reserve, and «refreshing» the old name would undo its choice;
        #   * AmneziaWG does not carry right now (another transport, no transport, the VPN switched off by hand) — the config is
        #     only laid out, as `stage` does: the full path would first let go of the carrier that works;
        #   * «home» of the reserve is not moved (SW_KEEP_HOME).
        # AmneziaWG carries — the full path with its own return: the new text does not shake hands ⇒ the previous copy is back.
        [ -n "$2" ] || { printf "${RED}[FAIL]${NC} укажите имя конфига\n"; exit 1; }
        _rf_src="$CONFIGS_DIR/${2}.conf"
        [ -f "$_rf_src" ] || { printf "${RED}[FAIL]${NC} Не найден файл %s\n" "$_rf_src"; exit 1; }
        if [ "$(head -n 1 "$ACTIVE_NAME" 2>/dev/null | tr -d ' \r\n')" != "$2" ]; then
            printf "${YELLOW}[refresh]${NC} %s — не активный конфиг, ничего не трогаю.\n" "$2"
            exit 3
        fi
        if [ "$(cat "$ENODIA_STATE/.transport" 2>/dev/null | tr -d ' \r\n')" = awg ] && ! carrier_barred; then
            SW_KEEP_HOME=1
            switch_to "$2"
        else
            if key_busy "$2"; then printf "${RED}[FAIL]${NC} %s\n" "$KEY_BUSY"; exit 1; fi
            acquire_lock || exit 1
            install_config "$_rf_src" "$2" || exit 1
            printf "${GREEN}[OK]${NC} конфиг %s разложен заново (awg.conf + amnezia_for_awg.conf). Несущая НЕ тронута.\n" "$2"
        fi
        ;;
    --live-only)
        [ "$#" = 2 ] || exit 1
        switch_to "$2" live-only
        ;;
    --live-only-probe)
        [ "$#" = 2 ] || exit 1
        switch_to "$2" live-only-probe
        ;;
    *)
        switch_to "$1"
        ;;
esac
