#!/bin/sh
# transport-hy2.sh — плагин ТРАНСПОРТА Hysteria2 (несущая xtun поверх общего mark-core).
#
# ИДЕЯ (как у xray-transport.sh — это его близкий клон). «Сменить протокол» = перенаправить
# default в table 1000 на xtun (несущую несёт hysteria2-клиент). Вся ОБЩАЯ маркировка
# (fwmark 0x1, ipset enodia_list/iplist_set, ip rule pref 99, цепочки VPN_EXCLUDE/VPN_FORCE,
# домены) НЕ трогается — Hysteria2 несёт ровно то же, что нёс awg/xray. Оркестратор
# (transport.sh) решает, какой транспорт поднять; плагин отвечает ТОЛЬКО за свою несущую.
#
# ПОЧЕМУ переиспользуем hev/xtun и socks 10808 (как xray): у hysteria2-клиента есть и
# нативный TUN-режим, но мы НАМЕРЕННО идём через тот же tun2socks-слой (hev-socks5-tunnel),
# что и xray — это уже проверенная на железе несущая, единый xtun и единый socks-порт. Для
# hev безразлично, КТО слушает 127.0.0.1:10808 (xray или hysteria) → hev.yaml общий, меняется
# лишь локальный socks-сервер. hysteria2 = userspace QUIC поверх UDP (спец-модулей ядра нет).
#
# ФЛЕШ (важно): hysteria2 ставится ВМЕСТО xray, не третьим — /data 20 МБ не держит оба
# альт-бинаря (см. заметку hysteria2-feasibility). На роутере: awg + ОДИН из {xray|hy2}.
# hev/xtun — общий слой для любого из альтов.
#
# БЕЗОПАСНОСТЬ. Всё держится на ip rule fwmark→table 1000. Если xtun исчезнет (hev/hysteria
# умер) — маршрут уходит с устройством, table 1000 пустеет, fwmark-трафик падает в main →
# НАПРЯМУЮ (fail-open, не блэкхол). awg0 при hy2 НЕ опускаем (тёплый резерв). Ребут = сброс
# к awg (heal). Управление/SSH (br-lan, main) от транспорта не зависят.
#
# ГРАБЛИ (как у xray): на роутере НЕТ nohup/setsid → демоны через start-stop-daemon -b; есть
# полноценный curl (--socks5-hostname) для health-пробы. Клиент hysteria запускается БЕЗ
# субкоманды run (client — режим по умолчанию): `hysteria -c <config>`.
#
# Использование:
#   transport-hy2.sh up        — активировать Hysteria2-транспорт (весь дом)
#   transport-hy2.sh down      — ЧИСТО отпустить несущую → fail-open в прямой (релинквиш)
#   transport-hy2.sh status    — показать состояние
#   transport-hy2.sh health    — здоровье транспорта (для watchdog): 0 здоров / 1 нет
#   transport-hy2.sh failover  — перебор hy2-резервов внутри транспорта

ENODIA_DIR=${ENODIA_DIR:-/data/usr/app/enodia}
ENODIA_BIN=${ENODIA_BIN:-/data/usr/app/enodia-bin}
ENODIA_STATE=${ENODIA_STATE:-/data/usr/app/enodia-state}
# Сброс УЖЕ УСТАНОВЛЕННЫХ соединений — только через ct-lib.sh: на ядре 4.4 (AX3600/BE3600)
# утилиты conntrack в прошивке НЕТ ВООБЩЕ, и прежний `conntrack -F || true` был тихим no-op —
# правило стояло, а поток шёл по-старому через NSS/ECM. Шим = прежнее поведение (частичный
# apply-scripts не должен падать), полноценный сброс живёт в самой библиотеке.
if [ -f "$ENODIA_DIR/ct-lib.sh" ]; then . "$ENODIA_DIR/ct-lib.sh"; fi
# Ожидание xtables-лока: ipt-lib.sh подменяет команду `iptables` и добавляет `-w`. Лок занят
# чужим кроном ⇒ без ожидания правило МОЛЧА не встаёт. Нет файла — прежний путь байт-в-байт.
if [ -f "$ENODIA_DIR/ipt-lib.sh" ]; then . "$ENODIA_DIR/ipt-lib.sh"; fi
# Нет ipt-lib.sh с `ipt_top` (частичное обновление) ⇒ прежнее «первым в цепочку», байт-в-байт.
command -v ipt_top >/dev/null 2>&1 || ipt_top() { _itc=$1; shift; iptables -C "$_itc" "$@" 2>/dev/null || iptables -I "$_itc" 1 "$@"; }
command -v ct_flush >/dev/null 2>&1 || ct_flush()      { conntrack -F >/dev/null 2>&1 || true; }
command -v ct_flush_slot >/dev/null 2>&1 || ct_flush_slot() { :; }
command -v ct_flush_route >/dev/null 2>&1 || ct_flush_route() { ct_flush; }
# Где лежит бинарь (store-lib.sh): без накопителя — прежний путь байт-в-байт. Шим на случай
# установки без lib.
if [ -f "$ENODIA_DIR/store-lib.sh" ]; then . "$ENODIA_DIR/store-lib.sh"; fi
command -v bin_path >/dev/null 2>&1 || bin_path() { printf '%s' "$ENODIA_BIN/$1"; }
# Ожидание СТАРТА демона (daemon-lib.sh). Фиксированный срок мерил не то: он подобран под флеш
# (1.4 ГБ/с) и заведомо мал для накопителя (замер 448 КБ/с ⇒ 8-МБ бинарь читается 18 с) — исправный
# демон объявлялся мёртвым и убивался. Владелец судит по ЖИЗНИ ПРОЦЕССА, потолок берёт от носителя.
# Нет файла (частичный apply-scripts) — шим повторяет ПРЕЖНИЙ путь: фиксированный срок и никакого
# различения «умер»/«жив, но не готов».
if [ -f "$ENODIA_DIR/daemon-lib.sh" ]; then . "$ENODIA_DIR/daemon-lib.sh"; fi
command -v dl_read_state_word >/dev/null 2>&1 || dl_read_state_word() { DL_STATE_WORD=$(tr -d ' \t\r\n' 2>/dev/null < "$1") || :; }
command -v daemon_exec_nofile >/dev/null 2>&1 || daemon_exec_nofile() { "$@"; }
command -v go_release_pidfile >/dev/null 2>&1 || { go_release() { :; }; go_release_pidfile() { :; }; }   # no Go pool: the old start
command -v go_launch >/dev/null 2>&1 || { go_launch() { daemon_exec_nofile "$@"; }; go_handoff_code() { :; }; }
# «VPN выключен вручную — несущую не берёт никто» (carrier_barred/carrier_run, разбор в daemon-lib.sh). Нет — прежний путь.
command -v carrier_barred >/dev/null 2>&1 || carrier_barred() { return 1; }
command -v carrier_run >/dev/null 2>&1 || carrier_run() { case "$1" in -l) return 4 ;; -s) shift 2 ;; esac; shift; "$@"; }
command -v daemon_log_fresh >/dev/null 2>&1 || daemon_log_fresh() { : > "$1" 2>/dev/null || true; }   # the old start: the log afresh, no `.prev`
command -v daemon_wait_port >/dev/null 2>&1 || daemon_wait_port() {
    DAEMON_WAIT_WHY=''; _dwi=0; while [ "$_dwi" -lt "$3" ]; do netstat -ltn 2>/dev/null | grep -q "$4:$5 " && return 0; sleep 1; _dwi=$((_dwi+1)); done
    netstat -ltn 2>/dev/null | grep -q "$4:$5 " && return 0
    DAEMON_WAIT_WHY="не появился за $3 с"; return 1; }
command -v daemon_wait_dev >/dev/null 2>&1 || daemon_wait_dev() {
    DAEMON_WAIT_WHY=''; _dwi=0; while [ "$_dwi" -lt "$3" ]; do ip link show "$4" >/dev/null 2>&1 && return 0; sleep 1; _dwi=$((_dwi+1)); done
    ip link show "$4" >/dev/null 2>&1 && return 0
    DAEMON_WAIT_WHY="не появился за $3 с"; return 1; }
