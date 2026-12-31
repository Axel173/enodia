#!/bin/sh
# daemon-lib.sh — ЕДИНСТВЕННЫЙ владелец ОЖИДАНИЯ СТАРТА ДЕМОНА (несущие, слоты, служебный socks).
#
# ЗАЧЕМ. Все плагины несущих поднимали демон и ждали готовности ФИКСИРОВАННЫМ сроком —
# `while [ $i -lt 8 ]` вокруг netstat. Восемь секунд подобраны под флеш роутера (1.4 ГБ/с) и
# ЗАВЕДОМО малы для внешнего накопителя: замер на живом роутере тестера (BE7000, 01.09.2026) —
# 448 КБ/с холодного чтения, бинарь xray весит 8.1 МБ ⇒ ОДНО ТОЛЬКО ЧТЕНИЕ 18 СЕКУНД. Демон при
# этом жив и исправен, а мы объявляли его мёртвым, убивали и уходили на резерв. Со стороны тестера
# это выглядело как «xray отваливается через 1–5 суток, лечит только переустановка»: переустановка
# ПЕРЕЗАПИСЫВАЕТ файл и тем самым греет кэш, вытеснение кэша возвращает холодное чтение.
# Разбор целиком — в заметках разработки (разбор xray, 01.09.2026).
#
# ПРАВИЛО, которое здесь живёт: СТАРТ НЕ МЕРЯЕТСЯ СЕКУНДОМЕРОМ, судим по ПРОЦЕССУ.
#   * процесс УМЕР ⇒ ждать нечего, отказ НЕМЕДЛЕННО (прежний код честно выжидал все 8 с за трупом);
#   * процесс ЖИВ  ⇒ он ГРУЗИТСЯ (или, как hysteria, договаривается с сервером) — ждём до потолка;
#   * потолок — от НОСИТЕЛЯ бинаря: флеш = прежний срок плагина БАЙТ-В-БАЙТ, накопитель = 60 с.
# Потолок нужен и при живом процессе: демон может остаться жив и никогда не забиндить порт
# (чужой держатель, зависший хендшейк), а тик сторожа не имеет права висеть вечно.
#
# И ОТДЕЛЬНО — ОТКАЗ ОБЯЗАН РАЗЛИЧАТЬ «умер» и «жив, но не готов» ($DAEMON_WAIT_WHY). Строка
# «xray не слушает 10808» с пустым логом читается человеком как поломка xray, хотя правда в том,
# что мы не дождались чтения бинаря — и лог пуст ровно потому, что демону ещё нечего было сказать.
#
# КОНТРАКТ ВЫЗЫВАЮЩЕГО: store-lib.sh (`bin_on_store`) — только ради выбора потолка. Нет его (или
# бинарь резидентен) ⇒ носитель считаем флешем, то есть прежний срок и прежнее поведение.
# Спрашиваем именно `bin_on_store`, а НЕ `bin_where`: в раскладке «всё на накопителе» каталог
# бинарей и есть накопитель, и bin_where отвечает «router» про файл на флешке (замер на железе
# 01.09.2026 — потолок тогда не поднимался как раз там, где он нужнее всего).

# Потолок для бинаря НА НАКОПИТЕЛЕ. 60 с = 18 с чтения xray на замеренных 448 КБ/с с запасом на
# вдвое худший носитель; выше поднимать нельзя — тик watchdog ходит раз в 2 минуты и не должен
# перекрываться сам с собой.
DAEMON_WAIT_STORE=${DAEMON_WAIT_STORE:-60}
# Сколько ждём САМ ПИДФАЙЛ. start-stop-daemon -m пишет его в родителе сразу после fork, но
# «пидфайл пуст» и «процесс умер» — РАЗНЫЕ вещи: пустой = ещё не записан (иначе первая же итерация
# читала бы пустоту и объявляла смерть, хотя демон только что стартовал).
DAEMON_PID_GRACE=${DAEMON_PID_GRACE:-3}
# Почему не дождались — заполняет _daemon_wait, читают плагины в строке отказа.
DAEMON_WAIT_WHY=''

# Raise only the child's limits. Prefer a soft-only change when the hard
# limit already has headroom. A refused raise must never prevent startup.
DAEMON_NOFILE=${DAEMON_NOFILE:-16384}
daemon_raise_nofile() {
    local _dn_target _dn_soft _dn_hard _dn_n
    _dn_target=${1:-$DAEMON_NOFILE}
    case "$_dn_target" in ''|*[!0-9]*) return 0 ;; esac
    _dn_soft=$(ulimit -Sn) || return 0
    case "$_dn_soft" in unlimited|''|*[!0-9]*) return 0 ;; esac
    [ "$_dn_soft" -lt "$_dn_target" ] 2>/dev/null || return 0
    _dn_hard=$(ulimit -Hn) || return 0
    set -- "$_dn_target"
    [ "$_dn_target" -le 8192 ] || set -- "$@" 8192
    [ "$_dn_target" -le 4096 ] || set -- "$@" 4096
    for _dn_n do
        [ "$_dn_n" -gt "$_dn_soft" ] || break
        if [ "$_dn_hard" = unlimited ] || [ "$_dn_n" -le "$_dn_hard" ]; then
            ulimit -Sn "$_dn_n" 2>/dev/null && return 0
        else
            ulimit -n "$_dn_n" 2>/dev/null && return 0
        fi
    done
    return 0
}
# Detached daemons have their own lifetime. Inherited marks would keep an
# abandoned switch lock live or let a daemon report into its caller's update,
# and inherited fd 5 would pin .mod-selection.lock/lease after a killed CGI.
# The watchdog's probe log on fd 3 also belongs to the caller.
daemon_exec_nofile() (
    exec 3>&- 5>&-
    unset ENODIA_SWITCH_HOLDER ENODIA_UPD_PROG ENODIA_GO_MAIN_TRANSPORT ENODIA_GO_RETURN_PROBE IP_PROBE_LOG_FD
    daemon_raise_nofile
    "$@"
)

# Without start-stop-daemon, fork the script inside the detached environment
# so the optional pidfile still names the script itself.
daemon_fork_sh() {   # <pidfile or empty> <arguments to sh>
    daemon_exec_nofile _daemon_fork_sh "$@"
}
_daemon_fork_sh() {
    _dfs_pidfile=$1
    shift
    sh "$@" </dev/null >/dev/null 2>&1 &
    [ -z "$_dfs_pidfile" ] || printf '%s\n' "$!" > "$_dfs_pidfile"
}

# Сколько ждать ЭТОГО демона: на флеше — срок вызывающего, на накопителе — не меньше потолка.
daemon_wait_secs() {   # $1 = имя бинаря ; $2 = срок для флеша ; -> секунды
    _dws=${2:-8}
    if daemon_on_store "$1" && [ "$_dws" -lt "$DAEMON_WAIT_STORE" ]; then _dws=$DAEMON_WAIT_STORE; fi
    printf '%s' "$_dws"
}

# «Бинарь на съёмном носителе?» — ответ ЧУЖОЙ (store-lib.sh), мы лишь переживаем его отсутствие:
# старая установка без библиотеки ⇒ считаем, что на флеше, и работаем прежним сроком.
daemon_on_store() {   # $1 = имя бинаря
    command -v bin_on_store >/dev/null 2>&1 || return 1
    bin_on_store "$1"
}

# Носитель бинаря СЛОВАМИ — для строки отказа и для диага: ответы владельца («да/нет», «store/
# router») машинные, а в лог панели уходит человеческий. Про НОСИТЕЛЬ спрашиваем первым — он и
# есть причина долгого старта; bin_where остаётся лишь чтобы отличить «нет бинаря вовсе».
# БИБЛИОТЕКИ НЕТ — МОЛЧИМ, а не отвечаем «не найден»: отсутствие store-lib.sh (частичный
# apply-scripts) и отсутствие самого бинаря — РАЗНЫЕ вещи, а строка уходит человеку в лог
# панели. «xray не найден» про живой, работающий бинарь отправляет чинить то, что цело.
daemon_where_ru() {   # $1 = имя бинаря
    if daemon_on_store "$1"; then printf 'на накопителе'; return 0; fi
    command -v bin_where >/dev/null 2>&1 || { printf 'носитель неизвестен'; return 0; }
    case "$(bin_where "$1" 2>/dev/null)" in
        '') printf 'не найден' ;;
        *)  printf 'на флеше роутера' ;;
    esac
}

# Пробы готовности. Пробел в шаблоне порта ОБЯЗАТЕЛЕН: без него "10832" матчит и "108320"
# (чужой порт) — грабля, уже оплаченная в slot-tun-lib.sh.
# ЖИВ ЛИ ПРОЦЕСС — И ТОТ ЛИ ЭТО (`pid_runs <pid> <ERE примет argv>`). pid переиспользуется: пидфайл сироты (ребут, OOM, `kill -9`
# посреди операции) указывает на ЧУЖОЙ живой процесс, и «идёт» висело бы, пока тот жив, — а кнопки заперты (ревью шага 6c, круги
# 2–3). Примета — имя нашего скрипта в argv; NUL → пробел ОБЯЗАТЕЛЕН: grep по сырому cmdline на busybox BE7000 не совпадает (замер).
# Спрашивают трое — движок компонентов (`busy` и лок), его CLI-двойник proto-install.sh и апдейтер (обновление и откат): ответ один,
# иначе `busy` пускал бы кнопку, а движок отказывал бы «уже выполняется» (круг 3). Без библиотеки у потребителей шим — прежнее «жив».
pid_runs() { [ -n "$1" ] && [ -r "/proc/$1/cmdline" ] && tr '\000' ' ' 2>/dev/null < "/proc/$1/cmdline" | grep -qE "$2"; }

# Alive check by pidfile (empty or unreadable pidfile = not alive; busybox `kill -0 ""` returns 0).
proc_alive() { _pa_p=; { IFS= read -r _pa_p < "$1" || :; } 2>/dev/null; case "$_pa_p" in *[!0-9]*) _pa_p=$(tr -d ' \r\n' 2>/dev/null < "$1") ;; esac; [ -n "$_pa_p" ] && kill -0 "$_pa_p" 2>/dev/null; }

# A normal one-line flag needs no external command. Any second line,
# including an empty or unterminated one, calls for reading the whole file.
dl_read_state_word() {
    DL_STATE_WORD=; _dlw_tail=
    [ -r "$1" ] || return 0
    {
        IFS= read -r DL_STATE_WORD || :
        if IFS= read -r _dlw_tail || [ -n "$_dlw_tail" ]; then _dlw_tail=' '; fi
    } 2>/dev/null < "$1" || :
    case "$DL_STATE_WORD$_dlw_tail" in
        *[[:space:]]*) DL_STATE_WORD=$(tr -d ' \t\r\n' 2>/dev/null < "$1") || : ;;
    esac
}

# Guard for slot-* verbs when slot-tun-lib.sh is absent (caller sets SLOT_TAG or passes $1).
slot_lib_ok() {
    [ -z "${SLOT_LIB_MISSING:-}" ] && return 0
    echo "[${1:-${SLOT_TAG:-slot}}] слот-слой недоступен: нет $ENODIA_DIR/slot-tun-lib.sh — обновите скрипты" >&2
    return 1
}

# PIDs of the amneziawg-go daemon serving exactly interface $1 (awg0 | awgN | awgs0).
# Multiple instances run side by side, so killall/pidof is forbidden; C115: busybox grep reads each NUL-separated arg as
# its own line, so prefilter by binary name first and verify the exact "<bin> <iface> " boundary after tr '\0' ' '.
awg_daemon_pids() {   # $1 = iface
    [ -n "$1" ] || return 0
    for _adp_f in $(grep -El '[a]mneziawg-go|[a]mnezia-wg|[w]ireguard-go' /proc/[0-9]*/cmdline 2>/dev/null); do   # argv0: prefilter by binary name, exact iface match follows after tr (C115)
        case " $(tr '\0' ' ' 2>/dev/null < "$_adp_f") " in
            *"/amneziawg-go $1 "*|*" amneziawg-go $1 "*|*"/amnezia-wg $1 "*|*" amnezia-wg $1 "*|*"/wireguard-go $1 "*|*" wireguard-go $1 "*)
                _adp_p=${_adp_f#/proc/}; echo "${_adp_p%/cmdline}" ;;
        esac
    done
}

# Preserve the caller's candidate order after the favourites recorded by the router.
server_candidates() {
    _dsc_kind=$1; shift
    _dsc_rank=
    if [ -s "$ENODIA_STATE/.srv-ranking" ] && [ -f "$ENODIA_DIR/server-ranking.sh" ]; then
        _dsc_rank=$(sh "$ENODIA_DIR/server-ranking.sh" reserve "$_dsc_kind" 2>/dev/null)
    fi
    if [ -z "$_dsc_rank" ] && { [ ! -s "$ENODIA_STATE/.server-favs" ] || [ ! -f "$ENODIA_DIR/server-favs.sh" ]; }; then printf '%s\n' "$@"; return; fi
    {
        [ -z "$_dsc_rank" ] || printf '%s\n' "$_dsc_rank"
        [ ! -f "$ENODIA_DIR/server-favs.sh" ] || sh "$ENODIA_DIR/server-favs.sh" list
        printf '%s\n' --
        printf '%s\n' "$@"
    } | awk -v kind="$_dsc_kind/" '
        $0 == "--" { paths=1; next }
        !paths { if (index($0,kind)==1) fav[++f]=$0; next }
        {
            path[++n]=$0; key=$0; sub(/^.*\//,"",key); sub(/\.[^.]+$/,"",key)
            pos[kind key]=n
        }
        END {
            for (i=1; i<=f; i++) if (fav[i] in pos) { j=pos[fav[i]]; if(!used[j]++) print path[j] }
            for (i=1; i<=n; i++) if (!(i in used)) print path[i]
        }'
}

# Serialize main intent changes with exit replay and firewall repair.
SETTLE_LOCK=${SETTLE_LOCK:-/tmp/enodia-vpnoff-settle.lock}
settle_lock_take() {
    _stw=0
    while ! (
        # Older libraries can create exclusively, but cannot safely reap.
        if command -v lbl_take_guard >/dev/null 2>&1; then
            lbl_take_guard "$SETTLE_LOCK"
            if [ -f "$SETTLE_LOCK" ]; then
                _sth=
                read -r _sth < "$SETTLE_LOCK" || :
                case "$_sth" in
                    ''|*[!0-9]*) [ "$_stw" -ge 2 ] || exit 1 ;;
                    *) if pid_runs "$_sth" '(vpn-toggle|mark-core|uninstall|road)\.sh|cgi-bin/backup'; then exit 1; fi ;;
                esac
                rm -f "$SETTLE_LOCK" || exit 1
            fi
        fi
        set -C; echo $$ > "$SETTLE_LOCK"
    ) 2>/dev/null; do
        [ "$_stw" -lt "${1:-60}" ] || return 1
        sleep 1; _stw=$((_stw + 1))
    done
}
settle_lock_drop() { [ "$(cat "$SETTLE_LOCK" 2>/dev/null)" = "$$" ] && rm -f "$SETTLE_LOCK" 2>/dev/null; return 0; }

# ИДЁТ ЛИ РАБОТА СПИСКОВ ИЛИ ГЕО — процессы движка списков, гео и iplist в ЛЮБОЙ фазе. Не по локам: фоновое применение списков
# (heal replay после установки, кнопка панели, cron) идёт ПО КАТЕГОРИЯМ и между ними лок отпускает, а держит ПУТИ, полученные на
# старте. Спрашивает смена раскладки (usb-offload.sh cmd_mode): процесс со старыми путями после переезда дописывал на флеш (замер
# BE7000 30.09.2026: двойник `enodia-state/lists/{adblock,ipblock}/blob`). Один проход по /proc: NUL → перевод строки, и элемент argv
# сверяем ЦЕЛИКОМ с путём скрипта В НАШЕМ каталоге кода (-xF: путь — не регулярка): чужие копии движка — не наша работа (у стендов их
# гоняет соседняя песочница, и смена раскладки ждала бы чужого до отказа), а запускают наши ровно по `$ENODIA_DIR/<скрипт>`.
# СПЕРВА СНИМАЕМ, ПОТОМ СВЕРЯЕМ — не одной трубой: grep в ней стартует раньше, чем cat дочитает /proc, а в его argv (`-e <путь>`) —
# ровно искомая строка, и под нагрузкой проверка находила САМУ СЕБЯ (стенд смены раскладки отказывал «идёт сборка», которой нет).
lists_work_alive() {
    _lwa=$(cat /proc/[0-9]*/cmdline 2>/dev/null | tr '\000' '\n')
    printf '%s\n' "$_lwa" | grep -qxF -e "$ENODIA_DIR/lists-update.sh" -e "$ENODIA_DIR/geo.sh" -e "$ENODIA_DIR/iplist-update.sh"
}

