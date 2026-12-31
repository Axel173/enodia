#!/bin/sh
# label-lib.sh — ОБЩЕЕ ХРАНИЛИЩЕ «КЛЮЧ ⇥ СВОЁ ИМЯ» для меток панели. Сорсится, сам ничего не делает.
#
# ЗАЧЕМ. Меток у панели две, и механика у них одна: свои имена УСТРОЙСТВ (dev-names.sh, ключ — MAC) и свои имена КОНФИГОВ
# (cfg-names.sh, ключ — «вид/имя файла»: в имя файла роутер кладёт только [A-Za-z0-9_.-], а человек назвал сервер
# «Frankfurt 🇩🇪 vps»). Каждая метка — read-modify-write целого файла несколькими писателями (две вкладки панели), и каждая
# отдаётся в JSON всего списка, где один управляющий байт из руками правленного файла ронял весь экран (ревью 27.09.2026).
# Вторая копия этой механики разошлась бы с первой на первой же правке — владелец один.
#
# Контракт вызывающего: определить `pid_runs` (daemon-lib.sh или его шим) — лок судит держателя по /proc.
#   lbl_lock_take <лок-каталог> <регулярка cmdline держателя> — 0 взяли, 1 не взяли за 5 с
#   lbl_lock_drop <лок-каталог>
#   lbl_san <текст>                                  — имя человека → строка персиста (stdout)
#   lbl_list <файл> <регулярка ключа> [lower]         — ЕДИНСТВЕННЫЙ разбор: `ключ⇥имя` построчно, ключ — первый на строку
#   lbl_write <файл> <ключ> <имя|пусто> <регулярка ключа> [lower] — записать (пусто = снять), атомарно; 0 — записано
#   lbl_merge <файл> <файл-источник> <регулярка ключа> [lower]   — влить метки источника (у своего ключа побеждает источник)
#   lbl_import <файл> <файл-архива> <ключи привезённого> <регулярка ключа> — импорт бэкапа «по привезённому» (см. функцию)
# …and the project's ONLY «replace a file whole or not at all» (any file, not only labels — see the two functions at the end):
#   lbl_commit <file> <text>                — the text is in a variable; an empty text removes the file
#   lbl_commit_out <file> <command> [args…] — the command's output; an empty output is an empty file
#   lbl_commit_out_as <temp> <file> <command> [args…] — the same, the temp file named by the caller (a file outside our dirs)
#   lbl_grep <grep args…>                   — grep for lbl_commit_out: «nothing selected» is not a failure
#   lbl_without <file> <pattern> [line]     — a producer: the file without the pattern's lines, then the line
LBL_TAB='	'
LBL_CFG_KEY_RE='^(awg|xray|hy2|trusttunnel)/[A-Za-z0-9_.-]+$'
# Anchors in grep match individual lines. Check the value before matching it.
line_fits() {
    case "$1" in *"$LBL_NL"*|*$'\r'*) return 1 ;; esac
    printf '%s\n' "$1" | grep -qEx -e "$2"
}
# Raw CGI form value from $body. Keep the first exact key and leave decoding to the caller.
# Bound ash's glob scans to forms under 2,000 bytes and keep those lookups in the shell.
field() {
    case ${#body} in
        ?|??|???|1???)
            _form_value="&$body"
            _form_value=${_form_value#*"&$1="}
            # With no match the leading ampersand makes the result empty.
            printf '%s' "${_form_value%%&*}" ;;
        *)
            printf '%s' "$body" | CGI_FORM_KEY="$1=" LC_ALL=C awk '
                BEGIN { RS = "&"; key = ENVIRON["CGI_FORM_KEY"]; n = length(key) }
                substr($0, 1, n) == key { printf "%s", substr($0, n + 1); exit }
            ' ;;
    esac
}
lbl_cfg_key() { line_fits "$1" "$LBL_CFG_KEY_RE"; }
lbl_endpoint_key() { sed -n 's/^key=//p' "$@" 2>/dev/null; }
lbl_endpoint_hosts() { sed -n 's/^host=//p' "$@" 2>/dev/null; }
lbl_profile_display() {
    case "$1" in
        pool-*|sub-*-pool-*)
            if printf '%s\n' "$1" | grep -qE '^(sub-[a-z0-9-]+-)?pool-[a-f0-9]{12}(-|$)'; then
                printf '%s' 'Профиль Xray'
                return
            fi ;;
    esac
    printf '%s' "$1"
}
lbl_endpoint_ips() { sed '/^key=/d; /^host=/d' "$@" 2>/dev/null; }
LBL_NL='
'

# Road edits and publication of a path-bound verdict share this lock.
ROAD_HOLDERS='road\.sh|cgi-bin/(backup|ping|action)|xray-batch\.sh'
XT_ROAD_LOCK=/tmp/enodia-xray-test.road
TRY_LOCK=/tmp/enodia-awg-try.lock
TRY_LOCK_HOLDERS='transport(-awg)?\.sh|road\.sh'
LBL_CFG_NAMES_LOCK=/tmp/enodia-cfg-names.lock
LBL_FAV_LOCK=${FAV_LOCK:-/tmp/enodia-server-favs.lock}
LBL_CFG_NAMES_HOLDERS='cfg-names|subs-import\.sh'
LBL_FAV_HOLDERS='server-favs\.sh|subs-import\.sh|cfg-names\.sh'

