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
LBL_TAB=$(printf '\t')
LBL_CFG_KEY_RE='^(awg|xray|hy2|trusttunnel)/[A-Za-z0-9_.-]+$'
lbl_cfg_key() {
    case "$1" in *"$LBL_NL"*) return 1 ;; esac
    printf '%s' "$1" | grep -qE "$LBL_CFG_KEY_RE"
}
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
TRY_LOCK_HOLDERS='transport-awg\.sh|road\.sh'
LBL_CFG_NAMES_LOCK=/tmp/enodia-cfg-names.lock
LBL_FAV_LOCK=${FAV_LOCK:-/tmp/enodia-server-favs.lock}
LBL_CFG_NAMES_HOLDERS='cfg-names|subs-import\.sh'
LBL_FAV_HOLDERS='server-favs\.sh|subs-import\.sh'
lbl_lock_live() {   # A missing PID can be a holder still publishing it.
    _lp=$(cat "$1/pid" 2>/dev/null | tr -cd '0-9')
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
lbl_lock_take() {   # lock, holder pattern, [owner PID for a nested operation]
    _lbli=0
    while ! mkdir "$1" 2>/dev/null; do
        _lbli=$((_lbli+1)); [ "$_lbli" -gt 5 ] && return 1
        _lblp=$(cat "$1/pid" 2>/dev/null | tr -d ' \r\n')
        if [ -n "$_lblp" ]; then
            pid_runs "$_lblp" "$2" || { rm -rf "$1" 2>/dev/null; continue; }
        elif [ "$_lbli" -ge 3 ]; then
            rm -rf "$1" 2>/dev/null; continue
        fi
        sleep 1
    done
    echo "${3:-$$}" > "$1/pid" 2>/dev/null || { lbl_lock_drop "$1"; return 1; }
}
lbl_lock_drop() { rm -rf "$1" 2>/dev/null; }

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
    _lblw=$(lbl_list "$1" "$4" "$5" | awk -F"$LBL_TAB" -v m="$2" '$1!=m')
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
lbl_commit_out_as() {
    _lct=$1; _lcf=$2; shift 2
    _lcr=$( { { "$@" 3>&-; echo "p$?" >&3; } | { { cat > "$_lct"; } 2>/dev/null; _lcs=$?; [ "$_lcs" = 0 ] || cat > /dev/null; echo "s$_lcs" >&3; }; } 3>&1 )
    case "$_lcr" in
        "p0${LBL_NL}s0"|"s0${LBL_NL}p0") mv -f "$_lct" "$_lcf" 2>/dev/null && return 0 ;;
    esac
    rm -f "$_lct" 2>/dev/null; return 1
}
# Restore an optionally present file from a same-filesystem snapshot.
lbl_restore_file() {
    [ -n "$2" ] || return 0
    if [ -f "$1" ]; then mv -f "$1" "$2"; else rm -f "$2"; fi
}

# Watchdog candidates replace their working profile and name together. Keep
# private same-volume snapshots so failed publication can undo by rename.
lbl_pair_save() (
    umask 077
    if [ -f "$1" ]; then lbl_commit_out "$3/live" cat "$1"; else : > "$3/no-live"; fi &&
        { if [ -f "$2" ]; then lbl_commit_out "$3/selection" cat "$2"; else : > "$3/no-selection"; fi; } && return 0
    rm -f "$3/live" "$3/selection" "$3/no-live" "$3/no-selection"
    return 1
)
lbl_pair_restore() (
    lbl_pair_recover "$1" "$2" && mv "$3" "$2.restore" && lbl_pair_recover "$1" "$2"
)
lbl_pair_discard() {
    [ -n "$1" ] && [ -d "$1" ] || return 0
    rm -f "$1/live" "$1/selection" "$1/no-live" "$1/no-selection" "$1/next-live" "$1/next-selection" && rmdir "$1"
}
lbl_pair_restore_one() {
    if [ -f "$1/$2" ]; then mv -f "$1/$2" "$3"
    elif [ -f "$1/no-$2" ]; then rm -f "$3"
    fi
}
# The marker rename commits the pair. If a process dies between renames,
# the marker still has its old value and only the working file needs undo.
lbl_pair_recover() (
    _lpr_old="$2.restore"
    if [ -d "$_lpr_old" ]; then
        lbl_pair_restore_one "$_lpr_old" live "$1" &&
            lbl_pair_restore_one "$_lpr_old" selection "$2" &&
            lbl_pair_discard "$_lpr_old" || return 1
    fi
    _lpr_j="$2.pair"
    [ -d "$_lpr_j" ] || return 0
    if [ ! -e "$_lpr_j/next-live" ] && [ -e "$_lpr_j/next-selection" ]; then
        lbl_pair_restore_one "$_lpr_j" live "$1" || return 1
    fi
    lbl_pair_discard "$_lpr_j"
)
lbl_pair_replace() (   # working profile, candidate, marker, name
    umask 077
    [ ! -d "$1" ] && [ ! -d "$3" ] || return 1
    lbl_pair_recover "$1" "$3" || return 1
    _lpp_snap=$(mktemp -d "${3%/*}/.select.XXXXXX") || return 1
    _lpp_j="$3.pair"
    trap '[ ! -d "$_lpp_snap" ] || lbl_pair_discard "$_lpp_snap"' EXIT
    if [ -f "$1" ]; then lbl_commit_out "$_lpp_snap/live" cat "$1"; else : > "$_lpp_snap/no-live"; fi &&
        lbl_commit_out "$_lpp_snap/next-live" cat "$2" &&
        lbl_commit_out "$_lpp_snap/next-selection" printf '%s\n' "$4" &&
        mv "$_lpp_snap" "$_lpp_j" || return 1
    if mv -f "$_lpp_j/next-live" "$1" && mv -f "$_lpp_j/next-selection" "$3"; then
        lbl_pair_discard "$_lpp_j"
        return 0
    fi
    lbl_pair_recover "$1" "$3" ||
        printf 'Profile rollback files retained in %s\n' "$_lpp_j" >&2
    return 1
)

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