# ЖИВА ЛИ РАБОТА, НАЧАТАЯ ДЕРЖАТЕЛЕМ switching-ЛОКА <пид> — даже если сам держатель уже мёртв. Спрашивают те, кто судит лок с пидом
# (сторож — switch_lock_held, панель — cgi hold_switch): CGI под своим локом ведёт смену ПОТОМКАМИ (оркестратор, плагин напрямую —
# set_xray_server, save_config_raw, — `transport.sh dns`), а закрытую вкладку uhttpd бьёт SIGKILL только у CGI. Лок оставался с
# мёртвым пидом при ЖИВОЙ смене: сторож снимал его и вёл лестницу поверх неё, вторая вкладка забирала «ничей» лок (ревью с.96,
# круги 2–3). Не по именам скриптов — список имён отставал от вызовов дважды подряд, — а по МЕТКЕ в окружении: держатель экспортирует
# ENODIA_SWITCH_HOLDER=<свой пид> (switch_holder_mark), её наследует любой потомок. Снимок /proc/*/environ — сперва, сверка — потом.
switch_holder_mark() { ENODIA_SWITCH_HOLDER=$$; export ENODIA_SWITCH_HOLDER; }
# Работа держателя — наш СКРИПТ (`$ENODIA_DIR/<имя>.sh` в argv: оркестратор, плагин, switch-vpn), а не демон, которого он запустил:
# xray и hev наследуют окружение и живут сутками — по ним лок держался бы вечно. Кандидатов даёт один `grep -l` (подстрока), точная
# метка и argv сверяются у каждого.
switch_work_alive() {   # $1 — пид держателя из лока
    case "$1" in ''|*[!0-9]*) return 1 ;; esac
    for _swf in $(grep -l "ENODIA_SWITCH_HOLDER=$1" /proc/[0-9]*/environ 2>/dev/null); do
        tr '\000' '\n' 2>/dev/null < "$_swf" | grep -qxF "ENODIA_SWITCH_HOLDER=$1" || continue
        _swp=${_swf#/proc/}; _swp=${_swp%/environ}
        tr '\000' '\n' 2>/dev/null < "${_swf%/environ}/cmdline" | awk -v d="$ENODIA_DIR/" -v self="$1" -v pid="$_swp" \
            '(substr($0, 1, length(d)) == d && substr($0, length($0) - 2) == ".sh") || (pid != self && substr($0, 1, length(d)) == d && substr($0, length($0) - 14) == "/cgi-bin/action") { f = 1 } END { exit f ? 0 : 1 }' && return 0
    done
    return 1
}
# СНЯТЬ МЁРТВЫЙ switching-ЛОК — ТОЛЬКО если в нём всё ещё ТО, что увидел вызывающий (пид мёртвого держателя или пустое у лока без
# пида). Снимают двое — сторож (протухший лок) и cgi hold_switch (вкладку убили посреди смены), — и голая пара «сверка → rm» давала
# щель: вторая сторона успевала снять тот же мёртвый лок и положить СВОЙ, а первая следом сносила уже живой (хвост ревью с.96 —
# микросекунды, но тогда две смены идут разом). Сверка и rm — под мьютексом-каталогом (mkdir атомарен), свой лок вызывающий кладёт
# потом сам (`set -C`): чужой, положенный после нашей сверки, не совпадёт с увиденным и уцелеет. Мьютекс, брошенный убитым в
# этой щели, старше 10 с — снимаем. Код 0 — лока с увиденным больше нет (сняли мы или кто-то раньше), 1 — мьютекс занят прямо сейчас.
# Лок БЕЗ пида (пустой: switch-vpn, transport.sh, установка) по содержимому неотличим от СВЕЖЕГО пустого — его сторож признаёт
# протухшим по возрасту и передаёт вторым аргументом увиденный mtime: совпали оба — тот же файл.
switch_lock_reap() {   # $1 — содержимое лока, по которому вызывающий признал его мёртвым; $2 — его mtime (`date -r`), опц.
    _srl=${SWITCH_LOCK:-/tmp/enodia-switching.lock}
    if ! mkdir "$_srl.reap" 2>/dev/null; then
        # Возраст — `date -r`, как mtime лока ниже: `stat` есть не в каждой сборке busybox, а без него брошенный мьютекс жил бы
        # вечно — и сторож (`|| exit 0`) молчал бы до ребута (ревью с.97).
        _srm=$(date -r "$_srl.reap" +%s 2>/dev/null)
        case "$_srm" in ''|*[!0-9]*) return 1 ;; esac
        [ $(( $(date +%s) - _srm )) -gt 10 ] || return 1   # clock-raw: брошенный мьютекс живёт микросекунды — скачок часов лишь снимет его раньше
        rmdir "$_srl.reap" 2>/dev/null; mkdir "$_srl.reap" 2>/dev/null || return 1
    fi
    if [ "$(cat "$_srl" 2>/dev/null | tr -d ' \r\n')" = "$1" ] && { [ -z "$2" ] || [ "$(date -r "$_srl" +%s 2>/dev/null)" = "$2" ]; }; then
        rm -f "$_srl" 2>/dev/null
    fi
    rmdir "$_srl.reap" 2>/dev/null
    return 0
}

# КТО СЕЙЧАС ВЕДЁТ НЕСУЩУЮ — ТИК СТОРОЖА И ПРОГОН HEAL (бутовый или переигрыш). Тот же вопрос «жив ли держатель», что и у старта демона, поэтому здесь.
# Спрашивают те, кто сам меняет то, на что они смотрят: перенос бинарей (usb-offload.sh::move_hold) и «Отключить VPN»
# (vpn-toggle.sh, доводчик выключения). Держатель — ЖИВОЙ процесс под своим локом, а не файл: лок переживает `kill -9`, а номер
# процесса переиспользуется (сверяем cmdline — C115). Пути — литералы владельцев (watchdog.sh LOCK/WD_PID, heal.sh HEAL_LOCK);
# стенды подменяют их окружением.
DL_WD_LOCK=${ENODIA_WD_LOCK:-/tmp/enodia-watchdog.lock}
DL_WD_PID=${ENODIA_WD_PID:-/tmp/enodia-watchdog.pid}
DL_HEAL_LOCK=${ENODIA_HEAL_LOCK:-/tmp/enodia-heal.lock}
wd_tick_alive() {
    [ -e "$DL_WD_LOCK" ] || return 1
    _wta=$(cat "$DL_WD_PID" 2>/dev/null | tr -cd '0-9')
    pid_runs "$_wta" 'watchdog\.sh'
}
probe_time_left() {   # absolute monotonic deadline; seconds remaining in _ptleft
    _ptleft=$(($1 - $(uptime_s)))
    [ "$_ptleft" -gt 0 ]
}
# Лок heal — «<pid> …» пока бежит и «done …» после; «done» и труп — не держатель.
# …И ПЕРЕИГРЫШ (`heal.sh replay`) — ТОЖЕ ПРОГОН HEAL: он поднимает несущую, выходы и маркировку тем же порядком, но бутового лока
# не пишет (лок = «в эту загрузку отработал»), и доводчик «Отключить VPN» его не видел (ревью ветки, круг 2). Свой пид он кладёт
# в DL_REPLAY_PID.
DL_REPLAY_PID=${ENODIA_REPLAY_PID:-/tmp/enodia-heal-replay.pid}
heal_boot_alive() {
    _hla=$(cat "$DL_HEAL_LOCK" 2>/dev/null | tr -d '\r'); _hla=${_hla%% *}
    case "$_hla" in ''|*[!0-9]*) return 1 ;; esac
    pid_runs "$_hla" 'heal\.sh'
}
heal_alive() {   # optional boot parent waiting for its recovery child
    heal_boot_alive && [ "$_hla" != "${1:-}" ] && return 0
    _hlr=$(cat "$DL_REPLAY_PID" 2>/dev/null | tr -cd '0-9')
    pid_runs "$_hlr" 'heal\.sh'
}
# The carrier is being driven by a watchdog tick or a heal run — both drive it WITHOUT the switching lock (the reserve sweep runs inside
# the plugin for minutes), so «nobody holds the lock» does not mean «nobody touches the carrier».
carrier_busy() { wd_tick_alive || heal_alive "${_sh_boot_parent:-}"; }
probe_carrier_busy() { [ -e "${SWITCH_LOCK:-/tmp/enodia-switching.lock}" ] || carrier_busy; }
# TAKE THE SWITCHING LOCK WITH OUR OWN PID once nobody drives the carrier (packages.sh::cmd_restart). Same order as the binary move
# (usb-offload.sh::move_hold, reasons there): wait until there is no tick, no heal run and no foreign switch (the lock is there), then
# take the lock exclusively (noclobber), and ask about the tick once more after a pause — the gap between its gate and its pid write.
# Unlike the move's lock, OUR PID IS INSIDE: cgi `hold_switch` waits for a live holder (a manual switch in the middle would otherwise
# run alongside, and whichever `up` finished last would overwrite the other's choice), and the watchdog drops a killed holder's lock at
# once (watchdog.sh::switch_lock_held). A dead holder's lock is reaped by its owner (switch_lock_reap). The mark goes to our children:
# the work is done by them (switch_work_alive). Code 0 — the lock is ours (DL_HOLD_MINE=1), 1 — not within $2 s.
mod_sweep_busy() {
    _dsb_boot=${ENODIA_BOOT:-/data/usr/app/enodia-boot}
    [ -f "$_dsb_boot/.mod-recovery" ] && sh "$_dsb_boot/mod-recover.sh" fence
}
switch_hold() {   # lock path, wait seconds, [poll gap], [verified boot parent]
    local _sh_boot_parent="${4:-}"
    _shw=0; DL_HOLD_MINE=0
    while :; do
        mod_sweep_busy && return 1
        _shp=$(cat "$1" 2>/dev/null | tr -d ' \r\n')
        case "$_shp" in ''|*[!0-9]*) ;; *) [ -d "/proc/$_shp" ] || switch_work_alive "$_shp" || ( SWITCH_LOCK=$1; switch_lock_reap "$_shp" ) ;; esac
        if ! carrier_busy && ( set -C; echo $$ > "$1" ) 2>/dev/null; then
            DL_HOLD_MINE=1
            sleep "${3:-1}"
            while carrier_busy && [ "$_shw" -lt "$2" ]; do sleep 1; _shw=$((_shw + 1)); done
            carrier_busy || { switch_holder_mark; return 0; }
            rm -f "$1" 2>/dev/null; DL_HOLD_MINE=0
        fi
        [ "$_shw" -ge "$2" ] && return 1
        sleep 1; _shw=$((_shw + 1))
    done
}
# A setter may run directly or under a panel worker. Only the process
# that acquired a new lease may release it on exit.
switch_inherit_or_hold() {
    DL_SWITCH_LOCK=${SWITCH_LOCK:-/tmp/enodia-switching.lock}
    DL_HOLD_MINE=0
    if [ -n "$ENODIA_SWITCH_HOLDER" ] && [ "$(cat "$DL_SWITCH_LOCK" 2>/dev/null)" = "$ENODIA_SWITCH_HOLDER" ]; then return 0; fi
    switch_hold "$DL_SWITCH_LOCK" 0 0
}
# СМЕНА РАСКЛАДКИ (`usb-offload.sh mode`) ИДЁТ? Пидфайл один у обоих, кто её запускает отцепленно, — CGI `store_mode` и мастер
# `enodia.py`. Судим по argv ЖИВОГО процесса, а не по файлу и не по голому `/proc/<pid>`: пидфайл в /tmp переживает убитый движок,
# номер переиспользуется, а у ответа есть потребитель, которому ложное «идёт» дорого, — гейт входа (totp.sh) на это время вместо
# формы входа говорит «панель переезжает». Шаблон — без пробела после `mode`: переезд кончается `exec` в `mode-drop-*`.
DL_MODE_PID=${ENODIA_MODE_PID:-/tmp/enodia-store-mode.pid}
store_mode_alive() {
    _sma=$(cat "$DL_MODE_PID" 2>/dev/null | tr -cd '0-9')
    pid_runs "$_sma" 'usb-offload\.sh.* mode'
}
# ИДЁТ УСТАНОВКА КОДА (pkg-install.sh: обновление, откат, установка с ПК)? Лок-каталог держит сам установщик на ВСЁ время прогона
# (ревью ветки pkg-update, круг 1): две установки разом рвали друг другу снимок отката, а смена раскладки посреди установки
# сносила каталог, в который та писала, — и на флеше вырастала вторая, пустая система. Держатель — по argv живого процесса.
DL_PKG_LOCK=${ENODIA_PKG_INST_LOCK:-/tmp/enodia-pkg-install.lock}
pkg_install_alive() {
    _pia=$(cat "$DL_PKG_LOCK/pid" 2>/dev/null | tr -cd '0-9')
    pid_runs "$_pia" 'pkg-install\.sh'
}
# ИДЁТ СНЯТИЕ СИСТЕМЫ (`uninstall.sh deactivate|purge`)? Пидфайл пишет CGI (`spawn_bg`) и сам uninstall.sh первым шагом — у снятия с
# ПК пидфайла иначе не было. Установка кода посреди purge пересоздавала снесённые каталоги и возвращала cron: половина дерева кода
# на «стоковом» роутере (ревью ветки pkg-update, круг 2). Шаблон — со СНЯТИЕМ в argv: `plan` и `cron-restore` короткоживущие.
DL_UNINST_PID=${ENODIA_UNINST_PID:-/tmp/enodia-uninstall.pid}
uninstall_alive() {
    _ual=$(cat "$DL_UNINST_PID" 2>/dev/null | tr -cd '0-9')
    pid_runs "$_ual" 'uninstall\.sh (deactivate|purge)'
}