TABLE=1000
TUN=xtun
SOCKS_ADDR=127.0.0.1
SOCKS_PORT=10808                             # ТОТ ЖЕ порт, что у xray → общий hev.yaml несёт оба
HY2=$(bin_path hysteria)
HEV=$(bin_path hev)
HY2_YAML="${ENODIA_SELECTION_INPUT:-$ENODIA_STATE}/hysteria.yaml"       # активный конфиг (генерит меню; socks5.listen ОБЯЗАН быть 127.0.0.1:10808)
SEED_CONF="/etc/dnsmasq.d/02-altserver.conf" # локальный dnsmasq-ответ server-host->IP (демон резолвит имя сам)
HEV_YAML="$ENODIA_DIR/hev.yaml"
HY2_PID=/tmp/enodia-hysteria.pid
IP_PROBE_LOG_DIR=${HY2_PID%/*}
HEV_PID=/tmp/enodia-hev.pid
HY2_LOG=/tmp/enodia-hysteria.log
HEV_LOG=/tmp/enodia-hev.log
TRANSPORT_FLAG="$ENODIA_STATE/.transport"
SWITCH_LOCK=/tmp/enodia-switching.lock
NOTIFY_EVENT="$ENODIA_DIR/events.sh"
APPLY_BYPASS="$ENODIA_DIR/apply-bypass.sh"
DNS1=1.1.1.1
DNS2=8.8.8.8
FWMARK=0x1

log() { echo "[hy2-transport] $*"; }
notify_event() { [ -f "$NOTIFY_EVENT" ] && sh "$NOTIFY_EVENT" emit "$1" "$2" "$3" "$4" >/dev/null 2>&1; }

# proc_alive lives in daemon-lib.sh. «Порт слушает» ≠ «слушает НАШ демон»: уходящая hysteria держит бинд ещё несколько секунд, а
# чужой демон (осиротевший xray/ciadpi после свопа альта) — сколько угодно. Проверка по одному
# netstat рапортовала бы успех, хотя наша hysteria не забиндила и умерла, а трафик пошёл бы через
# ЧУЖОЙ socks (egress чужого сервера при «всё ок» в панели). Владельца сверяет ОДНА реализация на
# проект — slot_socks_is_ours (slot-tun-lib.sh; держатель не определился = считаем наш).
socks_ours() { slot_socks_is_ours "$SOCKS_PORT" "$HY2_PID"; }

# The QUIC client opens SOCKS after the handshake. Report the actual route of
# a timed-out handshake while the endpoint publication still owns its rule.
hy2_warp_timeout() {   # daemon log, endpoint IPv4 rows
    local _hwt_ip _hwt_dev
    grep -Eq 'failed to initialize client.*handshake did not complete in time' "$1" 2>/dev/null || return 1
    [ -f "$ENODIA_DIR/road.sh" ] || return 1
    for _hwt_ip in $2; do
        _hwt_dev=$(ip -4 route get "$_hwt_ip" 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1);exit}}')  # not-wan: the selected path to this QUIC endpoint
        case "$_hwt_dev" in
            awg[2-9]|awg1[0-3]) sh "$ENODIA_DIR/road.sh" hy2-warp-timeout "${_hwt_dev#awg}" && return 0 ;;
        esac
    done
    return 1
}

# ---- резолв сервера по имени (анти-FATAL на старте) ----
# ЗАЧЕМ: пользователь даёт конфиг как удобно — почти всегда server ПО ИМЕНИ (ссылка
# hy2://…@host…). hysteria резолвит это имя ОДИН раз при старте через системный resolver
# (dnsmasq → 1.1.1.1, а он в iplist_set → маркирован в туннель, который ещё НЕ поднят) и при
# ЛЮБОЙ осечке падает FATAL без ретрая → несущая молча не встаёт («поставилось, но VPN нет»).
# resolve_ipv4/is_ipv4 живут в dns-lib.sh — ОДНОЙ копией на все три несущие (была продублирована
# сюда и в xray-transport.sh «зеркалом», awg нужна та же). Грабли busybox-резолва и порядок
# «dnsmasq → DoH» описаны там же.
# Сорсим ТОЛЬКО под `[ -f ]`: провалившийся `.` в ash — фатальная ошибка спецбилтина, шелл выходит
# НА МЕСТЕ и МОЛЧА (rc=2). Библиотека не опциональна (без резолва endpoint'а несущая не встанет) —
# отказываем честно, с причиной.
if [ -f "$ENODIA_DIR/dns-lib.sh" ]; then . "$ENODIA_DIR/dns-lib.sh"; else
    echo "[hy2] нет $ENODIA_DIR/dns-lib.sh — обновите установку (панель → «Обновление» или переустановка с компьютера)" >&2; exit 1
fi
# Шим на ДРЕЙФ ДЕПЛОЯ (dns-lib.sh есть, но старый — без seed_host_clear): без него снятие сида
# вылетело бы «command not found» и `address=/host/IP` пережил бы релинквиш. Логика та же —
# сносим ОБЕ копии сниппета (/etc и живую /tmp), см. разбор в dns-lib.sh.
command -v seed_host_clear >/dev/null 2>&1 || seed_host_clear() { rm -f "$1" "/tmp/dnsmasq.d/${1##*/}" 2>/dev/null; }
# Общий примитив «внешний IPv4» (ip-lib.sh): IP-литерал-проба, DNS-free — чинит пустой egress на
# ядре 4.4 (hostname api.ipify.org там молча пустел). Шим на случай частичной установки без lib.
if [ -f "$ENODIA_DIR/ip-lib.sh" ]; then . "$ENODIA_DIR/ip-lib.sh"; fi
# Слой шифрованного DNS (doh-lib.sh): при включённом DoH перехватывает установку upstream
# (dnsmasq→127.0.0.1#5053 + :443 резолвера в туннель). ВЫКЛ (дефолт) → doh_apply_dns даёт 1,
# работает прежний путь байт-в-байт. Шим на случай установки без lib (DoH просто недоступен).
if [ -f "$ENODIA_DIR/doh-lib.sh" ]; then . "$ENODIA_DIR/doh-lib.sh"; fi
command -v doh_apply_dns >/dev/null 2>&1 || doh_apply_dns() { return 1; }
# Наш upstream dnsmasq пишет ОДИН владелец (dns-lib.sh, разбор там). Нет библиотеки — прежняя пара «записать + рестарт».
command -v dns_upstream_put >/dev/null 2>&1 || dns_upstream_put() { mkdir -p /etc/dnsmasq.d; { echo no-resolv; for _dus in "$@"; do echo "server=$_dus"; done; } > /etc/dnsmasq.d/00-upstream.conf; /etc/init.d/dnsmasq restart >/dev/null 2>&1 || killall -HUP dnsmasq 2>/dev/null; }
command -v probe_ext_ip >/dev/null 2>&1 || probe_ext_ip() { curl -s $1 --max-time "${2:-7}" https://api.ipify.org 2>/dev/null; }
command -v probe_egress_ok >/dev/null 2>&1 || probe_egress_ok() { [ -n "$(probe_ext_ip "$1" "$2")" ]; }
# Язык письма/события о hy2-failover — панельный pref lang (деф. ru). Шим на случай установки без файла.
if [ -f "$ENODIA_DIR/nf-i18n.sh" ]; then . "$ENODIA_DIR/nf-i18n.sh"; fi
command -v nf_lang >/dev/null 2>&1 || nf_lang() { echo ru; }
# Отметка «несущую только что подняли» (clock-lib.sh) — грейс сторожу: демоны стартуют быстрее,
# чем поднимается egress, и тик в этом зазоре красил живой канал в SUSPECT. Шим = прежнее
# поведение (грейса нет). [[watchdog-clock-step-false-death]]
if [ -f "$ENODIA_DIR/clock-lib.sh" ]; then . "$ENODIA_DIR/clock-lib.sh"; fi
command -v carrier_up_mark >/dev/null 2>&1 || carrier_up_mark() { return 0; }
command -v uptime_s >/dev/null 2>&1 || uptime_s() { _cl_u=; { read -r _cl_u _cl_r < /proc/uptime || :; } 2>/dev/null; _cl_u=${_cl_u%%.*}; case "$_cl_u" in ''|*[!0-9]*) _cl_u=999999999 ;; esac; echo "$_cl_u"; }
# Кладёт ответ для server-host в ЛОКАЛЬНЫЙ dnsmasq (address=/host/IP), чтобы демон резолвил имя
# САМ (нативно, как обычный клиент) и получал ответ мгновенно ЛОКАЛЬНО — без upstream-запроса в
# ещё-не-поднятый туннель. Конфиг hysteria НЕ трогаем (остаётся ПО ИМЕНИ — источник истины; SNI
# берётся из него же демоном). Резолвим на КАЖДЫЙ старт → смена IP сервера подхватится. $SEED_CONF —
# ИЗОЛИРОВАННЫЙ файл (создаём/удаляем ТОЛЬКО его, общие файлы не правим; директива address= с
# валидным IP не может уронить dnsmasq) → положить интернет не способно. Возврат 1 = host не
# зарезолвлен -> ЧЕСТНО не поднимаемся (демон по имени упал бы FATAL; оркестратор/установщик
# скажут «несущая не встала», а не «всё ок»; трафик при этом fail-open в прямой).
# Сам сев (резолв + address=/host/IP + рестарт dnsmasq + ожидание ответа) живёт в
# dns-lib.sh::seed_host_dns — ОДНОЙ копией на hy2/xray и их доп-выходы (у слота свой seed-файл).
# Здесь остаётся hy2-специфика: вытащить `server:` из YAML (и отрезать :port).
# $1 — файл конфига (деф. боевой $HY2_YAML); параметр нужен доп-выходам (Ф3).
hy2_server_host() { hy2_conf_host "${1:-$HY2_YAML}"; }
seed_server_dns() {
    [ -s "$HY2_YAML" ] || { log "нет $HY2_YAML"; return 1; }
    _host=$(hy2_server_host)
    [ -n "$_host" ] || { log "не нашёл server в $HY2_YAML"; return 1; }
    seed_host_dns "$_host" "$SEED_CONF"
}