# The longest registry tag owns the config when subscription prefixes overlap.
sub_owner_tag() {
    awk -F '\t' -v n="$1" -v kind="${2:-}" '
        $1 != "" && index(n, "sub-" $1 "-")==1 && length($1)>length(tag) { tag=$1; url=$2 }
        END { if (kind!="premium" || url ~ /^vpn:\/\//) printf "%s", tag }
    ' "$ENODIA_STATE/.subs" 2>/dev/null || :
}

# The registry namespace owns Premium identity even with mod-subs removed.
sub_premium_cc_ok() {
    case "$1" in [!a-z]*|*[!a-z0-9-]*) return 1 ;; esac
    [ "${#1}" -ge 2 ] && [ "${#1}" -le 16 ]
}
sub_premium_parts() {   # name [print] — optionally print tag, country and protocol
    case "$1" in sub-*-awg|sub-*-vless) ;; *) return 1 ;; esac
    _lpp_tag=$(sub_owner_tag "$1" premium)
    case "$_lpp_tag" in ''|*[!a-z0-9-]*) return 1 ;; esac
    [ "${#_lpp_tag}" -le 16 ] || return 1
    _lpp_tail=${1#sub-"$_lpp_tag"-}
    sub_premium_cc_ok "${_lpp_tail%-*}" || return 1
    [ "$#" = 1 ] || printf '%s %s %s\n' "$_lpp_tag" "${_lpp_tail%-*}" "${_lpp_tail##*-}"
}

CFG_SUBS_RAM=${CFG_SUBS_RAM:-/tmp/}
CFG_SUBS_LOCK="${CFG_SUBS_RAM%/}/enodia-subs-update.lock"
CFG_ROW_HOLDERS='(subs-import|free-vless|heal)\.sh|cgi-bin/action|cgi-bin/backup|road\.sh|slots\.sh|warp\.sh|transport\.sh|cfg-names\.sh'

unpublished_lock_live() {
    local _ul_time
    _ul_time=$(date -r "$1" +%s 2>/dev/null)
    case "$_ul_time" in ''|*[!0-9]*) return 0 ;; esac
    if ! command -v age_since >/dev/null 2>&1; then
        [ -f "$ENODIA_DIR/clock-lib.sh" ] || return 0
        . "$ENODIA_DIR/clock-lib.sh"
    fi
    [ "$(age_since "$_ul_time")" -lt "${2:-1800}" ]
}

cfg_subs_lock_live() {
    local _csl_pid
    [ -d "$1" ] || return 1
    _csl_pid=$(cat "$1/pid" 2>/dev/null)
    case "$_csl_pid" in
        ''|*[!0-9]*) unpublished_lock_live "$1" ;;
        *) pid_runs "$_csl_pid" "$CFG_ROW_HOLDERS" ;;
    esac
}

cfg_subs_job_live() { cfg_subs_lock_live "$CFG_SUBS_LOCK.run"; }

# Preserve the directory/PID format shared with already running importers.
cfg_subs_lock_take() {
    pid_runs "$2" "$CFG_ROW_HOLDERS" || return 1
    lbl_lock_take "$1" "$CFG_ROW_HOLDERS" "$2" row 0
}

cfg_subs_lock_drop() {
    [ -n "$2" ] && [ "$(cat "$1/pid" 2>/dev/null)" = "$2" ] || return 1
    rm -f "$1/pid" && rmdir "$1"
}

cfg_row_lock() { cfg_subs_lock_take "$CFG_SUBS_LOCK" "$1"; }
cfg_row_unlock() { cfg_subs_lock_drop "$CFG_SUBS_LOCK" "$1"; }

# Normal row edits are excluded for the full import. Pruning itself
# takes only the state lease after the importer releases it.
cfg_row_edit_lock() {
    ! cfg_subs_job_live && cfg_row_lock "$1" || return 1
    if cfg_subs_job_live; then cfg_row_unlock "$1"; return 1; fi
    return 0
}

cfg_restore_lock() {
    pid_runs "$1" 'cgi-bin/backup' || return 1
    [ "$(cat "$CFG_SUBS_LOCK/pid" 2>/dev/null)" = "$1" ] || cfg_row_edit_lock "$1"
}
cfg_restore_unlock() { cfg_row_unlock "$1"; }

MOD_SELECTION_HOLDERS='(packages|pkg-install|mod-recover|enodia-restore-apply|speed-cap)\.sh|cgi-bin/(action|backup)'
LBL_FREE_MOD_DIR="${CFG_SUBS_RAM%/}/enodia-free-mod"
lbl_selection_lease_live() {
    [ -f "$1" ] || return 1
    if command -v flock >/dev/null 2>&1; then
        (exec 5<"$1" && ! flock -nx 5)
        return
    fi
    # Older leases are empty and survive reboot. A worker outliving its CGI
    # still inherits fd 5, even if this process cannot run flock.
    [ -r /proc/1/fd ] || return 0
    for _lbl_fd in /proc/[0-9]*/fd/5; do
        [ "$_lbl_fd" -ef "$1" ] && return 0
    done
    return 1
}
# Free job controls use a RAM lease. Flash writers publish their PID before
# checking it, so neither side can enter after missing the other's claim.
lbl_free_mod_take() {
    (umask 077; mkdir "$LBL_FREE_MOD_DIR") 2>/dev/null || :
    [ -d "$LBL_FREE_MOD_DIR" ] && [ ! -L "$LBL_FREE_MOD_DIR" ] && [ -O "$LBL_FREE_MOD_DIR" ] &&
        [ "$(stat -c %a "$LBL_FREE_MOD_DIR")" = 700 ] || return 1
    exec 5>>"$LBL_FREE_MOD_DIR/lease" && flock -nx 5 || return 1
    _lfm_flash="$ENODIA_STATE/.mod-selection.lock"
    { [ ! -d "$_lfm_flash" ] || ! lbl_lock_live "$_lfm_flash" "$MOD_SELECTION_HOLDERS" 2; } &&
        ! lbl_selection_lease_live "$_lfm_flash/lease"
}
LBL_NET_NAMES_LOCK=/tmp/.enodia-net-names.lock
LBL_NET_NAMES_HOLDERS='net-names[.]sh|cgi-bin/backup'

