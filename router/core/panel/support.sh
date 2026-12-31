#!/bin/sh
# support.sh — «РЕЖИМ ПОДДЕРЖКИ»: временный удалённый доступ разработчику к роутеру тестера.
#
# ИДЕЯ. Тестер кнопкой в веб-панели открывает разработчику ВРЕМЕННЫЙ SSH-доступ к
# своему роутеру для живой отладки, когда сам баг не находит. Механизм — ОБРАТНЫЙ SSH-туннель
# от роутера НАРУЖУ на подконтрольный VPS-релей: роутер сам инициирует исходящее соединение
# (`dbclient -N -R`), поэтому пробивает CGNAT/NAT тестера, а поверхность доступа = SSH роутера
# (:22, dropbear) — из одного SSH достаётся всё (панель :8088 локальным форвардом, дамп, консоль).
#
# ТОПОЛОГИЯ (единственное ИСХОДЯЩЕЕ соединение по инициативе тестера):
#   роутер тестера                 релей (VPS разработчика)      разработчик
#     dbclient -N -R  ──SSH,наружу─►  sshd, юзер `support`
#      127.0.0.1:PORT ◄─loopback-bind─ 127.0.0.1:PORT ◄─ssh -J─  ssh -J support@relay -p PORT root@127.0.0.1
#      :22 (dropbear)                  (GatewayPorts no)
#   Форвард биндится на LOOPBACK релея (не на публичный интерфейс) → снаружи релея не виден.
#   Внутренний SSH-хендшейк E2E между клиентом разработчика и dropbear роутера → релей видит только
#   ШИФРТЕКСТ, root-пароль роутера туда НЕ утекает.
#
# БЕЗОПАСНОСТЬ (инварианты). OFF по умолчанию; opt-in кнопкой; авто-экспайр (деф. 30 мин, cap 2 ч);
# ручной kill; смерть на ребуте (всё рантайм-состояние в /tmp = RAM). НЕ авто-резюмится на буте —
# для анти-цензурного инструмента удалённый доступ чувствителен, поэтому НЕ трогаем heal.sh.
# Двухфакторность: даже завладев support-креденшелом релея, атакующий получит лишь loopback-форвард;
# чтобы дойти до роутера, нужно (а) чтобы тестер был В режиме поддержки и (б) знать root-пароль роутера.
#
# АУТЕНТИФИКАЦИЯ — ТОЛЬКО ПО КЛЮЧУ. dbclient (dropbear v2017.75) на стоке BE7000 собран БЕЗ клиентской
# ПАРОЛЬНОЙ auth (usage без password; DROPBEAR_PASSWORD игнорируется → «exited: Interrupted» — проверено
# на железе 2026-07-12). Поэтому «код поддержки» несёт САМ ПРИВАТНЫЙ dropbear-КЛЮЧ (base64 внутри кода),
# а не пароль. Два источника ключа (DRY, без флагов):
#   * ключ ИЗ КОДА (ОСН.) — open-code декодирует ключ из base64-кода во временный $CODEKEY (RAM, 0600) →
#                     `dbclient -i $CODEKEY`. ЕДИНЫЙ путь веб-панели, одинаково на приватной и широкой
#                     сборке (разработчик тестирует РОВНО то же, что тестер). Ключ лежит в RAM ПОКА ЖИВА
#                     СЕССИЯ (не «до старта dbclient», как было): без него невозможен переподъём после
#                     разрыва (см. reup), а разрыв даёт любой ct_flush. Стирает cmd_down — руками, по
#                     TTL из reap или ребутом (/tmp = RAM).
#   * стоячий $KEY (ФОЛБЭК) — нет ключа из кода, но есть $KEY (0600) → `dbclient -i $KEY`. Только для
#                     голого CLI `support.sh up` без кода (аварийный заход для себя); панель им НЕ ходит.
#   Координаты релея (IP+порт, НЕ секрет) — в $RELAY_CONF (провижнятся кодом/set-relay).
#
# ГРАБЛИ (busybox / это железо — см. карту проекта):
#   * НЕТ nohup/setsid → фон через `start-stop-daemon -S -b -m -p` (как плагины-транспорты).
#   * Релей ТОЛЬКО по IP-литералу — при сломанном туннеле dnsmasq мёртв (DNS-SPOF), имя не резолвится.
#   * ПЕТЛЯ endpoint-в-iplist: IP релея может быть ∈ iplist_set → без прямого-пути guard'а туннель
#     завернётся в VPN (петля, если awg0 жив; не встанет, если мёртв). Guard ОБЯЗАТЕЛЕН (см. cmd_up).
#   * NSS/ECM-offload: после mangle-guard нужен conntrack -D по потоку, иначе старый маршрут залипнет.
#   * `-y -y` — не проверять host key релея (внешний хоп транзиентен; E2E к роутеру защищён его же
#     ключом, который верифицирует ssh-клиент разработчика). known_hosts на ramfs всё равно сбрасывается.
#   * `timeout -t СЕК CMD` (старый синтаксис) — срок сессии держит им сам dbclient (tunnel_spawn): сторожа после деактивации нет.
#
# Контракт (как у transport-*.sh — DRY):
#   support.sh up [ttl]      — открыть доступ (ttl сек, деф. 1800, cap 7200); печатает статус
#   support.sh down          — закрыть доступ (убить туннель, снять guard, стереть состояние)
#   support.sh status        — JSON {active,port,expires_in,ttl} для панели
#   support.sh reap          — экспайр/сборка мусора (зовёт watchdog.sh cron */2; сам себя гасит)
#   support.sh reup          — переподнять упавший туннель, пока сессия жива (внутри reap; см. ниже)
#   support.sh set-relay IP PORT [USER]  — записать координаты релея в $RELAY_CONF (деплой/тест)