# ---- анти-петля: endpoint своего VPS мимо маркировки ----------------------
# IP endpoint'а hy2-сервера: сперва из сида (точный IP, который пойдёт в QUIC-dial),
# фолбэк — server из конфига, если он сразу IP. Только IPv4 (iplist_set = cidr4).
# $1 — seed-файл (деф. боевой), $2 — конфиг (деф. боевой): параметры для доп-выходов (Ф3).
hy2_endpoint_ip() {
    seed_ipv4_rows "$(hy2_server_host "${2:-$HY2_YAML}")" "${1:-$SEED_CONF}"
}
# Исключить endpoint hy2-сервера из маркировки (иначе свои же пакеты к VPS, если его
# IP в iplist_set, заворачиваются в xtun = петля). Зовём ДО постановки default->xtun.
hy2_endpoints() {   # set|warm|clear, slot, [slot config]
    _hep=''; _hek=''; _he_host=''
    if [ "$1" != clear ]; then
        if [ -n "$2" ]; then
            _hep=$(hy2_endpoint_ip "$(slot_seed "$2")" "$(slot_conf "$2")")
            _he_host=$(hy2_server_host "$(slot_conf "$2")")
            _hek=${3:-}
        else
            _hep=$(hy2_endpoint_ip)
            _he_host=$(hy2_server_host)
            _hek=$(head -n1 "$ENODIA_STATE/.hy2-active" 2>/dev/null)
            if [ "$1" = warm ] && { dl_read_state_word "$TRANSPORT_FLAG"; [ "$DL_STATE_WORD" = hy2 ]; }; then
                _her="$ENODIA_STATE/.endpoint-bypass"; _he_tag=$(lbl_endpoint_key "$_her")
                if [ -n "$_hek" ] && [ "$_he_tag" = "hy2/$_hek" ]; then
                    if [ -f "$ENODIA_DIR/road.sh" ] && ! sh "$ENODIA_DIR/road.sh" wire >&2; then
                        log "warm Hy2: road wire failed for the live endpoint publication"
                    fi
                    return 0
                fi
                # This daemon can still be using the IP excluded by the previous release.
                if [ -z "$_he_tag" ]; then
                    for _he_ip in $(cat "$_her" 2>/dev/null); do
                        is_ipv4 "$_he_ip" && _hep="$_hep $_he_ip"
                    done
                fi
            fi
        fi
    fi
    carrier_endpoint "$2" "$_hep" "${_hek:+hy2/$_hek}" '' "$_he_host"
}

# ---- DNS ------------------------------------------------------------------
# В hy2-режиме внутренний Amnezia-DNS (172.29.x dev awg0) ненадёжен (awg0 = тёплый резерв,
# при заблокированном awg мёртв) → ведём DNS НЕЗАВИСИМО: публичный резолвер, принудительно
# маркированный в туннель (уйдёт в xtun→hysteria, не утечёт). Зеркало set_xray_dns.
set_hy2_dns() {
    # DoH ВКЛ → резолв через локальный прокси в туннель; ВЫКЛ → ниже как было. DOH_APPLY_NOTE — слово
    # библиотеки о том, что резолвер пришлось увести МИМО ещё не везущей несущей (см. doh_apply_dns).
    if doh_apply_dns tunnel; then
        [ -n "${DOH_APPLY_NOTE:-}" ] && log "DoH: $DOH_APPLY_NOTE"
        return 0
    else
        [ "$?" = 1 ] || return 1
    fi
    dns_marked_upstream "$FWMARK" "$DNS1" "$DNS2"
}
# Прямой DNS (релинквиш / прямой режим): публичный резолвер БЕЗ маркировки в туннель.
set_direct_dns() {
    dns_direct_unmark "$FWMARK" "${PBR_SUFFIX:-}" "$DNS1" "$DNS2"
}

# ---- демоны ---------------------------------------------------------------
# Запуск hysteria в фоне С ЗАХВАТОМ вывода в $HY2_LOG. ЗАЧЕМ: у hysteria2-клиента НЕТ опции
# «писать лог в файл» (он пишет в stderr), а start-stop-daemon -b при демонизации уводит
# stdio демона в /dev/null → причина сбоя (socks не поднялся: кривой сервер/sni/auth/порт)
# была НЕВИДНА — tail "$HY2_LOG" и в start_daemons, и в диагностике установщика выдавал пусто
# (из-за этого установка падала «без ошибки»). Обёртка `sh -c 'exec … >>log 2>&1'`
# переоткрывает stdout/stderr УЖЕ ПОСЛЕ демонизации (внутри sh, до exec) → лог пишется;
# exec сохраняет PID для pidfile. -x /bin/sh безопасен: дедуп у нас на proc_alive (по
# пидфайлу), а -K в stop/restart матчит по -p, не по -x.
# The Go heap ceiling (GOMEMLIMIT), one for every Go daemon of the tunnel: its ONLY owner is net-tune.sh (.go-memlimit; why a
# ceiling at all — that file's header); hysteria had none until 26.10.2026. The FORM is filtered here, next to the launch
# (net-tune.sh's reader contract): a word other than the variable would become the command and the daemon would not start.
# Prints `env GOMEMLIMIT=<N>MiB ` or nothing — then the launch line is the old one byte for byte.
# The role (MOD-1b): $1 = an exit's id, none — the main carrier; the cap is the one hy2_go_admit reserved for this start.
hy2_go_cap() {
    _hgr=main; _hgi=-; case "${1:-}" in [2-9]|1[0-3]) _hgr=exit; _hgi=$1 ;; esac
    _hgc=$(sh "$ENODIA_DIR/net-tune.sh" memlimit-env hy2 "$_hgr" "$_hgi" 2>/dev/null | grep -E '^GOMEMLIMIT=[0-9]+MiB$')
    [ -n "$_hgc" ] && printf 'env %s ' "$_hgc"
    return 0
}
# The start's share of the shared Go pool (daemon-lib.sh::go_admit), asked right before start-stop-daemon, once the previous daemon
# is gone (a replaced PID is charged until then). The main carrier and its road are never deferred; another exit is — with words.
hy2_go_admit() {   # exit id (empty for the main carrier), [replaced live role]
    command -v go_admit_log >/dev/null 2>&1 || return 0
    _hga_r=main; [ -z "$1" ] || _hga_r=exit
    go_admit_log hy2 "$_hga_r" "$1" "hysteria${1:+ выхода №$1} не запускаю" "${2:-}"
}
spawn_hysteria() {
    daemon_log_fresh "$HY2_LOG"
    HY2_PUBLISHING=1
    [ "${1:-}" = seeded ] || seed_server_dns || return 1
    hy2_endpoints set '' || return 1
    hy2_go_admit '' || return 1
    go_launch start-stop-daemon -S -b -m -p "$HY2_PID" -x /bin/sh -- -c "$(go_handoff_code)exec $(hy2_go_cap)'$HY2' -c '$HY2_YAML' >>'$HY2_LOG' 2>&1" enodia-go "$ENODIA_DIR/daemon-lib.sh" "${GO_RANK:-}" || { go_release; return 1; }
    go_release_pidfile "$HY2_PID" hysteria
}