lbl_lock_live() {   # A missing PID can be a holder still publishing it.
    _lp=$(cat "$1/pid" 2>/dev/null | tr -cd '0-9')
    if [ -z "$_lp" ] && [ -n "${3:-}" ]; then unpublished_lock_live "$1" "$3"; return; fi
    [ -n "$_lp" ] || { sleep 1; _lp=$(cat "$1/pid" 2>/dev/null | tr -cd '0-9'); }
    pid_runs "$_lp" "$2"
}
lbl_rule_sweep() {
    _lrs_n=$(ip rule show 2>/dev/null | grep -c "^$1:")
    while [ "$_lrs_n" -gt 0 ] && ip rule del pref "$@" 2>/dev/null; do _lrs_n=$((_lrs_n - 1)); done
}

# Лок-КАТАЛОГ (mkdir атомарен) с ПИДом. Протух — если держателя нет: пид мёртв ИЛИ уже чужой (пиды переиспользуются, а лок в
# /tmp живёт до ребута), либо пида нет дольше, чем живой держатель пишет его (миг после mkdir): держатель умер между mkdir и
# echo. Судим по /proc, а не по возрасту (часы роутера прыгают, C24). Не взять за 5 с — отказ словами, а не тихая потеря правки.
# A guard lives only as long as its open file description. On firmware
# without flock, advertise before scanning: two contenders can both back
# off, but neither can miss a predecessor still inside the critical section.
lbl_fd_busy() {
    read -r _lbl_self _lbl_rest < /proc/self/stat || return 0
    [ -r "/proc/$_lbl_self/fd" ] || return 0
    for _lbl_fd in /proc/[0-9]*/fd/"$1"; do
        [ "$_lbl_fd" = "/proc/$_lbl_self/fd/$1" ] && continue
        [ "$_lbl_fd" -ef "$2" ] && return 0
    done
    return 1
}
lbl_take_guard() {   # caller runs in a subshell
    _lbl_parent=${1%/*}
    _lbl_guard=${CFG_SUBS_RAM%/}/enodia-take-${_lbl_parent##*/}-${1##*/}.guard
    [ ! -L "$_lbl_guard" ] && { [ ! -e "$_lbl_guard" ] || [ -f "$_lbl_guard" ]; } || exit 1
    exec 9>>"$_lbl_guard" || exit 1
    if command -v flock >/dev/null 2>&1; then
        flock -nx 9 || exit 1
    elif lbl_fd_busy 9 "$_lbl_guard"; then
        exit 1
    fi
}

lbl_lock_new() {
    mkdir "$1" 2>/dev/null || return 1
    echo "${3:-$$}" > "$1/pid" 2>/dev/null || { lbl_lock_drop "$1"; return 2; }
    case "$1" in */.mod-selection.lock)
        if lbl_selection_lease_live "$LBL_FREE_MOD_DIR/lease"; then lbl_lock_drop_owned "$1" "${3:-$$}"; return 2; fi ;;
    esac
}
lbl_lock_try() (
    lbl_take_guard "$1"
    [ -d "$1" ] || { lbl_lock_new "$@"; exit $?; }
    # Pin this generation: an owner may drop it and exit during pid_runs.
    [ ! -L "$1" ] && [ ! -L "$1/pid" ] && exec 8<"$1" || exit 1
    _lblp=
    if [ ! -s "$1/pid" ]; then
        # fd 7 spans mkdir through publication on the uncontended path.
        # Check before reading again, even after a long scheduling pause.
        lbl_fd_busy 7 "$_lbl_parent" && exit 1
    fi
    if [ -s "$1/pid" ]; then
        read -r _lblp 2>/dev/null < "$1/pid" || [ -n "$_lblp" ] || exit 1
    fi
    if [ -z "$_lblp" ]; then
        if [ "${4:-}" = row ]; then unpublished_lock_live "$1" && exit 1
        else [ -z "$2" ] || [ "$_lbli" -ge 2 ] || exit 1; fi
    elif [ -z "$2" ]; then
        [ ! -d "/proc/$_lblp" ] || exit 1
    elif [ "${4:-}" != first ] || { [ "$_lblp" != "$$" ] && [ "$_lblp" != "${3:-$$}" ]; }; then
        if pid_runs "$_lblp" "$2"; then exit 1; fi
    fi
    # A CGI may be gone while its synchronous owner is still writing.
    case "$1" in */.mod-selection.lock)
        if lbl_selection_lease_live "$1/lease"; then exit 1; fi ;;
    esac
    [ /proc/self/fd/8 -ef "$1" ] && lbl_lock_drop "$1" || exit 1
    lbl_lock_new "$@"
)
lbl_lock_take() {   # lock, holder pattern (empty = any PID), [owner], [policy], [wait]
    _lbli=0
    while :; do
        lbl_lock_new "$@" 7<"${1%/*}" && return 0
        [ "$?" = 1 ] || return 1
        lbl_lock_try "$@" && return 0
        [ "$?" = 1 ] && [ "$_lbli" -lt "${5:-5}" ] || return 1
        _lbli=$((_lbli+1))
        sleep 1
    done
}
lbl_lock_drop() { rm -rf "$1" 2>/dev/null; }
lbl_lock_drop_owned() {
    [ "$(cat "$1/pid" 2>/dev/null)" = "${2:-$$}" ] || return 0
    lbl_lock_drop "$1"
}