ACTIVE=/tmp/.enodia-support-active        # confirmed forward: "PORT EXPIRE_EPOCH RELAY_IP RELAY_PORT PID START" (RAM)
ATTEMPT=/tmp/.enodia-support-attempt     # private attempt directory until the receipt is published or the process exits
CLOSING=/tmp/.enodia-support-closing      # relay coordinates until shutdown and guard cleanup are verified
SUPPORT_LOCK=/tmp/enodia-support.lock
# THE TICK'S GATE: the watchdog asks `reap` every two minutes, and nearly always there is nothing — no session, no attempt, no closing,
# no claim (a dead holder's one is given back by the way below). Then leave before the libraries: reading them was the whole cost.
if [ "$1" = reap ] && [ ! -s "$ACTIVE" ] && [ ! -e "$ATTEMPT" ] && [ ! -L "$ATTEMPT" ] && [ ! -e "$CLOSING" ] && [ ! -e "$SUPPORT_LOCK" ]; then exit 0; fi

ENODIA_DIR=${ENODIA_DIR:-/data/usr/app/enodia}
if [ -f "$ENODIA_DIR/daemon-lib.sh" ]; then . "$ENODIA_DIR/daemon-lib.sh"; fi
ENODIA_STATE=${ENODIA_STATE:-/data/usr/app/enodia-state}
# Сброс УЖЕ УСТАНОВЛЕННЫХ соединений — только через ct-lib.sh: на ядре 4.4 (AX3600/BE3600)
# утилиты conntrack в прошивке НЕТ ВООБЩЕ, и прежний `conntrack -F || true` был тихим no-op —
# правило стояло, а поток шёл по-старому через NSS/ECM. Шим = прежнее поведение (частичный
# apply-scripts не должен падать), полноценный сброс живёт в самой библиотеке.
if [ -f "$ENODIA_DIR/ct-lib.sh" ]; then . "$ENODIA_DIR/ct-lib.sh"; fi
# Ожидание xtables-лока: ipt-lib.sh подменяет команду `iptables` и добавляет `-w`. Лок занят
# чужим кроном ⇒ без ожидания правило МОЛЧА не встаёт. Нет файла — прежний путь байт-в-байт.
if [ -f "$ENODIA_DIR/ipt-lib.sh" ]; then . "$ENODIA_DIR/ipt-lib.sh"; fi
# Имя WAN-интерфейса — у владельца (ip-lib.sh::wan_iface, следит C81): его спрашивает гейт «WAN
# жив?» ниже. Шим = прежняя строка на случай частичной установки.
if [ -f "$ENODIA_DIR/ip-lib.sh" ]; then . "$ENODIA_DIR/ip-lib.sh"; fi
if [ -f "$ENODIA_DIR/mount-lib.sh" ]; then . "$ENODIA_DIR/mount-lib.sh"; fi
if ! command -v uptime_s >/dev/null 2>&1 && [ -f "$ENODIA_DIR/clock-lib.sh" ]; then . "$ENODIA_DIR/clock-lib.sh"; fi
command -v uptime_s >/dev/null 2>&1 || uptime_s() { _cl_u=; { read -r _cl_u _cl_r < /proc/uptime || :; } 2>/dev/null; _cl_u=${_cl_u%%.*}; case "$_cl_u" in ''|*[!0-9]*) _cl_u=999999999 ;; esac; echo "$_cl_u"; }
command -v wan_iface >/dev/null 2>&1 || wan_iface() { ip route show default 2>/dev/null | awk '/^default/{d=""; for(i=1;i<=NF;i++) if($i=="dev") d=$(i+1); if(d!="" && d !~ /^(awg|xtun|tt[0-9])/){print d; exit}}'; }
if ! command -v ct_flush_dst >/dev/null 2>&1; then
    ct_flush_dst()  { [ -n "$1" ] && conntrack -D -p tcp -d "$1" --dport "$2" >/dev/null 2>&1; return 0; }
fi
RELAY_CONF="$ENODIA_STATE/.support-relay" # "IP PORT [USER]" — координаты релея (НЕ секрет)
KEY="$ENODIA_STATE/.support-key"          # стоячий приватный ключ (0600), фолбэк для голого CLI `up`
CODEKEY=/tmp/.enodia-support-code-key     # приватный ключ, доставленный «кодом поддержки» (RAM, 0600, транзитный)
PIDFILE=/tmp/enodia-support-tunnel.pid
LOG=/tmp/enodia-support.log
SUPPORT_UNTIL=                            # monotonic deadline shared by recovery and its cleanup
FWMARK=0x1
TABLE=1000
TTL_DEF=1800                              # 30 мин по умолчанию
TTL_CAP=7200                              # жёсткий потолок 2 ч

log() { echo "[$(date '+%H:%M:%S' 2>/dev/null)] $*" >> "$LOG" 2>/dev/null; }

# A four-field session predates identity records. Validate the executable,
# reverse-forward argument and relay before trusting its pidfile.
legacy_ref() {
    case "$1" in ''|*[!0-9.]*) return 1 ;; esac
    _lg_host=$(printf '%s' "$1" | sed 's/\./[.]/g')
    read -r _lg_pid < "$PIDFILE" || return 1
    _lg_start=$(proc_start_id "$_lg_pid") && [ -n "$_lg_start" ] || return 1
    pid_runs "$_lg_pid" '^([^ ]*/)?(dbclient|dropbearmulti|dropbear) ' &&
        pid_runs "$_lg_pid" ' -R (127[.]0[.]0[.]1:)?[0-9]+:127[.]0[.]0[.]1:22 ' &&
        pid_runs "$_lg_pid" " $_lg_host *\$" &&
        proc_ref_alive "$_lg_pid" "$_lg_start"
}

support_time_left() { [ -z "$SUPPORT_UNTIL" ] || [ "$(uptime_s)" -lt "$SUPPORT_UNTIL" ]; }