# «ОТКЛЮЧИТЬ VPN» — ВОЛЯ ЧЕЛОВЕКА, И НЕСУЩУЮ ПРИ НЕЙ НЕ БЕРЁТ НИКТО. Флаг `.vpn-off` читают в начале сторож, heal и оркестратор, но
# автоматика, уже прошедшая свою проверку, досчитывала до живого сервера и поднимала несущую ПОСЛЕ `vpn-toggle off`: перебор серверов
# AmneziaWG (минуты), перебор резервов xray/hy2, переподъём awg0 и byedpi, heal, обновление подписки, диагностика (`health` byedpi
# переподнимает ciadpi). Латать каждую дорогу — копия «как выключить» в каждой (ревью ветки, круги 1–2: класс пришёл дважды), поэтому
# вопрос задаёт ТОТ, КТО НЕСУЩУЮ БЕРЁТ, — плагин, — и задаёт его ДВАЖДЫ:
#   · ДО: флаг есть ⇒ ничего не делаем (кроме «Включить VPN» и выбора транспорта человеком — они снимают флаг ПЕРВЫМ шагом);
#   · ПОСЛЕ: флаг появился, пока поднимали, ⇒ отпускаем поднятое своим же снятием и отвечаем отказом.
# Окна между ними нет: `off` пишет флаг ПЕРВЫМ шагом, а снимает после — значит флаг, появившийся после нашей второй проверки,
# означает снятие, которое ещё впереди и уберёт и наше. Нет библиотеки (частичное обновление) — у потребителей шим, прежний путь.
carrier_barred() { [ -f "$ENODIA_STATE/.vpn-off" ] || [ -f "$ENODIA_STATE/.vpn-deactivated" ]; }
# Runtime consumers read the same admitted rows, including the plugin's pre/post raise guard.
slot_rows() {   # enabled|admitted|off [id] [transport] [registry]
    slot_rows_v "$@" || return $?
    [ -z "$SLOT_ROWS" ] || printf '%s\n' "$SLOT_ROWS"
}
# Roads use an admitted AWG or MASQUE exit. Read the registry without taking a carrier lock.
slot_road_iface() {
    slot_map "$1" && slot_rows_v admitted "$1" || return 1
    case "$SLOT_ROWS" in
        "$1"'	awg	'*) printf '%s\n' "$SM_AWG" ;;
        "$1"'	masque	'*) printf '%s\n' "$SM_MQ" ;;
        *) return 1 ;;
    esac
}
# The same rows into SLOT_ROWS, by the shell alone: the watchdog asks «may this exit run now» before every exit of every tick.
slot_rows_v() {
    SLOT_ROWS=
    [ "$1" = enabled ] || [ ! -f "$ENODIA_STATE/.vpn-deactivated" ] || return 0
    _slr_mode=$1
    if [ "$1" = admitted ] && [ -f "$ENODIA_STATE/.vpn-off" ]; then _slr_mode=off; fi
    _slr_file=${4:-$ENODIA_STATE/.slots}
    [ -s "$_slr_file" ] || return 0
    while IFS= read -r _slr_l || [ -n "$_slr_l" ]; do
        # Every cut is a plain assignment: inside double quotes ash takes the quotes of `${x%%'<tab>'*}` for characters.
        case "$_slr_l" in [2-9]'	'*|1[0-3]'	'*) ;; *) continue ;; esac
        _slr_o=${_slr_l%%'	'*}
        [ -z "${2:-}" ] || [ "$_slr_o" = "$2" ] || continue
        _slr_r=${_slr_l#*'	'}'	'; _slr_r=${_slr_r#*'	'}   # past the id and the name: transport, config, fallback, on|off[, keep], a tab after each
        _slr_f=${_slr_r%%'	'*}; _slr_r=${_slr_r#*'	'}
        [ -z "${3:-}" ] || [ "$_slr_f" = "$3" ] || continue
        _slr_o="$_slr_o	$_slr_f"
        _slr_f=${_slr_r%%'	'*}; _slr_r=${_slr_r#*'	'}; _slr_o="$_slr_o	$_slr_f"
        _slr_f=${_slr_r%%'	'*}; _slr_r=${_slr_r#*'	'}; _slr_o="$_slr_o	$_slr_f"
        case "$_slr_mode:$_slr_r" in
            off:'on	keep_when_off=1	') ;;
            off:*) continue ;;
            *:'on	'*) ;;
            *) continue ;;
        esac
        SLOT_ROWS="${SLOT_ROWS:+$SLOT_ROWS
}$_slr_o"
    done < "$_slr_file" || return 2
}
slot_admitted() { slot_rows_v admitted "$@" || :; [ -n "$SLOT_ROWS" ]; }
slot_kept() { [ -n "$(slot_rows off "$@")" ]; }
carrier_run_barred() {
    if [ -n "$2" ]; then ! slot_admitted "$1" "$2"; else carrier_barred; fi
}
_crlog() { if command -v log >/dev/null 2>&1; then log "$1"; else echo "$1"; fi; }
# Issue the generation synchronously. A delayed worker must never adopt the
# next carrier just because both raises waited for the same switch lock.
udp_generation() {
    [ -f "$ENODIA_DIR/udp-check.sh" ] && sh "$ENODIA_DIR/udp-check.sh" renew
}
udp_post_up() {
    [ -f "$ENODIA_DIR/udp-check.sh" ] && ! carrier_barred || return 0
    _udp_gen=$(udp_generation) && [ -n "$_udp_gen" ] &&
        daemon_fork_sh '' "$ENODIA_DIR/udp-check.sh" post-up "$_udp_gen" || :
}
# Only watchdog, heal replay and staged restore schedule the cap owner.
DL_SC_BASE=${TMPDIR:-/tmp}/enodia-speed-cap
speed_cap_dispatch() {
    [ -f "$ENODIA_DIR/speed-cap.sh" ] || return 0
    # In particular don't retain heal's stdout copy or the reserve cursor.
    daemon_exec_nofile start-stop-daemon -S -b -m -p "$DL_SC_BASE.pid" \
        -x /bin/sh -- "$ENODIA_DIR/speed-cap.sh" worker \
        </dev/null >/dev/null 2>&1 3>&- 4>&- 5>&- 6>&- 7>&- 8>&- 9>&- || :
}
# carrier_run [-l switch-lock|-s transport] <undo> <raise> [args]. With -s, the first action argument is the slot ID.
carrier_run() {
    if [ "$1" = -l ]; then shift; carrier_failover "$@"; return $?; fi
    _crslot='' _crkind=''
    if [ "$1" = -s ]; then _crkind=$2; shift 2; _crslot=$3; fi
    _cru=$1; _crf=$2; shift 2
    if carrier_run_barred "$_crslot" "$_crkind"; then _crlog "VPN выключен вручную — несущую не поднимаю"; return 1; fi
    "$_crf" "$@"; _crr=$?
    # Main raises include same-kind server changes and watchdog reserves.
    # Health/slot calls must never schedule a main-server diagnostic.
    case "$_crslot:$_crr:$_crf" in
        :0:cmd_up|:0:cmd_failover) udp_post_up ;;
    esac
    carrier_run_barred "$_crslot" "$_crkind" || return "$_crr"
    _crlog "VPN выключили вручную, пока поднималась несущая, — отпускаю её"
    "$_cru" "$@" >/dev/null 2>&1
    return 1
}

# Hold the panel's admission through the candidate's health check and rollback.
# A caller with the same lease can run the sweep under that lease.
carrier_failover() (
    _cfo_lock=$1; shift
    _cfo_holder=$(cat "$_cfo_lock" 2>/dev/null)
    if [ -z "$_cfo_holder" ] || [ "$_cfo_holder" != "${ENODIA_SWITCH_HOLDER:-}" ]; then
        ( set -C; echo $$ > "$_cfo_lock" ) 2>/dev/null || return 4
        trap 'rm -f "$_cfo_lock"' EXIT
        trap 'exit 1' HUP INT TERM PIPE
        switch_holder_mark
    fi
    carrier_run "$@"
)
# ПРОЦЕССЫ, ИСПОЛНЯЮЩИЕ УДАЛЁННЫЙ ФАЙЛ: «pid путь» построчно, один обход /proc. Файл заменили или перенесли под живым демоном — он
# исполняет прежний inode до перезапуска, а `/proc/<pid>/exe` показывает путь с « (deleted)» (замер BE7000 29.09.2026, у UPX-бинаря
# так же). Спрашивают двое, и вопросы у них разные: «работает прежняя СБОРКА» (gh-update.sh bin-status: путь тот же, файл заменён)
# и «работает со СТАРОГО МЕСТА» (usb-offload.sh: файл переехал, а место держит удалённый inode).
exe_deleted() { ls -l /proc/[0-9]*/exe 2>/dev/null | sed -n 's#^.* /proc/\([0-9][0-9]*\)/exe -> \(.*\) (deleted)$#\1 \2#p'; }
# proc_ancestors — " pid pid … " of THIS shell (by /proc/self: in a subshell `$$` names the parent) and everything above it. For
# whoever stops processes by command line: a subshell of the caller has the caller's own.
proc_ancestors() {
	read -r _pan_p _pan_rest < /proc/self/stat || return 1
	_pan=' '
	while [ "${_pan_p:-0}" -gt 1 ]; do
		_pan="$_pan$_pan_p "
		_pan_p=$(sed -n 's/^PPid:[^0-9]*//p' "/proc/$_pan_p/status" 2>/dev/null)
	done
}
# proc_tree <pid> — the pid and ALL its descendants, every level (walk /proc by PPid). ONE copy of the walk; a KILL of the tree goes
# through proc_tree_kill below (C149), which freezes the tree between walks — a bare «walk, then kill» misses a child born mid-way.
# Its users: the panel console's ceiling (cgi-bin/action), gh-update.sh's background download, the task runner, lan-dns.sh. Killing the
# top alone leaves the grandchildren (a script's `ping`, curl under a subshell) alive and orphaned. Collect while the parent is
# ALIVE: once it dies its children get PPid 1 and this walk can no longer find them.
proc_tree() {
	_pt_all="$1"; _pt_q="$1"
	while [ -n "$_pt_q" ]; do
		_pt_n=""
		for _pt_p in $_pt_q; do
			for _pt_f in $(grep -l "^PPid:[[:space:]]*$_pt_p\$" /proc/[0-9]*/status 2>/dev/null); do
				_pt_c=${_pt_f#/proc/}; _pt_n="$_pt_n ${_pt_c%/status}"
			done
		done
		_pt_all="$_pt_all$_pt_n"; _pt_q=$_pt_n
	done
	echo "$_pt_all"
}
# proc_tree_kill <pid> [grace] — kill the pid and ALL its descendants, with NO survivor born mid-way: the ONE «kill the whole tree»
# (lan-dns.sh's cap, the console's ceiling in cgi-bin/action, the task runner, gh-update.sh's background download). «Walk, then
# kill» leaves whatever the tree forks between the walk and the signal — a loaded stand pool showed it (s.177: an `ip route get`
# born in that window outlived lan-dns.sh's cap). So the tree is FROZEN first: SIGSTOP on what a walk found (a stopped process
# forks no more), walked again — a child born before its parent stopped shows up now — until a walk finds nothing new (8 walks
# at most); then TERM and CONT (a stopped process takes TERM once it runs again). `grace` — seconds before KILL of the same list,
# for what ignores TERM. The caller is never in the tree: it is the parent, or a watchdog started apart from it.
# The signals go to EVERY walk's list, not the last one's (review s.177): a child stopped by an early walk whose parent exited before
# its own STOP landed is adopted by init and missing from the later walks — and a stopped process never exits by itself, it would
# sit in state T till the reboot, holding its pidfile and port, deaf to the TERM of `start-stop-daemon -K`.
proc_tree_kill() {
	_ptk=''; _ptk_i=0; _ptk_all=''
	while :; do
		_ptk_n=$(proc_tree "$1")
		kill -STOP $_ptk_n 2>/dev/null
		_ptk_all="$_ptk_all $_ptk_n"
		[ "$_ptk_n" = "$_ptk" ] && break
		_ptk=$_ptk_n; _ptk_i=$((_ptk_i+1))
		[ "$_ptk_i" -lt 8 ] || break
	done
	kill -TERM $_ptk_all 2>/dev/null; kill -CONT $_ptk_all 2>/dev/null
	case "${2:-}" in ''|0|*[!0-9]*) ;; *) sleep "$2"; kill -KILL $_ptk_all 2>/dev/null ;; esac
	return 0
}
# СМЕРТЬ ПРОЦЕССА ЖДЁМ ТОЖЕ ПО ПРОЦЕССУ. `start-stop-daemon -K` и `kill` шлют сигнал и возвращаются СРАЗУ, а за ними у нас идёт то,
# чему нужен уже мёртвый: бинд того же порта (перезапуск) или снос каталога, из которого процесс служит. Смена раскладки гасила
# uhttpd и тут же сносила настройки на флеше — недоживший сервер отвечал из полуснесённых «нужен вход» при живой сессии (замер
# BE7000 30.09.2026). Потолок — страховка от неубиваемого (D-state): по нему код 1, решать вызывающему. Шаг — `usleep` (дробного
# `sleep` в этом busybox нет); без него — секундный.
daemon_wait_gone() {   # $1 pid ; $2 потолок, с (по умолчанию 5) -> 0 процесса нет, 1 ещё жив
    case "$1" in ''|*[!0-9]*) return 0 ;; esac
    _dwg=0; _dwgm=$(( ${2:-5} * 10 ))
    while [ -d "/proc/$1" ]; do
        [ "$_dwg" -ge "$_dwgm" ] && return 1
        if command -v usleep >/dev/null 2>&1; then usleep 100000; else sleep 1; _dwg=$((_dwg+9)); fi
        _dwg=$((_dwg+1))
    done
    return 0
}

tt_retire_native() (
    tt="$ENODIA_DIR/transport-trusttunnel.sh"
    [ -f "$tt" ] || exit 0
    failed=0
    # The caller closed startup admission. Enter every instance lock, even
    # while a start admitted earlier has yet to publish any owned resource.
    for id in 0 2 3 4 5 6 7 8 9 10 11 12 13; do
        if [ "$id" = 0 ]; then sh "$tt" down || failed=1
        else sh "$tt" slot-down "$id" || failed=1; fi
    done
    for id in 0 2 3 4 5 6 7 8 9 10 11 12 13; do
        sh "$tt" owned "${id#0}" && failed=1
    done
    [ "$failed" = 0 ]
)

daemon_port_listens()  { netstat -ltn 2>/dev/null | grep -q "$1:$2 "; }
daemon_uport_listens() { netstat -lnu 2>/dev/null | grep -q "$1:$2 "; }   # UDP: резолвер DoH/DoT
daemon_dev_exists()    { ip link show "$1" >/dev/null 2>&1; }

# ONE STEP OF A SHORT POLL — a fifth of a second where busybox has `usleep` (the router), a whole second without it.
# DAEMON_STEP_Q = steps per second (5 or 1): a cap of N seconds is N*Q steps. The one owner of the form: the start wait below,
# the reload waits of the schedules' DNS filter and the task runner's poll live by it (s.114: three inline copies before).
daemon_step_init() { DAEMON_STEP_Q=1; if command -v usleep >/dev/null 2>&1; then DAEMON_STEP_Q=5; fi; }
daemon_step() { if [ "${DAEMON_STEP_Q:-1}" = 5 ]; then usleep 200000; else sleep 1; fi; }

probe_speed_key() { case "$1" in ''|*[!0-9a-f]*) return 1 ;; esac; [ "${#1}" = 16 ]; }
daemon_lease_live() {   # heartbeat file, maximum age in seconds
    { read -r _dll_stamp < "$1"; } 2>/dev/null &&
        read -r _dll_now _dll_rest < /proc/uptime || return 1  # raw-uptime: cheap lease check during launch
    case "$_dll_stamp" in ''|*[!0-9]*) return 1 ;; esac
    DAEMON_LEASE_NOW=${_dll_now%.*}
    [ "$DAEMON_LEASE_NOW" -ge "$_dll_stamp" ] && [ "$((DAEMON_LEASE_NOW-_dll_stamp))" -lt "$2" ]
}

# Ядро. Пробуем готовность, и ТОЛЬКО если её нет — спрашиваем процесс. Порядок важен: демон мог
# успеть стать готовым и умереть (или отдать пид другому — stale-пидфайл), и тогда «готово»
# честнее, чем «умер».
_daemon_wait() {   # $1 пидфайл ; $2 бинарь ; $3 срок-на-флеше ; $4 «чего ждём» словами ; далее — КОМАНДА-проба
    _dwpid="$1"; _dwbin="$2"; _dwwhat="$4"
    _dwmax=$(daemon_wait_secs "$_dwbin" "$3")
    if [ -n "${DAEMON_WAIT_END:-}" ]; then
        _dwleft=$((DAEMON_WAIT_END - $(uptime_s)))
        [ "$_dwleft" -gt 0 ] || return 1
        [ "$_dwmax" -le "$_dwleft" ] || _dwmax=$_dwleft
    fi
    shift 4
    # ШАГ — ПЯТАЯ ДОЛЯ СЕКУНДЫ (`usleep`, как у daemon_wait_gone): демон обычно готов через доли секунды, а секундный шаг
    # добавлял почти целую секунду к КАЖДОМУ подъёму — у смены сервера с «Шифрованным DNS» это прокси, у альтов hev и socks.
    # Счёт — в долях (`_dwt`), секунды (`_dwi`) — для потолка, грейса пидфайла и слов отказа, как раньше. Нет `usleep` — секундный.
    _dwi=0; _dwt=0; daemon_step_init; _dwq=$DAEMON_STEP_Q
    while :; do
        if [ -n "${DAEMON_WAIT_CHECK:-}" ] && ! "$DAEMON_WAIT_CHECK"; then DAEMON_WAIT_WHY=''; return 1; fi
        if "$@"; then DAEMON_WAIT_WHY=''; return 0; fi
        # Пид читаем САМИ, а не через proc_alive вызывающего: тому пустой пидфайл и мёртвый pid —
        # одинаково «не жив», а нам это два РАЗНЫХ вердикта («ещё не записан» и «умер»).
        # Жизнь судим по /proc, а НЕ по `kill -0`: ciadpi мы поднимаем под `nobody`, и сигнал
        # от не-root вернул бы EPERM = «умер» на живом демоне. Каталог /proc/<pid> uid-независим.
        # ПОРЯДОК ВЕТОК ОБЯЗАТЕЛЕН: при пустом пиде `/proc/$_dwp` вырождается в `/proc/` — каталог
        # СУЩЕСТВУЮЩИЙ, то есть «жив». Пустоту отсекаем ПЕРВОЙ (та же форма, что у `kill -0 ""`).
        _dwp=$(cat "$_dwpid" 2>/dev/null | tr -d ' \r\n')
        if [ -z "$_dwp" ]; then
            if [ "$_dwi" -ge "$DAEMON_PID_GRACE" ]; then
                DAEMON_WAIT_WHY="процесс НЕ ЗАПУСТИЛСЯ (пидфайл $_dwpid пуст через $_dwi с), $_dwwhat не появился"
                return 1
            fi
        elif [ ! -d "/proc/$_dwp" ]; then
            DAEMON_WAIT_WHY="процесс УМЕР через $_dwi с — $_dwwhat не появился"
            return 1
        fi
        [ "$_dwi" -ge "$_dwmax" ] && break
        daemon_step
        _dwt=$((_dwt+1)); _dwi=$((_dwt/_dwq))
    done
    DAEMON_WAIT_WHY="процесс ЖИВ, но за $_dwmax с $_dwwhat не появился (бинарь $_dwbin $(daemon_where_ru "$_dwbin"))"
    return 1
}