# Prepare a label removal beside the store. Publish only after the owner
# commits the operation the label belongs to.
lbl_stage_drop() {   # store, key, stage
    [ -e "$1" ] || return 0
    [ -f "$1" ] || return 1
    (umask 077; lbl_commit_out "$3" awk -F "$LBL_TAB" -v key="$2" '($1 "") != (key "")' "$1") || return 1
    if cmp -s "$1" "$3"; then rm -f "$3"; fi
}
lbl_publish_drop() {   # store, stage
    [ -f "$2" ] || return 0
    if [ -s "$2" ]; then mv -f "$2" "$1"; else rm -f "$1" "$2"; fi
}

# Имя человека → безопасная строка персиста: таб и переводы строки — в пробел (это разделители TSV, но человеку — пробел),
# прочие управляющие байты, кавычка и обратная косая — вон (JSON), пробелы по краям — вон, подряд идущие — в один.
lbl_san() { printf '%s' "$1" | tr '\t\r\n' '   ' | tr -d '\000-\037"\\' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//; s/[[:space:]][[:space:]]*/ /g'; }

# ЕДИНСТВЕННЫЙ разбор персиста: управляющие байты, кроме таба и перевода строки, кавычку и косую — вон ещё до awk; ключ — без
# пробелов (и строчными, если просили) и только подходящий под регулярку; хвост полей (таб в имени) — пробелом; пустое имя —
# не метка; на ключ — первая строка.
lbl_list() {
    [ -f "$1" ] || return 0
    tr -d '\000-\010\013-\037"\\' < "$1" 2>/dev/null | awk -F"$LBL_TAB" -v kre="$2" -v low="${3:-}" '
    {
        m = $1; if (low != "") m = tolower(m); gsub(/ /, "", m)
        if (m !~ kre) next
        if (m in seen) next
        n = $2; for (i = 3; i <= NF; i++) n = n " " $i
        gsub(/  +/, " ", n); sub(/^ /, "", n); sub(/ $/, "", n)
        if (n == "") next
        seen[m] = 1; print m "\t" n
    }'
}

# Запись: прочие строки — через тот же разбор (руками правленный файл чинится заодно), своя — заменой; пустое имя — снять,
# пустой итог — файл снят. Временный файл сверяем с тем, что хотели записать (полный раздел обрезал бы его молча).
lbl_write() {
    _lblw=$(lbl_list "$1" "$4" "$5" | awk -F"$LBL_TAB" -v m="$2" '($1 "")!=(m "")')
    [ -n "$3" ] && _lblw="${_lblw:+$_lblw$LBL_NL}$2$LBL_TAB$3"
    lbl_commit "$1" "$_lblw"
}
# lbl_merge <файл> <файл-источник> <регулярка ключа> [lower] — влить метки источника (импорт бэкапа): у СВОЕГО ключа побеждает
# источник, прочие метки файла остаются. Оба — через тот же разбор.
lbl_merge() {
    _lblw=$( { lbl_list "$2" "$3" "$4"; lbl_list "$1" "$3" "$4"; } | awk -F"$LBL_TAB" '!($1 in s) { s[$1] = 1; print }')
    lbl_commit "$1" "$_lblw"
}
lbl_cfg_keys() {
    for _lcf in "$1"/configs/*.conf "$1"/xray-configs/*.json "$1"/hy2-configs/*.yaml "$1"/trusttunnel-configs/*.toml; do
        [ -f "$_lcf" ] || continue
        _lcn=${_lcf##*/}
        case "$_lcf" in
            "$1"/configs/*) printf 'awg/%s\n' "${_lcn%.conf}" ;;
            "$1"/xray-configs/*) printf 'xray/%s\n' "${_lcn%.json}" ;;
            "$1"/hy2-configs/*) printf 'hy2/%s\n' "${_lcn%.yaml}" ;;
            "$1"/trusttunnel-configs/*) printf 'trusttunnel/%s\n' "${_lcn%.toml}" ;;
        esac
    done
}

# Backup import BY WHAT THE ARCHIVE BROUGHT ($3 — its keys, one per line): an archive line counts only for a key the archive
# brought (a line stuck in the archive would land on SOMEONE ELSE'S local file of the same name — review s.96, round 3); a
# local line of a key the archive brought is dropped even when the archive has none (it described the replaced file — the
# same review, round 2); other local lines stay. Owners: cfg-names.sh (config names) and road.sh (config roads). No lock here:
# the caller holds its own.
lbl_import() {   # store, archive file (may be absent), brought keys, key regex
    _lbia=""
    if [ -f "$2" ]; then
        while IFS= read -r _lbir || [ -n "$_lbir" ]; do
            [ -n "$_lbir" ] || continue
            case "$LBL_NL$3$LBL_NL" in *"$LBL_NL${_lbir%%"$LBL_TAB"*}$LBL_NL"*) _lbia="${_lbia:+$_lbia$LBL_NL}$_lbir" ;; esac
        done <<EOF
$(lbl_list "$2" "$4")
EOF
    fi
    _lbik=""
    while IFS= read -r _lbir || [ -n "$_lbir" ]; do
        [ -n "$_lbir" ] || continue
        case "$LBL_NL$3$LBL_NL" in *"$LBL_NL${_lbir%%"$LBL_TAB"*}$LBL_NL"*) continue ;; esac
        _lbik="${_lbik:+$_lbik$LBL_NL}$_lbir"
    done <<EOF
$(lbl_list "$1" "$4")
EOF
    lbl_commit "$1" "$(printf '%s\n%s\n' "$_lbia" "$_lbik" | awk -F"$LBL_TAB" 'NF >= 2 && !($1 in s) { s[$1] = 1; print }')"
}

# Записать готовое содержимое АТОМАРНО (пусто = файл снять). Временный файл сверяем с тем, что хотели записать: полный раздел
# обрезал бы его молча.
# Subscription revisions and endpoint identities hash exact bytes on stdin.
# Stock BusyBox omits sha256sum; OpenSSL is also used to verify signed updates.
lbl_sha256() {
	_lbl_digest=$(openssl dgst -sha256 2>/dev/null) || return 1
	_lbl_digest=${_lbl_digest##* }
	case "$_lbl_digest" in *[!0-9a-f]*) return 1 ;; esac
	[ "${#_lbl_digest}" = 64 ] || return 1
	printf '%s\n' "$_lbl_digest"
}

# Keep the vocabulary and diagnostic text together for writers, status and events.
lbl_off_reason() {
    LBL_OFF_BY=$1
    case "$1" in
        user)       LBL_OFF_TEXT='Вы выключили VPN'; LBL_OFF_INTENT='Вы запросили выключение VPN' ;;
        schedule)   LBL_OFF_TEXT='VPN выключен по расписанию'; LBL_OFF_INTENT='Запланированное выключение VPN началось' ;;
        task)       LBL_OFF_TEXT='VPN выключен задачей'; LBL_OFF_INTENT='Задача запросила выключение VPN' ;;
        backup)     LBL_OFF_TEXT='Выключение восстановлено из резервной копии'; LBL_OFF_INTENT=$LBL_OFF_TEXT ;;
        component)  LBL_OFF_TEXT='VPN выключен при установке или удалении компонента'; LBL_OFF_INTENT='Изменение компонентов требует выключения VPN' ;;
        deactivate) LBL_OFF_TEXT='VPN выключен при деактивации'; LBL_OFF_INTENT='Начато выключение VPN при деактивации' ;;
        update)     LBL_OFF_TEXT='VPN выключен для обновления'; LBL_OFF_INTENT='Начато выключение VPN для обновления' ;;
        memory)     LBL_OFF_TEXT='Защита памяти выключила VPN'; LBL_OFF_INTENT='Защита памяти запросила выключение VPN' ;;
        settle)     LBL_OFF_TEXT='Выключение завершалось автоматически'; LBL_OFF_INTENT=$LBL_OFF_TEXT ;;
        tool)       LBL_OFF_TEXT='VPN выключен внешней командой'; LBL_OFF_INTENT='Получена внешняя команда выключить VPN' ;;
        unknown)    LBL_OFF_TEXT='VPN выключен'; LBL_OFF_INTENT='Запрос на выключение VPN сохранён' ;;
        *)          LBL_OFF_BY=unknown; LBL_OFF_TEXT='VPN выключен'; return 1 ;;
    esac
}
lbl_off_read() {
    lbl_off_reason unknown
    _lbo_line=$(cat "$1/.vpn-off" 2>/dev/null) || return 0
    case "$_lbo_line" in *"$LBL_TAB"*) ;; *) return 0 ;; esac
    case "${_lbo_line#*"$LBL_TAB"}" in ''|*[!0-9]*) return 0 ;; esac
    lbl_off_reason "${_lbo_line%%"$LBL_TAB"*}" || :
}

lbl_off_write() {   # flag path, reason
    _lbo_epoch=$(date +%s) && [ -n "$_lbo_epoch" ] &&
        lbl_commit_out "$1" printf '%s\t%s\n' "$2" "$_lbo_epoch"
}

lbl_commit() {
    if [ -z "$2" ]; then rm -f "$1"; return $?; fi
    _lblt="$1.$$"
    if printf '%s\n' "$2" > "$_lblt" 2>/dev/null && [ "$(cat "$_lblt" 2>/dev/null)" = "$2" ]; then
        mv "$_lblt" "$1" && return 0
    fi
    rm -f "$_lblt"; return 1
}

# lbl_commit_out <file> <command> [args…] — THE COMMAND'S OUTPUT BECOMES THE FILE, WHOLE OR NOT AT ALL. The sibling of lbl_commit
# for a text that is not held in a variable (a filter over the file itself, a list of a hundred thousand lines); an empty output
# is an EMPTY FILE here — exactly what `cmd > tmp && mv tmp file` made, and that line is what this replaces.
# WHY IT EXISTS. `cmd > tmp && mv tmp file` rests on cmd's exit code, and BusyBox 1.25.1 applets write through stdio and never
# look at the result: on a partition with no free block awk, grep, sort, cut, uniq, base64 (and wc, md5sum, date, ls, tee…) EXIT 0
# with the temp file cut short — measured on BE7000 12.10.2026 (`awk … > /tmp-64k/a`: rc 0, 65536 of 820000 bytes), and the `&&`
# then puts the stump over the registry. cat, sed, tr, head, tail, printf, echo DO report it. So the bytes go to the file through
# `cat`, and BOTH codes are asked before the rename: the command's (it could not read, it was killed) and the sink's (the bytes
# did not land) — through fd 3, a pipe's own code is the sink's only. A sink that failed drains its input: the command must not
# get EPIPE and say so into a CGI's answer (uhttpd starts us with SIGPIPE ignored).
# The command may be a shell function (a pipe inside it is judged by its last link, as a pipe always was); its stdin and stderr
# are the caller's. A grep whose «nothing selected» is an answer, not a failure — lbl_grep.
# The project's check for the class — dev/blind-write-scan.py (the tool table is there).
# A dnsmasq conf-dir can load any filename, and stock init copies its glob.
# Put these drafts in the parent filesystem and keep registry drafts beside their targets.
lbl_commit_out() {
    _lcf=$1; shift
    case "$_lcf" in
        */dnsmasq.d/*) _lcd=${_lcf%/dnsmasq.d/*}/.enodia-${_lcf##*/} ;;
        *) _lcd=$_lcf ;;
    esac
    lbl_commit_out_as "$_lcd.$$.new" "$_lcf" "$@"
}
# lbl_commit_out_as <temp> <file> <command> [args…] — the same with the temp file NAMED BY THE CALLER: outside our directories
# a name of ours must say whose it is (`/etc/hosts.enodiatmp` — uninstall and the cleaner find ours by name).
# Durable publications use the same checked producer/sink as ordinary replaces.
# Validate mode and contents on the private inode before either name can change.
lbl_publish() (
    _lp_mode=$3
    [ -f "$1" ] && [ ! -L "$1" ] && [ ! -d "$2" ] || exit 1
    chmod "$_lp_mode" "$1" 2>/dev/null || :
    case "$2" in
        "${ENODIA_BOOT:-/data/usr/app/enodia-boot}"/*|"${ENODIA_CRONTAB:-/etc/crontabs/root}"|"${CRON:-}")
            [ "$(stat -c %a "$1")" = "$_lp_mode" ] || exit 1 ;;
        *) [ "$_lp_mode" != 755 ] || [ -x "$1" ] || exit 1 ;;
    esac
    case "${4:-}" in
        script) cmp -s "$1" "$5" && sh -n "$1" || exit 1 ;;
        text) [ -s "$1" ] && [ "$(cat "$1")" = "$5" ] || exit 1 ;;
        copy) cmp -s "$1" "$5" || exit 1 ;;
    esac
    sync && mv -f "$1" "$2" && sync
)

lbl_durable() (
    _ld_file=$1; shift
    if [ "$1" = clean ]; then rm -f "$_ld_file.enodia-new"; exit $?; fi
    lbl_durable_as "$_ld_file.enodia-new" "$_ld_file" "$@"
)

# Free Save holds the config writer lock. The flash plan names every draft
# before staging, and switches phase only after every draft is durable.
lbl_free_save_paths() {   # row number, relative config path
    case "$1" in ''|0*|*[!0-9]*) return 1 ;; esac
    [ "${#1}" -le 3 ] || return 1
    case "$2" in xray-configs/Free-*.json|hy2-configs/Free-*.yaml) ;; *) return 1 ;; esac
    case "${2#*/}" in *[!A-Za-z0-9._-]*) return 1 ;; esac
    LBL_FREE_FINAL="$ENODIA_STATE/$2"
    LBL_FREE_STAGE="${LBL_FREE_FINAL%/*}/.free-save-$1"
}
lbl_free_save_reap() (
    _lfr_plan="$ENODIA_STATE/.free-save"
    [ ! -e "$_lfr_plan.enodia-new" ] || lbl_durable "$_lfr_plan" clean || exit 1
    _lfr_publish=0
    if [ -e "$_lfr_plan.publish" ]; then _lfr_plan=$_lfr_plan.publish; _lfr_publish=1; fi
    [ -e "$_lfr_plan" ] || exit 0
    [ -f "$_lfr_plan" ] && [ ! -L "$_lfr_plan" ] || exit 1
    while IFS="$LBL_TAB" read -r _lfr_id _lfr_name _lfr_hash; do
        lbl_free_save_paths "$_lfr_id" "$_lfr_name" || exit 1
        if [ "$_lfr_publish" = 1 ] && [ ! -e "$LBL_FREE_STAGE" ] && [ ! -L "$LBL_FREE_STAGE" ] &&
            [ -f "$LBL_FREE_FINAL" ] && [ ! -L "$LBL_FREE_FINAL" ]; then
            _lfr_current=$(lbl_sha256 < "$LBL_FREE_FINAL") || exit 1
            if [ "$_lfr_hash" = "$_lfr_current" ]; then rm -f "$LBL_FREE_FINAL" || exit 1; fi
        fi
        rm -f "$LBL_FREE_STAGE" || exit 1
    done < "$_lfr_plan"
    sync && rm -f "$_lfr_plan" && sync
)