# WAN жив? Ответ ОДИН на проект — ip-lib.sh::wan_up (сорсится выше; следит C81). Зеркало сторожа
# тут стояло с пометкой DRY: сорсить watchdog.sh нельзя (он прогонит весь тик), и копия честно
# называла себя копией — а расходиться ей нельзя тем более, «жив ли аплинк» спрашивают ровно в
# аварии. Ниже шим на случай старой библиотеки: нет дефолта / carrier=0 → туннелю некуда идти.
command -v wan_up >/dev/null 2>&1 || wan_up() { _wu=$(wan_iface); [ -n "$_wu" ] || return 1; if [ -r "/sys/class/net/$_wu/carrier" ]; then [ "$(cat "/sys/class/net/$_wu/carrier" 2>/dev/null)" = "1" ] || return 1; fi; return 0; }

# Прочитать координаты релея. Заполняет RELAY_IP/RELAY_PORT/RELAY_USER; 1 = не настроено/битое.
load_relay() {
    [ -s "$RELAY_CONF" ] || { log "релей не настроен ($RELAY_CONF нет) — see set-relay"; return 1; }
    read -r RELAY_IP RELAY_PORT RELAY_USER _rest < "$RELAY_CONF"
    [ -n "$RELAY_USER" ] || RELAY_USER=support
    echo "$RELAY_IP"   | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || { log "релей: IP '$RELAY_IP' не литерал (нужен IPv4, не имя — dnsmasq-SPOF)"; return 1; }
    case "$RELAY_PORT" in ''|*[!0-9]*) log "релей: порт '$RELAY_PORT' не число"; return 1 ;; esac
    return 0
}

# --- прямой-путь guard: трафик туннеля к релею ВСЕГДА мимо VPN --------------------
# ЗАЧЕМ. Support должен работать РОВНО когда VPN сломан (тогда тестер и зовёт на помощь). Если
# пакеты к релею пойдут через маркировку в table $TABLE → в дохлый awg0 = туннель не встанет; а
# если IP релея ∈ iplist_set и awg0 жив — свои же пакеты к релею заворачиваются в VPN = ПЕТЛЯ
# (класс бага endpoint-в-iplist). Выводим router-локальный поток к релею из mangle OUTPUT РАНЬШЕ
# MARK (по образцу SMTP notify-guard в mark-core.sh), но ДИНАМИЧЕСКИ на IP:порт релея и БЕЗ персиста
# (support транзиентен; НЕ через apply-bypass, тот пишет на /data). -j ACCEPT, НЕ RETURN (в mangle
# RETURN не спасает от последующего MARK). conntrack -D по потоку
# (NSS-offload держит старый путь). На down guard снимаем.
guard_on() {
    guard_check "$RELAY_IP" "$RELAY_PORT"
    case "$?" in 0) return 0 ;; 1) ;; *) return 1 ;; esac
    iptables -t mangle -S OUTPUT >/dev/null 2>&1 || return 1
    iptables -t mangle -I OUTPUT 1 -d "$RELAY_IP" -p tcp --dport "$RELAY_PORT" -j ACCEPT 2>/dev/null || return 1
    guard_check "$RELAY_IP" "$RELAY_PORT" || return 1
    ct_flush_dst "$RELAY_IP" "$RELAY_PORT"
    log "guard: трафик к релею $RELAY_IP:$RELAY_PORT мимо VPN (прямой путь)"
}
guard_off() {
    _ip="$1"; _pt="$2"
    [ -n "$_ip" ] && [ -n "$_pt" ] || return 0
    _go_had=0
    _go_rc=0
    while :; do
        guard_check "$_ip" "$_pt"
        case "$?" in 1) break ;; 0) ;; *) _go_rc=1; break ;; esac
        iptables -t mangle -D OUTPUT -d "$_ip" -p tcp --dport "$_pt" -j ACCEPT 2>/dev/null || { _go_rc=1; break; }
        _go_had=1
    done
    iptables -t mangle -S OUTPUT >/dev/null 2>&1 || _go_rc=1
    # Flush only when a guard rule actually existed and was removed: without the conntrack tool
    # (kernel 4.4 / AX3600), ct_flush_dst degrades to a global ECM defunct.
    [ "$_go_had" = 1 ] && ct_flush_dst "$_ip" "$_pt"
    return "$_go_rc"
}
# Гард НА МЕСТЕ? Отдельной проверкой, потому что зовёт её ТИК СТОРОЖА: `guard_on` идемпотентен,
# но каждый раз пишет строку в лог и трогает conntrack — раз в две минуты это шум и работа впустую.
# А проверять надо: `mark-core.sh` пересобирает mangle OUTPUT ЦЕЛИКОМ (switch транспорта, repair
# после fw3 reload) и уносит наш ACCEPT вместе с чужими правилами — гард ставится ВНЕ ядра.
guard_check() {
    [ -n "$1" ] && [ -n "$2" ] || return 1
    iptables -t mangle -C OUTPUT -d "$1" -p tcp --dport "$2" -j ACCEPT 2>/dev/null
}