# Дождаться, пока демон ЗАЙМЁТ ПОРТ. 0 = слушает; 1 = нет, причина в $DAEMON_WAIT_WHY.
daemon_wait_port() {   # $1 пидфайл ; $2 бинарь ; $3 срок-на-флеше ; $4 адрес ; $5 порт
    _daemon_wait "$1" "$2" "$3" "порт $4:$5" daemon_port_listens "$4" "$5"
}

# A transparent listener is enabled only when the kernel names our PID as
# its owner. Unknown ownership is enough to keep the SOCKS path in use.
daemon_netstat_tcp() {
    if [ -x /bin/netstat ]; then /bin/netstat -ltnp; else netstat -ltnp; fi
}
daemon_owns_tcp() {   # pid file, IPv4 address, port
    _dot_pid=$(cat "$1" 2>/dev/null) || return 1
    case "$_dot_pid" in ''|*[!0-9]*|0|1) return 1 ;; esac
    if _dot_rows=$(daemon_netstat_tcp 2>/dev/null); then
        printf '%s\n' "$_dot_rows" | awk -v a="$2:$3" -v p="$_dot_pid/" '
            $1=="tcp" && $4==a && $6=="LISTEN" {
                n++
                for(i=7;i<=NF;i++) if($i ~ /^[0-9]+\//) {
                    if(index($i,p)==1) owned=1; else foreign=1
                    break
                }
            }
            END {if(n>1 || foreign) exit 2; exit !owned}'
        case "$?" in 0) return 0 ;; 2) return 1 ;; esac
    fi
    # Some stock netstat builds leave PID blank. Correlate a unique IPv4 LISTEN
    # inode with this process's open descriptors on the supported little-endian routers.
    _dot_key=$(printf '%s\n' "$2" | awk -F. -v p="$3" '
        NF==4 && p ~ /^[0-9]+$/ && p>=1 && p<=65535 {
            for(i=1;i<=4;i++) if($i !~ /^[0-9]+$/ || $i>255) exit 1
            printf "%02X%02X%02X%02X:%04X\n",$4,$3,$2,$1,p
        }') || return 1
    [ -n "$_dot_key" ] || return 1
    _dot_proc=${DAEMON_PROC_ROOT:-/proc}
    _dot_ino=$(awk -v a="$_dot_key" '$2==a && $4=="0A" {n++; ino=$10} END {if(n==1 && ino ~ /^[1-9][0-9]*$/) print ino}' \
        "$_dot_proc/net/tcp" 2>/dev/null) || return 1
    [ -n "$_dot_ino" ] || return 1
    for _dot_fd in "$_dot_proc/$_dot_pid/fd/"*; do
        [ "$(readlink "$_dot_fd" 2>/dev/null)" = "socket:[$_dot_ino]" ] && return 0
    done
    return 1
}

# То же для UDP-порта: резолвер DoH/DoT слушает :5053/udp, и «жив» там тоже не значит «готов»
# (замер 31.08.2026: между стартом и Listening у https-dns-proxy проходит 26-28 с).
daemon_wait_uport() {  # $1 пидфайл ; $2 бинарь ; $3 срок-на-флеше ; $4 адрес ; $5 порт
    _daemon_wait "$1" "$2" "$3" "порт $4:$5/udp" daemon_uport_listens "$4" "$5"
}

# Дождаться, пока демон СОЗДАСТ УСТРОЙСТВО (tun2socks → xtun/xtunN). 0 = есть; 1 = нет.
daemon_wait_dev() {    # $1 пидфайл ; $2 бинарь ; $3 срок-на-флеше ; $4 имя интерфейса
    _daemon_wait "$1" "$2" "$3" "устройство $4" "${5:-daemon_dev_exists}" "$4"
}

# go_quiet <команда запуска amneziawg-go…> — ТА ЖЕ КОМАНДА БЕЗ РАМКИ-ПРЕДУПРЕЖДЕНИЯ В stderr. Код возврата — команды.
# amneziawg-go при каждом старте печатает в stderr рамку «Running amneziawg-go is not required because this kernel has first
# class support…» (модуля в ядре стока нет, а выключить её нечем: единственный ключ, WG_PROCESS_FOREGROUND, заодно оставляет
# демона на переднем плане). Лог сторожа живёт в ОЗУ и не ротируется, а выход, чей сервер лежит, пробуют поднять раз за разом —
# дюжина строк на каждую пробу (замер BE7000 12.10.2026). Вырезаем строки рамки и ТОЛЬКО их: всё прочее, что демон сказал при
# старте (не создался tun, занято имя), идёт в stderr вызывающего как шло.
# ЧЕРЕЗ ФАЙЛ, А НЕ ТРУБУ: демон, оставивший себе stderr (запуск с LOG_LEVEL), держал бы трубу открытой, и вызывающий висел бы
# на подъёме несущей вечно; файл никого не ждёт. Нет mktemp — команда идёт как есть, с рамкой: терять из-за неё запуск нельзя.
# САМА КОМАНДА (env с потолком кучи из net-tune.sh) остаётся у вызывающего — см. разбор в awg_setup.sh.
go_quiet() {
    # LOG_LEVEL задан (ручной запуск ради отладки): демон оставляет себе stderr и пишет в него журнал — он обязан остаться
    # stderr вызывающего, а не файлом, который мы тут же удалим (журнал рос бы в ОЗУ невидимым).
    [ -z "${LOG_LEVEL:-}" ] || { "$@"; return $?; }
    _gqf=$(mktemp /tmp/enodia-awg-start.XXXXXX 2>/dev/null) || { "$@"; return $?; }
    "$@" 2>"$_gqf"; _gqr=$?
    # the frame's lines, and its one line that starts with an ASCII bar — the link (the bytes — from the log of BE7000, 12.10.2026)
    grep -v -e '^┌' -e '^│' -e '^└' -e '^| https://github\.com/amnezia-vpn/' "$_gqf" >&2
    rm -f "$_gqf"
    return "$_gqr"
}

# THE PREVIOUS RUN'S LAST WORDS (BE6500 tester, 26.10.2026). Every carrier start truncated its daemon's log (`: > log`) so the
# panel's «Лог:» showed this start only — and so the next raise (the watchdog's, a switch, a server test) erased the one witness of
# why the last daemon died: on the tester's router the xray that fell at 02:24 left nothing behind by morning. The start keeps the
# old log's tail as `<log>.prev` (bounded — it lives in RAM next to the log), then begins the log afresh. A daemon whose log is empty
# leaves the previous `.prev` alone: a raise that died before saying anything is not a reason to forget the run before it.
# The RAM-log registries (clean.sh `ramlog_targets`, dump.sh) know the `.prev` form; uninstall's masks cover it.
DAEMON_LOG_PREV=${DAEMON_LOG_PREV:-60}   # lines kept from the previous run
daemon_log_fresh() {   # $1 = log path
    if [ -s "$1" ]; then tail -n "$DAEMON_LOG_PREV" "$1" > "$1.prev" 2>/dev/null || rm -f "$1.prev" 2>/dev/null; fi
    : > "$1" 2>/dev/null || true
}

# ROOM FOR ONE MORE GO TUNNEL DAEMON (BE6500 tester, OOM 24.10.2026: the main xray 68 MB + a server test's own xray 39 MB + the
# panel's CGIs on a 393-MB router, and the kernel killed the TUNNEL). A second Go daemon — a server test (xray-test.sh), a heavy
# exit (slots.sh) — starts only while the kernel says this much is AVAILABLE and the reserve stays (the live tunnel's own growth,
# dnsmasq, the panel). GOMEMLIMIT is no answer to it: the heap ceiling leaves out the ~18 MB of UPX-unpacked code. No /proc/meminfo
# (or no number in it) — no guard: the old behaviour. MEMINFO — the stands' substitute (the convention of dump.sh / packages.sh).
DAEMON_GO_NEED_KB=${DAEMON_GO_NEED_KB:-40960}         # a Go tunnel daemon at its start: 39 MB measured (a test xray, BE6500 armv7)
DAEMON_RAM_RESERVE_KB=${DAEMON_RAM_RESERVE_KB:-49152}  # what the system keeps after it
DAEMON_TT_NEED_KB=16384    # native TrustTunnel client and TUN buffers
# One program table. The UPX comparison in Components is a typical reading
# (MiB), not the high-water mark used for the warning (KiB). Unknown form
# keeps the old UPX budget. bin_form checks storage without mounting anything.
daemon_bin_memory() {   # executable name [form already resolved by packages.sh]
    _dbm_need=$DAEMON_GO_NEED_KB; _dbm_test=$_dbm_need; _dbm_peak=; _dbm_upx=
    case "$1" in
        xray)
            _dbm_upx=49  # BE7000, 13 Dec: 49056 KiB anon before migration, 7760 after.
            _dbm_peak=89292  # UPX VmHWM on AX3600, 10 Dec; BE7000 measured 73064.
            _dbm_form=${2:-}
            if [ -z "$_dbm_form" ] && command -v bin_form >/dev/null 2>&1; then _dbm_form=$(bin_form xray); fi
            if [ "$_dbm_form" = image ]; then
                # Squashfs code pages are reclaimable. BE3600, 16 Dec: 6 MiB
                # anonymous in a SOCKS probe (7.1 on BE7000), 30–36 in live
                # traffic. Round probes up to 8, charge exits for traffic.
                _dbm_test=8192; _dbm_peak=36864; _dbm_need=$_dbm_peak
            fi ;;
        hysteria) _dbm_upx=30 ;;  # BE3600, 12 Dec, four streams, peak anonymous RSS.
        trusttunnel-client) _dbm_upx=11 ;;  # BE3600, 11 Dec, HTTP/3 RSS 10.6 MiB.
    esac
}
# Loaded main-carrier peaks for the panel warning, in KiB.
daemon_main_peak() {
    case "$1" in
        xray) daemon_bin_memory xray; printf '%s false\n' "$_dbm_peak" ;;
        awg)  printf '28672 false\n' ;;  # Loaded AX3600 AmneziaWG, about 28 MiB.
        hy2)  printf '78000 true\n'  ;;  # Estimate: 23.4 MB unpacked program plus Xray's growth over its program size.
        trusttunnel|byedpi|zapret) return 1 ;;  # No loaded measurement.
        *) return 1 ;;
    esac
}
# File pages of a mounted image can already count towards MemAvailable.
# Do not credit them again on replacement or subtract them from heap growth.
daemon_ram_credit() {   # /proc/pid, exe target
    _drc_key=RssAnon:
    _drc_exe=${2% (deleted)}
    if command -v bin_proc_form >/dev/null 2>&1 && bin_proc_form "$1" "$2"; then
        [ "$BIN_PROC_FORM" != upx ] || _drc_key=VmRSS:
    elif command -v img_capable >/dev/null 2>&1; then
        img_capable "${_drc_exe##*/}" || _drc_key=VmRSS:
    else
        case "${_drc_exe##*/}" in amneziawg-go|hev|ciadpi|nfqws) _drc_key=VmRSS: ;; esac
    fi
    awk -v k="$_drc_key" '$1==k && $2~/^[0-9]+$/ {print $2+0; exit}' "$1/status" 2>/dev/null
}
# Discretionary work only. Use strict admission's existing floor without
# treating a missing counter as a low reading. mkdir elects one reporter
# across the watchdog, scheduled jobs and detached checks.
daemon_bg_room() {
    _dbg_low=${TMPDIR:-/tmp}/enodia-mem-low
    if daemon_ram_room 0 strict; then
        [ ! -d "$_dbg_low" ] || rmdir "$_dbg_low" 2>/dev/null || :
        return 0
    fi
    [ -n "$_drm" ] || { [ ! -d "$_dbg_low" ]; return; }
    if [ ! -d "$_dbg_low" ] && mkdir "$_dbg_low" 2>/dev/null &&
        [ -f "$ENODIA_DIR/events.sh" ]; then
        # Use boot time even across clock steps or a rotated journal. No claim: its release may sleep under the
        # caller's lock, and a second crossing inside this moment costs at most one more journal line.
        _dbg_stamp=$_dbg_low.last
        _daemon_priv_dir "$_dbg_stamp" || return 1
        (
            _dbg_now=$(_go_uptime_s)
            if [ -s "$_dbg_stamp/next" ] && read -r _dbg_next < "$_dbg_stamp/next" &&
                [ "$_dbg_now" -lt "$_dbg_next" ]; then exit 0; fi
            echo "$((_dbg_now+3600))" > "$_dbg_stamp/next" &&
                sh "$ENODIA_DIR/events.sh" add mem-pressure 0 >/dev/null 2>&1
        ) 2>/dev/null || :
    fi
    return 1
}
DAEMON_RAM_WHY=''
daemon_ram_room() {   # growth KiB [strict [reserve KiB]]
    DAEMON_RAM_WHY=''
    _drm=
    _dr_reserve=$DAEMON_RAM_RESERVE_KB
    _drm=$(awk -v strict="${2:-}" '
        /^MemAvailable:/ && $2 ~ /^[0-9]+$/ {a=$2}
        /^MemFree:/ && $2 ~ /^[0-9]+$/ {f=$2}
        END {if (a!="") print a; else if (strict!="strict" && f!="") print f}
    ' "${MEMINFO:-/proc/meminfo}" 2>/dev/null)
    if [ "${2:-}" = strict ]; then
        _dr_reserve=${3:-16384}
        case "$1:$_dr_reserve" in *[!0-9:]*|:*|*:) return 1 ;; esac
        [ "$_dr_reserve" -ge 16384 ] || _dr_reserve=16384
        if [ -z "$_drm" ]; then DAEMON_RAM_WHY="неизвестно, сколько ОЗУ доступно"; return 1; fi
    else
        case "${3:-}" in ''|*[!0-9]*) ;; *) _dr_reserve=$3 ;; esac
        case "$_drm" in ''|*[!0-9]*) return 0 ;; esac
    fi
    [ "$_drm" -ge $(( $1 + _dr_reserve )) ] && return 0
    DAEMON_RAM_WHY="доступно $(( _drm / 1024 )) МБ, нужно $(( ($1 + _dr_reserve + 1023) / 1024 ))"
    return 1
}