lbl_boot_same() {
    [ ! -L "$2" ] && [ -f "$2" ] && cmp -s "$1" "$2" && [ "$(stat -c %a "$2")" = "$3" ]
}

lbl_boot_copy() {
    if lbl_boot_same "$@"; then
        [ ! -f "$2.enodia-new" ] || lbl_durable "$2" clean
    else
        lbl_durable "$2" "$3" cat "$1"
    fi
}

lbl_durable_as() (
    _lp_tmp=$1 _lp_file=$2 _lp_perm=$3; shift 3
    [ ! -L "$_lp_tmp" ] && [ ! -d "$_lp_tmp" ] || exit 1
    rm -f "$_lp_tmp" || exit 1
    case "$1" in
        text) _lp_check=text _lp_value=$2; set -- printf '%s\n' "$2" ;;
        cat) _lp_check=copy _lp_value=$2 ;;
        *) _lp_check= _lp_value= ;;
    esac
    case "$_lp_file" in *.sh) _lp_check=script ;; esac
    lbl_commit_out_as "$_lp_tmp" "$_lp_file" "$@"
)

lbl_commit_out_as() {
    _lct=$1; _lcf=$2; shift 2
    _lcr=$( { { "$@" 3>&-; echo "p$?" >&3; } | { { cat > "$_lct"; } 2>/dev/null; _lcs=$?; [ "$_lcs" = 0 ] || cat > /dev/null; echo "s$_lcs" >&3; }; } 3>&1 )
    case "$_lcr" in
        "p0${LBL_NL}s0"|"s0${LBL_NL}p0")
            if [ "$_lct" = "${_lp_tmp:-}" ]; then
                lbl_publish "$_lct" "$_lcf" "$_lp_perm" "$_lp_check" "$_lp_value" && return 0
            else
                mv -f "$_lct" "$_lcf" 2>/dev/null && return 0
            fi ;;

    esac
    rm -f "$_lct" 2>/dev/null; return 1
}
# Restore an optionally present file from a same-filesystem snapshot.
lbl_restore_file() {
    [ -n "$2" ] || return 0
    if [ -f "$1" ]; then mv -f "$1" "$2"; else rm -f "$2"; fi
}