# Check directories before their children so an untrusted parent cannot redirect the path.
client_trusted() {
    case "$1" in /mnt|/mnt/*|/tmp|/tmp/*) return 1 ;; esac
    _ct_parent=${1%/*}
    while [ -n "$_ct_parent" ]; do
        set -- "$_ct_parent" "$@"
        _ct_parent=${_ct_parent%/*}
    done
    set -- / "$@"
    for _ct_path do
        [ ! -L "$_ct_path" ] || return 1
        case "$(stat -c '%u:%a' "$_ct_path" 2>/dev/null)" in
            0:*[2367]?|0:*[2367]) return 1 ;;
            0:*) ;;
            *) return 1 ;;
        esac
    done
}

# Walk the path in lookup order, including intermediate symlinks. Checking only
# the final readlink -f result would miss a writable directory along the way.
client_stock_path() {
    command -v mount_path_readonly >/dev/null 2>&1 || return 1
    [ "$(stat -c %u / 2>/dev/null)" = 0 ] && mount_path_readonly / || return 1
    _cs_base=; _cs_pending=${1#/}; _cs_links=0
    while [ -n "$_cs_pending" ]; do
        _cs_part=${_cs_pending%%/*}
        _cs_pending=${_cs_pending#"$_cs_part"}; _cs_pending=${_cs_pending#/}
        case "$_cs_part" in
            ''|.) continue ;;
            ..) _cs_base=${_cs_base%/*}; continue ;;
        esac
        _cs_path="$_cs_base/$_cs_part"
        case "$_cs_path" in /mnt|/mnt/*|/tmp|/tmp/*) return 1 ;; esac
        [ "$(stat -c %u "$_cs_path" 2>/dev/null)" = 0 ] || return 1
        mount_path_readonly "$_cs_path" || return 1
        if [ -L "$_cs_path" ]; then
            _cs_links=$((_cs_links + 1))
            [ "$_cs_links" -le 40 ] || return 1
            _cs_link=$(readlink "$_cs_path" && printf .) || return 1
            _cs_link=${_cs_link%?.}  # Strip readlink's newline and keep any in the path itself.
            case "$_cs_link" in /*) _cs_base=; _cs_link=${_cs_link#/} ;; esac
            _cs_pending="$_cs_link${_cs_pending:+/$_cs_pending}"
        else
            _cs_base=$_cs_path
        fi
    done
}

client_help() (
    # A size-limited regular file lets the probe return even if a wrapper's child
    # inherits its output descriptors. Help must fit and the client must exit.
    ulimit -c 0
    ulimit -f 8 || exit 1
    _ch_file=$(mktemp /tmp/enodia-support-help.XXXXXX) || exit 1
    trap 'rm -f "$_ch_file"' EXIT
    timeout -t 1 -s KILL "$@" -h </dev/null > "$_ch_file" 2>&1
    case "$?" in 0|1) ;; *) exit 1 ;; esac
    [ "$(wc -c < "$_ch_file")" -lt 4096 ] &&
        grep -q '^Dropbear SSH client v' "$_ch_file" &&
        grep -q '^-i ' "$_ch_file" &&
        grep -q '^-R ' "$_ch_file" &&
        grep -q '^-o ' "$_ch_file"
)

client_try() {
    [ -n "$1" ] || return 1
    _cp=
    case "${1%/*}" in
        /bin|/sbin|/usr/bin|/usr/sbin)
            if client_stock_path "$1"; then
                # The stock name selects the applet.
                _cp=$1
            else
                [ ! -L "$1" ] || return 1
            fi ;;
    esac
    if [ -z "$_cp" ]; then
        _cp=$(readlink -f "$1") || return 1
        client_trusted "$_cp" || return 1
    fi
    [ -f "$_cp" ] && [ -x "$_cp" ] || return 1
    _ca=${2:-}
    if [ -z "$_ca" ] && [ "${_cp##*/}" != "${1##*/}" ]; then _ca=${1##*/}; fi
    [ "$(uptime_s)" -lt "$_client_until" ] || return 1
    client_help "$_cp" ${_ca:+"$_ca"} 2>/dev/null || return 1
    CLIENT="$_cp"; CLIENT_APPLET="$_ca"
}

client_select() {
    _client_now=$(uptime_s) || return 1
    [ "$_client_now" -lt 999999999 ] || return 1
    _client_until=$((_client_now + 3))
    if [ -n "$SUPPORT_UNTIL" ] && [ "$SUPPORT_UNTIL" -lt "$_client_until" ]; then _client_until=$SUPPORT_UNTIL; fi
    client_try "$(command -v dbclient)" && return 0
    client_try "$(command -v dropbearmulti)" dbclient && return 0
    # Fixed locations used by SSH kits. Never invoke a bare `dropbear` server.
    for _cd in /data/ /data/auto_ssh/ /data/ssh/ /data/etc/crontabs/ /data/etc/crontabs/dropbearmulti/; do
        client_try "${_cd}dbclient" && return 0
        client_try "${_cd}dropbearmulti" dbclient && return 0
    done
    return 1
}

# Ключ для dbclient → $AUTH_KEY. Приоритет — ключ ИЗ КОДА, стоячий $KEY — фолбэк; 1 = креда нет вовсе.
# ЗАЧЕМ функцией, а не строками в cmd_up: спрашивают ДВОЕ — открытие доступа и ПЕРЕПОДЪЁМ из
# сторожа. У второго нет ни `$SUPPORT_KEY_FILE` (то env одного вызова open-code), ни человека,
# который введёт код заново, — поэтому ключ из кода ищется и ПО ПУТИ ($CODEKEY), пока жива сессия.
auth_opt() {
    if [ -n "$SUPPORT_KEY_FILE" ] && [ -r "$SUPPORT_KEY_FILE" ]; then AUTH_KEY="$SUPPORT_KEY_FILE"; return 0; fi
    if [ -r "$CODEKEY" ]; then AUTH_KEY="$CODEKEY"; return 0; fi
    if [ -r "$KEY" ]; then AUTH_KEY="$KEY"; return 0; fi
    return 1
}