# ONE POOL OF GO HEADROOM FOR EVERY ROLE (MOD-1b; dev notes lead-modular «DESIGN-STEP1» §1b and «RAM-PROFILE»). A 128-MB router has
# room for one loaded Go carrier and its road, not for every Go daemon the settings name: main + twelve exits + home access + the warm
# reserve + tests is up to nine, each with a 64-MiB heap ceiling and ~20 MB of unpacked code (two loaded AmneziaWG already miss the
# 128-MB model by ~14 MiB). net-tune.sh owns the NUMBER (`memlimit-grant`: the pool, the rank of a role, the cap, the verdict); this
# library owns WHO is counted and the reservation:
#   · a live identity — an executable (amneziawg-go, xray, hysteria) by PID + start in /proc: charged the GOMEMLIMIT it was started
#     with (its environ; started uncapped — the model's top cap), its role read by the owners' keys (the awg interface, the
#     enodia-*.pid files — the keys packages.sh::rst_unit restarts by);
#   · a pending start — a lease in GO_LEASE_DIR written by go_admit under the SHORT admission lock (daemon_admit_try, proc-ref): the
#     launcher's pid.start in its name; family, role, id, the granted cap and the tick it was written inside. Charged while the
#     launcher lives and until go_release (after the PID is in /proc, or the start failed); a daemon of that role started after the
#     lease is the lease's own start and counts ONCE. A replaced daemon is charged until it is GONE: a switch's old and new PIDs both
#     count, the old one leaves with its process.
# The verdict: main and its road are never deferred (the route goes through its owners' recovery and fallback, GOMEMLIMIT is a soft
# target); exits/home, the warm AmneziaWG reserve and tests are DEFERRED with words (GO_WHY) when the pool cannot keep the minimum
# for every wanted role of a higher rank that is not running yet, or when the RSS loan check fails — in every mode, auto, manual or
# off. Observed RSS is already out of MemAvailable, so only the live daemons' prospective growth (to their cap, at most a loaded
# carrier's growth) and this start's own need are asked of it. The intent (slots, flags) is never touched: the next legitimate start
# (the tick, a person) asks again and gets the cap recalculated. Only the main route may start without accounting.
GO_ADMIT_LOCK=${ENODIA_GO_ADMIT_LOCK:-/tmp/enodia-go-admit.lock}
GO_LEASE_DIR=${ENODIA_GO_LEASE_DIR:-/tmp/enodia-go-lease.d}
GO_PROC=${GO_PROC:-/proc}            # the daemons' side of /proc (a stand plants its own); owners' liveness is always /proc
GO_PIDDIR=${GO_PIDDIR:-/tmp}         # where the owners' enodia-*.pid live
GO_GROWTH_KB=${GO_GROWTH_KB:-16384}  # a loaded Go carrier over its idle RSS: ~15 MB (RAM-PROFILE: two AmneziaWG 25.3 → 55.9 MB)
GO_AWG_NEED_KB=${GO_AWG_NEED_KB:-24576}   # awg0's roles (main, warm, return probe) at start: idle awg0 13–23 MB (BE / AX3600)
# A SECONDARY amneziawg-go (an exit, home access) carries only its own traffic: idle 5.5–12 MB measured (AX awg4 5.5 and
# 6.5, BE awg3/awg6/awg7/awgs0 5.6–12.0; RAM-PROFILE 30.11, AX 09.12). Asking it awg0's 24 MB left a WARP exit on a 400-MB AX3600
# deferred for good (MemAvailable ~90 MB vs 88 asked) after any take-down; its load growth is GO_GROWTH_KB like every carrier's.
# A quick awgt0 peaked at 4.9 MiB on AX3600. Allow 12 MiB plus 1 for the trace, keeping the full
# 48 MiB system reserve. Bare awgt0 (failback or an older launcher without the guard) stays at 24.
# Speed peaked at 37.9 MiB. Its distinct ID charges 40 even while pending. Curls use go_test_lanes.
GO_AWG_EXIT_NEED_KB=${GO_AWG_EXIT_NEED_KB:-12288}
# usque starts at 10-11 MB RSS on AX3600 and peaked at 16-20 MB under load (28.12.2026, both protocols, exit and main).
# Its load growth is GO_GROWTH_KB. The common 40 MB refused every MASQUE exit on a 400-MB router.
GO_MASQUE_NEED_KB=${GO_MASQUE_NEED_KB:-12288}
# A LIVE GO DAEMON YOUNGER THAN GO_YOUNG_SEC (same 30 s bound as watchdog.sh::SLOT_YOUNG) has just crossed exec and may still be
# faulting in pages toward its full startup RSS: keep charging its full go_need_kb (as if still pending) until it ages past this.
GO_YOUNG_SEC=${GO_YOUNG_SEC:-${SLOT_YOUNG:-30}}
# A NARROW RELAXATION FOR ONE TEST across Xray and AWG. Only Xray also reduces the reserve.
#   · ONLY when `/proc/sys/vm/panic_on_oom` = 0 AND `/proc/sys/vm/oom_kill_allocating_task` = 0 (fail-closed);
#   · ONLY when NO other test is live or pending (a second concurrent test falls back to strict arithmetic / queues);
#   · right before exec, the test child runs go_test_oom_arm (shared by the test launchers) which verifies both sysctls,
#     writes `1000` to `oom_score_adj` and reads back `1000`; any failure aborts relaxed exec and falls back to strict admission.
# Measured on AX3600 (11.12.2026): test xray VmHWM is 39.0–39.6 MiB (40 MiB DAEMON_GO_NEED_KB stays exact); idle awg0/awg4 grew 0,
# 4-stream loaded awg0 grew +2.9 MiB. Pending leases AND young (<GO_YOUNG_SEC) live daemons still pay full go_need_kb; settled
# live daemons pay 0 growth loan; reserve is GO_TEST_RESERVE_KB = 36 MiB (16 MiB min_free_kbytes + 16 MiB carrier burst + 4 MiB
# CGI/curl) -> 76 MiB for one UPX xray:test. Neither reserve changes for images.
GO_TEST_RESERVE_KB=${GO_TEST_RESERVE_KB:-36864}
# Post-load only. The reserve above already covers CGI and one curl.
# The first few curls share the executable and TLS libraries (AX VmData
# 216–304 KiB). Allow 2 MiB each for shell, data and buffers, then
# 4 MiB each beyond four, when concurrent handshakes can grow the heap.
go_test_lanes() {  # extra engine growth in KiB [lanes wanted: fewer = the clean file cache is dropped once]
    _gtl_drop=1
    while :; do
        GO_TEST_LANES=0
        if daemon_ram_room "$1" strict "$GO_TEST_RESERVE_KB"; then
            _gtl_free=$((_drm - GO_TEST_RESERVE_KB - $1))
            if [ "$_gtl_free" -le 6144 ]; then GO_TEST_LANES=$((1 + _gtl_free / 2048))
            else GO_TEST_LANES=$((4 + (_gtl_free - 6144) / 4096)); fi
        fi
        [ "$GO_TEST_LANES" -lt "${2:-1}" ] && [ "$_gtl_drop" = 1 ] &&
            _ram_cache_drop $(($1 + GO_TEST_RESERVE_KB + 6144)) || break
        _gtl_drop=0
    done
    [ "$GO_TEST_LANES" -gt 0 ]
}
GO_LEASE=''; GO_CAP=''; GO_WHY=''; GO_RANK=''; GO_LAUNCHING=0; GO_RELAXED=0
_GO_SEQ=0
go_implied_transport() {
    _git=$(head -n1 "$ENODIA_STATE/.transport" 2>/dev/null | tr -d ' \t\r\n')
    [ -n "$_git" ] || { [ -s "$ENODIA_STATE/awg.conf" ] && _git=awg; }
    printf '%s' "$_git"
}
# The road of the MAIN carrier (road.sh's `.cfg-via`: kind/file ⇥ exit) — that exit is protected like the main itself.
go_main_road() {
    carrier_barred && return 0
    _gmr_t=${ENODIA_GO_MAIN_TRANSPORT:-$(go_implied_transport)}
    go_config_road "$_gmr_t" "$(go_carrier_cfg "$_gmr_t")"
}
go_carrier_cfg() {
    case "$1" in
        awg) _gcc_file=.active ;;
        xray|hy2|trusttunnel) _gcc_file=.$1-active ;;
        *) return 0 ;;
    esac
    head -n1 "$ENODIA_STATE/$_gcc_file" 2>/dev/null | tr -d '\r'
}
go_config_road() {
    [ -n "$2" ] || return 0
    awk -F '\t' -v k="$1/$2" '($1 "") == (k "") && $2 ~ /^([2-9]|1[0-3])$/ { print $2; exit }' "$ENODIA_STATE/.cfg-via" 2>/dev/null
}
go_role_of() {   # pid, family, active transport -> "role id"
    case "$2" in
        awg)
            _gro_if=$(tr '\000' ' ' 2>/dev/null < "$GO_PROC/$1/cmdline" | awk '{ print $2 }')
            case "$_gro_if" in
                awg0) case "$3" in ''|awg) echo 'main -' ;; *) echo 'warm -' ;; esac ;;
                awg[2-9]|awg1[0-3]) echo "exit ${_gro_if#awg}" ;;
                awgs0) echo 'home -' ;;
                awgt0)
                    _gro_test=$(tr '\000' '\n' 2>/dev/null < "$GO_PROC/$1/environ" | sed -n 's/^AWG_TEST_ID=//p')
                    case "$_gro_test" in quick-awgt0|sample-awgt0|speed-awgt0) echo "test $_gro_test" ;; *) echo 'test awgt0' ;; esac ;;
                *) echo "test ${_gro_if:--}" ;;
            esac
            return 0 ;;
    esac
    _gro_n=xray; [ "$2" = hy2 ] && _gro_n=hysteria
    [ "$2" = masque ] && _gro_n=masque
    for _gro_f in "$GO_PIDDIR/enodia-$_gro_n.pid" "$GO_PIDDIR/enodia-$_gro_n"-s[2-9].pid "$GO_PIDDIR/enodia-$_gro_n"-s1[0-3].pid; do
        [ -f "$_gro_f" ] && [ "$(tr -cd '0-9' < "$_gro_f" 2>/dev/null)" = "$1" ] || continue
        _gro_f=${_gro_f%.pid}
        case "$_gro_f" in
            *-s[2-9]|*-s1[0-3]) echo "exit ${_gro_f##*-s}" ;;
            *) echo 'main -' ;;
        esac
        return 0
    done
    if [ "$2" = xray ]; then
        for _gro_f in "$GO_PIDDIR"/enodia-xray-test.*.pid; do
            [ -f "$_gro_f" ] && [ "$(tr -cd '0-9' < "$_gro_f" 2>/dev/null)" = "$1" ] || continue
            _gro_f=${_gro_f%.pid}
            if [ -f "$_gro_f.lock/speed" ]; then echo "test speed-${_gro_f##*.}"
            else echo "test ${_gro_f##*.}"; fi
            return 0
        done
    fi
    echo 'test -'
}
_go_lease_read() {   # the optional second line binds a detached launch to its own process generation
    _gl_line=''; _gl_pid=''; _gl_start=''
    { read -r _gl_line && { read -r _gl_pid _gl_start || :; }; } < "$1" 2>/dev/null
}
_go_lease_child() {   # 0 loading, 1 gone/unbound, 2 exec visible as a live Go process
    [ -n "$_gl_start" ] && [ "$(proc_start_id "$_gl_pid" "$GO_PROC")" = "$_gl_start" ] || return 1
    _gl_exe=$(readlink "$GO_PROC/$_gl_pid/exe" 2>/dev/null)
    _gl_exe=${_gl_exe% (deleted)}
    case "${_gl_line%% *}:${_gl_exe##*/}" in awg:amneziawg-go|xray:xray|hy2:hysteria|masque:usque) return 2 ;; esac
    return 0
}
_go_leases() {   # [prune] — walk GO_LEASE_DIR; without arg fills _glr_pend and prints pending rows
    [ -d "$GO_LEASE_DIR" ] && [ ! -L "$GO_LEASE_DIR" ] || return 0
    for _gl_f in "$GO_LEASE_DIR"/*.*.*; do
        [ -f "$_gl_f" ] && [ ! -L "$_gl_f" ] || continue
        _gl_o=${_gl_f##*/}; _gl_os=${_gl_o#*.}
        _go_lease_read "$_gl_f" || continue
        _gl_child=0; _go_lease_child || _gl_child=$?
        if [ "$_gl_child" != 0 ] && ! proc_ref_alive "${_gl_o%%.*}" "${_gl_os%%.*}"; then
            [ "${1:-}" = prune ] && rm -f "$_gl_f"
        elif [ "${1:-}" != prune ] && [ "$_gl_child" != 2 ]; then
            set -f; set -- $_gl_line; set +f
            [ "$#" = 5 ] || continue
            printf '%s %s %s %s pending -\n' "$1" "$2" "$3" "$4"
            _glr_pend="$_glr_pend$1 $2 $3 $5 ${_gl_pid:--} ${_gl_start:--}
"
        fi
    done
}
_go_uptime_s() {   # integer seconds since boot: planted GO_PROC/uptime for stands, else clock-lib.sh::uptime_s
    if [ "$GO_PROC" != /proc ]; then
        awk '$1 ~ /^[0-9]+(\.[0-9]+)?$/ { print int($1); exit }' "$GO_PROC/uptime" 2>/dev/null
        return 0
    fi
    command -v uptime_s >/dev/null 2>&1 || {
        if [ -f "$ENODIA_DIR/clock-lib.sh" ]; then . "$ENODIA_DIR/clock-lib.sh"; fi
    }
    command -v uptime_s >/dev/null 2>&1 || uptime_s() { _cl_u=; { read -r _cl_u _cl_r < /proc/uptime || :; } 2>/dev/null; _cl_u=${_cl_u%%.*}; case "$_cl_u" in ''|*[!0-9]*) _cl_u=999999999 ;; esac; echo "$_cl_u"; }
    uptime_s
}
_go_sysctl_zero() {
    [ "$(awk '$1 ~ /^-?[0-9]+$/ { print $1 + 0; exit }' "$GO_PROC/sys/vm/$1" 2>/dev/null)" = 0 ]
}
# Fail-closed: relaxed test admission applies ONLY when panic_on_oom=0 AND oom_kill_allocating_task=0
# (BE3600 has panic_on_oom=2 -> OOM panics; oom_kill_allocating_task=1 lets an allocating carrier be killed before scoring).
go_oom_policy_ok() {
    _go_sysctl_zero panic_on_oom && _go_sysctl_zero oom_kill_allocating_task
}
# ONE helper for test launchers — run ONLY in the short-lived test child right
# before exec (never in a carrier or supervisor). Writes 1000 to oom_score_adj and reads it back; under a relaxed grant
# ($1=1), ALL THREE must hold (panic_on_oom=0, oom_kill_allocating_task=0, oom_score_adj reads back 1000), otherwise
# returns 1 so the launcher does NOT exec on the relaxed grant.
go_test_oom_arm() {   # [relaxed: 1|0]
    _gto_f="$GO_PROC/self/oom_score_adj"
    _gto_adj=0
    if [ -e "$_gto_f" ] && { printf '1000\n' > "$_gto_f"; } 2>/dev/null &&
        [ "$(tr -d ' \t\r\n' < "$_gto_f" 2>/dev/null)" = 1000 ]; then
        _gto_adj=1
    fi
    [ "${1:-0}" != 1 ] && return 0
    [ "$_gto_adj" = 1 ] && go_oom_policy_ok
}
# Shell snippet for a detached test child (xray-test.sh): ensures daemon-lib.sh is loaded, runs go_test_oom_arm "$3" right
# before exec, and on failure touches marker "$4" and exits 126 without exec.
go_test_oom_code() {
    printf '%s' 'if ! command -v go_test_oom_arm >/dev/null 2>&1 && [ -f "$1" ]; then . "$1"; fi; if command -v go_test_oom_arm >/dev/null 2>&1; then go_test_oom_arm "$3" || { [ -z "$4" ] || : > "$4"; exit 126; }; elif [ "$3" = 1 ]; then [ -z "$4" ] || : > "$4"; exit 126; fi; '
}
# Every counted Go identity, each once: "family role id cap live|pending rssKiB" (cap «-» = started without a ceiling).
# With $1=age, live rows carry a 7th field «young» (< GO_YOUNG_SEC s, still faulting in) or «old» (USER_HZ=100; string-strip last
# two digits of starttime so 32-bit busybox arithmetic never overflows after 248 days of uptime).
go_live_rows() {   # [age]
    _glr_t=$(go_implied_transport)
    _glr_pend=''
    _glr_want_age=${1:-}
    _glr_up=''; _glr_y=$GO_YOUNG_SEC
    if [ "$_glr_want_age" = age ]; then
        _glr_up=$(_go_uptime_s)
        case "$_glr_y" in ''|*[!0-9]*) _glr_y=30 ;; esac
    fi
    _go_leases
    ls -l "$GO_PROC"/[0-9]*/exe 2>/dev/null | sed -n "s#^.* $GO_PROC/\\([0-9][0-9]*\\)/exe -> \\(.*\\)\$#\\1 \\2#p" |
    while read -r _glr_p _glr_x; do
        _glr_x=${_glr_x% (deleted)}
        case "${_glr_x##*/}" in amneziawg-go) _glr_fa=awg ;; xray) _glr_fa=xray ;; hysteria) _glr_fa=hy2 ;; usque) _glr_fa=masque ;; *) continue ;; esac
        _glr_st=$(proc_start_id "$_glr_p" "$GO_PROC")
        [ -n "$_glr_st" ] || continue
        _glr_ri=$(go_role_of "$_glr_p" "$_glr_fa" "$_glr_t")
        printf '%s' "$_glr_pend" | awk -v k="$_glr_fa $_glr_ri" -v p="$_glr_p" -v s="$_glr_st" '
            ($5 == p && $6 == s) || ($5 == "-" && ($1 " " $2 " " $3) == k && $4 + 0 <= s + 0) { f = 1 }
            END { exit !f }' && continue
        _glr_c=$(tr '\000' '\n' 2>/dev/null < "$GO_PROC/$_glr_p/environ" | sed -n 's/^GOMEMLIMIT=\([0-9][0-9]*\)MiB$/\1/p' | head -n 1)
        _glr_r=$(daemon_ram_credit "$GO_PROC/$_glr_p" "$_glr_x")
        if [ "$_glr_want_age" = age ]; then
            _glr_age=young
            case "$_glr_up:$_glr_st" in
                :*|999999999:*|*:*[!0-9]*|*[!0-9]*:*|*:) ;;
                *)
                    case "$_glr_st" in ?|??) _glr_sts=0 ;; *) _glr_sts=${_glr_st%??} ;; esac
                    [ "$((_glr_up - _glr_sts))" -lt "$_glr_y" ] || _glr_age=old ;;
            esac
            printf '%s %s %s live %s %s\n' "$_glr_fa" "$_glr_ri" "${_glr_c:--}" "${_glr_r:-0}" "$_glr_age"
        else
            printf '%s %s %s live %s\n' "$_glr_fa" "$_glr_ri" "${_glr_c:--}" "${_glr_r:-0}"
        fi
    done
}
# Every Go role the settings want running now: "family role id" (main matches transport.sh::implied, exits by slot_rows, home by `.on`, warm by home mode + cfg + both bins).
go_intent_rows() {
    if ! carrier_barred; then
        _gir_t=$(go_implied_transport)
        case "$_gir_t" in
            awg|xray|hy2|masque) printf '%s main -\n' "$_gir_t" ;;
        esac
        _gir_b=${BIN_RESIDENT:-${ENODIA_BIN:-}}
        case "$_gir_t" in
            ''|awg|none) ;;
            *) [ "$(tr -d ' \t\r\n' 2>/dev/null < "$ENODIA_STATE/.transport-home")" = awg ] &&
               [ "$(tr -d ' \t\r\n' 2>/dev/null < "$ENODIA_STATE/.failover-mode")" = home ] &&
               [ -s "$ENODIA_STATE/awg.conf" ] &&
               [ -n "$_gir_b" ] && [ -x "$_gir_b/amneziawg-go" ] && [ -x "$_gir_b/awg" ] &&
               # Match transport.sh ready awg choose without launching the orchestrator under the admission lock.
               { [ ! -s "$ENODIA_STATE/.active" ] || {
                   _gir_a=$(head -n1 "$ENODIA_STATE/.active" 2>/dev/null | tr -d ' \r\n')
                   [ -n "$_gir_a" ] && [ -s "$ENODIA_STATE/configs/$_gir_a.conf" ]
               }; } &&
               echo 'awg warm -' ;;
        esac
    fi
    slot_rows admitted | awk -F '\t' -v main="$_gir_t" '$2 == "awg" || $2 == "xray" || $2 == "hy2" || ($2 == "masque" && main != "masque") { print $2, "exit", $1 }'
    [ ! -f "$ENODIA_STATE/server/.on" ] || echo 'awg home -'
}
# What a Go daemon of this family and role needs at its start (KiB) — the ONE owner read for both this launch and pending/young rows.
go_need_kb() {   # family role [id]
    # Batch peak 44352 KiB with probes on AX. Charge 44 MiB through
    # startup (also pending/young), then budget TLS growth and each curl
    # against post-load MemAvailable in xray-batch before starting probes.
    case "$1:$2" in
        xray:test)
            daemon_bin_memory xray
            # Speed uses the same port and test rank, but drives sustained traffic.
            case "${3:-}" in
                speed-10818) if [ "$_dbm_form" = image ]; then echo "$_dbm_need"; else echo "$((_dbm_test+4096))"; fi ;;
                speed-*) echo "$_dbm_need" ;;
                10818) echo "$((_dbm_test+4096))" ;;
                *) echo "$_dbm_test" ;;
            esac ;;
        xray:*) daemon_bin_memory xray; echo "$_dbm_need" ;;
        awg:exit|awg:home) echo "$GO_AWG_EXIT_NEED_KB" ;;
        masque:*) echo "$GO_MASQUE_NEED_KB" ;;
        awg:test)
            case "${3:-}" in
                quick-awgt0) echo 13312 ;;
                sample-awgt0) echo 30720 ;;   # fourteen samples in one process: RSS 29.9 MB (AX3600, 28.12.2026)
                speed-awgt0) echo 40960 ;;
                *) echo "$GO_AWG_NEED_KB" ;;
            esac ;;
        awg:*) echo "$GO_AWG_NEED_KB" ;;
        *) echo "$DAEMON_GO_NEED_KB" ;;
    esac
}
# Reserve kept in MemAvailable after the launch (KiB) — the ONE table beside go_need_kb. Only a relaxed xray:test ($3=1) uses
# GO_TEST_RESERVE_KB; AWG/WARP probes, permanent roles, panic_on_oom!=0, and concurrent tests keep DAEMON_RAM_RESERVE_KB.
go_reserve_kb() {   # family role [relaxed: 1|0]
    case "$1:$2:${3:-0}" in
        xray:test:1) echo "$GO_TEST_RESERVE_KB" ;;
        *) echo "$DAEMON_RAM_RESERVE_KB" ;;
    esac
}
# Use the same live and pending rows as the grant. A second scan could see a different holder.
_go_rows_have_test() {
    while read -r _gj_f _gj_r _gj_rest; do
        [ "$_gj_r" != test ] || return 0
    done <<EOF
$_gj_rows
EOF
    return 1
}
# MemAvailable holds the low watermark back from the clean file cache and the slab: on AX3600 (kernel 4.4) 15-20 MB that are free
# for the asking read as taken, and a start was refused at 81 MB of 88 (28.12.2026). Before a refusal that cache could turn into
# room, drop it (0.1 s) and read again. At most every 20 s: the cache is back in a minute, and a pick asks for each address.
_ram_cache_drop() {   # KiB needed
    _daemon_priv_dir "$GO_LEASE_DIR" || return 1
    _rcd_mark=$GO_LEASE_DIR/.cache-drop; _rcd_now=$(_go_uptime_s); _rcd_last=
    [ ! -f "$_rcd_mark" ] || read -r _rcd_last < "$_rcd_mark" || :
    case "$_rcd_now" in ''|*[!0-9]*) return 1 ;; esac
    case "$_rcd_last" in ''|*[!0-9]*) ;; *) [ $((_rcd_now - _rcd_last)) -ge 20 ] || return 1 ;; esac
    awk -v need="$1" '/^(MemFree|Buffers|Cached|SReclaimable):/ {s+=$2} /^Shmem:/ {s-=$2} END {exit !(s >= need)}' \
        "${MEMINFO:-/proc/meminfo}" 2>/dev/null || return 1
    _rcd_to=/proc/sys/vm/drop_caches
    [ -z "${MEMINFO:-}" ] || _rcd_to=${RAM_DROP:-/dev/null}   # a planted meminfo never touches the real cache
    echo "$_rcd_now" > "$_rcd_mark" 2>/dev/null && echo 3 > "$_rcd_to" 2>/dev/null
}
_go_cache_room() {   # growth KiB, reserve KiB — the same question after the drop; an unread answer is a refusal
    _gcr_why=$DAEMON_RAM_WHY
    if _ram_cache_drop $(( $1 + $2 )) && daemon_ram_room "$1" '' "$2"; then
        case "$_drm" in ''|*[!0-9]*) ;; *) return 0 ;; esac
    fi
    DAEMON_RAM_WHY=${DAEMON_RAM_WHY:-$_gcr_why}
    return 1
}
# The verdict without a reservation: GO_CAP / GO_RANK, GO_WHY. GO_POOL_TEST marks a pool refusal with a test in flight.
# 0 — start, 1 — deferred, 2 — no accounting here (old net-tune.sh).
go_judge() {   # family role [id [exclude_key]]
    GO_JUDGED_ID=${3:--}
    # Standalone home and warm AWG launchers also account for other live engines.
    if ! command -v bin_proc_form >/dev/null 2>&1 && [ -f "$ENODIA_DIR/store-lib.sh" ]; then
        . "$ENODIA_DIR/store-lib.sh"
    fi
    GO_CAP=''; GO_WHY=''; GO_RANK=''; GO_RELAXED=0; GO_POOL_TEST=0
    _gj_role=$2
    case "${ENODIA_GO_RETURN_PROBE:-}:$1:$2:${3:-}" in 1:awg:test:awgt0) _gj_role=return ;; esac
    # Only tests can waive settled growth. Never waive a young daemon's startup.
    _gj_young=0
    case "$1:$_gj_role:${3:-}" in xray:test:*|awg:test:quick-awgt0|awg:test:sample-awgt0|awg:test:speed-awgt0) _gj_young=1 ;; esac
    _gj_rows=$(go_live_rows age)
    _gj_intent=$(go_intent_rows)
    _gj_ex_rss=0
    if [ -n "${4:-}" ]; then
        _gj_ex_rss=$(printf '%s\n' "$_gj_rows" | awk -v ex="$4" '($1 " " $2 " " $3) == ex && $5 == "live" { s += $6 + 0 } END { print s + 0 }')
        _gj_rows=$(printf '%s\n' "$_gj_rows" | awk -v ex="$4" '($1 " " $2 " " $3) != ex || $5 != "live"')
        _gj_intent=$(printf '%s\n' "$_gj_intent" | awk -v ex="$4" '($1 " " $2 " " $3) != ex')
    fi
    _gj_road=$(go_main_road)
    # A return replaces the main carrier. Count actual resident daemons plus the
    # prospective road; the probe uses the place of the incoming main.
    if [ "$_gj_role" = return ]; then
        _gj_intent=$(printf '%s\n' "$_gj_intent" | awk -v id="$_gj_road" '$2 == "exit" && $3 == id')
    fi
    _gj_out=$(ENODIA_GO_ROWS=$_gj_rows ENODIA_GO_INTENT=$_gj_intent ENODIA_GO_ROAD=$_gj_road \
        sh "$ENODIA_DIR/net-tune.sh" memlimit-grant "$1" "$_gj_role" "${3:--}" 2>/dev/null | head -n 1)
    case "$_gj_out" in
        'grant '[0-9-]*' '[0-3]) _gj_out=${_gj_out#grant }; GO_RANK=${_gj_out#* }; GO_CAP=${_gj_out%% *}
            [ "$GO_CAP" != - ] || GO_CAP='' ;;
        'defer '[0-3]' '*) _gj_out=${_gj_out#defer }; GO_RANK=${_gj_out%% *}; GO_WHY=${_gj_out#* }
            _go_rows_have_test && GO_POOL_TEST=1
            return 1 ;;
        *) return 2 ;;
    esac
    [ "$GO_RANK" != 0 ] || return 0
    # A pending or young start always pays the full loan. Waive settled growth only for one protected test.
    _gj_relaxed=0
    if [ "${GO_NO_RELAX:-0}" != 1 ] && [ "$_gj_young" = 1 ] && ! _go_rows_have_test && go_oom_policy_ok; then
        _gj_relaxed=1
    fi
    # A launcher without the OOM safety net cannot take the lower handshake charge.
    if [ "$1:$_gj_role:${3:-}:$_gj_relaxed" = awg:test:quick-awgt0:0 ]; then GO_JUDGED_ID=awgt0; fi
    _gj_need=$(go_need_kb "$1" "$_gj_role" "$GO_JUDGED_ID")
    _gj_need=$((_gj_need - _gj_ex_rss)); [ "$_gj_need" -ge 0 ] || _gj_need=0
    _gj_grow=$GO_GROWTH_KB
    [ "$_gj_relaxed" != 1 ] || _gj_grow=0
    _gj_pend_loan=0; _gj_live_loan=0
    while read -r _gj_f _gj_r _gj_i _gj_c _gj_s _gj_rss _gj_age; do
        [ -n "$_gj_s" ] || continue
        if [ "$_gj_s" = pending ] || { [ "$_gj_young" = 1 ] && [ "$_gj_age" = young ]; }; then
            _gj_n=$(go_need_kb "$_gj_f" "$_gj_r" "$_gj_i")
            _gj_pend_loan=$((_gj_pend_loan + _gj_n))
        elif [ "$_gj_r" = test ] && [ "$_gj_age" = young ]; then
            # The pool lets a carrier start beside a check (net-tune.sh). One that has just begun still loads the rest of its RAM.
            case "$_gj_rss" in ''|*[!0-9]*) _gj_rss=0 ;; esac
            _gj_n=$(($(go_need_kb "$_gj_f" test "$_gj_i") - _gj_rss))
            [ "$_gj_n" -ge "$_gj_grow" ] || _gj_n=$_gj_grow
            _gj_pend_loan=$((_gj_pend_loan + _gj_n))
        elif [ "$_gj_grow" -gt 0 ]; then
            _gj_h=$_gj_grow
            case "$_gj_rss" in ''|*[!0-9]*) _gj_rss=0 ;; esac
            case "$_gj_c" in ''|*[!0-9]*) ;; *)
                _gj_h=$((_gj_c * 1024 - _gj_rss))
                [ "$_gj_h" -ge 0 ] || _gj_h=0
                [ "$_gj_h" -le "$_gj_grow" ] || _gj_h=$_gj_grow ;;
            esac
            _gj_live_loan=$((_gj_live_loan + _gj_h))
        fi
    done <<EOF