# Remove a selection journal directory (used by selection-journal.sh).
lbl_pair_discard() {
    [ -n "$1" ] && [ -d "$1" ] || return 0
    rm -f "$1/live" "$1/selection" "$1/no-live" "$1/no-selection" "$1/next-live" "$1/next-selection" && rmdir "$1"
}

# grep as a producer for lbl_commit_out: code 1 («no line selected») is an empty answer, 2 and above — a failure.
# `||`, not `;`: under `set -e` (inherited by the helper's subshell) a bare grep that selects nothing ENDS the producer before
# its code is reported — the last line of a registry could not be removed (review s.127; no caller runs under -e today).
lbl_grep() { grep "$@" || [ "$?" -le 1 ]; }
# lbl_without <file> <pattern> [line] — the commonest producer, «the registry with this key's line replaced»: the file without
# the lines grep finds by the pattern (a basic regex: `^key<TAB>`), then the line (none or empty — the key is simply gone).
# A file that is not there is an empty one; a file that could not be read is a FAILURE — the writer then leaves it as it was.
lbl_without() { if [ -f "$1" ]; then lbl_grep -v -- "$2" "$1" || return 1; fi; [ -z "${3:-}" ] || printf '%s\n' "$3"; }

# Byte identity for config observations and the owners that act on them.
lbl_cfg_digest() {
    [ -f "$1" ] || return 1
    _lcd=$(md5sum < "$1" 2>/dev/null) || return 1
    printf '%s\n' "${_lcd%% *}"
}
lbl_cfg_matches() {
    [ "${#2}" -eq 32 ] || return 1
    [ "$(lbl_cfg_digest "$1")" = "$2" ]
}