# Dropbear writes the allocated port only after SSH_MSG_REQUEST_SUCCESS for -R with port 0.
# A fixed port has no positive acknowledgement in its log. Restrict the receipt to this
# attempt, and bind the published port to the process identity so recovery cannot inherit it.
tunnel_spawn() {
    _tse="$1"; _tsn="$2"
    port=""; _tsi=0; _ts_error=tunnel-failed
    while [ "$_tsi" -lt "$_tsn" ] && support_time_left; do
        _tsl=$(( _tse - $(date +%s) ))
        [ "$_tsl" -gt 0 ] || return 1
        _tsi=$((_tsi+1))
        _ts_pid=; _ts_id=
        log "attempt $_tsi: request a reverse forward from $RELAY_IP:$RELAY_PORT"
        _ts_dir=$(mktemp -d /tmp/enodia-support-attempt.XXXXXX) || return 1
        if ! ( umask 077; set -C; printf '%s\n' "$_ts_dir" > "$ATTEMPT" ); then
            rmdir "$_ts_dir"
            return 1
        fi
        : > "$_ts_dir/go" || return 1
        # СРОК ДЕРЖИТ САМ ТУННЕЛЬ, А НЕ ТОЛЬКО СТОРОЖ (ревью шага 6d): `reap` зовёт тик сторожа, а после деактивации его cron-строки нет
        # — сессия не истекала бы до ребута при обещании «закроется сам». busybox `timeout -t` запускает программу В ТОМ ЖЕ pid (свой
        # сторож — дочерним процессом; замер BE7000 23.09.2026), поэтому пидфайл остаётся пидом dbclient.
        set -- -o ExitOnForwardFailure=yes -N -y -y -K 30 -i "$AUTH_KEY" -R 127.0.0.1:0:127.0.0.1:22 -p "$RELAY_PORT" -l "$RELAY_USER" "$RELAY_IP"
        set -- "$CLIENT" ${CLIENT_APPLET:+"$CLIENT_APPLET"} "$@"
        set -- timeout -t "$_tsl" "$@"
        rm -f "$PIDFILE" || return 1
        # Publish our own PID/start before exec. Removing go cancels a
        # wrapper that has not published yet. Neither path trusts the pidfile.
        daemon_exec_nofile start-stop-daemon -S -b -m -p "$PIDFILE" -x /bin/sh -- -c \
            'dir=$1; lib=$2; shift 2
             . "$lib" || exit 1
             start=$(proc_start_id "$$") && [ -n "$start" ] || exit 1
             printf "%s %s\n" "$$" "$start" > "$dir/ref.new" && mv -f "$dir/ref.new" "$dir/ref" || exit 1
             [ -f "$dir/go" ] || exit 1
             exec "$@" >> "$dir/receipt" 2>&1' sh "$_ts_dir" "$ENODIA_DIR/daemon-lib.sh" "$@"
        for _ts_poll in 1 2 3 4 5; do
            support_time_left || break
            sleep 1
            [ "$(date +%s)" -lt "$_tse" ] || break
            [ -s "$_ts_dir/ref" ] || continue
            read -r _ts_pid _ts_id < "$_ts_dir/ref" || break
            proc_ref_alive "$_ts_pid" "$_ts_id" || break
            port=$(sed -n 's/^[^ ]*: Allocated port \([1-9][0-9]\{0,4\}\) for remote forward to 127\.0\.0\.1:22$/\1/p' "$_ts_dir/receipt" 2>/dev/null | tail -n 1)
            [ -n "$port" ] && [ "$port" -le 65535 ] || continue
            if printf '%s %s %s %s %s %s\n' "$port" "$_tse" "$RELAY_IP" "$RELAY_PORT" "$_ts_pid" "$_ts_id" > "$ACTIVE.new" &&
                mv -f "$ACTIVE.new" "$ACTIVE"; then attempt_clear "$_ts_dir"; return $?; fi
            break
        done
        if [ "$_ts_poll" = 5 ] && proc_ref_alive "$_ts_pid" "$_ts_id"; then _ts_error=relay-timeout; fi
        attempt_stop || return 1
        log "attempt $_tsi ended without a confirmed reverse forward"
    done
    return 1
}

stop_ref() {
    proc_ref_alive "$1" "$2" || return 0
    kill -TERM "$1" 2>/dev/null
    _sr_until=$(( $(uptime_s) + 5 ))
    while proc_ref_alive "$1" "$2"; do
        support_time_left && [ "$(uptime_s)" -lt "$_sr_until" ] || return 1
        sleep 1
    done
}

attempt_clear() {
    if [ -d "$1" ]; then
        if [ -f "$1/receipt" ]; then cat "$1/receipt" >> "$LOG" 2>/dev/null; fi
        rm -f "$1/go" "$1/ref" "$1/ref.new" "$1/receipt" && rmdir "$1" || return 1
    fi
    rm -f "$ATTEMPT"
}

attempt_stop() {
    [ -e "$ATTEMPT" ] || [ -L "$ATTEMPT" ] || return 0
    _as_uid=$(id -u)
    [ ! -L "$ATTEMPT" ] && [ -f "$ATTEMPT" ] &&
        [ "$(stat -c '%u %a' "$ATTEMPT" 2>/dev/null)" = "$_as_uid 600" ] || return 1
    if [ ! -s "$ATTEMPT" ]; then rm -f "$ATTEMPT"; return $?; fi
    read -r _as_dir < "$ATTEMPT" || return 1
    case "$_as_dir" in /tmp/enodia-support-attempt.??????) ;; *) return 1 ;; esac
    if [ ! -e "$_as_dir" ] && [ ! -L "$_as_dir" ]; then rm -f "$ATTEMPT"; return $?; fi
    [ ! -L "$_as_dir" ] && [ -d "$_as_dir" ] &&
        [ "$(stat -c '%u %a' "$_as_dir" 2>/dev/null)" = "$_as_uid 700" ] || return 1
    rm -f "$_as_dir/go" || return 1
    if [ -s "$_as_dir/ref" ]; then
        read -r _as_pid _as_start < "$_as_dir/ref" || return 1
        stop_ref "$_as_pid" "$_as_start" || return 1
    fi
    attempt_clear "$_as_dir" && rm -f "$PIDFILE"
}

tunnel_stop() {
    if [ -s "$ACTIVE" ]; then
        read -r _st_port _st_exp _st_ip _st_relay_port _st_pid _st_start < "$ACTIVE" || return 1
        if [ -z "$_st_pid" ] && legacy_ref "$_st_ip" 2>/dev/null; then
            _st_pid=$_lg_pid; _st_start=$_lg_start
        fi
        stop_ref "$_st_pid" "$_st_start" || return 1
    fi
    attempt_stop || return 1
    rm -f "$PIDFILE"
}