$_gj_rows
EOF
    _gj_loan=$((_gj_pend_loan + _gj_live_loan))
    _gj_res=$(go_reserve_kb "$1" "$_gj_role" "$_gj_relaxed")
    if daemon_ram_room "$((_gj_need + _gj_loan))" '' "$_gj_res" || _go_cache_room "$((_gj_need + _gj_loan))" "$_gj_res"; then GO_RELAXED=$_gj_relaxed; return 0; fi
    if [ "$_gj_live_loan" -gt 0 ] && [ "$_gj_pend_loan" -gt 0 ]; then
        DAEMON_RAM_WHY="$DAEMON_RAM_WHY, из них $(( (_gj_live_loan + 1023) / 1024 )) МБ — запас на рост работающих и $(( (_gj_pend_loan + 1023) / 1024 )) МБ — запускающиеся демоны"
    elif [ "$_gj_live_loan" -gt 0 ]; then
        DAEMON_RAM_WHY="$DAEMON_RAM_WHY, из них $(( (_gj_live_loan + 1023) / 1024 )) МБ — запас на рост работающих"
    elif [ "$_gj_pend_loan" -gt 0 ]; then
        DAEMON_RAM_WHY="$DAEMON_RAM_WHY, из них $(( (_gj_pend_loan + 1023) / 1024 )) МБ — запускающиеся демоны"
    fi
    GO_WHY="мало свободной памяти ($DAEMON_RAM_WHY)"
    return 1
}
go_admit_unreserved() {
    case "$2" in
        main) return 0 ;;
        exit) [ -n "${3:-}" ] && [ "$3" = "$(go_main_road)" ] && return 0 ;;
    esac
    GO_WHY="${GO_WHY:-не удалось зарезервировать память для Go-демона}"
    return 1
}
go_lock_take() {
    daemon_step_init
    _glt_i=0
    until daemon_admit_try "$GO_ADMIT_LOCK" '' "$1" nosleep proc-ref; do
        _glt_i=$((_glt_i + 1))
        [ "$_glt_i" -lt "${GO_ADMIT_TRIES:-50}" ] || return 1
        daemon_step
    done
    return 0
}
# go_admit family role [id] — 0: a published reservation or main route recovery, 1: deferred (GO_WHY).
# GO_LEASE is exported as ENODIA_GO_LEASE for the launch line's role-aware memlimit-env.
# The lock covers count + verdict + lease only: take it LAST, after the caller's own locks, and wait for readiness outside it;
# go_release once the PID is in /proc or the start failed.
go_admit() {
    if _go_admit_once "$@"; then return 0
    elif [ "$?" != 2 ]; then return 1; fi
    go_search_yield "$2" "${3:-}" || return 1
    _go_admit_once "$@" || return 1
}
_go_admit_once() {   # same arguments; 2 means the budget refused the start
    go_release   # one reservation per launcher at a time: a previous one not handed back is over
    GO_CAP=''; GO_WHY=''; GO_RANK=''; GO_RELAXED=0; GO_POOL_TEST=0
    _ga_st=$(proc_start_id "$$")
    if [ -z "$_ga_st" ]; then
        GO_WHY="не удалось зарезервировать память для Go-демона (нет метки процесса)"
        go_admit_unreserved "$@"; return $?
    fi
    if [ ! -f "$ENODIA_DIR/net-tune.sh" ]; then
        GO_WHY="не удалось зарезервировать память для Go-демона (нет net-tune.sh)"
        go_admit_unreserved "$@"; return $?
    fi
    _ga_tok="$$.$_ga_st"
    if ! go_lock_take "$_ga_tok"; then
        GO_WHY="учёт памяти Go-демонов занят"
        go_admit_unreserved "$@"; return $?
    fi
    _go_leases prune
    _ga_rc=0; go_judge "$@" || _ga_rc=$?
    if [ "$_ga_rc" = 0 ]; then
        if _daemon_priv_dir "$GO_LEASE_DIR"; then
            _GO_SEQ=$((_GO_SEQ + 1))
            _ga_file="$GO_LEASE_DIR/$_ga_tok.$_GO_SEQ"
            _ga_tick=$(proc_start_id self)
            if [ -n "$_ga_tick" ] && (set -C; printf '%s %s %s %s %s\n' "$1" "$2" "$GO_JUDGED_ID" "${GO_CAP:--}" "$_ga_tick" > "$_ga_file") 2>/dev/null; then
                GO_LEASE=$_ga_file
            else
                GO_WHY="не удалось зарезервировать память для Go-демона (запись аренды не удалась)"
            fi
        else
            GO_WHY="не удалось зарезервировать память для Go-демона (каталог учёта не наш)"
        fi
    elif [ "$_ga_rc" != 1 ]; then
        GO_WHY="не удалось зарезервировать память для Go-демона (нет вердикта net-tune.sh)"
    fi
    daemon_admit_drop "$GO_ADMIT_LOCK" "$_ga_tok"
    # The launch line's `net-tune.sh memlimit-env <family> <role> [id]` reads the cap from the lease it is handed in the environment
    # (it answers only for the role the lease names, so a child launching another role is not misled).
    if [ -n "$GO_LEASE" ]; then ENODIA_GO_LEASE=$GO_LEASE; export ENODIA_GO_LEASE; return 0; fi
    [ "$_ga_rc" != 1 ] || return 2
    go_admit_unreserved "$@"
}
# A search over the Proton list holds its probe for up to half an hour (AX3600, 30.12.2026: a MASQUE exit stayed down for as long).
# A real connection takes that place; the search keeps its rows and goes on by itself once there is room.
go_search_yield() {   # role id
    case "$1:$2" in *:free) return 1 ;; main:*|exit:*|home:*) ;; *) return 1 ;; esac
    [ -s "${ENODIA_PROTON_RAM:-/tmp}/enodia-proton.pid" ] && [ -f "$ENODIA_DIR/proton.sh" ] || return 1
    sh "$ENODIA_DIR/proton.sh" carrier-yield >/dev/null 2>&1
}
go_lease_matches() {   # lease path, family, role, id
    [ -n "$1" ] && [ -f "$1" ] && [ ! -L "$1" ] &&
        read -r _gal_f _gal_r _gal_i _gal_rest < "$1" 2>/dev/null &&
        [ "$_gal_f $_gal_r $_gal_i" = "$2 $3 ${4:--}" ]
}
go_admit_log() {   # family role id log_prefix [replaced live role] -> 0 admitted (or reused), 7 deferred
    go_lease_matches "$GO_LEASE" "$1" "$2" "$3" && return 0
    go_admit "$1" "$2" "$3" "${5:-}"
    [ "$?" = 1 ] || return 0
    log "$4 — $GO_WHY"
    return 7
}
go_slot_road_before() {
    [ -s "$ENODIA_STATE/.cfg-via" ] && [ -f "$ENODIA_DIR/transport.sh" ] || return 0
    sh "$ENODIA_DIR/transport.sh" slot-road-before "$@"
}
go_release() {
    if [ -n "$GO_LEASE" ]; then
        if [ "$GO_LAUNCHING" = 0 ]; then
            rm -f "$GO_LEASE"
        elif _go_lease_read "$GO_LEASE" && [ -n "$_gl_pid" ] && ! _go_lease_child; then
            rm -f "$GO_LEASE"
        fi
    fi
    GO_LEASE=''; GO_LAUNCHING=0; GO_RELAXED=0; unset ENODIA_GO_LEASE
    return 0
}
# The child claims the lease before attempting exec. If pruning wins the lock after a killed launcher,
# an unaccounted optional child cannot start. A child already in exec stays charged regardless of its parent.
go_handoff() {
    _gh_st=$(proc_start_id "$$")
    [ -n "$_gh_st" ] || return 1
    _gh_tok="$$.$_gh_st"
    go_lock_take "$_gh_tok" || return 1
    _gh_rc=1
    if [ -f "$1" ] && _go_lease_read "$1"; then
        _gh_tmp=$(mktemp "$GO_LEASE_DIR/.handoff.XXXXXX")
        if [ -n "$_gh_tmp" ]; then
            printf '%s\n%s %s\n' "$_gl_line" "$$" "$_gh_st" > "$_gh_tmp" && mv -f "$_gh_tmp" "$1" && _gh_rc=0
            [ "$_gh_rc" = 0 ] || rm -f "$_gh_tmp"
        fi
    fi
    daemon_admit_drop "$GO_ADMIT_LOCK" "$_gh_tok"
    return "$_gh_rc"
}
go_launch() {
    [ -z "$GO_LEASE" ] || GO_LAUNCHING=1
    daemon_exec_nofile "$@"
}
go_handoff_code() {
    [ -n "$GO_LEASE" ] || return 0
    printf '%s' 'if [ -f "$1" ]; then . "$1"; fi; go_handoff "$ENODIA_GO_LEASE" || [ "$2" = 0 ] || exit 1; unset ENODIA_GO_LEASE; '
}
# A start through start-stop-daemon is visible as the daemon once its pidfile's PID executes the program (`env`/`sh` before it would
# be counted by nobody): release then, or once that PID is gone. Past this short wait the child's reference protects the lease.
go_release_pidfile() {   # pidfile, program file name
    [ -n "$GO_LEASE" ] || return 0
    daemon_step_init; _grp_i=0
    while [ "$_grp_i" -lt 10 ]; do
        _grp_p=$(cat "$1" 2>/dev/null | tr -cd '0-9')
        if [ -n "$_grp_p" ]; then
            [ -d "$GO_PROC/$_grp_p" ] || break
            case "$(ls -l "$GO_PROC/$_grp_p/exe" 2>/dev/null)" in *"/$2"|*"/$2 (deleted)") break ;; esac
        fi
        daemon_step; _grp_i=$((_grp_i + 1))
    done
    [ "$_grp_i" -lt 10 ] && go_release
    return 0
}