# Relative config path for the archive and the installed registry.
lbl_cfg_path() {
    lbl_cfg_key "$1/$2" || return 1
    case "$1" in
        awg) printf 'configs/%s.conf\n' "$2" ;;
        xray) printf 'xray-configs/%s.json\n' "$2" ;;
        hy2) printf 'hy2-configs/%s.yaml\n' "$2" ;;
        trusttunnel) printf 'trusttunnel-configs/%s.toml\n' "$2" ;;
        *) return 1 ;;
    esac
}

# One parser for a WireGuard/AmneziaWG config's `MTU =` line (shared by awg_setup.sh,
# transport-awg.sh, net-tune.sh, and CGI fallback). An inline `#` comment is cut (wg-quick does); garbage, spaces
# inside digits, or leading zeros are not valid MTU lines -> empty (callers use 1376).
lbl_conf_mtu() {
    [ -f "$1" ] || return 0
    _lcm=$(grep -E '^[[:space:]]*MTU[[:space:]]*=' "$1" 2>/dev/null | head -n 1 | tr -d '\r' | sed 's/^[^=]*=[[:space:]]*//; s/#.*//; s/[[:space:]]*$//')
    case "$_lcm" in ''|0*|*[!0-9]*) return 0 ;; esac
    printf '%s\n' "$_lcm" | cut -c1-5
}