# Освободить socks-порт, если его держит ЧУЖОЙ процесс. ЗАЧЕМ: hysteria и xray
# делят ОДИН socks 10808 и общий hev → провайдер socks должен быть РОВНО один.
# При свопе альта (reinstall hy2<->xray) старый демон остаётся ЖИВ (purge-alt
# убирает лишь файл-бинарь, не процесс) и держит порт → наша hysteria не забиндит
# и молча умрёт ("bind: address already in use"), а netstat увидит ЧУЖОГО
# слушателя → start_daemons вернул бы ЛОЖНЫЙ успех, hev пошёл бы через старый
# протокол (egress чужого сервера, не нашего). Поэтому перед стартом бьём чужого.
free_foreign_socks() { slot_free_socks_port "$SOCKS_PORT" "$HY2_PID" '' 'своп альта/рестарт'; }
start_daemons() {
    local _hy_warm=0 HY2_YAML=$HY2_YAML
    if [ -n "${ENODIA_SELECTION_INPUT:-}" ]; then HY2_YAML="$ENODIA_SELECTION_INPUT/hysteria.yaml"; fi
    [ -x "$HY2" ] || { log "НЕТ бинаря $HY2 — поставьте его в панели: «Компоненты»"; return 1; }
    [ -x "$HEV" ] || { log "НЕТ бинаря $HEV"; return 1; }
    [ -s "$HY2_YAML" ] || { log "НЕТ конфига $HY2_YAML — добавьте hy2-конфиг (меню)"; return 1; }
    [ -s "$HEV_YAML" ] || { log "НЕТ $HEV_YAML"; return 1; }

    free_foreign_socks   # выгнать оставшийся xray/чужой демон с порта 10808
    if ! proc_alive "$HY2_PID"; then
        log "запускаю hysteria…"
        spawn_hysteria || { log "hysteria не запущена: не удалось зарезолвить server-host. Лог:"; tail -n 15 "$HY2_LOG" 2>/dev/null; return 1; }
    else
        _hy_warm=1
    fi
    # ВНИМАНИЕ: socks открывается ТОЛЬКО ПОСЛЕ установления QUIC-сессии с сервером, а у
    # hysteria2 (UDP/QUIC) на цензурируемых/throttle-сетях хендшейк бывает медленным — на
    # живом железе замерено от ~1с до ~17с (DPI по UDP 443 заставляет QUIC ретраить). Раньше
    # ждали 8с → при медленном коннекте socks не успевал, start_daemons возвращал 1, cmd_up
    # делал stop_daemons, и установщик под set -e обрывался ДО регистрации cron. Ждём до 25с
    # (запас к наблюдавшимся 15-17с). Здоровье/перебор резервов потом стерегёт watchdog.
    # Эти 25 с — СРОК ДЛЯ ФЛЕША: на накопителе к хендшейку добавляется чтение 5.2-МБ бинаря
    # (замер 448 КБ/с = 12 с), и потолок поднимает сам daemon-lib.sh — по НОСИТЕЛЮ бинаря
    # (bin_on_store), а не по каталогу: в раскладке «всё на накопителе» каталог бинарей и есть
    # накопитель, и вопрос «в хранилище ли он» отвечает «нет» про файл на флешке.
    if ! daemon_wait_port "$HY2_PID" hysteria 25 "$SOCKS_ADDR" "$SOCKS_PORT"; then
        go_release
        if [ "$_hy_warm" = 1 ] || ! hy2_warp_timeout "$HY2_LOG" "$(hy2_endpoint_ip)"; then
            log "hysteria не слушает $SOCKS_PORT: $DAEMON_WAIT_WHY (socks5.listen в конфиге обязан быть $SOCKS_ADDR:$SOCKS_PORT). Лог:"
        fi
        tail -n 15 "$HY2_LOG" 2>/dev/null
        return 1
    fi
    go_release
    socks_ours || { log "socks $SOCKS_PORT держит ЧУЖОЙ демон — наша hysteria не забиндила (несущую поверх чужого socks не поднимаю)"; return 1; }
    if [ "$_hy_warm" = 1 ]; then
        HY2_PUBLISHING=1
        hy2_endpoints warm '' || return 1
    fi
    if ! proc_alive "$HEV_PID"; then
        log "запускаю hev (tun2socks)…"
        _hy2_hev_yaml=$(hev_main_yaml "$HEV_YAML") || { log "не удалось записать конфиг hev"; return 1; }
        daemon_exec_nofile start-stop-daemon -S -b -m -p "$HEV_PID" -x "$HEV" -- "$_hy2_hev_yaml"
    fi
    daemon_wait_dev "$HEV_PID" hev 6 "$TUN" || {
        log "tun $TUN не создан: $DAEMON_WAIT_WHY. Лог hev:"; tail -n 15 "$HEV_LOG" 2>/dev/null; return 1; }
    return 0
}
stop_daemons() {
    # hev — с ожиданием смерти (slot-tun-lib.sh::hev_stop): за `down` в смене транспорта и в перезапуске сразу идёт `up` с новым hev
    # на тот же TUN. Нет слоя — прежний путь.
    if command -v hev_stop >/dev/null 2>&1; then hev_stop "$HEV_PID" || return 1; else start-stop-daemon -K -p "$HEV_PID" 2>/dev/null; fi
    start-stop-daemon -K -p "$HY2_PID" 2>/dev/null
    ip link del "$TUN" 2>/dev/null
    # Пидфайлы чистим СРАЗУ (как slot_stop_daemons): busybox start-stop-daemon -K их не убирает,
    # а по stale-пидфайлу proc_alive однажды попадёт в ПЕРЕИСПОЛЬЗОВАННЫЙ системой pid и решит
    # «демон жив» — start_daemons тогда его не поднимет, а несущей нет.
    rm -f "$HEV_PID" "$HY2_PID" 2>/dev/null
    if [ "${HY2_PUBLISHING:-}" = 1 ] || { dl_read_state_word "$TRANSPORT_FLAG"; [ "$DL_STATE_WORD" = hy2 ]; } || [ "${1:-}" = defer ]; then
        seed_host_retire "$SEED_CONF" "${1:-}"
        hy2_endpoints clear ''
    fi
}