# The download, installer and component engine share one admission token.
UPDATE_WORK_LOCK=${ENODIA_UPDATE_WORK_LOCK:-/tmp/enodia-update-work.lock}
update_work_ref_alive() {
    _uw_ref=
    [ -f "$1" ] && [ ! -L "$1" ] && read -r _uw_ref < "$1" &&
        proc_ref_alive "${_uw_ref%%.*}" "${_uw_ref#*.}"
}
update_work_alive() {
    [ ! -L "$UPDATE_WORK_LOCK" ] &&
        { [ -z "${1:-}" ] || [ "$(cat "$UPDATE_WORK_LOCK/kind" 2>/dev/null)" = "$1" ]; } &&
        { update_work_ref_alive "$UPDATE_WORK_LOCK/tok" || update_work_ref_alive "$UPDATE_WORK_LOCK/worker"; }
}

# Shared kernel-serialized admission lock for /tmp/enodia-xray-test.admit
# (xray-test.sh, packages.sh, xray-profile-lib.sh). Non-blocking `flock -x -n 9`
# on a stable inode inside a private 0700 owner-only dir (never a shared-/tmp
# FIFO/symlink target), with an atomic `mkdir` meta-lock fallback on firmware
# without `flock`, serializes stale-owner checks, reaping, atomic replacement
# and token-verified writes/release. Also checks `$1/sup.pid` and `$1/xray.pid`
# so a dying CGI/importer/updater never opens admission while its child runs.
_DAEMON_ADMIT_SEQ=0
_daemon_priv_dir() {   # $1 = dir -> 0 if private 0700 dir owned by the current uid
    if [ ! -e "$1" ] && [ ! -L "$1" ]; then
        ( umask 077; mkdir "$1" ) 2>/dev/null || :
    fi
    # The owner is `test -O` (the shell's own, the effective uid), the mode has no builtin.
    [ ! -L "$1" ] && [ -d "$1" ] && [ -O "$1" ] && [ "$(stat -c %a "$1" 2>/dev/null)" = 700 ]
}
_daemon_admit_dir() {   # $1 = lock dir -> sets _DAF_DIR (private 0700 owner-only) and _DAF_BASE
    _DAF_DIR=''; _DAF_BASE=''
    # A claim costs a tick a few of these: names are cut by the shell, not by dirname/basename.
    case "$1" in */*) _daf_d=${1%/*}/.enodia-flock.d ;; *) _daf_d=./.enodia-flock.d ;; esac
    _daemon_priv_dir "$_daf_d" || return 1
    _DAF_DIR=$_daf_d; _DAF_BASE=${1##*/}
}

# Serialize a short-lived script command and its children without leaking a
# lock fd into a daemon it starts. Only the admitting shell owns the claim.
daemon_command_claim() {   # $1 = lock dir, $2 = seconds to wait
    _dcc_start=$(proc_start_id "$$") || return 1
    _dcc_token="$$.$_dcc_start"
    _dcc_left=$2
    until daemon_admit_try "$1" '' "$_dcc_token" nosleep proc-ref; do
        [ "$_dcc_left" -gt 0 ] || return 1
        sleep 1
        _dcc_left=$((_dcc_left - 1))
    done
    _dcc_lock=$1
    trap 'daemon_admit_drop "$_dcc_lock" "$_dcc_token" >/dev/null 2>&1' EXIT
    trap 'exit 1' HUP INT TERM PIPE
}
_daemon_admit_flock_file() {   # $1 = lock dir -> sets _DAF_PATH (regular file in private 0700 dir)
    _DAF_PATH=''
    _daemon_admit_dir "$1" || return 1
    _daf_f="$_DAF_DIR/$_DAF_BASE.flock"
    if [ -e "$_daf_f" ] || [ -L "$_daf_f" ]; then
        [ ! -L "$_daf_f" ] && [ -f "$_daf_f" ] && [ -O "$_daf_f" ] || return 1
    fi
    _DAF_PATH=$_daf_f
    return 0
}
_daemon_admit_mlock_take() {   # $1 = mlock dir, $2 = wait secs (0 = try once) -> 0 acquired
    _dam_i=0
    while ! mkdir "$1" 2>/dev/null; do
        _dam_m=$(date -r "$1" +%s 2>/dev/null)
        case "$_dam_m" in
            ''|*[!0-9]*) ;;
            *)
                if [ $(( $(date +%s) - _dam_m )) -gt 10 ]; then   # clock-raw: meta-lock lives milliseconds
                    mv "$1" "$1.stale.$$" 2>/dev/null && rm -rf "$1.stale.$$" 2>/dev/null
                    mkdir "$1" 2>/dev/null && return 0
                fi ;;
        esac
        [ "$_dam_i" -ge "${2:-0}" ] && return 1
        sleep 1; _dam_i=$((_dam_i+1))
    done
    return 0
}
pkg_lock_publish() {
    echo $$ > "$1/pid" || return 1
    printf '%s\n' "$3" > "$1/tok" || return 1
    # The worker may die before its lock helper. Never publish after its
    # parent has reaped the lease, even if the helper was waiting for flock.
    proc_ref_alive "$$" "${3#*.}" && mv "$1" "$2"
}
daemon_pkg_take() {
    PKG_LOCK_TOKEN=${1:-}
    if [ -z "$PKG_LOCK_TOKEN" ]; then
        _dpt_start=$(proc_start_id "$$") && [ -n "$_dpt_start" ] || return 1
        PKG_LOCK_TOKEN="$$.$_dpt_start"
    fi
    daemon_admit_try "$LOCK" 'packages\.sh|proto-install\.sh' "$PKG_LOCK_TOKEN" '' component
}
daemon_admit_child_alive() (
    if [ -f "$1/sup.pid" ]; then
        _dac_pid=$(cat "$1/sup.pid" 2>/dev/null | tr -cd '0-9')
        [ -n "$_dac_pid" ] && pid_runs "$_dac_pid" "$2|sh|ash|bash" && exit 0
    fi
    if [ -f "$1/xray.pid" ]; then
        _dac_pid=$(cat "$1/xray.pid" 2>/dev/null | tr -cd '0-9')
        [ -n "$_dac_pid" ] && pid_runs "$_dac_pid" xray && exit 0
    fi
    exit 1
)

daemon_admit_try() {   # $1 = lock dir, $2 = holder regex, $3 = token, [$4 = nosleep], [$5 = proc-ref: token is pid.start]
    case "$3" in *[!A-Za-z0-9._-]*) _dat_tok=$(printf '%s' "$3" | tr -cd 'A-Za-z0-9._-') ;; *) _dat_tok=$3 ;; esac
    [ -n "$_dat_tok" ] || _dat_tok="$$"
    (
        _dat_ml=''
        if command -v flock >/dev/null 2>&1; then
            _daemon_admit_flock_file "$1" || exit 1
            [ -e "$_DAF_PATH" ] || ( umask 077; : >> "$_DAF_PATH" ) 2>/dev/null || exit 1
            [ ! -L "$_DAF_PATH" ] && [ -f "$_DAF_PATH" ] || exit 1
            exec 9>>"$_DAF_PATH" || exit 1
            flock -x -n 9 || exit 1
        else
            _daemon_admit_dir "$1" || exit 1
            _dat_ml="$_DAF_DIR/$_DAF_BASE.mlock"
            _daemon_admit_mlock_take "$_dat_ml" 0 || exit 1
            trap 'rmdir "$_dat_ml" 2>/dev/null' EXIT
            trap 'exit 1' INT TERM HUP PIPE
        fi
        _dat_owner=$$
        _dat_rws=''; _dat_rwid=''; _dat_rwork=''; _dat_rworkid=''
        if [ "${5:-}" = proc-ref ] || [ "${5:-}" = update ]; then
            _dat_owner=${3%%.*}
            proc_ref_alive "$_dat_owner" "${3#*.}" || exit 1
            # Ref-mode claims live in a private parent. Check the process
            # generation, including when the owner is a shell subshell.
            if [ -e "$1" ] || [ -L "$1" ]; then
                [ -d "$1" ] && [ ! -L "$1" ] || exit 1
                _dat_claim=''
                if [ -f "$1/tok" ] && [ ! -L "$1/tok" ]; then
                    read -r _dat_claim < "$1/tok"
                fi
                proc_ref_alive "${_dat_claim%%.*}" "${_dat_claim#*.}" && exit 1
                if [ "${5:-}" = update ]; then
                    update_work_ref_alive "$1/worker" && exit 1
                    if [ -f "$1/ws" ] && [ ! -L "$1/ws" ]; then read -r _dat_rws < "$1/ws" || :; fi
                    if [ -f "$1/ws_id" ] && [ ! -L "$1/ws_id" ]; then read -r _dat_rwid < "$1/ws_id" || :; fi
                    if [ -f "$1/work" ] && [ ! -L "$1/work" ]; then read -r _dat_rwork < "$1/work" || :; fi
                    if [ -f "$1/work_id" ] && [ ! -L "$1/work_id" ]; then read -r _dat_rworkid < "$1/work_id" || :; fi
                fi
                mv "$1" "$1.stale.$_dat_tok" 2>/dev/null && rm -rf "$1.stale.$_dat_tok" 2>/dev/null || exit 1
            fi
        elif [ -d "$1" ]; then
            _dat_live=1
            # Check supervisor and xray child PIDs first (zero sleep): an empty $1/pid during
            # publication or a dead CGI with live sup.pid/xray.pid stays busy immediately (R6-M4).
            daemon_admit_child_alive "$1" "$2" && _dat_live=0
            if [ "$_dat_live" != 0 ]; then
                _dat_p=$(cat "$1/pid" 2>/dev/null | tr -cd '0-9')
                if [ -n "$_dat_p" ]; then
                    pid_runs "$_dat_p" "$2" && _dat_live=0
                elif [ "${4:-}" = nosleep ]; then
                    # Budget exhausted: do not sleep 1s waiting for PID publication; stay conservatively busy.
                    exit 1
                elif command -v lbl_lock_live >/dev/null 2>&1; then
                    lbl_lock_live "$1" "$2" && _dat_live=0
                else
                    sleep 1
                    _dat_p=$(cat "$1/pid" 2>/dev/null | tr -cd '0-9')
                    [ -n "$_dat_p" ] && pid_runs "$_dat_p" "$2" && _dat_live=0
                fi
            fi
            [ "$_dat_live" != 0 ] || exit 1
            mv "$1" "$1.stale.$_dat_tok" 2>/dev/null && rm -rf "$1.stale.$_dat_tok" 2>/dev/null || exit 1
        fi
        if [ "${5:-}" = component ]; then
            # USB treats the directory itself as busy. Publish a complete
            # generation under the same serialization as daemon_admit_drop.
            [ ! -e "$1" ] && [ ! -L "$1" ] || exit 1
            _dat_dir=$(umask 077; mktemp -d "$1.new.XXXXXX") || exit 1
            if ! pkg_lock_publish "$_dat_dir" "$1" "$3"; then
                rm -rf "$_dat_dir" 2>/dev/null
                exit 1
            fi
            exit 0
        fi
        _dat_created=0
        if mkdir "$1" 2>/dev/null; then
            _dat_created=1
            if printf '%s\n' "$_dat_owner" > "$1/pid" 2>/dev/null && printf '%s\n' "$3" > "$1/tok" 2>/dev/null; then
                if [ -n "$_dat_rws" ] && [ -n "$_dat_rwid" ]; then
                    printf '%s\n' "$_dat_rws" > "$1/reclaim_ws" 2>/dev/null || :
                    printf '%s\n' "$_dat_rwid" > "$1/reclaim_ws_id" 2>/dev/null || :
                fi
                if [ -n "$_dat_rwork" ] && [ -n "$_dat_rworkid" ]; then
                    printf '%s\n' "$_dat_rwork" > "$1/reclaim_work" 2>/dev/null || :
                    printf '%s\n' "$_dat_rworkid" > "$1/reclaim_work_id" 2>/dev/null || :
                fi
                exit 0
            fi
        fi
        if [ "$_dat_created" = 1 ] && [ -d "$1" ]; then
            mv "$1" "$1.fail.$_dat_tok" 2>/dev/null && rm -rf "$1.fail.$_dat_tok" 2>/dev/null
        fi
        exit 1
    )
}
daemon_admit_write() {   # $1 = lock dir, $2 = tok, $3 = file, $4 = val, [$5 = wait secs (default 0)]
    [ -n "$2" ] || return 1
    (
        _daw_w=${5:-0}
        _daw_ml=''
        if command -v flock >/dev/null 2>&1; then
            _daemon_admit_flock_file "$1" || exit 1
            [ -e "$_DAF_PATH" ] || ( umask 077; : >> "$_DAF_PATH" ) 2>/dev/null || exit 1
            [ ! -L "$_DAF_PATH" ] && [ -f "$_DAF_PATH" ] || exit 1
            exec 9>>"$_DAF_PATH" || exit 1
            _daw_i=0
            while ! flock -x -n 9; do
                [ "$_daw_i" -ge "$_daw_w" ] && exit 1
                sleep 1; _daw_i=$((_daw_i+1))
            done
        else
            _daemon_admit_dir "$1" || exit 1
            _daw_ml="$_DAF_DIR/$_DAF_BASE.mlock"
            _daemon_admit_mlock_take "$_daw_ml" "$_daw_w" || exit 1
            trap 'rmdir "$_daw_ml" 2>/dev/null' EXIT
            trap 'exit 1' INT TERM HUP PIPE
        fi
        [ -d "$1" ] && [ "$(cat "$1/tok" 2>/dev/null)" = "$2" ] || exit 1
        printf '%s\n' "$4" > "$1/$3" 2>/dev/null
    )
}
daemon_admit_drop() {   # $1 = lock dir, $2 = generation token
    [ -n "$2" ] || return 0
    case "$2" in *[!A-Za-z0-9._-]*) _dad_tok=$(printf '%s' "$2" | tr -cd 'A-Za-z0-9._-') ;; *) _dad_tok=$2 ;; esac
    [ -n "$_dad_tok" ] || _dad_tok="$$"
    (
        _dad_ml=''
        if command -v flock >/dev/null 2>&1; then
            _daemon_admit_flock_file "$1" || exit 1
            [ -e "$_DAF_PATH" ] || ( umask 077; : >> "$_DAF_PATH" ) 2>/dev/null || exit 1
            [ ! -L "$_DAF_PATH" ] && [ -f "$_DAF_PATH" ] || exit 1
            exec 9>>"$_DAF_PATH" || exit 1
            _dad_i=0
            while ! flock -x -n 9; do
                _dad_i=$((_dad_i+1))
                [ "$_dad_i" -ge 5 ] && exit 1
                sleep 1
            done
        else
            _daemon_admit_dir "$1" || exit 1
            _dad_ml="$_DAF_DIR/$_DAF_BASE.mlock"
            _daemon_admit_mlock_take "$_dad_ml" 5 || exit 1
            trap 'rmdir "$_dad_ml" 2>/dev/null' EXIT
            trap 'exit 1' INT TERM HUP PIPE
        fi
        if [ -d "$1" ] && [ ! -L "$1" ] && [ -f "$1/tok" ] && [ ! -L "$1/tok" ] &&
            [ "$(cat "$1/tok" 2>/dev/null)" = "$2" ]; then
            mv "$1" "$1.rel.$_dad_tok" 2>/dev/null && rm -rf "$1.rel.$_dad_tok" 2>/dev/null
        fi
        # Callers release claims from EXIT traps. On stock ash the nested
        # EXIT trap can be suppressed, so release this meta-lock here.
        if [ -n "$_dad_ml" ]; then
            trap - EXIT
            rmdir "$_dad_ml" 2>/dev/null
        fi
        exit 0
    )
}