support_close() {
    _sc_ip=; _sc_port=
    if [ -f "$CLOSING" ]; then
        read -r _sc_ip _sc_port _unused < "$CLOSING"
    else
        if [ -s "$ACTIVE" ]; then read -r _sc_unused _sc_unused _sc_ip _sc_port _sc_unused < "$ACTIVE"; fi
        if [ -z "$_sc_ip" ]; then
            # Loading fallback coordinates must not replace the target of an admitted up.
            _sc_relay=$(load_relay && printf '%s %s' "$RELAY_IP" "$RELAY_PORT")
            read -r _sc_ip _sc_port <<EOF
$_sc_relay
EOF
        fi
    fi
    printf '%s %s\n' "$_sc_ip" "$_sc_port" > "$CLOSING.new" && mv -f "$CLOSING.new" "$CLOSING" || return 1
    # Keep admission closed and retain the original relay across cleanup failures.
    tunnel_stop || return 1
    rm -f "$ACTIVE" || return 1
    if [ "$1" != keep-key ]; then rm -f "$CODEKEY" || return 1; fi
    guard_off "$_sc_ip" "$_sc_port" || return 1
    rm -f "$CLOSING"
}

cmd_up() {
    ttl="$1"; case "$ttl" in ''|*[!0-9]*) ttl=$TTL_DEF ;; esac
    [ "$ttl" -gt "$TTL_CAP" ] && ttl=$TTL_CAP
    [ "$ttl" -lt 60 ] && ttl=60

    load_relay || { echo '{"active":0,"error":"relay-unset"}'; return 1; }

    # Аутентификация ТОЛЬКО по ключу (dbclient без парольной auth) — владелец ответа один, auth_opt.
    auth_opt || {
        log "нет ключа из кода и нет $KEY — открыть доступ нечем"
        echo '{"active":0,"error":"no-credential"}'; return 1
    }

    # Сессии не случилось — ключу из кода жить незачем (тот же довод, что у `tunnel-failed` ниже).
    wan_up || {
        log "WAN мёртв — туннелю некуда идти"
        if [ ! -s "$ACTIVE" ] && [ ! -f "$CLOSING" ] && [ ! -e "$ATTEMPT" ]; then rm -f "$CODEKEY"; fi
        echo '{"active":0,"error":"wan-down"}'; return 1
    }

    : > "$LOG" 2>/dev/null || true
    if [ -f "$CLOSING" ] || [ -s "$ACTIVE" ] || [ -e "$ATTEMPT" ] || [ -f "$PIDFILE" ]; then
        support_close keep-key || { echo '{"error":"close-pending"}'; return 1; }
    fi
    # Keep cleanup coordinates even when installing the guard or publishing
    # ACTIVE fails partway through startup.
    printf '%s %s opening\n' "$RELAY_IP" "$RELAY_PORT" > "$CLOSING" || return 1
    if ! guard_on; then
        support_close down
        echo '{"active":0,"error":"guard-failed"}'; return 1
    fi

    expire=$(( $(date +%s) + ttl ))
    # Ключ из кода ОСТАВЛЯЕМ в $CODEKEY на время сессии (RAM, 0600), а не стираем сразу после
    # старта dbclient, как было. ЗАЧЕМ: соединение рвёт ЛЮБОЙ ct_flush (switch транспорта = два
    # подряд), а `dbclient -N` переподключаться не умеет — переподъём из сторожа без ключа
    # невозможен, и режим поддержки гас ровно на том действии, ради разбора которого его
    # открывали (замерено вживую 01.09.2026). Секрет живёт не дольше сессии: его сносит cmd_down
    # (в том числе по TTL из reap), а /tmp пуст после ребута.
    if ! tunnel_spawn "$expire" 3; then
        if ! support_close down; then echo '{"error":"close-pending"}'; return 1; fi
        log "туннель не поднялся за 3 попытки — см. лог выше"
        printf '{"active":0,"error":"%s","relay":"%s"}\n' "$_ts_error" "$RELAY_IP"
        return 1
    fi

    rm -f "$CLOSING" || return 1

    log "ДОСТУП ОТКРЫТ: порт $port, истекает через ${ttl}с. Заходить: ssh -J $RELAY_USER@$RELAY_IP -p $port root@127.0.0.1"
    cmd_status
}

# ПЕРЕПОДЪЁМ упавшего туннеля, пока сессия не истекла. Зовёт тик сторожа (через reap).
# ЗАЧЕМ. Доступ держится на ОДНОМ долгоживущем исходящем TCP, а его рвёт любой сброс conntrack:
# `transport.sh switch` зовёт ct_flush ДВАЖДЫ (down старого + up нового), и на BE7000 это
# `conntrack -F` — вся таблица. `dbclient -N` не переподключается вовсе, поэтому доступ гас
# ровно на том действии, ради разбора которого его открывали. Гард маршрута тут не спасает: он
# защищает МАРШРУТ (релей мимо маркировки), а рвётся СОЕДИНЕНИЕ — разные вопросы.
# Recovery keeps the consent deadline. The relay allocates a fresh port on each successful connection.
cmd_reup() {
    if [ -f "$CLOSING" ] || [ -e "$ATTEMPT" ]; then support_close down; return $?; fi
    [ -s "$ACTIVE" ] || return 0          # доступ не открыт — не наше дело (штатный no-op после ребута)
    read -r _rp _re _rip _rpt _rpid _rid < "$ACTIVE"
    case "$_re" in ''|*[!0-9]*) _re=0 ;; esac
    _rnow=$(date +%s)
    [ "$_rnow" -ge "$_re" ] && return 1   # TTL истёк — поднимать нечего, закрытие за reap
    # Координаты релея берём ИЗ ЗАПИСИ: доступ открыт к ТОМУ релею, а .support-relay мог с тех
    # пор поменяться (set-relay из панели). Записи нет полей — фолбэк на конфиг.
    load_relay >/dev/null 2>&1 || true    # ради RELAY_USER (и координат, если в записи их нет)
    [ -n "$RELAY_USER" ] || RELAY_USER=support
    if [ -n "$_rip" ] && [ -n "$_rpt" ]; then RELAY_IP="$_rip"; RELAY_PORT="$_rpt"; fi
    [ -n "$RELAY_IP" ] && [ -n "$RELAY_PORT" ] || { log "reup: координат релея нет ни в записи, ни в конфиге"; return 1; }
    if proc_ref_alive "$_rpid" "$_rid"; then
        # Туннель жив — переподнимать нечего, но ГАРД мог унести mark-core (он пересобирает mangle
        # OUTPUT целиком). Ставим молча и только когда правила действительно нет.
        guard_on; return $?
    fi
    if [ -z "$_rpid" ] && legacy_ref "$_rip" 2>/dev/null; then return 1; fi
    wan_up || { log "reup: туннель мёртв, но и WAN мёртв — жду следующего тика"; return 1; }
    auth_opt || { log "reup: туннель мёртв, а ключа для переподъёма нет (сессия открыта старым кодом?) — закрываю"; return 1; }
    client_select || { log 'reup: SSH client unavailable'; return 1; }
    guard_on || return 1
    if tunnel_spawn "$_re" 2; then
        log "reup: confirmed reverse forward on port $port"
        return 0
    fi
    if [ -e "$ATTEMPT" ]; then printf '%s %s\n' "$RELAY_IP" "$RELAY_PORT" > "$CLOSING"; fi
    log "reup: поднять не удалось — попробую на следующем тике (осталось $(( _re - _rnow ))с)"
    return 1
}