# Перезапустить ТОЛЬКО hysteria с текущим $HY2_YAML (hev/xtun не трогаем — тот же socks-порт).
# Для перебора hy2-резервов: меняем конфиг и поднимаем hysteria заново. 0 — socks снова слушает;
# 1 — не поднялась; 2 — server-host НЕ РЕЗОЛВИТСЯ (несущую не трогали) — код для cmd_failover.
restart_hy2() {   # [config, name (empty if restored), seed retire mode]
    # Резолв кандидата ДО остановки живой hysteria — зеркало restart_xray: seed_host_dns ретраит
    # до 6 раз, и всё это время демон был бы уже убит ради кандидата, который может не встать
    # вовсе (минуты «интернет есть/нет» на каждом проходе пула).
    local _hfr_host _hfr_ip="" HY2_YAML=$HY2_YAML
    if [ "$#" -gt 0 ]; then
        _hfr_host=$(hy2_server_host "$1")
        [ -n "$_hfr_host" ] || return 2
        if ! is_ipv4 "$_hfr_host"; then
            seed_resolve_host "$_hfr_host" || return 2
            _hfr_ip=$_sh_ip
        fi
    else
        seed_server_dns || { log "restart_hy2: server-host не резолвится — несущую не трогаю"; return 2; }
    fi
    # ГОНКА РЕСТАРТА (поймана на ciadpi слота, dev43; здесь ТОТ ЖЕ класс, см. разбор в
    # xray-transport.sh::restart_xray). Ждём РЕАЛЬНОЙ смерти демона, убираем пидфайл (иначе
    # start-stop-daemon -S по нему найдёт живого и не стартует вовсе), добиваем держателя порта,
    # и лишь потом спавним; успех = «порт слушает И держит НАШ pid», а не просто «кто-то слушает».
    if [ -n "${2:-}" ]; then
        sel_trial hy2 "$2" "$1" || return 1
        HY2_YAML="$ENODIA_SELECTION_INPUT/hysteria.yaml"
    fi
    start-stop-daemon -K -p "$HY2_PID" 2>/dev/null
    i=0; while [ $i -lt 6 ] && proc_alive "$HY2_PID"; do sleep 1; i=$((i+1)); done
    rm -f "$HY2_PID" 2>/dev/null
    free_foreign_socks
    if { [ "$#" = 0 ] || {
        seed_host_dns "$_hfr_host" "$SEED_CONF" "$_hfr_ip"
    }; } && spawn_hysteria seeded && {
        [ -z "${ENODIA_SELECTION_TOKEN:-}" ] || ! ip link show "$TUN" >/dev/null 2>&1 ||
            carrier_trial_track hy2 0 "$TUN" "$(cat "$HY2_PID" 2>/dev/null)" hysteria
    } && daemon_wait_port "$HY2_PID" hysteria 25 "$SOCKS_ADDR" "$SOCKS_PORT" && { go_release; socks_ours; }; then return 0; fi
    go_release
    log "restart_hy2: $DAEMON_WAIT_WHY"
    start-stop-daemon -K -p "$HY2_PID" 2>/dev/null
    rm -f "$HY2_PID" 2>/dev/null
    seed_host_retire "$SEED_CONF" "${3:-}"
    hy2_endpoints clear ''
    return 1
}