# A listening SOCKS port precedes the first observatory round. Retry actual
# egress while THIS process is in its bounded first-probe window. A usable fallback
# can finish immediately; no fixed sleep can guess when probes finish.
# Linux /proc starttime uses USER_HZ=100 on all supported router architectures.
XRAY_EGRESS_TIMEOUT=8   # one egress attempt, shared by readiness and health
daemon_xray_ready() {
    command -v xp_pool >/dev/null 2>&1 || return 0
    _dxr_pid=; { IFS= read -r _dxr_pid < "$1" || :; } 2>/dev/null
    case "$_dxr_pid" in *[!0-9]*) _dxr_pid=$(tr -cd '0-9' 2>/dev/null < "$1") ;; esac
    _dxr_start=; [ -z "$_dxr_pid" ] || _dxr_start=$(proc_start_id "$_dxr_pid")
    _dxr_mark="$1.pool-ready"
    _dxr_mp=''; _dxr_ms=''; _dxr_end=''
    if [ -r "$_dxr_mark" ]; then read -r _dxr_mp _dxr_ms _dxr_end < "$_dxr_mark" || true; fi
    # The mark is about THIS daemon (pid and start) and the program reads its config once, at the start: `single` = asked and not a pool.
    # A config written after the mark is asked again. Without this the question cost thirty processes in every health check.
    if [ "$_dxr_end" = single ]; then
        [ "$_dxr_mp $_dxr_ms" != "$_dxr_pid $_dxr_start" ] || [ -z "$_dxr_start" ] || [ "$2" -nt "$_dxr_mark" ] || return 0
        _dxr_mp=''
    fi
    if ! xp_pool "$2"; then
        # Kept only on a proven answer: a parser that could not run says «not a pool» too, and that must be asked again.
        [ -n "$_dxr_start" ] && [ -n "$(xp_members "$2" endpoints 2>/dev/null)" ] || return 0
        if [ -f "$ENODIA_DIR/label-lib.sh" ]; then . "$ENODIA_DIR/label-lib.sh"; fi
        ! command -v lbl_commit_out >/dev/null 2>&1 || lbl_commit_out "$_dxr_mark" printf '%s %s single\n' "$_dxr_pid" "$_dxr_start" || :
        return 0
    fi
    command -v uptime_s >/dev/null 2>&1 || {
        if [ -f "$ENODIA_DIR/clock-lib.sh" ]; then . "$ENODIA_DIR/clock-lib.sh"; fi
    }
    command -v uptime_s >/dev/null 2>&1 || uptime_s() { _cl_u=; { read -r _cl_u _cl_r < /proc/uptime || :; } 2>/dev/null; _cl_u=${_cl_u%%.*}; case "$_cl_u" in ''|*[!0-9]*) _cl_u=999999999 ;; esac; echo "$_cl_u"; }
    [ -n "$_dxr_start" ] || return 1
    if [ "$_dxr_mp" != "$_dxr_pid" ] || [ "$_dxr_ms" != "$_dxr_start" ]; then
        _dxr_end=$(( $(uptime_s)+30 ))
        if [ -f "$ENODIA_DIR/label-lib.sh" ]; then . "$ENODIA_DIR/label-lib.sh"; fi
        command -v lbl_commit_out >/dev/null 2>&1 || return 1
        lbl_commit_out "$_dxr_mark" printf '%s %s %s\n' "$_dxr_pid" "$_dxr_start" "$_dxr_end" || return 1
    fi
    [ "$_dxr_end" != ready ] || return 0
    case "$_dxr_end" in ''|*[!0-9]*) return 1 ;; esac
    # Keep the daemon's stored window for later checks.
    _dxr_until=$_dxr_end
    if [ "${IP_PROBE_PRECHECK:-0}" = 1 ] && [ "${IP_PROBE_END:-$_dxr_end}" -lt "$_dxr_end" ]; then
        _dxr_until=$IP_PROBE_END
    fi
    command -v probe_egress_ok >/dev/null 2>&1 || probe_egress_ok() { [ -n "$(probe_ext_ip "$1" "$2")" ]; }
    daemon_step_init
    while :; do
        pid_runs "$_dxr_pid" 'xray' || { DAEMON_WAIT_WHY='xray exited during pool warm-up'; return 1; }
        _dxr_timeout=$((_dxr_until - $(uptime_s)))
        [ "$_dxr_timeout" -gt 0 ] || break
        [ "$_dxr_timeout" -le "$XRAY_EGRESS_TIMEOUT" ] || _dxr_timeout=$XRAY_EGRESS_TIMEOUT
        if ( IP_PROBE_END=$_dxr_until; probe_egress_ok "--socks5-hostname 127.0.0.1:$3" "$_dxr_timeout" "${HEALTH_ALT:-1}" ); then
            lbl_commit_out "$_dxr_mark" printf '%s %s ready\n' "$_dxr_pid" "$_dxr_start" || return 1
            DAEMON_WAIT_WHY=''; return 0
        fi
        [ "$(uptime_s)" -lt "$_dxr_until" ] || break
        daemon_step
    done
    DAEMON_WAIT_WHY='pool has no usable egress after bounded observatory warm-up'
    return 1
}
# A diagnostic keeps PID start identity when stopping its own detached work.
proc_start_id() {
	case "$1" in self) ;; ''|*[!0-9]*|0|1) return 1 ;; esac
	# Field 22 of the line, counted after the LAST «) » (a process name may hold spaces and brackets); a zombie has no generation.
	# By the shell: locks ask it several times a tick, and each awk was one more process.
	_psi_l=; { IFS= read -r _psi_l < "${2:-/proc}/$1/stat"; } 2>/dev/null || [ -n "$_psi_l" ] || return 1
	_psi_l=${_psi_l##*') '}
	case "$_psi_l" in 'Z '*) return 0 ;; esac
	_psi_i=19
	while [ "$_psi_i" -gt 0 ]; do
		case "$_psi_l" in *' '*) _psi_l=${_psi_l#* } ;; *) return 0 ;; esac
		_psi_i=$((_psi_i - 1))
	done
	printf '%s\n' "${_psi_l%% *}"
}

proc_ref_alive() { [ -n "$2" ] && [ "$(proc_start_id "$1")" = "$2" ]; }

sel_trial() {
    unset ENODIA_SELECTION_TOKEN ENODIA_SELECTION_INPUT
    ENODIA_SELECTION_TOKEN=$(sh "$ENODIA_DIR/transport.sh" select-trial "$@") || return "$?"
    ENODIA_SELECTION_INPUT="$ENODIA_STATE/.selection/B"
    export ENODIA_SELECTION_TOKEN ENODIA_SELECTION_INPUT
}
sel_trial_accept() {
    sh "$ENODIA_DIR/transport.sh" select-trial-accept || return 1
    unset ENODIA_SELECTION_TOKEN ENODIA_SELECTION_INPUT
}
sel_trial_recover() {
    sh "$ENODIA_DIR/transport.sh" select-abort || return 1
    unset ENODIA_SELECTION_TOKEN ENODIA_SELECTION_INPUT
}

# The selection owner records the carrier the plugin is about to route.
carrier_trial_track() (
    [ -n "${ENODIA_SELECTION_TOKEN:-}" ] || return 0
    pid_runs "$4" "$5" || return 1
    _ctt_start=$(proc_start_id "$4") && [ -n "$_ctt_start" ] &&
        _ctt_boot=$(cat /proc/sys/kernel/random/boot_id) &&
        _ctt_index=$(cat "/sys/class/net/$3/ifindex") || return 1
    sh "$ENODIA_DIR/transport.sh" select-track "$ENODIA_SELECTION_TOKEN" "$2" "$_ctt_boot" "$1" "$4" "$_ctt_start" "$3" "$_ctt_index"
)

# A reused PID, device name or same-kind replacement cannot authorize down.
# The carrier's route may survive the recorded process.
carrier_trial_down() (
    _ctd_now=$1 _ctd_match=$2 _ctd_table=$3 _ctd_down=$4
    shift 4
    read -r _ctd_boot _ctd_pid _ctd_start _ctd_iface _ctd_index <<EOF
$1
EOF
    [ "$_ctd_boot" = "$(cat /proc/sys/kernel/random/boot_id)" ] || return 2
    [ -z "$_ctd_now" ] || [ "$_ctd_now" = "$_ctd_pid" ] || return 2
    if [ -d "/proc/$_ctd_pid" ]; then
        proc_ref_alive "$_ctd_pid" "$_ctd_start" && pid_runs "$_ctd_pid" "$_ctd_match" || return 2
    fi
    _ctd_route=$(ip route show table "$_ctd_table" 2>/dev/null) || { ip_routes_absent "$_ctd_table" || return 1; _ctd_route=; } # not-wan: compare this plugin's route before release
    if [ -n "$_ctd_route" ]; then
        printf '%s\n' "$_ctd_route" | awk -v dev="$_ctd_iface" '$1=="default" {
            n++; for(i=2;i<NF;i++) if($i=="dev" && $(i+1)==dev) owned++
        } END { exit !(n==1 && owned==1) }' || return 2
    elif [ -z "$_ctd_now" ]; then return 3
    fi
    [ "$(cat "/sys/class/net/$_ctd_iface/ifindex" 2>/dev/null)" = "$_ctd_index" ] || return 2
    shift
    "$_ctd_down" "$@"
)

proc_ref_tree_kill() (
	proc_ref_alive "$1" "$2" || exit 0
	_prtk_root=$1; _prtk_ref=$2; _prtk_seen=''; _prtk_round=0
	while proc_ref_alive "$_prtk_root" "$_prtk_ref" && [ "$_prtk_round" -lt 8 ]; do
		_prtk_new=0
		for _prtk_p in $(proc_tree "$_prtk_root"); do
			case " $_prtk_seen " in *" $_prtk_p:"*) continue ;; esac
			_prtk_s=$(proc_start_id "$_prtk_p"); [ -n "$_prtk_s" ] || continue
			proc_ref_alive "$_prtk_p" "$_prtk_s" && kill -STOP "$_prtk_p" 2>/dev/null
			_prtk_seen="$_prtk_seen $_prtk_p:$_prtk_s"; _prtk_new=1
		done
		[ "$_prtk_new" = 1 ] || break
		_prtk_round=$((_prtk_round + 1))
	done
	for _prtk_r in $_prtk_seen; do
		_prtk_p=${_prtk_r%:*}; _prtk_s=${_prtk_r#*:}
		if proc_ref_alive "$_prtk_p" "$_prtk_s"; then kill -TERM "$_prtk_p" 2>/dev/null; kill -CONT "$_prtk_p" 2>/dev/null; fi
	done
	sleep 1
	for _prtk_r in $_prtk_seen; do
		_prtk_p=${_prtk_r%:*}; _prtk_s=${_prtk_r#*:}
		proc_ref_alive "$_prtk_p" "$_prtk_s" && kill -KILL "$_prtk_p" 2>/dev/null
	done
	exit 0
)
# A cold carrier only needs a Proton handoff while an input or a worker exists.
awg_proton_handoff() {
    if [ -f "$ENODIA_DIR/proton.sh" ]; then
        for _aph_dir in "${ENODIA_PROTON_RAM:-/tmp}"/enodia-proton.input.* "${ENODIA_PROTON_RAM:-/tmp}"/enodia-proton.work.*; do
            [ -d "$_aph_dir" ] && [ ! -L "$_aph_dir" ] || continue
            sh "$ENODIA_DIR/proton.sh" "$@"
            _aph_rc=$?
            [ "$_aph_rc" = 2 ] || return "$_aph_rc"   # Older Proton has neither handoff verb.
            break
        done
    fi
    [ "$1" != carrier-setconf ] || "$ENODIA_BIN/awg" setconf "$2" "$3"
}

# Compare sets: a userspace WireGuard daemon can enumerate peers in any order.
awg_peers_match() {   # awg binary, interface, config; 2 if live peers cannot be read
    local _ap_expected _ap_live
    [ -s "$3" ] || return 1
    _ap_expected=$(awk -F= 'NF>1 {
        field=$1; gsub(/[[:space:]]/, "", field)
        if (tolower(field)!="publickey") next
        sub(/^[^=]*=/, ""); sub(/#.*/, ""); print
    }' "$3" 2>/dev/null | tr -d ' \t\r' | sort -u)
    [ -n "$_ap_expected" ] || return 1
    [ -n "$1" ] || return 2
    _ap_live=$("$1" show "$2" peers 2>/dev/null) || return 2
    _ap_live=$(printf '%s\n' "$_ap_live" | tr -d ' \t\r' | sort -u)
    [ -n "$_ap_live" ] || return 2
    [ "$_ap_live" = "$_ap_expected" ]
}

carrier_endpoint() {   # slot ID or empty for main, IPv4 rows, [typed key], [held IPv4 rows], [dial names]
    [ -f "$APPLY_BYPASS" ] || return 0
    if [ -n "$1" ]; then
        sh "$APPLY_BYPASS" endpoint-slot-set "$@" >/dev/null
    else
        shift
        sh "$APPLY_BYPASS" endpoint-set "$@" >/dev/null
    fi
}