cmd_down() {
    if ! support_close down; then
        log "закрытие доступа не подтверждено — повторю очистку"
        echo '{"error":"close-pending"}'
        return 1
    fi
    log "доступ закрыт (туннель снят, guard убран)"
    echo '{"active":0}'
}

status_off() {
    _client_available=0
    if client_select; then _client_available=1; fi
    printf '{"active":0,"relay_set":%s,"need_cred":%s,"client_available":%s}\n' "$rset" "$ncred" "$_client_available"
}

cmd_status() {
    # ИСТЁКШУЮ СЕССИЮ ЗАКРЫВАЕМ И ЗДЕСЬ, а не только тиком сторожа (`reap`): после «Отключить VPN» сторожа нет, и ключ релея из кода,
    # запись и правило-гард лежали бы до ребута, а каждый опрос статуса форкал бы нас вечно (ревью шага 6d, круг 2). `reap` на
    # истёкшей записи — тот же `down`, идемпотентен; при живом стороже это тот же шаг на минуту раньше.
    # A pending close retries without reading the session record: `up` writes CLOSING before ACTIVE exists and a failed close
    # has already removed ACTIVE, so the read only printed «can't open» to stderr on every poll (the data CGI keeps stderr).
    if [ -f "$CLOSING" ] || { [ -e "$ATTEMPT" ] && [ ! -s "$ACTIVE" ]; }; then
        # Status can be polled while up runs. Only the cleanup takes admission.
        sh "$0" reap >/dev/null 2>&1
    elif [ -s "$ACTIVE" ]; then
        read -r _sp _se _sr < "$ACTIVE"
        case "$_se" in ''|*[!0-9]*) _se=0 ;; esac
        if [ "$(date +%s)" -ge "$_se" ]; then
            sh "$0" reap >/dev/null 2>&1
        fi
    fi
    # relay_set — настроен ли релей (панель гасит кнопку, если нет). need_cred — нужно ли поле
    # одноразового креда: есть стоячий ключ → 0 (просто кнопка), нет → 1 (per-session пароль).
    rset=0;  [ -s "$RELAY_CONF" ] && rset=1
    ncred=1; [ -r "$KEY" ] && ncred=0
    if [ -s "$ACTIVE" ]; then
        read -r port expire _gip _gpt _spid _sid < "$ACTIVE"
    fi
    case "$expire" in ''|*[!0-9]*) expire=0 ;; esac
    case "$port" in ''|*[!0-9]*) port=0 ;; esac
    left=$(( expire - $(date +%s) ))
    if [ -f "$CLOSING" ]; then
        read -r _unused _unused _phase 2>/dev/null < "$CLOSING"
        if [ "$_phase" = opening ]; then
            printf '{"active":0,"pending":1,"reconnecting":0,"relay_set":%s,"need_cred":%s}\n' "$rset" "$ncred"
        else
            printf '{"active":0,"closing":1,"relay_set":%s,"need_cred":%s}\n' "$rset" "$ncred"
        fi
    elif [ "$left" -gt 0 ] && proc_ref_alive "$_spid" "$_sid"; then
        printf '{"active":1,"port":%s,"expires_in":%s,"relay_set":%s,"need_cred":%s}\n' "$port" "$left" "$rset" "$ncred"
    elif [ "$left" -le 0 ] && proc_ref_alive "$_spid" "$_sid"; then
        printf '{"active":0,"closing":1,"relay_set":%s,"need_cred":%s}\n' "$rset" "$ncred"
    elif [ "$left" -gt 0 ] && auth_opt; then
        # The confirmed record has a process identity. Legacy records without it may predate any relay confirmation.
        reconnecting=0
        if [ -n "$_spid" ] && [ -n "$_sid" ]; then reconnecting=1; fi
        printf '{"active":0,"pending":1,"reconnecting":%s,"port":%s,"expires_in":%s,"relay_set":%s,"need_cred":%s}\n' "$reconnecting" "$port" "$left" "$rset" "$ncred"
    elif [ -e "$ATTEMPT" ] || { [ -z "$_spid" ] && legacy_ref "$_gip" 2>/dev/null; }; then
        printf '{"active":0,"closing":1,"relay_set":%s,"need_cred":%s}\n' "$rset" "$ncred"
    else
        status_off
    fi
}

# Сборка мусора: экспайр по времени ИЛИ мёртвый демон при живой записи → закрыть. Зовёт watchdog
# (cron */2 — DRY, не плодим демон). Плюс страховка на ребут: /tmp сброшен → ACTIVE нет → no-op.
cmd_reap() {
    if [ -f "$CLOSING" ] || [ -e "$ATTEMPT" ]; then cmd_down >/dev/null; return $?; fi
    [ -s "$ACTIVE" ] || return 0
    read -r _reap_port _reap_expire _reap_ip _reap_relay_port _reap_pid _reap_start < "$ACTIVE"
    case "$_reap_expire" in ''|*[!0-9]*) _reap_expire=0 ;; esac
    if [ "$(date +%s)" -lt "$_reap_expire" ]; then
        # Recovery checks the guard of a live tunnel and attempts to restart a dead one.
        # A failed restart preserves consent for the next tick while the key and TTL remain.
        _reap_rc=0
        cmd_reup >/dev/null 2>&1 || _reap_rc=$?
        if [ "$(date +%s)" -lt "$_reap_expire" ]; then
            if [ "$_reap_rc" != 0 ] && ! proc_ref_alive "$_reap_pid" "$_reap_start" && ! auth_opt; then
                log "reap: no key for an unconfirmed session; closing"
                cmd_down >/dev/null
            fi
            return 0
        fi
    fi
    log "reap: TTL истёк (порт $_reap_port) — закрываю доступ"
    cmd_down >/dev/null
}