# Transport padding belongs to the rider's config on both direct and nested paths.
lbl_conf_s4() {
    awk -F= '/^[[:space:]]*S4[[:space:]]*=/ {
        sub(/#.*/, "", $2)
        if ($2 ~ /^[[:space:]]*[0-9]+[[:space:]]*$/ && $2+0 <= 65535) print $2+0
        else exit 1
        exit
    }' "$1" 2>/dev/null
}

# Active AmneziaWG config name (`.active`, first line without CR/LF). Shared by road.sh and CGI.
lbl_active_cfg() { head -n1 "${1:-$ENODIA_STATE}/.active" 2>/dev/null | tr -d '\r\n'; }

fam_set() {
	case "$1" in
		trusttunnel)
			FAM_DIR="$ENODIA_STATE/trusttunnel-configs"; FAM_EXT=toml; FAM_ACT="$ENODIA_STATE/.trusttunnel-active"
			FAM_LIVE=""; FAM_TSH=transport-trusttunnel.sh; FAM_TNAME=trusttunnel ;;
		hy2)
			FAM_DIR="$ENODIA_STATE/hy2-configs"; FAM_EXT=yaml; FAM_ACT="$ENODIA_STATE/.hy2-active"
			FAM_LIVE="$ENODIA_STATE/hysteria.yaml"; FAM_TSH=transport-hy2.sh; FAM_TNAME=hy2 ;;
		awg)
			# AmneziaWG (plain WireGuard too): the working copy is THREE files (awg.conf, amnezia_for_awg.conf and the derived
			# awg0.conf) and only switch-vpn.sh lays them out ⇒ FAM_LIVE here is what the config is COMPARED with, never a
			# target of `cp` (refresh_awg).
			FAM_DIR="$ENODIA_STATE/configs";  FAM_EXT=conf; FAM_ACT="$ENODIA_STATE/.active"
			FAM_LIVE="$ENODIA_STATE/awg.conf";      FAM_TSH=switch-vpn.sh; FAM_TNAME=awg ;;
		*)
			FAM_DIR="$ENODIA_STATE/xray-configs";  FAM_EXT=json; FAM_ACT="$ENODIA_STATE/.xray-active"
			FAM_LIVE="$ENODIA_STATE/xray.json";     FAM_TSH=xray-transport.sh; FAM_TNAME=xray ;;
	esac
}
# name_elsewhere <name> — a file of this name lies in ANOTHER family's directory (FAM_* = the family being laid out).
name_elsewhere() {
	[ "$FAM_EXT" = json ] || [ ! -f "$ENODIA_STATE/xray-configs/$1.json" ] || return 0
	[ "$FAM_EXT" = yaml ] || [ ! -f "$ENODIA_STATE/hy2-configs/$1.yaml" ] || return 0
	[ "$FAM_EXT" = conf ] || [ ! -f "$ENODIA_STATE/configs/$1.conf" ] || return 0
	return 1
}

held_by() {
	[ -f "$ENODIA_DIR/slots.sh" ] || return 0
	_hb_out=$(sh "$ENODIA_DIR/slots.sh" holders "$1" "$2" ${3:+"$3"} 2>/dev/null </dev/null) || return 1
	case "$_hb_out" in
		'') return 0 ;;
		*[!0-9,]*) return 1 ;;
	esac
	printf '%s\n' "$_hb_out" | grep -xE '([2-9]|1[0-3])(,([2-9]|1[0-3]))*'
}

# Validate the persisted HEV limit even when the tunnel payload is absent.
hev_cap_valid() {
    case "$1" in ''|0*|*[!0-9]*) return 1 ;; esac
    [ "$1" -ge 64 ] && [ "$1" -le 4096 ]
} 2>/dev/null

# Pair digests with arguments by position. GNU md5sum can escape filenames.
# If a file disappeared since enumeration, mismatched counts reject the result.
lbl_sum_pair() { { printf '%s\0' "$@" | xargs -0 md5sum 2>/dev/null; echo --; printf '%s\n' "$@"; } | awk '
    $0 == "--" && !part { part = 1; next }
    !part { sub(/^\\/, ""); h[++n] = substr($0, 1, 32); next }
    { p[++m] = $0 }
    END { if (n != m) exit 1; for (i = 1; i <= n; i++) print h[i] "\t" p[i] }'; }
lbl_live_sums() {
    # When a refresh prunes a file after the glob, retry the surviving files once.
    if _lls_sums=$(lbl_sum_pair "$@"); then printf '%s\n' "$_lls_sums"; return 0; fi
    _lls_n=$#
    while [ "$_lls_n" -gt 0 ]; do
        _lls_f=$1; shift
        [ ! -f "$_lls_f" ] || set -- "$@" "$_lls_f"
        _lls_n=$((_lls_n - 1))
    done
    [ "$#" -eq 0 ] || lbl_sum_pair "$@"
}

# Shared with boot.sh refresh. Forced sync and package preparation can
# wait for a live publisher. An ordinary tick never waits to refresh.
boot_sync_lock() { lbl_lock_take "$BOOT_SYNC_LOCK" "" "${2:-}" "" "${1:-0}"; }