# Перебор hy2-резервов ВНУТРИ транспорта (зеркало cmd_failover из xray-transport.sh).
# Перебирает $ENODIA_STATE/hy2-configs/*.yaml (кроме активного) по алфавиту, встаёт на первый,
# прошедший health (egress-проба). hev/xtun не трогаем — рестартим лишь hysteria.
# Возврат: 0 — встали на рабочий hy2-резерв (.hy2-active обновлён); 1 — ни один не поднялся
# (вызывающий watchdog эскалирует: cross→awg или прямой режим).
# 0 — on a reserve; 1 — none came up; 5 — the same, but the ceiling came before the end of the list (разбор — xray-transport.sh).
hy2_socks_ok() {   # the server itself, past hev and the clients' route
    probe_egress_ok "--socks5-hostname $SOCKS_ADDR:$SOCKS_PORT" "${1:-8}" "${HEALTH_ALT:-1}" '' socks
}
hy2_reserve_carries() {   # the server answers first, and only then the clients get its route
    reserve_attempt_begin
    hy2_socks_ok || return 1
    [ "$(carrier_iface)" = "$TUN" ] || { start_daemons && apply_hy2_routing; } || return 1
    reserve_attempt_begin
    cmd_health && set_hy2_dns && sel_trial_accept
}
hy2_addr_known() {   # the server's address needs no lookup: given as an IPv4 or remembered from the last raise (dns-lib.sh)
    _hak_host=$(hy2_server_host "$1")
    is_ipv4 "$_hak_host" || [ -n "$(seed_cache_get "$_hak_host")" ]
}
cmd_failover() {
    local HEALTH_ALT=1 IP_PROBE_LOG=hy2-main
    local ENODIA_CLIENT_CHECK=1 IP_PROBE_END= DNS_SEED_DEADLINE=
    # Путь клиентов через hev мёртв, и перезапуск hev не помог — сменой сервера не вылечить (разбор — xray-transport.sh cmd_failover).
    if command -v hev_path_dead >/dev/null 2>&1 && hev_path_dead main; then
        log "hy2-failover: путь клиентов через hev мёртв и перезапуск hev не помог — серверы не перебираю, эскалация у сторожа"; return 1; fi
    # ГАРД активности hysteria. РАНЬШЕ бросали при отсутствии xtun — но xtun-устройство tun2socks
    # НЕПОСТОЯННО: смерть общего hev уносит xtun с собой (table 1000 пустеет). Это и есть отказ
    # несущей, ради которого нужна ФАЗА 0 → старый гард отсекал починку РАНЬШЕ, чем она стартовала
    # (зеркало бага xray-transport.sh, железо 2026-07-09). Теперь при отсутствии xtun отличаем
    # «hysteria вовсе не активна» от «несущая умерла» по единой истине .transport.
    if ! ip link show "$TUN" >/dev/null 2>&1; then
        dl_read_state_word "$TRANSPORT_FLAG"
        [ "$DL_STATE_WORD" = hy2 ] || {
            log "hy2-failover: нет $TUN и транспорт не hy2 — hysteria не активна"; return 1; }
        log "hy2-failover: нет $TUN, но транспорт=hy2 — несущая (hev) умерла, иду в ФАЗУ 0"
    fi
    cur=$(cat "$ENODIA_STATE/.hy2-active" 2>/dev/null | tr -d ' \r\n')

    # Уже здоров? Ни чинить, ни перебирать нечего (разовая осечка сама прошла).
    if (
        IP_PROBE_END=$(( $(_ip_probe_now) + 8 ))
        IP_PROBE_PRECHECK=1 IP_PROBE_LOG=hy2-precheck
        cmd_health
    ); then
        log "hy2-failover: транспорт уже здоров — нечего делать"; return 0
    fi

    # ФАЗА 0 — ПОЧИНКА ОБЩЕЙ НЕСУЩЕЙ (hev/xtun/socks), а НЕ перебор серверов. Зеркало
    # xray-transport.sh (hev общий на xray/hy2): смерть hev маскировалась под «сервер мёртв»,
    # и failover впустую перебирал ВСЕ конфиги (инцидент 2026-07-09). Чиним на месте: снимаем
    # осиротевший xtun, start_daemons поднимает hysteria+hev, apply_hy2_routing возвращает default→xtun.
    plumbing_down=0
    proc_alive "$HY2_PID" || plumbing_down=1
    proc_alive "$HEV_PID" || plumbing_down=1
    netstat -ltn 2>/dev/null | grep -q "$SOCKS_ADDR:$SOCKS_PORT" || plumbing_down=1
    if [ "$plumbing_down" = 1 ]; then
        log "hy2-failover: несущая (hysteria/hev/socks) мертва → ЧИНЮ на месте, серверы НЕ перебираю"
        proc_alive "$HEV_PID" || { start-stop-daemon -K -p "$HEV_PID" 2>/dev/null; ip link del "$TUN" 2>/dev/null; }
        DNS_SEED_DEADLINE=$(($(uptime_s) + 12))
        if start_daemons; then
            reserve_attempt_begin   # the server answers first, then the route (разбор — xray-transport.sh)
            if hy2_socks_ok; then
                apply_hy2_routing || return 1
                reserve_attempt_begin
                ct_flush_route "$FWMARK" "$TABLE"   # the server changed, the transport did not: only the flows riding table $TABLE (ct-lib.sh)
                if cmd_health && set_hy2_dns; then
                    log "hy2-failover: несущая восстановлена на текущем сервере ${cur:-?} — перебор не понадобился"
                    return 0
                fi
            fi
        fi
        [ "$(carrier_iface)" = "$TUN" ] || stop_daemons   # разбор — xray-transport.sh: the next retry must start them afresh
        log "hy2-failover: починка несущей не помогла — перехожу к перебору серверов"
    fi

    tried=""; dns_dead=0; _hfwl=0; _hfr_touched=0; _hfr_left=0; _hfr_down=0; _hfr_dns=8
    # Аплинк пропал посреди перебора — прерываем; спрашиваем, только если он был жив НА СТАРТЕ (разбор — зеркало в
    # xray-transport.sh::cmd_failover: молчащая уже на старте проба = перебор вслепую, обрывать его ею нельзя).
    _hfw=0
    command -v wan_probe_ok >/dev/null 2>&1 && command -v wan_recheck >/dev/null 2>&1 && wan_probe_ok && _hfw=1
    if command -v server_candidates >/dev/null 2>&1; then
        _hf_files=$(server_candidates hy2 "$ENODIA_STATE"/hy2-configs/*.yaml)
    else
        _hf_files=$(printf '%s\n' "$ENODIA_STATE"/hy2-configs/*.yaml)
    fi
    _hfr_cursor="$HY2_PID.reserve-cursor"
    _hf_files=$(probe_reserve_order "$_hfr_cursor" "$_hf_files")
    IP_PROBE_LOG=hy2-reserve
    reserve_walk_begin "$_hfr_cursor" "$_hf_files"
    while IFS= read -r f <&8; do
        reserve_walk_see "$f"
        [ -f "$f" ] || continue
        # VPN выключили вручную посреди перебора — дальше не пробуем (зеркало xray-transport.sh).
        carrier_barred && { log "hy2-failover: VPN выключили вручную — прерываю перебор"; break; }
        name=$(basename "$f" .yaml)
        [ "$name" = "$cur" ] && continue       # текущий (дохлый) пропускаем
        # DNS мёртв (см. restart_hy2 код 2) ⇒ сервер ПО ИМЕНИ не поднимется ничем — пропускаем,
        # не тратя 6 ретраев резолва на каждого. Кандидат по голому IP или с запомненным адресом резолва не требует.
        if [ "$dns_dead" = 1 ] && ! hy2_addr_known "$f"; then
            log "hy2-failover: пропускаю $name — сервер задан именем, а DNS сейчас мёртв"
            continue
        fi
        reserve_walk_room || { _hfr_left=$((1 - RESERVE_ROUND_OVER)); break; }
        # The dead carrier goes first: the clients stay direct while the reserves are tried (разбор — xray-transport.sh).
        if [ "$_hfr_down" = 0 ]; then cmd_down || reserve_path_clear || return 1; _hfr_down=1; fi
        log "hy2-failover: пробую $name…"
        reserve_walk_try "$f"
        DNS_SEED_DEADLINE=$(($(uptime_s) + _hfr_dns))
        _sh_from_cache=0; restart_hy2 "$f" "$name" defer; rc=$?
        [ "$rc" = 2 ] || _hfr_touched=1
        if [ "$rc" = 2 ]; then
            if dns_answers; then log "hy2-failover: $name не резолвится, хотя DNS отвечает — беда в этом имени, иду дальше"
            else dns_dead=1; _hfr_dns=0; log "hy2-failover: $name не резолвится — DNS мёртв"; fi   # then only known addresses, no lookups
        fi
        if [ "$rc" = 0 ] && hy2_reserve_carries; then
            IP_PROBE_END=
            rm -f "$_hfr_cursor"
            seed_dns_reload_pending   # A literal winner can have no new seed to publish.
            ct_flush_route "$FWMARK" "$TABLE"
            ip=$(probe_ext_ip "--socks5-hostname $SOCKS_ADDR:$SOCKS_PORT" 8)
            log "hy2-failover OK: встал на $name (egress ${ip:-?})"
            if [ "$(nf_lang)" = en ]; then
                notify_event "hy2-failover-ok" 1800 "BE7000: Hysteria2 failover -> $name" \
"Hysteria2 server ${cur:-?} stopped responding. The router switched to a backup
hy2 config: $name — VPN works again. External IP: ${ip:-unknown}.

Change manually: panel :8088 -> the VPN card -> pick the hy2 server."
            else
                notify_event "hy2-failover-ok" 1800 "BE7000: Hysteria2-failover -> $name" \
"Hysteria2-сервер ${cur:-?} перестал отвечать. Роутер переключился на резервный
hy2-конфиг: $name — VPN снова работает. Внешний IP: ${ip:-неизвестен}.

Сменить вручную: панель :8088 -> карточка VPN -> выбрать hy2-сервер."
            fi
            return 0
        fi
        [ "$rc" = 2 ] || sel_trial_recover || return 4   # 2: the files and the carrier were not touched
        tried="$tried $name"
        # A remembered address stood in for a silent DNS: ask once whether it is dead, or every such name pays its 8 s of lookups again.
        [ "$_sh_from_cache:$_hfr_dns" != 1:8 ] || dns_answers || _hfr_dns=0
        if [ "$_hfw" = 1 ] && ! wan_probe_ok && ! wan_recheck; then
            _hfwl=1; log "hy2-failover: интернет через WAN пропал посреди перебора — прерываю (недостижим любой сервер)"; break
        fi
    done 8<<EOF
$_hf_files
EOF
    [ "$_hfr_touched" = 0 ] || seed_dns_reload_pending
    carrier_barred && { log "hy2-failover: перебор прерван — VPN выключен вручную, несущую не поднимаю"; return 1; }
    if [ "$_hfwl" = 1 ]; then
        log "hy2-failover: перебор прерван — нет интернета от провайдера (пробовал:$tried); ${cur:-текущий} поднимет сторож, когда связь вернётся"
    elif [ "$_hfr_left" = 1 ]; then
        log "hy2-failover: время перебора вышло, проверенные резервы не поднялись (пробовал:$tried); остальные — первыми в следующий раз"
        return 5
    else
        log "hy2-failover FAIL: ни один резерв не поднялся (пробовал:${tried:- нет})"
    fi
    return 1
}

# ---- маршрутизация (xtun-слой поверх общих правил) ------------------------
apply_hy2_routing() {
    ip link set "$TUN" up 2>/dev/null || return 1
    ipt_top FORWARD -o "$TUN" -j ACCEPT || return 1
    ipt_top FORWARD -i "$TUN" -j ACCEPT || return 1
    if [ -n "${ENODIA_SELECTION_TOKEN:-}" ]; then
        carrier_trial_track hy2 0 "$TUN" "$(cat "$HY2_PID" 2>/dev/null)" hysteria || return 1
    fi
    ip route replace default dev "$TUN" table "$TABLE"
}

# ============================================================
cmd_up() {
    if ! start_daemons; then
        log "запуск не удался — несущая не поднята (оркестратор решит, что дальше)"
        stop_daemons
        return 1
    fi
    apply_hy2_routing && set_hy2_dns || { cmd_down preserve-dns; return 1; }
    dl_read_state_word "$TRANSPORT_FLAG"
    [ "$DL_STATE_WORD" = hy2 ] || echo hy2 > "$TRANSPORT_FLAG"
    # Сброс watchdog-состояния: ручная смена транспорта = новый «эпизод» для авто-failover.
    rm -f /tmp/enodia-watchdog.xstate /tmp/enodia-failover-episode 2>/dev/null
    carrier_up_mark         # грейс сторожу: демоны стартовали, но egress поднимается ещё секунды (clock-lib.sh)
    # Отметка «путь через hev мёртв» (slot-tun-lib.sh) — про ПРЕЖНЮЮ несущую: она общая на xray/hy2/byedpi, и без снятия до получаса
    # отказывала бы перебору только что поднятого транспорта (ревью с.93, круг 3). Свежий путь судит следующий health тика.
    if command -v hev_dead_clear >/dev/null 2>&1; then hev_dead_clear main; fi
    ct_flush
    log "транспорт = HYSTERIA2 (default table $TABLE -> $TUN). Общие правила сохранены."
    cmd_status
}

cmd_down() {
    # ЧИСТЫЙ РЕЛИНКВИШ (симметрично transport-awg/xray down): отпускаем ТОЛЬКО свою несущую
    # (xtun) → fail-open в прямой. НЕ решаем, что поднять следом, и НЕ трогаем .transport —
    # это забота ОРКЕСТРАТОРА (transport.sh switch <name>).
    stop_daemons defer || return 1
    iptables -D FORWARD -o "$TUN" -j ACCEPT 2>/dev/null
    iptables -D FORWARD -i "$TUN" -j ACCEPT 2>/dev/null
    _down_rc=0
    if command -v tun_flush_routes >/dev/null 2>&1; then
        tun_flush_routes "$TABLE" || _down_rc=1
    elif ! ip route flush table "$TABLE" 2>/dev/null; then
        if command -v ip_routes_absent >/dev/null 2>&1; then
            ip_routes_absent "$TABLE" || _down_rc=1
        else
            _down_rt=$(LC_ALL=C ip route show table "$TABLE" 2>&1)
            case "$?:$_down_rt" in 0:|[1-9]*:*'FIB table does not exist'*) ;; *) _down_rc=1 ;; esac
        fi
    fi
    # The DNS setter unwinds only the marks it installed during this raise.
    if [ "${1:-}" != preserve-dns ]; then
        set_direct_dns
        [ "$?" = 0 ] || _down_rc=1
    fi
    if reserve_walking; then ct_flush_route "$FWMARK" "$TABLE"; else ct_flush; fi   # the carrier is gone whatever the setters said
    [ "$_down_rc" = 0 ] || return "$_down_rc"
    if ! reserve_walking; then
        rm -f /tmp/enodia-watchdog.xstate /tmp/enodia-failover-episode 2>/dev/null
    fi
    log "Hysteria2-несущая снята (релинквиш) -> прямой режим (fail-open). Следующий транспорт ставит оркестратор."
}

cmd_status() {
    # ФАКТ ФЛАГА, а не догадка (разбор — в transport-byedpi.sh cmd_status): `t=awg` печатало
    # «транспорт: awg» там, где транспорта нет вовсе. Сравнение ниже пусто ≠ hy2 — не меняется.
    dl_read_state_word "$TRANSPORT_FLAG"; t=$DL_STATE_WORD
    echo "=== транспорт: ${t:-(флаг пуст — транспорт не выбран)} ==="
    echo "--- default в table $TABLE ---"; ip route show table "$TABLE" 2>/dev/null | grep default   # raw-print: сырой вывод человеку в `status`, вердикта тут нет
    echo "--- демоны ---"
    proc_alive "$HY2_PID" && echo "hysteria: pid $(cat $HY2_PID) жив" || echo "hysteria: не запущен"
    proc_alive "$HEV_PID" && echo "hev:      pid $(cat $HEV_PID) жив" || echo "hev:      не запущен"
    echo "--- tun $TUN ---"; ip -o link show "$TUN" 2>/dev/null || echo "нет"
    echo "--- socks $SOCKS_PORT ---"; netstat -ltn 2>/dev/null | grep "$SOCKS_PORT" || echo "не слушает"
    if [ "$t" = hy2 ]; then
        echo "--- egress через hysteria socks ---"
        probe_ext_ip "--socks5-hostname $SOCKS_ADDR:$SOCKS_PORT" 8; echo
    fi
    echo "--- awg0 (тёплый резерв) ---"; ip link show awg0 >/dev/null 2>&1 && echo "поднят" || echo "нет"
}

# health для watchdog: 0 = здоров ИЛИ транспорт не hy2; 1 = hy2 нездоров.
cmd_health() {
    local PROBE_EGRESS_LAST= IP_PROBE_LOG=${IP_PROBE_LOG:-hy2-main}
    dl_read_state_word "$TRANSPORT_FLAG"
    [ "$DL_STATE_WORD" = hy2 ] || return 0
    proc_alive "$HY2_PID" || { log "health: hysteria не жив"; return 1; }
    proc_alive "$HEV_PID" || { log "health: hev не жив"; return 1; }
    ip link show "$TUN" >/dev/null 2>&1 || { log "health: нет $TUN"; return 1; }
    if [ "${ENODIA_CLIENT_CHECK:-0}" = 1 ]; then hev_accept; return; fi
    hy2_socks_ok "$IP_PROBE_MAIN_TIMEOUT" || return 1
    # Сервер жив — а путь КЛИЕНТОВ (TUN → hev → socks)? Мимо hev проба выше не видит залипшего hev (разбор и лечение —
    # slot-tun-lib.sh::hev_path_check). Нет функции (старый слой) — как раньше.
    command -v hev_path_check >/dev/null 2>&1 || return 0
    PROBE_EGRESS_HINT=${PROBE_EGRESS_LAST:-}; hev_path_check apply_hy2_routing
}

# ============================================================
# hy2-СЛОТ (доп-выход мульти-транспорта, Ф3) ----------------------------------------------
# Зеркало xray-слота (см. подробный разбор в xray-transport.sh): ВТОРОЙ инстанс hysteria со
# своим сервером + свой hev → свой xtunN → своя table 100N. Отличие только в конфиге: у
# hysteria это YAML, и слоту переписываем `socks5.listen` на порт слота (у xray — JSON-инбаунд).
# Логи hysteria пишет в stderr → перехватываем обёрткой sh -c (как основной путь).
# БЕЗ DNS-сеттера (dnsmasq ведёт ОСНОВНОЙ транспорт) и БЕЗ MASQUERADE (tun2socks терминирует).
# Под `[ -f ]`: провалившийся `.` убил бы весь плагин (вместе с ОСНОВНОЙ несущей) из-за отсутствия
# слотового слоя. Нет файла ⇒ деградация по контракту: слот-вербы отвечают «не умею» (код 2).
if [ -f "$ENODIA_DIR/slot-tun-lib.sh" ]; then . "$ENODIA_DIR/slot-tun-lib.sh"; else SLOT_LIB_MISSING=1; fi
command -v hev_main_yaml >/dev/null 2>&1 || hev_main_yaml() { printf '%s\n' "$1"; }
SLOT_TAG=hy2
# Сверка «порт держит НАШ pid» нужна и ОСНОВНОМУ пути (socks_ours в шапке), а единственная
# реализация живёт в слот-слое. Нет библиотеки (старая установка) → шим «считаем наш»:
# диагностики нет, зато прежнее поведение основной несущей сохраняется байт-в-байт.
command -v slot_socks_is_ours >/dev/null 2>&1 || slot_socks_is_ours() { return 0; }
command -v slot_free_socks_port >/dev/null 2>&1 || slot_free_socks_port() { return 0; }
slot_srcconf()  { echo "$ENODIA_STATE/hy2-configs/$1.yaml"; }   # $1 = имя конфига
slot_conf()     { echo "$ENODIA_STATE/hysteria-s$1.yaml"; }
slot_hy2_pid()  { echo "/tmp/enodia-hysteria-s$1.pid"; }
slot_hy2_log()  { echo "/tmp/enodia-hysteria-s$1.log"; }
slot_seed()     { echo "/etc/dnsmasq.d/02-altserver-s$1.conf"; }

# Копия конфига под слот: socks5.listen 10808 → порт слота (боевой socks не трогаем).
slot_gen_conf() {   # $1 = id ; $2 = имя конфига
    _id="$1"; _src=$(slot_srcconf "$2"); _dst=$(slot_conf "$_id"); _port=$(slot_socks_port "$_id")
    [ -s "$_src" ] || { log "слот №$_id: нет конфига $_src"; return 1; }
    sed -e "s/127\.0\.0\.1:10808/127.0.0.1:$_port/" "$_src" > "$_dst" 2>/dev/null
    [ -s "$_dst" ] || { log "слот №$_id: не удалось подготовить конфиг"; return 1; }
    chmod 600 "$_dst" 2>/dev/null
    # Порт обязан попасть в конфиг: с чужим (10808) listen слот сел бы на ОСНОВНОЙ socks —
    # трафик выхода пошёл бы через основной сервер, а панель рапортовала бы «ок».
    grep -q "127.0.0.1:$_port" "$_dst" || { log "слот №$_id: в конфиге нет socks5.listen 127.0.0.1:10808 — не могу выделить порт слоту"; return 1; }
    return 0
}

slot_start_daemons() {   # $1 = id ; $2 = имя конфига
    [ -x "$HY2" ] || { log "слот №$1: НЕТ бинаря $HY2"; return 1; }
    [ -x "$HEV" ] || { log "слот №$1: НЕТ бинаря hev"; return 1; }
    _id="$1"; _port=$(slot_socks_port "$_id")
    hy2_go_admit "$_id" "hy2 exit $_id" || return $?
    if command -v go_slot_road_before >/dev/null 2>&1; then go_slot_road_before hy2 "$2" "$_id" || { go_release; return 7; }; fi
    if ! proc_alive "$(slot_hy2_pid "$_id")"; then
        slot_gen_conf "$_id" "$2" || { go_release; return 1; }
    fi
    _h=$(hy2_server_host "$(slot_conf "$_id")")
    [ -n "$_h" ] || { go_release; log "слот №$_id: не нашёл server в конфиге"; return 1; }
    seed_host_dns "$_h" "$(slot_seed "$_id")" || { go_release; return 1; }   # без резолва hysteria упала бы FATAL
    hy2_endpoints set "$_id" "$2" || { go_release; return 1; }
    slot_free_socks "$_id" "$(slot_hy2_pid "$_id")"
    if ! proc_alive "$(slot_hy2_pid "$_id")"; then
        log "слот №$_id: запускаю hysteria на socks :$_port (конфиг $2)…"
        daemon_log_fresh "$(slot_hy2_log "$_id")"
        go_launch start-stop-daemon -S -b -m -p "$(slot_hy2_pid "$_id")" -x /bin/sh -- -c "$(go_handoff_code)exec $(hy2_go_cap "$_id")'$HY2' -c '$(slot_conf "$_id")' >>'$(slot_hy2_log "$_id")' 2>&1" enodia-go "$ENODIA_DIR/daemon-lib.sh" "${GO_RANK:-}" || { go_release; return 1; }
        go_release_pidfile "$(slot_hy2_pid "$_id")" hysteria
    fi
    if ! slot_wait_socks "$_port" "$(slot_hy2_pid "$_id")" hysteria 25; then
        go_release
        if ! hy2_warp_timeout "$(slot_hy2_log "$_id")" "$(hy2_endpoint_ip "$(slot_seed "$_id")" "$(slot_conf "$_id")")"; then
            log "слот №$_id: hysteria не слушает :$_port ($DAEMON_WAIT_WHY). Лог:"
        fi
        tail -n 15 "$(slot_hy2_log "$_id")" 2>/dev/null
        return 1
    fi
    go_release
    slot_hev_up "$_id"          # hev + ожидание xtunN (общий слой)
}
slot_stop_daemons() {   # $1 = id
    _id="$1"
    slot_hev_down "$_id" || return 1
    start-stop-daemon -K -p "$(slot_hy2_pid "$_id")" 2>/dev/null
    rm -f "$(slot_hy2_pid "$_id")" 2>/dev/null
    seed_host_retire "$(slot_seed "$_id")"
    hy2_endpoints clear "$_id"
}

# Контракт слота (transport.sh _slot_dispatch): slot-up <id> <cfg> / slot-down <id> / slot-health <id>.
cmd_slot_up() {   # $1 = id ; $2 = имя конфига
    _id="$1"; _cfg="$2"
    case "$_id" in [2-9]|1[0-3]) ;; *) log "слот: id = 2..13"; return 1 ;; esac
    [ -n "$_cfg" ] && [ "$_cfg" != "-" ] || { log "слот №$_id: не задан конфиг сервера"; return 1; }
    slot_start_daemons "$_id" "$_cfg"; _ssd_rc=$?
    [ "$_ssd_rc" != 7 ] || return 7
    if [ "$_ssd_rc" != 0 ]; then
        log "слот №$_id: hy2-несущая не поднялась -> выход живёт по fallback-политике (mark-core)"
        slot_stop_daemons "$_id"
        return 1
    fi
    slot_apply_routing "$_id" || { cmd_slot_down "$_id"; return 1; }
    ct_flush_slot "$_id"   # only this exit's flows (ct-lib.sh)
    log "слот №$_id: hy2-несущая $(slot_tun "$_id") в table $(slot_table "$_id") (конфиг $_cfg)"
    return 0
}
cmd_slot_down() {   # $1 = id
    _id="$1"
    case "$_id" in [2-9]|1[0-3]) ;; *) log "слот: id = 2..13"; return 1 ;; esac
    _down_rc=0
    slot_remove_routing "$_id" || _down_rc=1
    slot_stop_daemons "$_id" || _down_rc=1
    rm -f "$(slot_hev_yaml "$_id")" "$(slot_conf "$_id")" 2>/dev/null || _down_rc=1
    ct_flush_slot "$_id" || _down_rc=1
    [ "$_down_rc" = 0 ] && log "слот №$_id: hy2-несущая снята"
    return "$_down_rc"
}
# Здоровье выхода для watchdog: 0 = жив, 1 = просел (смерть VPS видна только egress-пробой).
cmd_slot_health() {   # $1 = id
    local PROBE_EGRESS_LAST= IP_PROBE_LOG=hy2-exit-$1
    _id="$1"
    case "$_id" in [2-9]|1[0-3]) ;; *) return 1 ;; esac
    proc_alive "$(slot_hy2_pid "$_id")" || { log "слот №$_id health: hysteria не жива"; return 1; }
    proc_alive "$(slot_hev_pid "$_id")" || { log "слот №$_id health: hev не жив"; return 1; }
    ip link show "$(slot_tun "$_id")" >/dev/null 2>&1 || { log "слот №$_id health: нет $(slot_tun "$_id")"; return 1; }
    probe_egress_ok "--socks5-hostname $SOCKS_ADDR:$(slot_socks_port "$_id")" 8 "${HEALTH_ALT:-1}" '' socks || return 1
    # Сервер жив — а путь клиентов выхода через его hev? (slot-tun-lib.sh::slot_hev_path_check; нет функции — как раньше)
    command -v slot_hev_path_check >/dev/null 2>&1 || return 0
    PROBE_EGRESS_HINT=${PROBE_EGRESS_LAST:-}; slot_hev_path_check "$_id"
}

case "$1" in
    # Берущие несущую — через carrier_run (daemon-lib.sh), см. xray-transport.sh.
    up)       carrier_run cmd_down cmd_up ;;
    down)     cmd_down ;;
    selection-release) carrier_trial_down "$(cat "$HY2_PID" 2>/dev/null)" hysteria "$TABLE" cmd_down "$3" ;;
    cold)     : ;;                        # тёплого резерва нет: демонов гасит сам `down` (stop_daemons)
    status)   cmd_status ;;
    health)   carrier_run cmd_down cmd_health ;;   # залипший hev перезапускает на месте (hev_path_check) — берёт несущую
    failover) carrier_run -l "$SWITCH_LOCK" cmd_down cmd_failover ;;
    # DNS активной несущей (DoH toggle/смена резолвера) — через doh_apply_dns. При выключенном VPN — прямой, как после `down`.
    dns)      if carrier_barred; then set_direct_dns; else set_hy2_dns; fi ;;
    # Слот-вербы ОПЦИОНАЛЬНЫ: нет слот-слоя → код 2 «не умею», основная несущая не страдает.
    slot-up)     slot_lib_ok || exit 2; carrier_run -s hy2 cmd_slot_down cmd_slot_up "$2" "$3" ;;   # доп-выход (Ф3): 2-я hysteria + hev + xtunN в table 100N
    slot-down)   slot_lib_ok || exit 2; cmd_slot_down "$2" ;;      # доп-выход: снять несущую слота (-> fallback-политика mark-core)
    slot-health) slot_lib_ok || exit 2; carrier_run -s hy2 cmd_slot_down cmd_slot_health "$2" ;;   # доп-выход: жив ли (watchdog); залипший hev выхода перезапускает — берёт несущую
    slot-iface)  slot_lib_ok || exit 2; slot_tun "$2" ;;           # имя несущей слота — учёту трафика (владелец имени один: slot-tun-lib.sh)
    *) echo "usage: $0 up|down|cold|status|health|failover|dns|slot-up <id> <cfg>|slot-down <id>|slot-health <id>|slot-iface <id>"; exit 2 ;;
esac