cmd_set_relay() {
    _ip="$1"; _pt="$2"; _u="$3"
    echo "$_ip" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || { echo "IP должен быть литералом IPv4"; return 2; }
    case "$_pt" in ''|*[!0-9]*) echo "порт должен быть числом"; return 2 ;; esac
    mkdir -p "$ENODIA_STATE"
    printf '%s %s %s\n' "$_ip" "$_pt" "${_u:-support}" > "$RELAY_CONF"
    chmod 600 "$RELAY_CONF" 2>/dev/null
    echo "релей записан: $_ip:$_pt (${_u:-support})"
}

# --- open-code: провижн релея + подъём туннеля из «кода поддержки» --------------------
# Широкая сборка НЕ несёт ни координат релея, ни ключа (ничего серверного в билде/репе). Разработчик
# присылает ОДНУ base64-строку `BE7SUP2 IP PORT USER KEY_B64` (KEY_B64 = base64 сырых байт приватного
# dropbear-ключа = ПОСЛЕДНЕЕ поле, без пробелов). Тестер вставляет её в панель → сюда приходит base64
# ЧЕРЕЗ STDIN. Декодируем внешний base64, валидируем магию/IP/порт, пишем координаты (cmd_set_relay,
# .support-relay — НЕ секрет), декодируем ключ во временный $CODEKEY (RAM, 0600) и поднимаем туннель
# `dbclient -i` (cmd_up). The RAM key survives reconnects and is removed after verified shutdown.
# NB: почему КЛЮЧ, а не пароль — dbclient на стоке БЕЗ парольной auth (см. шапку АУТЕНТИФИКАЦИЯ). Ключ
# из кода БЬЁТ стоячий $KEY (cmd_up: $SUPPORT_KEY_FILE приоритетнее) — код работает ОДИНАКОВО на
# приватной и широкой сборке. Магия BE7SUP2 отбивает случайную/битую вставку.
cmd_open_code() {
    ttl="$1"
    _b64=$(cat 2>/dev/null | tr -d ' \t\r\n')
    [ -n "$_b64" ] || { echo '{"active":0,"error":"empty-code"}'; return 1; }
    _dec=$(printf '%s' "$_b64" | base64 -d 2>/dev/null | tr -d '\r')
    [ -n "$_dec" ] || { log "open-code: base64 не декодируется"; echo '{"active":0,"error":"bad-code"}'; return 1; }
    read -r _magic _ip _port _user _keyb64 <<EOF
$_dec
EOF
    [ "$_magic" = "BE7SUP2" ] || { log "open-code: неверная магия кода"; echo '{"active":0,"error":"bad-code"}'; return 1; }
    echo "$_ip" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || { log "open-code: IP '$_ip' не литерал"; echo '{"active":0,"error":"bad-code"}'; return 1; }
    case "$_port" in ''|*[!0-9]*) log "open-code: порт '$_port' не число"; echo '{"active":0,"error":"bad-code"}'; return 1 ;; esac
    [ -n "$_user" ] || _user=support
    [ -n "$_keyb64" ] || { log "open-code: нет ключа в коде"; echo '{"active":0,"error":"bad-code"}'; return 1; }
    # Приватный ключ из кода → временный файл (RAM, 0600). umask 077 на случай гонки создания.
    ( umask 077; printf '%s' "$_keyb64" | base64 -d > "$CODEKEY" 2>/dev/null )
    [ -s "$CODEKEY" ] || { rm -f "$CODEKEY" 2>/dev/null; log "open-code: ключ из кода не декодируется"; echo '{"active":0,"error":"bad-code"}'; return 1; }
    chmod 600 "$CODEKEY" 2>/dev/null
    cmd_set_relay "$_ip" "$_port" "$_user" >/dev/null 2>&1 || { rm -f "$CODEKEY" 2>/dev/null; echo '{"active":0,"error":"bad-relay"}'; return 1; }
    SUPPORT_KEY_FILE="$CODEKEY"   # локальная — cmd_up возьмёт ключ из кода приоритетно
    cmd_up "$ttl"
}

# Recovery reads ACTIVE only after admission. Holding the claim through spawn
# and confirmed exit makes down the last writer even for an in-flight recovery.
case "$1" in
    up|down|reap|reup|set-relay|open-code)
        _sl_wait=20
        case "$1" in reap|reup) _sl_wait=0; SUPPORT_UNTIL=$(( $(uptime_s) + 6 )) ;; esac
        daemon_command_claim "$SUPPORT_LOCK" "$_sl_wait" || { echo '{"error":"busy"}'; exit 1; } ;;
esac
case "$1" in
    up|open-code)
        client_select || { echo '{"active":0,"error":"no-ssh-client"}'; exit 1; } ;;
esac
case "$1" in
    up)        cmd_up "$2" ;;
    down)      cmd_down ;;
    status)    cmd_status ;;
    reap)      cmd_reap ;;
    reup)      cmd_reup ;;   # переподнять упавший туннель, пока сессия не истекла (зовёт reap из сторожа)
    set-relay) cmd_set_relay "$2" "$3" "$4" ;;
    open-code) cmd_open_code "$2" ;;   # base64-код поддержки на STDIN
    *) echo "usage: $0 up [ttl]|down|status|reap|reup|set-relay IP PORT [USER]|open-code [ttl] (base64<stdin)"; exit 2 ;;
esac
