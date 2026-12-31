#!/bin/sh
# Pure backup codecs shared by Core restore and the live feature owners.
# Callers supply the state path and hold the appropriate owner/restore locks.
# The release builder generates this optional catalogue outside source checkouts.
_bk_module_library=modules-lib.sh
if [ -f "$ENODIA_DIR/$_bk_module_library" ] && ! command -v mod_code_installed >/dev/null 2>&1; then
    . "$ENODIA_DIR/$_bk_module_library"
fi

_bk_owner_present() {
    [ -f "$ENODIA_DIR/$2" ] || return 1
    case " ${MOD_IDS:-} " in
        *" $1 "*) ! command -v mod_code_installed >/dev/null 2>&1 || mod_code_installed "$1" ;;
    esac
}

# Receipt entries accumulate across partial restores. The CGI serializes writers.
bk_record_needs_module() { bk_receipt_add "$ENODIA_STATE/.restore-needs-module" "$1" "$2"; }
bk_receipt_add() (
    umask 077
    _bk_receipt=$1
    _bk_entry=$(printf '%s\t%s' "$2" "$3")
    _bk_existing=''
    if [ -f "$_bk_receipt" ]; then
        _bk_existing=$(cat "$_bk_receipt") || exit 1
    fi
    lbl_commit_out "$_bk_receipt" awk 'NF && !seen[$0]++' <<EOF
$_bk_existing
$_bk_entry
EOF
)

bk_private_copy() (
    umask 077
    [ ! -d "$1" ] || exit 1
    _bk_private_tmp=$(mktemp "$1.XXXXXX") || exit 1
    lbl_commit_out_as "$_bk_private_tmp" "$1" cat "$2"
)
bk_regular() { [ -f "$1" ] && [ ! -L "$1" ]; }

bk_private_tree() (
    umask 077
    [ -d "$2" ] && [ ! -L "$2" ] && [ ! -L "$1" ] && mkdir -p "$1" && chmod 700 "$1" || exit 1
    for _bk_tree_src in "$2"/* "$2"/.[!.]* "$2"/..?*; do
        [ -e "$_bk_tree_src" ] || continue
        _bk_tree_name=${_bk_tree_src##*/}
        # Only the operator can turn on the home VPN listener.
        case "${2##*/}/$_bk_tree_name" in server/.on|server/.on-deact|server/.reconcile) continue ;; esac
        if [ -d "$_bk_tree_src" ]; then
            bk_private_tree "$1/$_bk_tree_name" "$_bk_tree_src" || exit 1
        else
            bk_regular "$_bk_tree_src" || exit 1
            if bk_regular "$1/$_bk_tree_name" && cmp -s "$_bk_tree_src" "$1/$_bk_tree_name"; then
                chmod 600 "$1/$_bk_tree_name" 2>/dev/null || :
                continue
            fi
            bk_private_copy "$1/$_bk_tree_name" "$_bk_tree_src" || exit 1
        fi
    done
)

# Read the last allocated number without ash's octal interpretation.
bk_counter() {
    [ -e "$1" ] || { printf '0\n'; return; }
    bk_regular "$1" && awk '
        NR!=1 || $0 !~ /^[0-9]+$/ { bad=1 }
        { sub(/^0+/, ""); if (length($0)>6) bad=1; value=$0+0 }
        END { if (bad || NR!=1) exit 1; print value }
    ' "$1"
}

bk_id_ok() {
    case "$2" in "$1"[1-9]*) ;; *) return 1 ;; esac
    case "${2#"$1"}" in *[!0-9]*|???????*) return 1 ;; esac
}

bk_caps_mac() {
    case "$1" in 00:00:00:00:00:00|*[!0-9a-f:]*) return 1;; ?[02468ace]:*) printf '%s' "$1" | grep -qE '^[0-9a-f]{2}(:[0-9a-f]{2}){5}$' ;; *) return 1;; esac
}
bk_caps_rate() {
    case "$1" in 0) return 0;; ''|0*|*[!0-9]*|???????*) return 1;; esac
    [ "$1" -ge 1000 ] && [ "$1" -le 500000 ]
}
# Unknown or unproved scopes must never silently become whole-Internet.
bk_caps_scopes() { [ "$1" = all ] && [ "$2" = vpn ]; }
bk_caps_valid() (
    [ -f "$1" ] && [ ! -L "$1" ] && [ "$(wc -c < "$1")" -le 1024 ] || exit 1
    [ "$(tail -c 1 "$1" | wc -l)" -eq 1 ] || exit 1
    IFS= read -r _bk_header && { [ "$_bk_header" = v1 ] || [ "$_bk_header" = v2 ]; } || exit 1
    _bk_seen=' '; _bk_n=0
    while IFS= read -r _bk_line || [ -n "$_bk_line" ]; do
        read -r _bk_mac _bk_down _bk_up _bk_ds _bk_us <<EOF
$_bk_line
EOF
        if [ "$_bk_header" = v1 ]; then
            [ "$_bk_line" = "$_bk_mac $_bk_down $_bk_up" ] || exit 1
        else
            [ "$_bk_line" = "$_bk_mac $_bk_down $_bk_up $_bk_ds $_bk_us" ] && bk_caps_scopes "$_bk_ds" "$_bk_us" || exit 1
        fi
        bk_caps_mac "$_bk_mac" && bk_caps_rate "$_bk_down" && bk_caps_rate "$_bk_up" &&
            [ "$_bk_down:$_bk_up" != 0:0 ] || exit 1
        case "$_bk_seen" in *" $_bk_mac "*) exit 1;; esac
        _bk_seen="$_bk_seen$_bk_mac "; _bk_n=$((_bk_n+1)); [ "$_bk_n" -le 16 ] || exit 1
    done
    exit 0
) < "$1"


bk_geo_rows() (
	bk_regular "$1" || return 1
	_bk_geo_strict=${2:-1}
	_bk_geo_skip_cn=${4:-0}
	if [ -n "${3:-}" ]; then
		bk_regular "$3" || return 1
		set -- "$1" "$3"
	else
		set -- "$1"
	fi
	awk -F '\t' -v OFS='\t' -v strict="$_bk_geo_strict" -v skip_cn="$_bk_geo_skip_cn" '
		NF==0 { next }
		strict && (NF<4 || NF>5 || length($1)>64 || $1 !~ /^[a-z0-9][a-z0-9._!-]*$/ ||
		    $2 !~ /^(vpn|bypass|block|desync)$/ || $3 !~ /^[0-9]+$/ || $4 !~ /^[0-9]{1,12}$/ ||
		    (NF==5 && ($5 !~ /^([02-9]|1[0-3])$/ || ($2!="vpn" && $5!="0")))) { bad=1; exit 1 }
		{
			k=$1; leg=0
			if (k=="ru-blocked" || k=="re-filter" || k=="ru-blocked-community") { k="rfip-" k; leg=1 }
			a=$2
			c=($3 ~ /^[0-9]+$/) ? $3 : "0"
			t=($4 ~ /^[0-9]+$/) ? $4+0 : 0
			s=(NF>=5 && $5 ~ /^([2-9]|1[0-3])$/) ? $5 : "0"
			if (a != "vpn") s="0"
			if (skip_cn && NR != FNR && (k in seen) && k == "cn" && a == "bypass" && c == "0" && s == "0") next
			if (!(k in seen)) {
				ord[++n]=k; seen[k]=1
				act[k]=a; cnt[k]=c; ts[k]=t; slt[k]=s; canon[k]=(!leg)
			} else {
				take=0
				if (t > ts[k]) take=1
				else if (t == ts[k] && (!leg || !canon[k])) take=1
				if (take) {
					if (a == "vpn" && s == "0" && slt[k] != "0") s=slt[k]
					act[k]=a; cnt[k]=c; ts[k]=t; slt[k]=s; canon[k]=(!leg)
				} else {
					if (act[k] == "vpn" && slt[k] == "0" && s != "0") slt[k]=s
				}
			}
		}
		END { if (bad) exit 1; for (i=1; i<=n; i++) { k=ord[i]; print k, act[k], cnt[k], ts[k], slt[k] } }
	' "$@"
)

bk_geo_park_rows() {
	if [ ! -f "$1" ]; then bk_geo_rows "$2"; return; fi
	if [ ! -f "$2" ]; then bk_geo_rows "$1"; return; fi
	# A pending default China row in the live registry must not displace a parked choice,
	# while other live rows still merge normally.
	bk_geo_rows "$2" 1 "$1" 1
}

bk_fav_keys() {
    [ -f "$1" ] || return 0
    awk -F "$LBL_TAB" -v key="$LBL_CFG_KEY_RE" '
        NF==2 && $1 ~ key && $2=="1" && !seen[$1]++ {print $1}
    ' "$1"
}
bk_config_exists() {
    _bk_config_path=$(lbl_cfg_path "${1%%/*}" "${1#*/}") || return 1
    [ -f "$ENODIA_STATE/$_bk_config_path" ]
}
bk_fav_live() {
    while IFS= read -r _bk_fav_key; do
        if bk_config_exists "$_bk_fav_key"; then printf '%s\n' "$_bk_fav_key"; fi
    done
}

bk_fav_import() (
    _bk_fav_old=$(bk_fav_keys "$1") || exit 1
    _bk_fav_requested=$(bk_fav_keys "$2") || exit 1
    _bk_fav_found=$(printf '%s\n' "$_bk_fav_requested" | bk_fav_live)
    _bk_fav_kept=$_bk_fav_old
    if [ -n "${3:-}" ]; then
        _bk_fav_brought=$(lbl_cfg_keys "$3")
        _bk_fav_found=$(printf '%s\n' "$_bk_fav_brought" --- "$_bk_fav_found" |
            awk '$0=="---" {archive=1; next} !archive {brought[$0]=1; next} NF && ($0 in brought)')
        _bk_fav_kept=$(printf '%s\n' "$_bk_fav_brought" --- "$_bk_fav_old" |
            awk '$0=="---" {prior=1; next} !prior {brought[$0]=1; next} NF && !($0 in brought)')
    fi
    _bk_fav_new=$(printf '%s\n%s\n' "$_bk_fav_kept" "$_bk_fav_found" | awk 'NF && !seen[$0]++')
    if [ "$_bk_fav_new" != "$_bk_fav_old" ]; then
        _bk_fav_rows=$(printf '%s\n' "$_bk_fav_new" | awk 'NF {print $0 "\t1"}')
        umask 077
        lbl_commit "$1" "$_bk_fav_rows" || exit 1
    fi
    [ "$_bk_fav_found" = "$_bk_fav_requested" ] || exit 2
)

# /tmp is shared with stock daemons (some run as nobody): a symlink or a foreign directory laid on our name beforehand would
# turn every write of ours into a write as root into ITS target (the class cap_run in cgi-bin/action is built against).
# So the directory is ours only when it is a real directory owned by root; anything else is removed and made anew, 700.
tk_rundir() {
	if [ -L "$TK_RUN" ] || { [ -e "$TK_RUN" ] && { [ ! -d "$TK_RUN" ] || [ "$(stat -c %u "$TK_RUN" 2>/dev/null)" != "$(id -u)" ]; }; }; then
		rm -rf "$TK_RUN" 2>/dev/null
	fi
	[ -d "$TK_RUN" ] || ( umask 077; mkdir "$TK_RUN" ) 2>/dev/null
	[ -d "$TK_RUN" ] && [ ! -L "$TK_RUN" ]
}
# tk_link_take <path> -> rc 0 = the lock is ours now, rc 1 = a live process holds it. Every lock of this file (registry, a task's
# run, its wait place) is a SYMBOLIC LINK whose target is the holder's pid, made in one step: a lock never exists without its pid
# (a mkdir-then-echo lock had that moment — a reader took a live lock then, or a TERM in it left a lock nobody removed; review
# s.106). A reaper publishes its own claim before looking for peers, then unlinks only an unchanged stale holder.
# A DIRECTORY on the name is an older version's lock (mkdir + `pid` inside): held while that pid lives, cleared otherwise. It is
# checked FIRST — busybox `ln -s` makes the link INSIDE an existing directory and returns 0, so the lock «succeeded» for everyone
# and the run went alongside a live one (round 5). `-n`: a link to a directory is a name, not a place to write into.
tk_reaper_id() {
	IFS= read -r _tkr_stat < "$1/stat" || return 1
	_tkr_pid=${_tkr_stat%% *}
	set -- ${_tkr_stat##*) }
	_tkr_id="$_tkr_pid.${20}"
}
# Only the registry has a closed set of owners. Keep the PID-only format
# shared with older workers and leave task run/queue leases alone.
tk_link_live() {
	[ -d "/proc/$2" ] || return 1
	[ "$1" = "${TK_LOCK:-}" ] && command -v pid_runs >/dev/null 2>&1 || return 0
	[ -r "/proc/$2/cmdline" ] || return 0
	pid_runs "$2" '(^|[ /])(tasks\.sh|backup)( |$)'
}
tk_link_reap() (
	tk_reaper_id /proc/self || exit 1
	_tkr_claim="$1.reap.$_tkr_id"
	ln -sn "$_tkr_id" "$_tkr_claim" 2>/dev/null || exit 1
	trap 'rm -f "$_tkr_claim"' EXIT
	trap 'exit 1' HUP INT TERM PIPE
	# Any later contender sees our claim. Dead claims have unique PID/start tokens, so removing one cannot unlink its successor.
	for _tkr_peer in "$1".reap.*; do
		[ "$_tkr_peer" != "$_tkr_claim" ] || continue
		_tkr_peer_id=${_tkr_peer##*.reap.}
		if tk_reaper_id "/proc/${_tkr_peer_id%%.*}" 2>/dev/null && [ "$_tkr_id" = "$_tkr_peer_id" ]; then exit 1; fi
		rm -f "$_tkr_peer"
	done
	case "$3" in ''|*[!0-9]*) ;; *) if tk_link_live "$1" "$3"; then exit 0; fi ;; esac
	if [ "$2" = dir ]; then
		if [ -d "$1" ] && [ ! -L "$1" ] && [ "$(cat "$1/pid" 2>/dev/null)" = "$3" ]; then
			rm -rf "$1"
		fi
	elif [ "$(readlink "$1" 2>/dev/null)" = "$3" ]; then
		rm -f "$1"
	fi
)
tk_link_take() {
	_kn=0
	while [ "$_kn" -lt 50 ]; do
		_kn=$((_kn + 1))
		if [ -d "$1" ] && [ ! -L "$1" ]; then
			_kd=dir
			_kh=$(cat "$1/pid" 2>/dev/null)
		else
			_kd=link
			ln -sn "$$" "$1" 2>/dev/null && return 0
			_kh=$(readlink "$1" 2>/dev/null)
			# The holder may have unlocked between ln and readlink.
			[ -n "$_kh" ] || continue
		fi
		case "$_kh" in
			''|*[!0-9]*) ;;
			*) if tk_link_live "$1" "$_kh"; then return 1; fi ;;
		esac
		tk_link_reap "$1" "$_kd" "$_kh" || return 1
	done
	return 1
}
tk_link_drop() { [ "$(readlink "$1" 2>/dev/null)" = "$$" ] && rm -f "$1"; return 0; }

# Readers and Lite imports need only the registry, not the crontab lease.
tk_registry_lock() {
	tk_rundir || return 1
	_bk_tk_wait=0
	until tk_link_take "$TK_LOCK"; do
		[ "${1:-}" != nowait ] || return 1
		_bk_tk_wait=$((_bk_tk_wait + 1))
		[ "$_bk_tk_wait" -le 20 ] || return 1
		sleep 1
	done
	TK_LOCKED=1
}

tk_num() {
	case "$1" in
		''|*[!0-9A-Za-z]*) return 1 ;;
		*[!0-9]*)
			_bk_tn=$(printf '%s' "$1" | tr 'A-Z' 'a-z')
			case "$2" in
				mon) case "$_bk_tn" in jan) echo 1;; feb) echo 2;; mar) echo 3;; apr) echo 4;; may) echo 5;; jun) echo 6;;
				                    jul) echo 7;; aug) echo 8;; sep) echo 9;; oct) echo 10;; nov) echo 11;; dec) echo 12;; *) return 1;; esac ;;
				dow) case "$_bk_tn" in sun) echo 0;; mon) echo 1;; tue) echo 2;; wed) echo 3;; thu) echo 4;; fri) echo 5;; sat) echo 6;; *) return 1;; esac ;;
				*) return 1 ;;
			esac ;;
		*) [ "${#1}" -le 4 ] || return 1
		   _bk_tz=$(printf '%s' "$1" | sed 's/^0*//'); echo "${_bk_tz:-0}" ;;   # textually: `$((08))` is an octal error in ash
	esac
}
# tk_expand <field> <lo> <hi> <kind> -> TKX=" n n n " (ascending, de-duplicated), TKE = reason on failure (rc 1)
tk_expand() {
	TKX=" "; TKE=""; _bk_xf=$1; _bk_xlo=$2; _bk_xhi=$3; _bk_xk=$4
	[ -n "$_bk_xf" ] || { TKE="пустое поле"; return 1; }
	_bk_xrest="$_bk_xf,"
	while [ -n "$_bk_xrest" ]; do
		_bk_xit=${_bk_xrest%%,*}; _bk_xrest=${_bk_xrest#*,}
		[ -n "$_bk_xit" ] || { TKE="пустой элемент списка: $_bk_xf"; return 1; }
		_bk_xst=1; _bk_xhas=0
		case "$_bk_xit" in */*) _bk_xst=${_bk_xit#*/}; _bk_xit=${_bk_xit%/*}; _bk_xhas=1
			case "$_bk_xst" in ''|*[!0-9]*) TKE="шаг — число: $_bk_xf"; return 1 ;; esac
			_bk_xst=$(tk_num "$_bk_xst" min) || { TKE="шаг — число: $_bk_xf"; return 1; }
			[ "$_bk_xst" -ge 1 ] || { TKE="шаг — от 1: $_bk_xf"; return 1; } ;;
		esac
		_bk_xstar=0
		case "$_bk_xit" in
			'*') _bk_xa=$_bk_xlo; _bk_xb=$_bk_xhi; _bk_xstar=1; [ "$_bk_xk" = dom ] && _bk_xa=0 ;;   # crond's day slots start at 0 (see the header)
			*-*) _bk_xa=$(tk_num "${_bk_xit%%-*}" "$_bk_xk") || { TKE="не число: $_bk_xf"; return 1; }
			     _bk_xb=$(tk_num "${_bk_xit#*-}" "$_bk_xk") || { TKE="не число: $_bk_xf"; return 1; } ;;
			*)   [ "$_bk_xhas" = 1 ] && { TKE="шаг — только после «*» или диапазона (например 0-59/10): $_bk_xf"; return 1; }
			     _bk_xa=$(tk_num "$_bk_xit" "$_bk_xk") || { TKE="не число: $_bk_xf"; return 1; }; _bk_xb=$_bk_xa ;;
		esac
		[ "$_bk_xstar" = 1 ] || { [ "$_bk_xa" -ge "$_bk_xlo" ] && [ "$_bk_xb" -le "$_bk_xhi" ]; } || { TKE="вне диапазона $_bk_xlo–$_bk_xhi: $_bk_xf"; return 1; }
		[ "$_bk_xa" -le "$_bk_xb" ] || { TKE="диапазон — по возрастанию: $_bk_xf"; return 1; }
		_bk_xi=$_bk_xa
		while [ "$_bk_xi" -le "$_bk_xb" ]; do
			case "$TKX" in *" $_bk_xi "*) ;; *) TKX="$TKX$_bk_xi " ;; esac
			_bk_xi=$((_bk_xi + _bk_xst))
		done
	done
	# ascending order (busybox sort has no -k, a plain numeric sort of one column is fine)
	TKX=" $(printf '%s\n' $TKX | sort -n | tr '\n' ' ')"
	return 0
}
# tk_sched_parse "<m h dom mon dow>" -> TK_M TK_H TK_D TK_MO TK_W lists, TK_DU/TK_WU «restricted» flags; TKE on failure
tk_sched_parse() {
	# the alphabet first: a newline would split into a 5-field «valid» schedule and then into a SECOND crontab line
	case "$1" in *[!0-9A-Za-z\ \*/,-]*) TKE="в расписании — только цифры, названия, пробелы и * / , -"; return 1 ;; esac
	set -f; set -- $1; set +f
	[ "$#" -eq 5 ] || { TKE="в расписании нужно ровно пять полей: минута, час, день месяца, месяц, день недели"; return 1; }
	tk_expand "$1" 0 59 min || { TKE="минута: $TKE"; return 1; }; TK_M=$TKX
	tk_expand "$2" 0 23 hour || { TKE="час: $TKE"; return 1; }; TK_H=$TKX
	tk_expand "$3" 1 31 dom || { TKE="день месяца: $TKE"; return 1; }; TK_D=$TKX
	tk_expand "$4" 1 12 mon || { TKE="месяц: $TKE"; return 1; }; TK_MO=$TKX
	tk_expand "$5" 0 6 dow || { TKE="день недели (0–6, воскресенье — 0): $TKE"; return 1; }; TK_W=$TKX
	# busybox FixDayDow: «used» = not every slot set — for days, slots 0..31 (32 values), slot 0 filled only by a `*`
	set -- $TK_D; if [ "$#" -ge 32 ]; then TK_DU=0; else TK_DU=1; fi
	if [ "$TK_W" = " 0 1 2 3 4 5 6 " ]; then TK_WU=0; else TK_WU=1; fi
	return 0
}

# Validate the complete task directory before changing either the registry or cron.
# Command and environment contents are data here; no archive code is executed.
bk_tasks_validate() (
    [ -d "$1" ] && bk_counter "$1/.last-id" >/dev/null || exit 1
    for _bk_task_file in "$1"/* "$1"/.[!.]* "$1"/..?*; do
        [ -e "$_bk_task_file" ] || continue
        _bk_task_name=${_bk_task_file##*/}
        case "$_bk_task_name" in
            .last-id) continue ;;
            *.task|*.body|*.env) ;;
            *) exit 1 ;;
        esac
        _bk_task_id=${_bk_task_name%.*}
        bk_id_ok t "$_bk_task_id" && bk_regular "$_bk_task_file" || exit 1
        [ "${_bk_task_name##*.}:$2" != env:0 ] || continue
        [ -f "$1/$_bk_task_id.task" ] || exit 1
        _bk_task_limit=16384
        [ "${_bk_task_name##*.}" != body ] || _bk_task_limit=16385
        _bk_task_size=$(wc -c < "$_bk_task_file") || exit 1
        [ "$_bk_task_size" -le "$_bk_task_limit" ] || exit 1
        case "$_bk_task_name" in
            *.task)
                bk_task_validate "$_bk_task_file" || exit 1
                [ "$T_KIND" != script ] || { bk_regular "$1/$_bk_task_id.body" && [ -s "$1/$_bk_task_id.body" ]; } || exit 1 ;;
            *.body)
                _bk_task_lang=$(sed -n 's/^lang=//p' "$1/$_bk_task_id.task" | tr -d '\r')
                case "$_bk_task_lang" in
                    ''|sh) sh -n "$_bk_task_file" >/dev/null 2>&1 || exit 1 ;;
                    auto)
                        case "$(head -n 1 "$_bk_task_file")" in
                            '#!'*) ;;
                            *) sh -n "$_bk_task_file" >/dev/null 2>&1 || exit 1 ;;
                        esac ;;
                esac ;;
        esac
    done
)

tk_defaults() {
	T_NAME=""; T_ENABLED=1; T_KIND=script; T_LANG=sh; T_TARGET=""; T_ARGS=""; T_SCHED=""; T_BOOT=0; T_DELAY=60
	T_TIMEOUT=300; T_OVERLAP=skip; T_PRIO=low; T_CLOCK=1; T_WORKDIR=""; T_KEEP=5; T_MAIL=fail; T_JOURNAL=0
	T_ORIGIN=""   # base64 of the crontab line the task was adopted from (see «adopted lines»)
}
bk_task_read() {  # file, [strict import]; sets T_* just like the normal owner loader
	tk_defaults
	bk_regular "$1" || return 1
	: "${_bk_task_cr:=$(printf '\r')}"   # here, not at the load: slots.sh sources this file several times a tick
	_bk_task_seen=" "
	while IFS= read -r _bk_task_line || [ -n "$_bk_task_line" ]; do
		_bk_task_line=${_bk_task_line%"$_bk_task_cr"}; _bk_task_value=${_bk_task_line#*=}
		_bk_task_key=${_bk_task_line%%=*}
		if [ "${2:-0}" = 1 ]; then
			case "$_bk_task_line" in *=*) ;; *) return 1 ;; esac
			case "$_bk_task_seen" in *" $_bk_task_key "*) return 1 ;; esac
			_bk_task_seen="$_bk_task_seen$_bk_task_key "
		fi
		case "$_bk_task_key" in
			name) T_NAME=$_bk_task_value ;; enabled) T_ENABLED=$_bk_task_value ;; kind) T_KIND=$_bk_task_value ;; lang) T_LANG=$_bk_task_value ;;
			target) T_TARGET=$_bk_task_value ;; args) T_ARGS=$_bk_task_value ;; sched) T_SCHED=$_bk_task_value ;; boot) T_BOOT=$_bk_task_value ;; delay) T_DELAY=$_bk_task_value ;;
			timeout) T_TIMEOUT=$_bk_task_value ;; overlap) T_OVERLAP=$_bk_task_value ;; prio) T_PRIO=$_bk_task_value ;; clockwait) T_CLOCK=$_bk_task_value ;;
			workdir) T_WORKDIR=$_bk_task_value ;; keep) T_KEEP=$_bk_task_value ;; mail) T_MAIL=$_bk_task_value ;; journal) T_JOURNAL=$_bk_task_value ;;
			origin) T_ORIGIN=$_bk_task_value ;;
			*) [ "${2:-0}" != 1 ] || return 1 ;;
		esac
	done < "$1"
	# The file is ours only by convention (hand edits, archives): every enum and flag goes into JSON and decisions unquoted,
	# so a value outside its set reads as the default, and a schedule outside cron's alphabet as «no schedule».
	case "$T_ENABLED" in 0|1) ;; *) [ "${2:-0}" != 1 ] || return 1; T_ENABLED=0 ;; esac
	case "$T_KIND" in script|file|cmd) ;; *) [ "${2:-0}" != 1 ] || return 1; T_KIND=cmd ;; esac
	case "$T_LANG" in sh|lua|auto) ;; *) [ "${2:-0}" != 1 ] || return 1; T_LANG=sh ;; esac
	case "$T_OVERLAP" in skip|wait|par) ;; *) [ "${2:-0}" != 1 ] || return 1; T_OVERLAP=skip ;; esac
	case "$T_PRIO" in normal|low) ;; *) [ "${2:-0}" != 1 ] || return 1; T_PRIO=low ;; esac
	case "$T_MAIL" in never|fail|always) ;; *) [ "${2:-0}" != 1 ] || return 1; T_MAIL=fail ;; esac
	case "$T_BOOT" in 0|1) ;; *) [ "${2:-0}" != 1 ] || return 1; T_BOOT=0 ;; esac
	case "$T_CLOCK" in 0|1) ;; *) [ "${2:-0}" != 1 ] || return 1; T_CLOCK=1 ;; esac
	case "$T_JOURNAL" in 0|1) ;; *) [ "${2:-0}" != 1 ] || return 1; T_JOURNAL=0 ;; esac
	case "$T_KEEP" in 0|1|5) ;; *) [ "${2:-0}" != 1 ] || return 1; T_KEEP=5 ;; esac
	case "$T_DELAY" in ''|*[!0-9]*) [ "${2:-0}" != 1 ] || return 1; T_DELAY=60 ;; esac
	case "$T_TIMEOUT" in ''|*[!0-9]*) [ "${2:-0}" != 1 ] || return 1; T_TIMEOUT=300 ;; esac
	case "$T_SCHED" in *[!0-9A-Za-z\ \*/,-]*) [ "${2:-0}" != 1 ] || return 1; T_SCHED="" ;; esac
	case "$T_ORIGIN" in *[!A-Za-z0-9+/=]*) [ "${2:-0}" != 1 ] || return 1; T_ORIGIN="" ;; esac
	if [ "${2:-0}" = 1 ]; then
		[ "$_bk_task_seen" != " " ] && [ "${#T_DELAY}" -le 6 ] && [ "${#T_TIMEOUT}" -le 6 ] || return 1
		[ -z "$T_SCHED" ] || tk_sched_parse "$T_SCHED" || return 1
	fi
	return 0
}

bk_task_validate() {
    LC_ALL=C awk '{sub(/\r$/, ""); gsub(/\t/, ""); if ($0 ~ /[[:cntrl:]]/) exit 1}' "$1" &&
        bk_task_read "$1" 1
}

bk_task_disabled_rows() {
    awk '{sub(/\r$/, ""); if ($0 ~ /^enabled=/) {print "enabled=0"; seen=1} else print}
         END {if (!seen) print "enabled=0"}' "$1"
}

# The live registry is the only evidence of prior consent. Compare the entire
# row, including LAN access and enabled state, not just a reusable device ID.
bk_peer_rows() {
    _bk_prior_peers="$ENODIA_STATE/server/peers.tsv"
    [ -f "$_bk_prior_peers" ] || _bk_prior_peers=/dev/null
    LC_ALL=C awk -F '\t' -v OFS='\t' -v held_out="${2:-}" '
        FILENAME==ARGV[1] { own[$0]=1; next }
        NF!=8 || $1 !~ /^[1-9][0-9]*$/ || $1+0 < 2 || $1+0 > 21 || $2 !~ /^[A-Za-z0-9+\/=]+$/ || seen[$1]++ || /(^\t|\t\t|\t$)/ ||
            $6 !~ /^(split|direct|vpn)$/ || $7 !~ /^(on|off)$/ || $8 !~ /^(on|off)$/ { bad=1; exit 1 }
        !($0 in own) { if ($8 == "on") { held++; if (held_out != "") print $1 > held_out } $8="off" }
        { print }
        END {
            if (bad) exit 1
            if (held_out != "" && !held) printf "" > held_out
        }
    ' "$_bk_prior_peers" "$1"
}

# Remove disabled home peers' <subnet>.<id> rows from .fullvpn-ips / .bypass-ips,
# matching vpn-server.sh::cmd_peer_toggle off.
bk_strip_peer_ips() {
    bk_regular "$1" || return 0
    LC_ALL=C awk -F '\t' -v pfx="$2." '
        FILENAME==ARGV[1] { if ($0 != "") drop[pfx $0]=1; next }
        { ip=$1; sub(/\r$/, "", ip); if (!(ip in drop)) print }
    ' "$3" "$1"
}

bk_task_part_same() {
    { [ ! -e "$1" ] && [ ! -e "$2" ]; } || cmp -s "$1" "$2"
}

# Settings can retain the environment only for the same metadata (apart from
# the enable flag) and the same script.
bk_task_same() (
    bk_regular "$2.task" || exit 1
    _bk_task_source=$(sed '/^enabled=/d; s/\r$//' "$1.task") || exit 1
    _bk_task_current=$(sed '/^enabled=/d; s/\r$//' "$2.task") || exit 1
    [ "$_bk_task_source" = "$_bk_task_current" ] || exit 1
    bk_task_part_same "$1.body" "$2.body"
)

# The caller owns the registry lock. Stage on the state volume so publishing
# and rolling back each file are renames even when RAM and flash differ.
bk_tasks_begin() {
    BK_TASK_PENDING=''; BK_TASK_CHANGED=''
    mkdir -p "$ENODIA_STATE/tasks" || return 1
    TK_IMPORT=$(mktemp -d "$ENODIA_STATE/tasks/.import.XXXXXX") || return 1
    mkdir -p "$TK_IMPORT/old/tasks" "$TK_IMPORT/new/tasks"
}
bk_tasks_save() {
    [ ! -e "$ENODIA_STATE/$1" ] && [ ! -L "$ENODIA_STATE/$1" ] && return 0
    bk_regular "$ENODIA_STATE/$1" && bk_private_copy "$TK_IMPORT/old/$1" "$ENODIA_STATE/$1"
}
bk_tasks_track() {
    case " $BK_TASK_CHANGED " in *" $1 "*) return 0 ;; esac
    bk_tasks_save "$1" || return 1
    BK_TASK_CHANGED="$1 $BK_TASK_CHANGED"
}
bk_tasks_stage() {
    BK_TASK_HELD=0
    for _bk_batch_task in "$1"/t*.task; do
        [ -f "$_bk_batch_task" ] || continue
        _bk_batch_id=${_bk_batch_task##*/}; _bk_batch_id=${_bk_batch_id%.task}
        _bk_batch_parts='body env task'
        _bk_batch_hold=1
        _bk_live="$ENODIA_STATE/tasks/$_bk_batch_id"
        if [ "$2" = 0 ] && bk_task_same "$1/$_bk_batch_id" "$ENODIA_STATE/tasks/$_bk_batch_id"; then
            _bk_batch_parts='body task'
            cmp -s "$_bk_batch_task" "$_bk_live.task" && _bk_batch_hold=$3
        elif [ "$2" = 1 ] && cmp -s "$_bk_batch_task" "$_bk_live.task" &&
            bk_task_part_same "$1/$_bk_batch_id.body" "$_bk_live.body" &&
            bk_task_part_same "$1/$_bk_batch_id.env" "$_bk_live.env"; then
            _bk_batch_hold=$3
        fi
        for _bk_batch_ext in $_bk_batch_parts; do
            _bk_batch_rel="tasks/$_bk_batch_id.$_bk_batch_ext"
            _bk_batch_src="$1/$_bk_batch_id.$_bk_batch_ext"
            _bk_batch_dst="$TK_IMPORT/new/$_bk_batch_rel"
            bk_tasks_save "$_bk_batch_rel" || return 1
            if [ "$_bk_batch_ext:$_bk_batch_hold" = task:1 ]; then
                bk_task_read "$_bk_batch_src" || return 1
                [ "$T_ENABLED" != 1 ] || BK_TASK_HELD=$((BK_TASK_HELD+1))
                ( umask 077; lbl_commit_out "$_bk_batch_dst" bk_task_disabled_rows "$_bk_batch_src" ) || return 1
            elif [ -f "$_bk_batch_src" ] && { [ "$_bk_batch_ext" != env ] || [ "$2" = 1 ]; }; then
                bk_private_copy "$_bk_batch_dst" "$_bk_batch_src" || return 1
            fi
            BK_TASK_PENDING="$BK_TASK_PENDING $_bk_batch_rel"
        done
    done
    _bk_batch_count=$(bk_counter "$1/.last-id") || return 1
    _bk_batch_prior=$(bk_counter "$ENODIA_STATE/tasks/.last-id") || _bk_batch_prior=0
    if [ "$_bk_batch_count" -gt "$_bk_batch_prior" ]; then
        bk_tasks_save tasks/.last-id && lbl_commit "$TK_IMPORT/new/tasks/.last-id" "$_bk_batch_count" || return 1
        BK_TASK_PENDING="$BK_TASK_PENDING tasks/.last-id"
    fi
}
bk_tasks_publish() {
    for _bk_batch_rel in $BK_TASK_PENDING; do
        BK_TASK_CHANGED="$_bk_batch_rel $BK_TASK_CHANGED"
        lbl_restore_file "$TK_IMPORT/new/$_bk_batch_rel" "$ENODIA_STATE/$_bk_batch_rel" || return 1
    done
}
bk_tasks_finish() {
    _bk_batch_failed=0
    if [ "$1" = rollback ]; then
        for _bk_batch_rel in $BK_TASK_CHANGED; do
            _bk_batch_live="$ENODIA_STATE/$_bk_batch_rel"
            _bk_batch_old="$TK_IMPORT/old/$_bk_batch_rel"
            cmp -s "$_bk_batch_old" "$_bk_batch_live" ||
                lbl_restore_file "$_bk_batch_old" "$_bk_batch_live" || _bk_batch_failed=1
        done
    fi
    if [ "$_bk_batch_failed" = 0 ]; then
        rm -rf "$TK_IMPORT"
    else
        printf 'tasks: rollback incomplete, snapshots retained in %s\n' "$TK_IMPORT" >&2
    fi
    TK_IMPORT=''
    [ "$_bk_batch_failed" = 0 ]
}

bk_tasks_snapshot() (
    TK_RUN=/tmp/enodia-tasks; TK_LOCK="$TK_RUN/registry.lock"; TK_LOCKED=0
    trap '[ "$TK_LOCKED" != 1 ] || tk_link_drop "$TK_LOCK"' EXIT
    trap 'exit 1' HUP INT TERM PIPE
    tk_registry_lock && mkdir "$1/tasks" || exit 1
    _bk_snap_bytes=0
    for _bk_snap in "$ENODIA_STATE"/tasks/t*.task "$ENODIA_STATE"/tasks/t*.body "$ENODIA_STATE"/tasks/t*.env "$ENODIA_STATE"/tasks/.last-id; do
        [ -f "$_bk_snap" ] || continue
        _bk_snap_name=${_bk_snap##*/}
        [ "${_bk_snap_name##*.}:$2" != env:0 ] || continue
        [ "$_bk_snap_name" = .last-id ] || bk_id_ok t "${_bk_snap_name%.*}" || continue
        bk_regular "$_bk_snap" && _bk_snap_size=$(wc -c < "$_bk_snap") || exit 1
        _bk_snap_bytes=$((_bk_snap_bytes + 512 + ((_bk_snap_size + 511) / 512) * 512))
        [ "$_bk_snap_bytes" -le "$3" ] || exit 2
        bk_private_copy "$1/tasks/$_bk_snap_name" "$_bk_snap" || exit 1
        printf 'tasks/%s\n' "$_bk_snap_name"
    done
)

bk_tasks_dormant() (
    bk_tasks_validate "$1" "$2" || exit 1
    TK_RUN=/tmp/enodia-tasks; TK_LOCK="$TK_RUN/registry.lock"
    TK_IMPORT=''; TK_LOCKED=0
    trap '[ -z "$TK_IMPORT" ] || bk_tasks_finish rollback; [ "$TK_LOCKED" != 1 ] || tk_link_drop "$TK_LOCK"' EXIT
    trap 'exit 1' HUP INT TERM
    tk_registry_lock && bk_tasks_begin && bk_tasks_stage "$1" "$2" 1 || exit 1
    _bk_task_receipt=.restore-needs-module
    for _bk_task_file in "$1"/t*.task; do
        [ -f "$_bk_task_file" ] || continue
        if [ ! -f "$TK_IMPORT/new/$_bk_task_receipt" ]; then
            bk_tasks_save "$_bk_task_receipt" || exit 1
            [ ! -f "$TK_IMPORT/old/$_bk_task_receipt" ] ||
                bk_private_copy "$TK_IMPORT/new/$_bk_task_receipt" "$TK_IMPORT/old/$_bk_task_receipt" || exit 1
            BK_TASK_PENDING="$BK_TASK_PENDING $_bk_task_receipt"
        fi
        _bk_task_id=${_bk_task_file##*/}; _bk_task_id=${_bk_task_id%.task}
        bk_receipt_add "$TK_IMPORT/new/$_bk_task_receipt" mod-tasks "tasks:$_bk_task_id" || exit 1
    done
    bk_tasks_publish || exit 1
    trap '' HUP INT TERM PIPE
    bk_tasks_finish commit && printf '%s\n' "$BK_TASK_HELD"
)

SC_POOL_MAX=32
SC_SITE_MAX=200                     # own sites and addresses per schedule
SC_DEV_MAX=32                       # devices per schedule
SC_WIN_MAX=24                       # windows per schedule
SC_MAX=16                           # schedules
SC_CATS='social|v2fly-category-social-media-!cn||Соцсети
msg|v2fly-telegram v2fly-whatsapp v2fly-discord v2fly-signal v2fly-viber v2fly-messenger|rfip-telegram|Мессенджеры
video|v2fly-youtube v2fly-tiktok v2fly-twitch v2fly-vimeo v2fly-dailymotion||Видео
games|v2fly-category-games||Игры
ent|v2fly-category-entertainment||Развлечения
adult|v2fly-category-porn||Для взрослых'
SC_NL='
'
sc_num() {
	case "$2" in ''|*[!0-9]*|???????????????????*) eval "$1=\$3" ;;
		*) _bk_snv=$2; while :; do case "$_bk_snv" in 0?*) _bk_snv=${_bk_snv#0} ;; *) break ;; esac; done; eval "$1=\$_bk_snv" ;; esac
}
sc_cat_ok() { case "$1" in ''|*[!a-z]*) return 1 ;; esac; case "$SC_NL$SC_CATS" in *"$SC_NL$1|"*) return 0 ;; esac; return 1; }
sc_geo_ok() { case "$1" in ''|.*|*[!a-z0-9._!-]*) return 1 ;; esac; [ "${#1}" -le 64 ]; }   # a pool key's form (geo.sh judges it on a save)
sc_ids() { for _bk_f in "$SC_DIR"/s*.sch; do [ -f "$_bk_f" ] || continue; _bk_b=${_bk_f##*/}; echo "${_bk_b%.sch}"; done | grep -E '^s[1-9][0-9]{0,5}$' | sed 's/^s//' | sort -n | sed 's/^/s/'; }
# Window line «<days> <HH:MM> <HH:MM> <state>»: days are digits 0..6 (0 = Sunday), ascending, each once. ONE program for the
# load and the save — two copies of «what a window is» would let a save write what the next load silently drops. Prints the
# valid `win=` lines of a registry file (or of bare window lines with -v bare=1).
SC_WIN_AWK='
{ l = $0; if (bare != 1) { if (l !~ /^win=/) next; l = substr(l, 5) } }
l !~ /^[0-6]+ ([01][0-9]|2[0-3]):[0-5][0-9] ([01][0-9]|2[0-3]):[0-5][0-9] (open|limited|closed)$/ { next }
{ d = l; sub(/ .*/, "", d); ok = (length(d) <= 7); p = -1
  for (i = 1; i <= length(d); i++) { c = substr(d, i, 1) + 0; if (c <= p) ok = 0; p = c }
  if (ok && !(l in seen)) { seen[l] = 1; print l } }'
# Load one schedule. The whole file is read ONCE (CR from a hand edit stripped at once): the tick runs every minute, and a fork
# per line — per window, per device — cost a tenth of a second per schedule on the router. The name is kept as written and
# sanitised where it leaves (JSON, journal): the tick itself never needs it.
# One break course belongs to the whole roster or to one current member.
sc_break_parse() {
	SC_BREAKS_CFG=off; SC_SCOPE=; SC_AFTER=0; SC_REST=0
	[ "$1" != off ] || return 0
	_bk_bs=${1%%,*}; _bk_bt=${1#*,}; _bk_bn=${_bk_bt%%,*}; _bk_bm=${_bk_bt#*,}
	[ "$1" = "$_bk_bs,$_bk_bn,$_bk_bm" ] || return 1
	for _bk_bv in "$_bk_bn" "$_bk_bm"; do
		case "$_bk_bv" in ''|0*|*[!0-9]*|?????*) return 1 ;; esac
		[ "$_bk_bv" -le 1440 ] || return 1
	done
	case "$_bk_bs" in all) ;; ''|*[!0-9a-f:]*) return 1 ;; *) case " $SC_DEVS " in *" $_bk_bs "*) ;; *) return 1 ;; esac ;; esac
	SC_BREAKS_CFG=$1; SC_SCOPE=$_bk_bs; SC_AFTER=$_bk_bn; SC_REST=$_bk_bm
}
sc_load() {   # sc_load <id> [<file>] -> SC_* ; rc 1 = no such schedule. A file = the same schedule from elsewhere (import)
	SC_F=${2:-"$SC_DIR/$1.sch"}; [ -f "$SC_F" ] || return 1
	SC_ID=$1; SC_NAME=""; SC_ON=0; SC_BASE=open; SC_HOL=0; SC_VER=0; SC_LWD=0; SC_LWE=0; SC_LMODE=block; SC_CATON=""; SC_GEO=""; SC_SAFE=0
	_bk_break=off; SC_BREV=0
	_bk_slt=$(tr -d '\r' < "$SC_F" 2>/dev/null)
	while IFS= read -r _bk_sl; do
		case "$_bk_sl" in
			name=*)       [ -n "$SC_NAME" ] || SC_NAME=${_bk_sl#name=} ;;
			enabled=1)    SC_ON=1 ;;
			base=open|base=limited|base=closed) SC_BASE=${_bk_sl#base=} ;;
			hol=*)        sc_num SC_HOL "${_bk_sl#hol=}" 0 ;;
			# ≤ 15 digits: a JS number past 2^53 came back to the router another number, and every save was refused as stale
			ver=*)        sc_num SC_VER "${_bk_sl#ver=}" 0; [ "${#SC_VER}" -le 15 ] || SC_VER=1 ;;
			lim_wd=*)     sc_num SC_LWD "${_bk_sl#lim_wd=}" 0 ;;
			breaks=*)     _bk_break=${_bk_sl#breaks=} ;;
			break_rev=*)  sc_num SC_BREV "${_bk_sl#break_rev=}" 0 ;;
			lim_we=*)     sc_num SC_LWE "${_bk_sl#lim_we=}" 0 ;;
			lmode=block|lmode=allow) SC_LMODE=${_bk_sl#lmode=} ;;
			safe=1)       SC_SAFE=1 ;;
			cat=*)        sc_cat_ok "${_bk_sl#cat=}" && case " $SC_CATON " in *" ${_bk_sl#cat=} "*) ;; *) SC_CATON="${SC_CATON:+$SC_CATON }${_bk_sl#cat=}" ;; esac ;;
			geo=*)        sc_geo_ok "${_bk_sl#geo=}" && case " $SC_GEO " in *" ${_bk_sl#geo=} "*) ;; *) SC_GEO="${SC_GEO:+$SC_GEO }${_bk_sl#geo=}" ;; esac ;;
		esac
	done <<EOF
$_bk_slt
EOF
	# own sites: `site=` lines, the same form a save writes (lowercase host names, each once) — a hand edit loads what is valid
	SC_SITES=$(printf '%s\n' "$_bk_slt" | awk -v max="$SC_SITE_MAX" '
		/^site=/ { d = substr($0, 6)
		  if (d ~ /^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+$/ && !(d in s) && n < max) { s[d] = 1; n++; print d } }')
	# own addresses: `addr=` lines — a v4 or v6 address/CIDR as a save writes it (bogons were cut there)
	SC_ADDRS=$(printf '%s\n' "$_bk_slt" | awk -v max="$SC_SITE_MAX" '
		/^addr=/ { a = substr($0, 6)
		  if ((a ~ /^[0-9][0-9]?[0-9]?(\.[0-9][0-9]?[0-9]?)(\.[0-9][0-9]?[0-9]?)(\.[0-9][0-9]?[0-9]?)(\/[0-9][0-9]?)?$/ || a ~ /^[23][0-9a-f][0-9a-f][0-9a-f]:[0-9a-f:]*(\/[0-9][0-9]?[0-9]?)?$/) && !(a in s) && n < max) { s[a] = 1; n++; print a } }')
	# …and their VALUES by the save's own judges (octets, masks, the v6 form): the awk above is the shape only, and a hand-edited or
	# imported «1.2.300.4» would stop the restore of the set that carries Telegram's network too (review s.112, round 2)
	if [ -n "$SC_ADDRS" ]; then
		command -v cidr4_ok >/dev/null 2>&1 || { if [ -f "$ENODIA_DIR/lists-lib.sh" ]; then . "$ENODIA_DIR/lists-lib.sh"; fi; }
		if command -v cidr4_ok >/dev/null 2>&1 && command -v norm_cidr6 >/dev/null 2>&1; then
			SC_ADDRS=$( { printf '%s\n' "$SC_ADDRS" | grep -v ':' | cidr4_ok; printf '%s\n' "$SC_ADDRS" | grep ':' | norm_cidr6; } | grep .)
		fi
	fi
	[ "$(set -- $SC_GEO; echo $#)" -le "$SC_POOL_MAX" ] || SC_GEO=$(printf '%s\n' $SC_GEO | head -n "$SC_POOL_MAX" | tr '\n' ' ' | sed 's/ $//')
	[ "$SC_LWD" -le 1440 ] || SC_LWD=0; [ "$SC_LWE" -le 1440 ] || SC_LWE=0
	# capped as a save caps them (SC_WIN_MAX, SC_DEV_MAX below): an imported file of thousands of windows held every tick's lock
	# for minutes (the change walk is quadratic) and hung the panel's list (review s.113, round 5)
	SC_WINS=$(printf '%s\n' "$_bk_slt" | awk "$SC_WIN_AWK" | head -n "$SC_WIN_MAX")
	[ -n "$SC_WINS" ] && SC_WINS="$SC_WINS$SC_NL"
	# devices: `dev=mac:` lines, lowercase, valid, each once
	SC_DEVS=$(printf '%s\n' "$_bk_slt" | awk -v max="$SC_DEV_MAX" '
		/^dev=mac:/ { m = tolower(substr($0, 9)); gsub(/[ \t]/, "", m)
		  if (m ~ /^[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]:[0-9a-f][0-9a-f]$/ && !(m in s) && n < max) {
		    s[m] = 1; printf "%s%s", (n++ ? " " : ""), m } }')
	sc_break_parse "$_bk_break" || :
	[ "$SC_BREV" -gt 0 ] && [ "$SC_BREV" -le "$SC_VER" ] || SC_BREV=$SC_VER
	return 0
}
sc_format() {
	if [ "${SC_BREAKS_CFG:-off}" != off ]; then
		printf 'breaks=%s\nbreak_rev=%s\n' "$SC_BREAKS_CFG" "$SC_BREV" || return 1
	fi
	printf 'name=%s\nenabled=%s\nbase=%s\nhol=%s\nver=%s\nlim_wd=%s\nlim_we=%s\nlmode=%s\nsafe=%s\n' "$SC_NAME" "$SC_ON" "$SC_BASE" "$SC_HOL" "$SC_VER" "$SC_LWD" "$SC_LWE" "$SC_LMODE" "$SC_SAFE" || return 1
	while IFS= read -r _bk_sch_line; do
		if [ -n "$_bk_sch_line" ]; then printf 'win=%s\n' "$_bk_sch_line" || return 1; fi
	done <<EOF
$SC_WINS
EOF
	for _bk_sch_item in $SC_DEVS; do printf 'dev=mac:%s\n' "$_bk_sch_item" || return 1; done
	for _bk_sch_item in $SC_CATON; do printf 'cat=%s\n' "$_bk_sch_item" || return 1; done
	for _bk_sch_item in $SC_GEO; do printf 'geo=%s\n' "$_bk_sch_item" || return 1; done
	for _bk_sch_item in $SC_SITES; do printf 'site=%s\n' "$_bk_sch_item" || return 1; done
	for _bk_sch_item in $SC_ADDRS; do printf 'addr=%s\n' "$_bk_sch_item" || return 1; done
}
sc_name() { lbl_san "$SC_NAME" | cut -c1-200; }   # the loaded schedule's name, safe for JSON and the journal

# The normal loader tolerates hand edits. Import also verifies that each supplied
# field survived that loader, before any stage is published.
bk_sched_read() {
    bk_regular "$2" && sc_load "$1" "$2" || return 1
    _bk_sched_canonical=$(sc_format) || return 1
    LC_ALL=C BK_SCHED_CANONICAL="$_bk_sched_canonical" awk '
        BEGIN { n=split(ENVIRON["BK_SCHED_CANONICAL"], rows, "\n"); for (i=1;i<=n;i++) valid[rows[i]]=1 }
        {
            sub(/\r$/, "")
            if ($0 ~ /^(hol|ver|lim_wd|lim_we)=0+[0-9]+$/) sub(/=0+/, "=")
            if ($0 ~ /^(hol|ver|lim_wd|lim_we)=$/) $0=$0 "0"
            if (!($0 in valid) || seen[$0]++) exit 1
        }
        END {if (!NR) exit 1}
    ' "$2"
}

bk_sched_rollback() {
	for _bk_mp in $_bk_mpublished; do
		# The staged file vanishes only when its rename has published it.
		[ ! -e "$SC_IMPORT_STAGE/$_bk_mp" ] || continue
		lbl_restore_file "$SC_IMPORT_STAGE/$_bk_mp.old" "$SC_DIR/$_bk_mp" || SC_IMPORT_KEEP=1
	done
	_bk_mpublished=""
	[ "$SC_IMPORT_KEEP" = 0 ]
}
bk_sched_exit() {
	[ "$SC_IMPORT_COMMITTED" = 1 ] || bk_sched_rollback
	if [ "${SC_IMPORT_KEEP:-0}" = 0 ]; then
		rm -f "$SC_IMPORT_STAGE"/*.sch "$SC_IMPORT_STAGE"/.last-id "$SC_IMPORT_STAGE"/.last-id.old "$SC_IMPORT_STAGE"/*.old
		rmdir "$SC_IMPORT_STAGE"
	fi
}
bk_sched_stage() {   # filename, producer, args
	_bk_mstage_file=$1; shift
	if [ -f "$SC_DIR/$_bk_mstage_file" ]; then
		lbl_commit_out "$SC_IMPORT_STAGE/$_bk_mstage_file.old" cat "$SC_DIR/$_bk_mstage_file" || return 1
	fi
	lbl_commit_out "$SC_IMPORT_STAGE/$_bk_mstage_file" "$@" || return 1
	_bk_mfiles="$_bk_mfiles $_bk_mstage_file"
}
bk_sched_merge() (
	[ -d "$1" ] || exit 1
	SC_DIR=$2
	_bk_sched_counter=$(bk_counter "$1/.last-id") || exit 1
	mkdir -p "$SC_DIR" || exit 1
	SC_IMPORT_STAGE=$(mktemp -d "$SC_DIR/.import.XXXXXX") || exit 1
	SC_IMPORT_KEEP=0; SC_IMPORT_COMMITTED=0
	trap 'bk_sched_exit' EXIT
	_bk_mi=""; _bk_mdevs=""; _bk_mfiles=""; _bk_mpublished=""
	_bk_mcount=$(sc_ids | wc -l | tr -d ' ')
	for _bk_mf in "$1"/*.sch; do
		[ -e "$_bk_mf" ] || continue
		_bk_mid=${_bk_mf##*/}; _bk_mid=${_bk_mid%.sch}
		bk_id_ok s "$_bk_mid" && bk_sched_read "$_bk_mid" "$_bk_mf" || exit 1
		if [ "$3" = 1 ] || { [ "$3" = geo ] && [ -n "$SC_CATON$SC_GEO" ]; }; then SC_ON=0; fi
		[ "$3" = 1 ] || SC_NAME=$(sc_name)
		[ -n "$SC_NAME" ] || SC_NAME=$_bk_mid
		SC_HOL=0                                   # a holiday of the archive's past means nothing here
		# the version moves past BOTH: a panel tab open on the local schedule must see «changed elsewhere», not save over it
		sc_num _bk_mlv "$(sed -n 's/^ver=//p' "$SC_DIR/$_bk_mid.sch" 2>/dev/null | head -n 1 | tr -cd '0-9')" 0
		[ "$_bk_mlv" -gt "$SC_VER" ] && SC_VER=$_bk_mlv
		SC_VER=$((SC_VER + 1)); SC_BREV=$SC_VER
		for _bk_mm in $SC_DEVS; do case " $_bk_mdevs " in *" $_bk_mm "*) exit 1 ;; esac; done
		if [ ! -f "$SC_DIR/$_bk_mid.sch" ]; then
			[ "$_bk_mcount" -lt "$SC_MAX" ] || exit 1
			_bk_mcount=$((_bk_mcount + 1))
		fi
		bk_sched_stage "$_bk_mid.sch" sc_format || exit 1
		_bk_mi="$_bk_mi $_bk_mid"; _bk_mdevs="$_bk_mdevs $SC_DEVS"
	done
	for _bk_mo in $(sc_ids); do
		case " $_bk_mi " in *" $_bk_mo "*) continue ;; esac
		sc_load "$_bk_mo" || continue
		_bk_mk=""; _bk_mch=0
		for _bk_mm in $SC_DEVS; do case " $_bk_mdevs " in *" $_bk_mm "*) _bk_mch=1 ;; *) _bk_mk="${_bk_mk:+$_bk_mk }$_bk_mm" ;; esac; done
		[ "$_bk_mch" = 1 ] || continue
		SC_DEVS=$_bk_mk; SC_VER=$((SC_VER + 1)); SC_BREV=$SC_VER
		sc_break_parse "$SC_BREAKS_CFG" || :
		bk_sched_stage "$_bk_mo.sch" sc_format || exit 1
	done
	_bk_ml=$(bk_counter "$SC_DIR/.last-id") || _bk_ml=0
	if [ "$_bk_sched_counter" -gt "$_bk_ml" ]; then
		bk_sched_stage .last-id printf '%s\n' "$_bk_sched_counter" || exit 1
	fi
	for _bk_mf in $_bk_mfiles; do
		_bk_mpublished="$_bk_mf $_bk_mpublished"
		if ! mv -f "$SC_IMPORT_STAGE/$_bk_mf" "$SC_DIR/$_bk_mf"; then
			bk_sched_rollback || exit 1
			exit 1
		fi
	done
	SC_IMPORT_COMMITTED=1
	for _bk_mid in $_bk_mi; do rm -f "$SC_DIR/$_bk_mid.ovr" 2>/dev/null; done
	printf '%s\n' "$_bk_mi"
)

bk_sched_dormant() (
    _bk_sched_ids=$(bk_sched_merge "$1" "$ENODIA_STATE/sched" 1) || exit 1
    for _bk_sched_id in $_bk_sched_ids; do
        bk_record_needs_module mod-parental "sched:$_bk_sched_id" || exit 1
    done
)

cfg_val() {
    awk -v key="$2" 'tolower($0) ~ ("^[[:space:]]*" tolower(key) "[[:space:]]*=") {
        sub(/^[^=]*=[[:space:]]*/, ""); sub(/\r$/, ""); print; exit
    }' "$1" 2>/dev/null
}
cfg_pub() { _bk_warp_private=$(cfg_val "$1" PrivateKey | tr -d ' \t'); [ -n "$_bk_warp_private" ] && printf '%s' "$_bk_warp_private" | "${ENODIA_BIN:-/data/usr/app/enodia-bin}/awg" pubkey 2>/dev/null | tr -d ' \r\n'; }

# The registry may describe a profile different from the one already running.
# Read the runtime interface inventory once, and fail if any live key is unreadable.
bk_live_awg_keys() (
    _bk_live_dump=$(ip -o link show 2>/dev/null) || exit 1
    _bk_live_names=$(printf '%s\n' "$_bk_live_dump" | awk '$2 ~ /^awg/ {sub(/[@:].*$/, "", $2); print $2}') || exit 1
    if command -v bin_path >/dev/null 2>&1; then
        _bk_live_bin=$(bin_path awg) || exit 1
    else
        _bk_live_bin="${ENODIA_BIN:-/data/usr/app/enodia-bin}/awg"
    fi
    for _bk_live_name in $_bk_live_names; do
        [ "$_bk_live_name:${1:-}" != awg0:stop-selected-reserve ] || continue
        [ -x "$_bk_live_bin" ] || exit 1
        _bk_live_pub=$("$_bk_live_bin" show "$_bk_live_name" public-key 2>/dev/null) || exit 1
        case "$_bk_live_pub" in '(none)') continue ;; '') exit 1 ;; esac
        printf '%s\t%s\n' "${_bk_live_name#awg}" "$_bk_live_pub"
    done
)

bk_desync_rows() (
    if [ "$#" = 2 ] && [ ! -e "$1" ]; then shift; fi
    for _bk_desync_file do bk_regular "$_bk_desync_file" || exit 1; done
    LC_ALL=C awk -F . '
        {sub(/\r$/, "")}
        $0=="" {next}
        NF!=4 {exit 1}
        {for (i=1; i<=4; i++) if ($i !~ /^[0-9]{1,3}$/ || $i>255) exit 1}
        !seen[$0]++ {print}
    ' "$@"
)

bk_warp_keys() {   # optional argument: saved config to exclude
    [ -x "${ENODIA_BIN:-/data/usr/app/enodia-bin}/awg" ] || return 1
    for _bk_warp_conf in "$ENODIA_STATE"/configs/*.conf; do
        [ -f "$_bk_warp_conf" ] || continue
        [ "$_bk_warp_conf" != "${1:-}" ] || continue
        _bk_warp_key=$(cfg_pub "$_bk_warp_conf")
        if [ -z "$_bk_warp_key" ]; then
            [ -z "$(cfg_val "$_bk_warp_conf" PrivateKey)" ] || return 1
            continue
        fi
        printf '%s\n' "$_bk_warp_key"
    done
}

bk_warp_import() (
    _bk_warp_store="$ENODIA_STATE/.warp-reg"
    _bk_warp_archive=$1
    [ -e "$_bk_warp_store" ] || [ -e "$_bk_warp_archive" ] || exit 0
    [ -e "$_bk_warp_store" ] || _bk_warp_store=/dev/null
    [ -e "$_bk_warp_archive" ] || _bk_warp_archive=/dev/null
    [ "$_bk_warp_archive" = /dev/null ] || bk_regular "$_bk_warp_archive" || exit 1
    _bk_warp_prune=0
    # Keep registrations when a key cannot be checked (e.g. Lite without AWG).
    if _bk_warp_keys=$(bk_warp_keys) && _bk_warp_runtime=$(bk_live_awg_keys); then
        _bk_warp_runtime=$(printf '%s\n' "$_bk_warp_runtime" | cut -f2) || exit 1
        _bk_warp_prune=1
        _bk_warp_keys=$(printf '%s\n%s\n' "$_bk_warp_keys" "$_bk_warp_runtime")
    fi
    umask 077
    _bk_warp_rows=$(awk -F "$LBL_TAB" \
        -v keys="$_bk_warp_keys" -v prune="$_bk_warp_prune" '
        BEGIN { split(keys, pub, "\n"); for (i in pub) keep[pub[i]]=1 }
        FILENAME==ARGV[2] {
            fields=NF-(NF>10 && $NF ~ /^(free|plus|limited)$/)
            if (n>=64 || fields<10 || fields>12 || (fields==12 && $12 !~ /^[0-9a-f]{32}$/) || (fields>=11 && $11 !~ /^[0-9]{1,7}[.][0-9]{3}$/) || $1 !~ /^[A-Za-z0-9+\/]{43}=$/ || $2 !~ /^[01]$/ ||
                $3 !~ /^(-|[A-Za-z0-9_-]{1,64})$/ || $4 !~ /^(-|[A-Za-z0-9_-]{1,64})$/ ||
                $5 !~ /^(0|[1-9][0-9]{0,11})$/ || $10 !~ /^(0|[1-9][0-9]{0,11})$/ ||
                $6 !~ /^(-|[1-9][0-9]*)$/ || $7 !~ /^(-|[0-9,]+)$/ ||
                $8 !~ /^(-|[A-Z]{3})$/ || $9 !~ /^(-|gen|custom)$/) next
            n++
        }
        NF {
            if (!($1 in rows)) order[++count]=$1
            rows[$1]=$0
        }
        END {
            for (i=1;i<=count;i++) if (!prune || (order[i] in keep)) print rows[order[i]]
        }
    ' "$_bk_warp_store" "$_bk_warp_archive") || exit 1
    lbl_commit "$ENODIA_STATE/.warp-reg" "$_bk_warp_rows"
)

# Shared by registry restore and the live editor's proposed edge.
bk_slot_fallback_path() (
    if [ ! -e "$1" ]; then set -- /dev/null "$2" "$3" "$4"; fi
    awk -F "$LBL_TAB" -v from="$2" -v edge="$3" -v carrier="$4" '
        {kind[$1]=$3; parent[$1]=$5}
        END {
            if (carrier=="zapret") {
                print "Для выхода Zapret запасной путь — основной выход или напрямую"; exit 1
            }
            seen[from]=1; path=from
            while (edge ~ /^([2-9]|1[0-3])$/) {
                path=path " → " edge
                if (seen[edge]++) {print "Цикл запасных выходов: " path; exit 1}
                if (!(edge in kind)) {print "Запасной выход не найден: №" edge; exit 1}
                if (kind[edge] !~ /^(awg|xray|hy2|trusttunnel|masque|byedpi)$/) {
                    print "Запасным может быть только туннельный выход"; exit 1
                }
                edge=parent[edge]
            }
            if (edge!="main" && edge!="direct") {print "[slots] Повреждён запасной путь"; exit 1}
        }
    ' "$1"
)

bk_slots_validate() (
    bk_regular "$1" && awk -F "$LBL_TAB" '
        $1 !~ /^([2-9]|1[0-3])$/ || seen[$1]++ || $6 !~ /^(on|off)$/ {exit 1}
        $2 !~ /^([A-Za-z0-9+\/]+={0,2})?$/ || length($2)%4 {exit 1}
        $3 !~ /^(awg|xray|hy2|byedpi|zapret|trusttunnel|masque)$/ || $4 !~ /^[A-Za-z0-9._-]+$/ {exit 1}
        $3=="masque" && ($4!="WARP-MASQUE" || mq++) {exit 1}
        $5 !~ /^(main|direct|([2-9]|1[0-3]))$/ {exit 1}
        NF!=6 && !(NF==7 && $7=="keep_when_off=1") {exit 1}
    ' "$1" || exit 1
    _bk_slot_graph=$(awk -F "$LBL_TAB" '$5 ~ /^([2-9]|1[0-3])$/ {print $1, $5, $3}' "$1") || exit 1
    while read -r _bk_slot_from _bk_slot_edge _bk_slot_proto; do
        [ -n "$_bk_slot_from" ] || continue
        bk_slot_fallback_path "$1" "$_bk_slot_from" "$_bk_slot_edge" "$_bk_slot_proto" || exit 1
    done <<EOF
$_bk_slot_graph
EOF
)

bk_carrier_missing_modules() (
    case "$1" in
        xray) _bk_carrier=xray-transport.sh ;;
        zapret) _bk_carrier=zapret.sh ;;
        *) _bk_carrier=transport-$1.sh ;;
    esac
    if ! _bk_owner_present "proto-$1" "$_bk_carrier"; then printf 'proto-%s\n' "$1"; fi
    case "$1" in
        xray|hy2|byedpi)
            if ! _bk_owner_present shared-socks-tun slot-tun-lib.sh || [ ! -f "$ENODIA_DIR/hev.yaml" ]; then
                printf '%s\n' shared-socks-tun
            fi ;;
    esac
)

# Report IDs and owning modules before rewriting so the CGI can record the
# reason after successful publication. Already disabled rows need no rewrite.
bk_slot_deferrals() (
    _bk_slot_enabled=$(awk -F "$LBL_TAB" '$6=="on" {print $1 FS $3}' "$1") || exit 1
    while IFS="$LBL_TAB" read -r _bk_slot_id _bk_slot_kind; do
        [ -n "$_bk_slot_id" ] || continue
        if [ "$2" = 1 ]; then
            printf '%s\t%s\n' "$_bk_slot_id" mod-exits
        fi
        for _bk_slot_module in $(bk_carrier_missing_modules "$_bk_slot_kind"); do
            printf '%s\t%s\n' "$_bk_slot_id" "$_bk_slot_module"
        done
    done <<EOF
$_bk_slot_enabled
EOF
)

bk_slots_disabled_rows() {
    awk -F "$LBL_TAB" -v OFS="$LBL_TAB" -v ids=" $2 " '
        index(ids, " " $1 " ") && $6=="on" {$6="off"} {print}
    ' "$1"
}

bk_roads_archive() {
    [ -e "$1" ] || return 0
    bk_regular "$1" && awk -F "$LBL_TAB" -v key="$LBL_CFG_KEY_RE" '
        NF!=2 || $1 !~ key || $2 !~ /^([2-9]|1[0-3])$/ || seen[$1]++ {exit 1}
        {print}
    ' "$1"
}

# Compute the installed owner's identity-based drops, or the dormant owner's
# merge against files actually present after profile publication.
# $6 — exits this router did not have at all: the archive brings both the exit and its road (a restore on a fresh install), and
# there is no older carrier under that number the road could ride by mistake, so the archive's road stays.
bk_road_rows() {
    printf 'archive\n%s\nprior\n%s\n' "$1" "$2" |
        awk -F "$LBL_TAB" -v OFS="$LBL_TAB" -v ids=" $3 " -v brought="\n$4\n" -v mode="$5" -v fresh=" ${6:-} " '
        NF==1 {src=$1; next}
        $2 ~ /^([2-9]|1[0-3])$/ {
            own=(src=="archive" && index(fresh, " " $2 " ") && index(brought, "\n" $1 "\n"))
            if (mode=="live" && index(ids, " " $2 " ") && !own) {
                if (!drop[$1,$2]++) print "drop", $1, $2
            } else if (mode=="dormant" ? index(ids, " " $2 " ") :
                       (src=="prior" || index(brought, "\n" $1 "\n"))) {
                if (!seen[$1]++) print "keep", $1, $2
            }
        }'
}

# Check all edges against the same candidate graph. Dropping an edge must
# not make another edge of the original cycle appear eligible.
bk_road_graph() {
    awk -F "$LBL_TAB" '
        FILENAME==ARGV[1] {
            if ($1 ~ /^([2-9]|1[0-3])$/ && ($3=="awg" || $3=="masque")) exit_key[$1]=$3 "/" $4
            next
        }
        NF==2 {edge[++n]=$0; rider[$1]=1; dest[n]=$2}
        END {
            for (i=1; i<=n; i++) {
                id=dest[i]
                if ((id in exit_key) && !(exit_key[id] in rider)) print edge[i]
            }
        }' "$1" "$2"
}

# The same allowlist drives both archive scopes, adoption and panel actions.
# The old intercept marker has no live setting. Keep it local, as before.
bk_leaves() {
    while read -r _bl_owner _bl_name _bl_scope _bl_script _bl_codec; do
        _bl_live="$ENODIA_STATE/$_bl_name"
        _bl_saved="$_bl_live.restore-dormant"
        "$@" </dev/null || return 1
    done <<'LEAVES'
mod-dns-tools .dns-fwd settings dns-fwd.sh forward
mod-dns-tools .dns-hosts settings dns-hosts.sh hosts
mod-dns-tools .split-runet settings dns-split.sh split
mod-dns-tools .dns-intercept local dns-intercept.sh legacy
mod-parental .speed-caps settings speed-cap.sh caps
mod-checks .ranking-sched settings server-ranking.sh ranking
mod-tasks notify.conf full notify.sh mail
LEAVES
}

bk_leaf_forget() (
    umask 077
    _bl_log="$ENODIA_STATE/.restore-needs-module"
    if [ -f "$_bl_log" ]; then
        lbl_commit_out "$_bl_log" awk -v owner="$_bl_owner" -v key="${_bl_name#.}" \
            '$1!=owner || $2!=key' "$_bl_log" || exit 1
    fi
    rm -f "$_bl_saved"
)

# The selection lease protects both the installed owner and the receipt.
# Disabled codecs publish atomically. Presence-only formats stay private.
bk_leaf_valid() (
    case "$_bl_codec" in
        hosts) sh "$ENODIA_DIR/$_bl_script" validate "$_bl_saved" ;;
        split) [ ! -s "$_bl_saved" ] ;;
        caps) bk_caps_valid "$_bl_saved" ;;
        mail)
            [ -f "$ENODIA_DIR/conf-lib.sh" ] || exit 1
            . "$ENODIA_DIR/conf-lib.sh"
            SMTP_HOST= SMTP_PORT=465 SMTP_USER= SMTP_PASS= MAIL_TO=
            conf_load "$_bl_saved" SMTP_HOST SMTP_PORT SMTP_USER SMTP_PASS MAIL_TO || exit 1
            case "$SMTP_HOST" in ''|*[!a-zA-Z0-9.-]*) exit 1 ;; esac
            [ "$SMTP_PORT" -gt 0 ] && [ "$SMTP_PORT" -le 65535 ] && [ -n "$SMTP_PASS" ] &&
                [ -n "$SMTP_USER" ] && [ -n "$MAIL_TO" ] ;;
        *) exit 1 ;;
    esac
)
bk_leaf_adopt() {
    case "$_bl_codec" in
        forward) sh "$ENODIA_DIR/$_bl_script" dormant "$_bl_saved" >/dev/null || return 0 ;;
        ranking) sh "$ENODIA_DIR/update-sched.sh" dormant ranking "$_bl_saved" || return 0 ;;
        *) bk_leaf_valid || echo "backup: invalid $_bl_name" >&2; return 0 ;;
    esac
    bk_regular "$_bl_live" && bk_leaf_forget
}
# Enable starts with no live registry or flag. The runtime snippet can still
# exist, so preserve its inode outside dnsmasq's include directory.
bk_leaf_dns() (
    _bl_prev=$(mktemp -d /tmp/.enodia-parked.XXXXXX) || exit 1
    trap 'rm -f "$_bl_prev/old"; rmdir "$_bl_prev"' EXIT
    if [ -e "$1" ] || [ -L "$1" ]; then
        bk_regular "$1" && ln "$1" "$_bl_prev/old" || exit 1
    fi
    _bl_pid=$(pidof dnsmasq 2>/dev/null || :)
    if [ "$_bl_codec" = hosts ]; then
        bk_private_copy "$_bl_live" "$_bl_saved" || exit 1
        sh "$ENODIA_DIR/$_bl_script" apply parked && exit 0
    else
        sh "$ENODIA_DIR/$_bl_script" on && exit 0
    fi
    rm -f "$_bl_live"
    if ! cmp -s "$_bl_prev/old" "$1" && ! lbl_restore_file "$_bl_prev/old" "$1"; then
        trap - EXIT
        echo "DNS rollback retained in $_bl_prev" >&2
        exit 1
    fi
    # A failed health check can follow an actual restart.
    [ "$(pidof dnsmasq 2>/dev/null)" = "$_bl_pid" ] ||
        sh "$ENODIA_DIR/dns-merge.sh" reload >/dev/null 2>&1
    exit 1
)
bk_leaf_action() {
    case "$1" in
        owner|enable)
            [ "$_bl_codec" = "$2" ] && [ "$_bl_scope" != local ] || return 0
            if [ "$1" = owner ]; then echo "$_bl_owner"; return 0; fi ;;
    esac
    [ "$_bl_scope" != local ] && bk_regular "$_bl_saved" || return 0
    if [ -e "$_bl_live" ] || [ -L "$_bl_live" ]; then
        if [ "$1" = adopt ] && bk_regular "$_bl_live"; then bk_leaf_forget; fi
        return 0
    fi
    _bk_owner_present "$_bl_owner" "$_bl_script" || return 0
    case "$1" in
        list) printf '%s"%s"' "$_bl_sep" "$_bl_codec"; _bl_sep=,; return 0 ;;
        adopt) bk_leaf_adopt; return $? ;;
        enable) bk_leaf_valid || return 1 ;;
        *) return 1 ;;
    esac
    case "$_bl_codec" in
        caps) SC_MOD_LEASE_HELD=1 sh "$ENODIA_DIR/$_bl_script" import "$_bl_saved" ;;
        split) bk_leaf_dns /tmp/dnsmasq.d/09-split-runet.conf ;;
        hosts) bk_leaf_dns /tmp/dnsmasq.d/08-dns-hosts.conf ;;
        mail) bk_private_copy "$_bl_live" "$_bl_saved" && rm -f "$ENODIA_STATE/.notify-off" ;;
    esac && bk_regular "$_bl_live" && bk_leaf_forget && _bl_done=1
}

bk_restore_mark_written() {
    [ -n "${_bk_restore_dir:-}" ] || return 0
    printf '%s\n' "$1" >> "$_bk_restore_dir/.written"
}
bk_restore_mark_traffic_token() {
    [ -n "${_bk_restore_dir:-}" ] || return 0
    case "$1" in .traffic-*)
        _bmt_tok=$(stat -c '%Y:%s:%i' "$ENODIA_STATE/$1" 2>/dev/null) || return 0
        printf '%s\t%s\n' "$1" "$_bmt_tok" >> "$_bk_restore_dir/.traffic-tokens" ;;
    esac
}
bk_restore_copy() {   # src, dst — atomic replace preserving metadata, failing cleanly on ENOSPC
    [ ! -d "$2" ] && [ ! -L "$2" ] || return 1
    if [ "$2" = "$ENODIA_STATE/.vpn-off" ] && [ -n "${BK_RESTORE_OFF_STAGE:-}" ]; then
        sh "$ENODIA_DIR/vpn-toggle.sh" restore-flag publish "$BK_RESTORE_OFF_STAGE"
        return $?
    fi
    _brc_tmp=$(mktemp "$2.XXXXXX") || return 1
    if cp -p "$1" "$_brc_tmp" 2>/dev/null && cmp -s "$1" "$_brc_tmp"; then
        mv -f "$_brc_tmp" "$2" 2>/dev/null && return 0
    elif lbl_commit_out_as "$_brc_tmp" "$2" cat "$1"; then
        return 0
    fi
    rm -f "$_brc_tmp" 2>/dev/null
    return 1
}
bk_restore_copy_tree() (   # src_root, rel_dir — 0 copied/matched >=1, 2 empty dir, 1 error
    _brct_any=0
    [ -d "$1/$2" ] && [ ! -L "$1/$2" ] && [ ! -L "$ENODIA_STATE/$2" ] && mkdir -p "$ENODIA_STATE/$2" || exit 1
    _brct_list=$(cd "$1" && find "$2") || exit 1
    while IFS= read -r _brct_rel; do
        [ -n "$_brct_rel" ] || continue
        _brct_src="$1/$_brct_rel"
        _brct_dst="$ENODIA_STATE/$_brct_rel"
        if [ -d "$_brct_src" ]; then
            [ ! -L "$_brct_dst" ] && mkdir -p "$_brct_dst" || exit 1
            continue
        fi
        bk_regular "$_brct_src" || exit 1
        _brct_any=1
        if bk_regular "$_brct_dst" && cmp -s "$_brct_src" "$_brct_dst"; then
            continue
        fi
        bk_restore_mark_written "$_brct_rel" || exit 1
        bk_restore_copy "$_brct_src" "$_brct_dst" || exit 1
    done <<EOF
$_brct_list
EOF
    [ "$_brct_any" = 1 ] && exit 0
    exit 2
)
bk_restore_mark_tree() (   # src_root, rel_dir — mark files under $1/$2 that bk_private_tree can overwrite
    [ -d "$1/$2" ] || exit 0
    _brmt_list=$(cd "$1" && find "$2") || exit 1
    while IFS= read -r _brmt_rel; do
        [ -n "$_brmt_rel" ] && [ -f "$1/$_brmt_rel" ] || continue
        case "$_brmt_rel" in server/.on|server/.on-deact|server/.reconcile) continue ;; esac
        if bk_regular "$ENODIA_STATE/$_brmt_rel" && cmp -s "$1/$_brmt_rel" "$ENODIA_STATE/$_brmt_rel"; then
            continue
        fi
        bk_restore_mark_written "$_brmt_rel" || exit 1
    done <<EOF
$_brmt_list
EOF
)
bk_restore_tree_walk() {   # staged archive, its member names (skip owners with own locks/rollbacks and non-copied markers)
    cd "$1" || return 1
    for _brt_m in $2; do
        case "$_brt_m" in tasks|sched|.stock-svc|.killswitch|.speed-caps) continue ;; esac
        [ ! -e "$_brt_m" ] || find "$_brt_m" || return 1
    done
}
# Verify room on the real state volume for pre-images AND incoming files before the first write.
bk_restore_check_space() (   # staged archive, _bk_restore_paths, mode, member names
    command -v fs_free_b >/dev/null 2>&1 && [ -n "$(fs_line "$ENODIA_STATE")" ] || exit 0
    _bcs_pre=0; _bcs_new=0; _bcs_peak=0; _bcs_sel=0
    for _bcs_f in $2; do
        _bcs_ob=0; _bcs_nb=0
        if [ "$_bcs_f" != .vpn-off ] && [ -f "$ENODIA_STATE/$_bcs_f" ] && [ ! -L "$ENODIA_STATE/$_bcs_f" ]; then
            _bcs_s=$(stat -c %s "$ENODIA_STATE/$_bcs_f" 2>/dev/null) || _bcs_s=0
            _bcs_ob=$(( (_bcs_s + 4095) / 4096 * 4096 ))
            _bcs_pre=$((_bcs_pre + _bcs_ob))
        fi
        if [ -f "$1/$_bcs_f" ]; then
            _bcs_s=$(stat -c %s "$1/$_bcs_f" 2>/dev/null) || _bcs_s=0
            _bcs_nb=$(( (_bcs_s + 4095) / 4096 * 4096 ))
            case "$_bcs_f" in
                panel-cert.pem|panel-key.pem|.subs|.sub-client)
                    _bcs_new=$((_bcs_new + _bcs_nb)) ;;
                *)
                    if [ "$_bcs_ob" = 0 ]; then
                        _bcs_new=$((_bcs_new + _bcs_nb))
                    else
                        [ "$_bcs_nb" -le "$_bcs_ob" ] || _bcs_new=$((_bcs_new + _bcs_nb - _bcs_ob))
                        [ "$_bcs_nb" -le "$_bcs_peak" ] || _bcs_peak=$_bcs_nb
                    fi ;;
            esac
        fi
        # The servers are published by one journal (selection-journal.sh sel_import), which holds the old and the new of all of them.
        case "$_bcs_f" in
            configs/*|xray-configs/*|hy2-configs/*|trusttunnel-configs/*|awg.conf|amnezia_for_awg.conf|.active|awg0.conf|xray.json|.xray-active|hysteria.yaml|.hy2-active|.trusttunnel-active|.failover-home)
                _bcs_sel=$((_bcs_sel + _bcs_ob + _bcs_nb)) ;;
        esac
    done
    # Plus the journal's reserve (16 KiB) and its own small files.
    [ "$_bcs_sel" = 0 ] || _bcs_sel=$((_bcs_sel + 32768))
    if [ "${3:-}" = cgi ]; then
        _bcs_list=$(bk_restore_tree_walk "$1" "$4") || exit 1
        while IFS= read -r _bcs_f; do
            [ -n "$_bcs_f" ] && [ ! -d "$1/$_bcs_f" ] || continue
            case "$_bcs_f" in server/.on|server/.on-deact|server/.reconcile) continue ;; esac
            case " $2 " in *" $_bcs_f "*) continue ;; esac
            _bcs_ob=0
            if [ -f "$ENODIA_STATE/$_bcs_f" ] && [ ! -L "$ENODIA_STATE/$_bcs_f" ]; then
                [ ! -f "$1/$_bcs_f" ] || ! cmp -s "$1/$_bcs_f" "$ENODIA_STATE/$_bcs_f" || continue
                _bcs_s=$(stat -c %s "$ENODIA_STATE/$_bcs_f" 2>/dev/null) || _bcs_s=0
                _bcs_ob=$(( (_bcs_s + 4095) / 4096 * 4096 ))
                _bcs_pre=$((_bcs_pre + _bcs_ob))
            fi
            if [ -f "$1/$_bcs_f" ]; then
                _bcs_s=$(stat -c %s "$1/$_bcs_f" 2>/dev/null) || _bcs_s=0
                _bcs_nb=$(( (_bcs_s + 4095) / 4096 * 4096 ))
                if [ "$_bcs_ob" = 0 ]; then
                    _bcs_new=$((_bcs_new + _bcs_nb))
                else
                    [ "$_bcs_nb" -le "$_bcs_ob" ] || _bcs_new=$((_bcs_new + _bcs_nb - _bcs_ob))
                    [ "$_bcs_nb" -le "$_bcs_peak" ] || _bcs_peak=$_bcs_nb
                fi
            fi
        done <<EOF
$_bcs_list
EOF
        if [ -d "$1/tasks" ]; then
            for _bcs_tf in "$ENODIA_STATE"/tasks/* "$1"/tasks/*; do
                [ -f "$_bcs_tf" ] || continue
                _bcs_s=$(stat -c %s "$_bcs_tf" 2>/dev/null) || _bcs_s=0
                _bcs_new=$((_bcs_new + (_bcs_s + 4095) / 4096 * 4096))
            done
        fi
    fi
    _bcs_need=$((_bcs_pre + _bcs_new + _bcs_peak + _bcs_sel + 16384))
    _bcs_free=$(fs_free_b "$ENODIA_STATE")
    [ "$_bcs_free" -ge "$_bcs_need" ] || exit 2
    exit 0
)

# Keep rollback images and staged paired files on the state volume.
bk_restore_begin() {
    _bk_restore_dir=''
    _bk_restore_files=''
    _bk_restore_paths=''
    _bk_restore_sched_new=0
    [ "${3:-1}" = 0 ] || _bk_restore_paths='.slots .cfg-via .cfg-via.restore-dormant'
    [ ! -e "$1/.doh-on" ] || _bk_restore_paths="$_bk_restore_paths .doh-on"
    [ ! -e "$1/.hev-session-cap" ] || _bk_restore_paths="$_bk_restore_paths .hev-session-cap"
    [ ! -f "$1/.vpn-off" ] || _bk_restore_paths="$_bk_restore_paths .vpn-off"
    if [ "${2:-}" = cgi ]; then
        _bk_restore_paths="$_bk_restore_paths .restore-needs-module ${6:-}"
        for _bk_restore_file in ${4:-}; do
            _bk_restore_paths="$_bk_restore_paths $_bk_restore_file $_bk_restore_file.restore-dormant"
        done
        if [ -e "$1/geo/actions.tsv" ] || [ -e "$1/geo/actions.tsv.dormant" ]; then
            _bk_restore_paths="$_bk_restore_paths geo/actions.tsv geo/actions.tsv.dormant"
        fi
        # Zapret import unlinks/merges these even when archive bytes equal live state.
        if [ -e "$1/.zapret-on" ] || [ -e "$1/.desync-ips" ] || [ -e "$1/.desync-ips.dormant" ]; then
            _bk_restore_paths="$_bk_restore_paths .zapret-on .desync-ips .desync-ips.dormant"
        fi
        for _bk_restore_cat in adblock ipblock; do
            _bk_restore_file=lists/$_bk_restore_cat/.enabled
            [ ! -e "$1/$_bk_restore_file" ] || _bk_restore_paths="$_bk_restore_paths $_bk_restore_file"
        done

        if [ -e "$1/.subs" ] || [ -e "$1/.subs-interval" ]; then
            _bk_restore_paths="$_bk_restore_paths .subs-interval"
        fi
        if [ -e "$1/.import-batches" ] || [ -e "$1/geo/actions.tsv" ] || [ -d "$1/groups" ]; then
            _bk_restore_paths="$_bk_restore_paths .import-batches"
        fi
        _bk_restore_premium_new=0
        if [ -d "$1/premium" ]; then
            [ ! -L "$ENODIA_STATE/premium" ] || return 1
            [ -d "$ENODIA_STATE/premium" ] || _bk_restore_premium_new=1
            for _bk_restore_source in "$1"/premium/* "$1"/premium/.[!.]* "$1"/premium/..?*; do
                [ -e "$_bk_restore_source" ] || continue
                _bk_restore_base=${_bk_restore_source##*/}
                case "$_bk_restore_base" in *[!A-Za-z0-9._-]*) return 1 ;; esac
                bk_regular "$_bk_restore_source" || return 1
                if [ -e "$ENODIA_STATE/premium/$_bk_restore_base" ] || [ -L "$ENODIA_STATE/premium/$_bk_restore_base" ]; then
                    bk_regular "$ENODIA_STATE/premium/$_bk_restore_base" || return 1
                    ! cmp -s "$_bk_restore_source" "$ENODIA_STATE/premium/$_bk_restore_base" || continue
                fi
                _bk_restore_paths="$_bk_restore_paths premium/$_bk_restore_base"
            done
        fi
        [ ! -e "$1/.subs" ] || _bk_restore_paths="$_bk_restore_paths .subs"
        [ ! -e "$1/.proton-source.conf" ] || _bk_restore_paths="$_bk_restore_paths .proton-source.conf .proton-results"
        for _bk_restore_file in .transport .sub-names .sub-picks panel-cert.pem panel-key.pem .masque-profile .masque-options; do
            [ -e "$1/$_bk_restore_file" ] || continue
            if [ -e "$ENODIA_STATE/$_bk_restore_file" ] || [ -L "$ENODIA_STATE/$_bk_restore_file" ]; then
                bk_regular "$ENODIA_STATE/$_bk_restore_file" || return 1
                [ ! -f "$1/$_bk_restore_file" ] || ! cmp -s "$1/$_bk_restore_file" "$ENODIA_STATE/$_bk_restore_file" || continue
            fi
            _bk_restore_paths="$_bk_restore_paths $_bk_restore_file"
        done
        if [ -e "$1/.subs" ] || [ -e "$1/.sub-client" ] || [ -e "$1/.sub-unusable" ]; then
            _bk_restore_paths="$_bk_restore_paths .sub-client .sub-unusable"
        fi
        if [ -e "$1/.warp-reg" ] || [ -d "$1/configs" ]; then
            _bk_restore_paths="$_bk_restore_paths .warp-reg"
        fi
        if [ -e "$1/.cfg-names" ] || [ -e "$1/.server-favs" ] ||
           [ -d "$1/configs" ] || [ -d "$1/xray-configs" ] || [ -d "$1/hy2-configs" ] || [ -d "$1/trusttunnel-configs" ]; then
            _bk_restore_paths="$_bk_restore_paths .cfg-names .server-favs"
        fi
        if [ -d "$1/sched" ]; then
            [ ! -L "$ENODIA_STATE/sched" ] || return 1
            [ ! -e "$ENODIA_STATE/sched" ] || [ -d "$ENODIA_STATE/sched" ] || return 1
            [ -d "$ENODIA_STATE/sched" ] || _bk_restore_sched_new=1
            # Merge can also modify an existing schedule when a device
            # moves, and the first tick can remove expired overrides.
            _bk_restore_paths="$_bk_restore_paths sched/.last-id sched/.all sched/.use sched/.pauses sched/.breaks"
            for _bk_restore_source in "$ENODIA_STATE"/sched/s*.sch "$ENODIA_STATE"/sched/s*.ovr "$1"/sched/s*.sch; do
                [ -e "$_bk_restore_source" ] || [ -L "$_bk_restore_source" ] || continue
                _bk_restore_file=${_bk_restore_source##*/}
                bk_id_ok s "${_bk_restore_file%.*}" || continue
                case " $_bk_restore_paths " in *" sched/$_bk_restore_file "*) continue ;; esac
                _bk_restore_paths="$_bk_restore_paths sched/$_bk_restore_file"
            done
        fi
    fi
    for _bk_restore_file in awg.conf amnezia_for_awg.conf .active awg0.conf; do
        [ ! -e "$1/$_bk_restore_file" ] || {
            _bk_restore_paths="$_bk_restore_paths awg.conf amnezia_for_awg.conf .active awg0.conf"
            break
        }
    done
    for _bk_restore_source in "$1"/xray.json "$1"/.xray-active "$1"/hysteria.yaml "$1"/.hy2-active "$1"/.trusttunnel-active "$1"/.failover-home "$1"/.byedpi-args "$1"/.byedpi-args-s[2-9] "$1"/.byedpi-args-s1[0-3] "$1"/.zapret-args; do
        [ -f "$_bk_restore_source" ] || continue
        _bk_restore_file=${_bk_restore_source##*/}
        if [ -e "$ENODIA_STATE/$_bk_restore_file" ] || [ -L "$ENODIA_STATE/$_bk_restore_file" ]; then
            bk_regular "$ENODIA_STATE/$_bk_restore_file" || return 1
            ! cmp -s "$_bk_restore_source" "$ENODIA_STATE/$_bk_restore_file" || continue
        fi
        _bk_restore_paths="$_bk_restore_paths $_bk_restore_file"
    done
    for _bk_restore_source in "$1"/configs/*.conf "$1"/configs/.*.conf "$1"/xray-configs/*.json "$1"/xray-configs/.*.json \
        "$1"/hy2-configs/*.yaml "$1"/hy2-configs/.*.yaml "$1"/trusttunnel-configs/*.toml "$1"/trusttunnel-configs/.*.toml; do
        [ -f "$_bk_restore_source" ] || continue
        _bk_restore_file=${_bk_restore_source#"$1/"}
        case "${_bk_restore_file##*/}" in *[!A-Za-z0-9._-]*) continue ;; esac
        [ ! -L "$ENODIA_STATE/${_bk_restore_file%/*}" ] || return 1
        if [ -e "$ENODIA_STATE/$_bk_restore_file" ] || [ -L "$ENODIA_STATE/$_bk_restore_file" ]; then
            bk_regular "$ENODIA_STATE/$_bk_restore_file" || return 1
            ! cmp -s "$_bk_restore_source" "$ENODIA_STATE/$_bk_restore_file" || continue
        fi
        _bk_restore_paths="$_bk_restore_paths $_bk_restore_file"
    done
    bk_restore_check_space "$1" "$_bk_restore_paths" "${2:-}" "${5:-}" || return $?
    _bk_restore_dir=$(mktemp -d "$ENODIA_STATE/.restore-roads.XXXXXX") || return 1
    : > "$_bk_restore_dir/.written" || return 1
    if [ -f "$1/.vpn-off" ]; then
        # Keep the staged inode open through rollback, even if a later writer unlinks it.
        bk_restore_copy "$1/.vpn-off" "$_bk_restore_dir/.off-next" &&
            exec 9<"$_bk_restore_dir/.off-next" || return 1
        BK_RESTORE_OFF_STAGE="$_bk_restore_dir/.off-next"
        export BK_RESTORE_OFF_STAGE
    fi
    if [ "${2:-}" = cgi ]; then
        [ ! -d "$1/sched" ] || mkdir "$_bk_restore_dir/sched" || return 1
        mkdir "$_bk_restore_dir/new" || return 1
    fi
    for _bk_restore_file in $_bk_restore_paths; do
        [ "$_bk_restore_file" != .vpn-off ] || continue   # captured under the OFF writer lock
        _bk_restore_live="$ENODIA_STATE/$_bk_restore_file"
        _bk_restore_old="$_bk_restore_dir/$_bk_restore_file"
        if [ -e "$_bk_restore_live" ] || [ -L "$_bk_restore_live" ]; then
            bk_regular "$_bk_restore_live" || return 1
            mkdir -p "${_bk_restore_old%/*}" || return 1
            # Some state volumes emulate permissions and refuse chown/chmod.
            if ! cp -p "$_bk_restore_live" "$_bk_restore_old" 2>/dev/null || ! cmp -s "$_bk_restore_live" "$_bk_restore_old"; then
                cmp -s "$_bk_restore_live" "$_bk_restore_old" &&
                    [ "$(stat -c '%a:%u:%g' "$_bk_restore_live")" = "$(stat -c '%a:%u:%g' "$_bk_restore_old")" ] || return 1
            fi
        fi
    done
    _bk_restore_files=$_bk_restore_paths
    [ "${2:-}" != cgi ] || bk_restore_tree "$1" "${5:-}"
}
# Everything else the archive can write: the files under its members (whole state dirs), skipping owners with their own locks
# and rollbacks (`tasks`, `sched`) and unchanged files. Written through `lbl_commit_out` so BusyBox `find` cannot truncate on ENOSPC.
bk_restore_tree() {   # staged archive, its member names
    _brt_list="$_bk_restore_dir/.tree"
    lbl_commit_out "$_brt_list" bk_restore_tree_walk "$1" "$2" || return 1
    : > "$_bk_restore_dir/.files" && : > "$_bk_restore_dir/.dirs" || return 1
    while IFS= read -r _brt_f; do
        [ -n "$_brt_f" ] || continue
        case "$_brt_f" in server/.on|server/.on-deact|server/.reconcile) continue ;; esac
        _brt_live="$ENODIA_STATE/$_brt_f"
        _brt_up=$_brt_f
        [ -d "$1/$_brt_f" ] || _brt_up=${_brt_f%/*}
        # Dirs the restore creates: a rollback takes them away again.
        while [ "$_brt_up" != . ] && [ ! -e "$ENODIA_STATE/$_brt_up" ]; do
            printf '%s\n' "$_brt_up" >> "$_bk_restore_dir/.dirs" || return 1
            case "$_brt_up" in */*) _brt_up=${_brt_up%/*} ;; *) break ;; esac
        done
        [ ! -d "$1/$_brt_f" ] || continue
        case " $_bk_restore_files " in *" $_brt_f "*) continue ;; esac
        if [ -e "$_brt_live" ] || [ -L "$_brt_live" ]; then
            bk_regular "$_brt_live" || return 1
            # The domain owner may filter or migrate even identical archive bytes.
            if [ "$_brt_f" != .enodia-custom.conf ] && cmp -s "$1/$_brt_f" "$_brt_live"; then continue; fi
            case "$_brt_f" in */*) mkdir -p "$_bk_restore_dir/${_brt_f%/*}" || return 1 ;; esac
            if ! cp -p "$_brt_live" "$_bk_restore_dir/$_brt_f" 2>/dev/null || ! cmp -s "$_brt_live" "$_bk_restore_dir/$_brt_f"; then
                cmp -s "$_brt_live" "$_bk_restore_dir/$_brt_f" || return 1
            fi
        fi
        printf '%s\n' "$_brt_f" >> "$_bk_restore_dir/.files" || return 1
    done < "$_brt_list"
}
bk_restore_undo_file() {   # name under the state dir
    _bk_restore_old="$_bk_restore_dir/$1"
    _bk_restore_live="$ENODIA_STATE/$1"
    if [ "$1" = .vpn-off ]; then
        [ -n "${BK_RESTORE_OFF_STAGE:-}" ] && [ ! -e "$BK_RESTORE_OFF_STAGE" ] || return 0
        sh "$ENODIA_DIR/vpn-toggle.sh" restore-flag undo "$BK_RESTORE_OFF_STAGE" || _bk_restore_ok=0
        return 0
    fi
    [ ! "$_bk_restore_old" -ef "$_bk_restore_live" ] || return 0
    if cmp -s "$_bk_restore_old" "$_bk_restore_live" &&
       [ "$(stat -c '%a:%u:%g:%Y' "$_bk_restore_old")" = "$(stat -c '%a:%u:%g:%Y' "$_bk_restore_live")" ]; then
        return 0
    fi
    lbl_restore_file "$_bk_restore_old" "$_bk_restore_live" || _bk_restore_ok=0
}
bk_restore_end() {
    [ -n "${_bk_restore_dir:-}" ] || return 0
    _bk_restore_ok=1
    if [ "$1" = rollback ]; then
        for _bk_restore_file in $_bk_restore_files; do
            bk_restore_undo_file "$_bk_restore_file"
        done
        if [ -f "$_bk_restore_dir/.files" ]; then
            while IFS= read -r _bk_restore_file; do
                [ -f "$_bk_restore_dir/.written" ] && grep -Fxq -- "$_bk_restore_file" "$_bk_restore_dir/.written" || continue
                case "$_bk_restore_file" in .traffic-*)
                    if [ -f "$_bk_restore_dir/.traffic-tokens" ]; then
                        _bkt_exp=$(awk -F "$LBL_TAB" -v k="$_bk_restore_file" '($1 "") == (k "") { t = $2 } END { printf "%s", t }' "$_bk_restore_dir/.traffic-tokens")
                        if [ -n "$_bkt_exp" ] && [ "$(stat -c '%Y:%s:%i' "$ENODIA_STATE/$_bk_restore_file" 2>/dev/null)" != "$_bkt_exp" ]; then
                            continue
                        fi
                    fi ;;
                esac
                bk_restore_undo_file "$_bk_restore_file"
            done < "$_bk_restore_dir/.files"
            # Deepest first; only what is empty — a dir someone else has filled meanwhile stays.
            sort -r "$_bk_restore_dir/.dirs" | while IFS= read -r _bk_restore_file; do
                rmdir "$ENODIA_STATE/$_bk_restore_file" 2>/dev/null || :
            done
        fi
        if [ "${_bk_restore_premium_new:-0}" = 1 ] && [ -d "$ENODIA_STATE/premium" ]; then
            rmdir "$ENODIA_STATE/premium" || _bk_restore_ok=0
        fi
        if [ "${_bk_restore_sched_new:-0}" = 1 ] && [ -d "$ENODIA_STATE/sched" ]; then
            rmdir "$ENODIA_STATE/sched" || _bk_restore_ok=0
        fi
    fi
    if [ -n "${BK_RESTORE_OFF_STAGE:-}" ]; then
        exec 9<&-
        unset BK_RESTORE_OFF_STAGE
    fi
    if [ "$_bk_restore_ok" = 1 ]; then
        _bk_restore_discard=$_bk_restore_dir
        _bk_restore_dir=''
        rm -rf "$_bk_restore_discard"
    else
        printf 'backup: restore rollback incomplete, snapshots retained in %s\n' "$_bk_restore_dir" >&2
    fi
    _bk_restore_dir=''
    [ "$_bk_restore_ok" = 1 ]
}

bk_restore_stage_tls() (
    bk_regular "$1/panel-cert.pem" && bk_regular "$1/panel-key.pem" &&
        ( umask 022; lbl_commit_out "$_bk_restore_dir/new/panel-cert.pem" cat "$1/panel-cert.pem" ) &&
        bk_private_copy "$_bk_restore_dir/new/panel-key.pem" "$1/panel-key.pem"
)

bk_restore_stage_subs() (
    _bss_new="$_bk_restore_dir/new"
    if [ -e "$1/.subs" ]; then
        bk_regular "$1/.subs" && bk_private_copy "$_bss_new/.subs" "$1/.subs" || exit 1
    fi
    if [ -e "$1/.sub-client" ]; then
        bk_regular "$1/.sub-client" && bk_private_copy "$_bss_new/.sub-client" "$1/.sub-client"
    elif [ -f "$_bss_new/.subs" ] && [ -f "$_bk_restore_dir/.sub-client" ]; then
        # A legacy archive carries no client identities. Keep a tag only if
        # its subscription URL matches the pre-image.
        _bss_old="$_bk_restore_dir/.subs"
        [ -f "$_bss_old" ] || _bss_old=/dev/null
        umask 077
        lbl_commit_out "$_bss_new/.sub-client" awk -F '\t' '
            FILENAME==ARGV[1] {old[$1]=$2; next}
            FILENAME==ARGV[2] {if ($1 != "" && ($1 in old) && old[$1]==$2) keep[$1]=1; next}
            $1 in keep
        ' "$_bss_old" "$_bss_new/.subs" "$_bk_restore_dir/.sub-client"
    fi
)

# Compare before importing profiles. Different bytes under the same name
# change the identity too, and an unchanged profile can be renamed safely.
bk_road_changed_slots() (
    _bk_road_old="$ENODIA_STATE/.slots"
    _bk_road_new="$1/.slots"; [ -f "$_bk_road_new" ] || _bk_road_new=$_bk_road_old
    [ ! -e "$_bk_road_old" ] || bk_regular "$_bk_road_old" || exit 1
    [ -f "$_bk_road_old" ] || _bk_road_old=/dev/null
    [ -f "$_bk_road_new" ] || _bk_road_new=/dev/null
    for _bk_road_id in 2 3 4 5 6 7 8 9 10 11 12 13; do
        _bk_road_prev=$(awk -F "$LBL_TAB" -v id="$_bk_road_id" '$1==id {print $3 "/" $4; exit}' "$_bk_road_old") || exit 1
        _bk_road_next=$(awk -F "$LBL_TAB" -v id="$_bk_road_id" '$1==id {print $3 "/" $4; exit}' "$_bk_road_new") || exit 1
        [ -n "$_bk_road_prev$_bk_road_next" ] || continue
        if [ -n "$_bk_road_prev" ] && [ -n "$_bk_road_next" ]; then
            case "$_bk_road_prev:$_bk_road_next" in
                masque/*:masque/*|zapret/*:zapret/*) continue ;;
                byedpi/*:byedpi/*)
                    _bk_road_args=.byedpi-args-s$_bk_road_id
                    if [ -f "$1/$_bk_road_args" ]; then cmp -s "$1/$_bk_road_args" "$ENODIA_STATE/$_bk_road_args" && continue
                    elif [ ! -f "$1/.slots" ] || [ ! -e "$ENODIA_STATE/$_bk_road_args" ]; then continue; fi
                    printf '%s ' "$_bk_road_id"; continue ;;
            esac
            if [ "${_bk_road_prev%/*}" != "${_bk_road_next%/*}" ]; then printf '%s ' "$_bk_road_id"; continue; fi
            _bk_road_prev_path=$(lbl_cfg_path "${_bk_road_prev%/*}" "${_bk_road_prev#*/}") || exit 1
            _bk_road_next_path=$(lbl_cfg_path "${_bk_road_next%/*}" "${_bk_road_next#*/}") || exit 1
            _bk_road_src="$1/$_bk_road_next_path"
            if [ ! -f "$_bk_road_src" ]; then
                [ "$_bk_road_prev_path" != "$_bk_road_next_path" ] || continue
                _bk_road_src="$ENODIA_STATE/$_bk_road_next_path"
            fi
            cmp -s "$_bk_road_src" "$ENODIA_STATE/$_bk_road_prev_path" && continue
        fi
        printf '%s ' "$_bk_road_id"
    done
)

# The CGI keeps the preimages for profiles, slots and roads in one batch.
bk_roads_dormant() (
    _bk_road_incoming=$(bk_roads_archive "$1/.cfg-via") || exit 1
    _bk_road_prior=$( {
        lbl_list "$ENODIA_STATE/.cfg-via" "$LBL_CFG_KEY_RE" &&
        lbl_list "$ENODIA_STATE/.cfg-via.restore-dormant" "$LBL_CFG_KEY_RE"
    } ) || exit 1
    _bk_road_registry="$1/.slots"
    [ -f "$_bk_road_registry" ] || _bk_road_registry="$ENODIA_STATE/.slots"
    [ -f "$_bk_road_registry" ] || _bk_road_registry=/dev/null
    _bk_road_exits=$(awk -F "$LBL_TAB" '$3=="awg" && $1 ~ /^([2-9]|1[0-3])$/ {print $1 FS "awg/" $4}' "$_bk_road_registry") || exit 1
    _bk_road_rows=$(
        printf 'archive\n%s\nprior\n%s\n' "$_bk_road_incoming" "$_bk_road_prior" |
            awk -F "$LBL_TAB" -v changed=" $2 " -v exits="$_bk_road_exits" '
                BEGIN {n=split(exits, rows, "\n"); for (i=1;i<=n;i++) {split(rows[i], row, FS); target[row[1]]=row[2]}}
                NF==1 {src=$1; next}
                ($2 in target) && $1!=target[$2] && (src=="archive" || !index(changed, " " $2 " ")) && !seen[$1]++ {
                    print $0 FS target[$2]
                }
            '
    ) || exit 1
    _bk_road_kept=$(
        while IFS="$LBL_TAB" read -r _bk_road_rider _bk_road_id _bk_road_exit; do
            bk_config_exists "$_bk_road_rider" && bk_config_exists "$_bk_road_exit" || continue
            printf '%s\t%s\n' "$_bk_road_rider" "$_bk_road_id" || exit 1
        done <<EOF
$_bk_road_rows
EOF
    ) || exit 1

    _bk_road_kept=$(bk_road_graph "$_bk_road_registry" - <<EOF
$_bk_road_kept
EOF
    ) || exit 1
    [ ! -f "$1/.slots" ] || bk_private_copy "$ENODIA_STATE/.slots" "$1/.slots" || exit 1
    lbl_commit "$ENODIA_STATE/.cfg-via.restore-dormant" "$_bk_road_kept" &&
        rm -f "$ENODIA_STATE/.cfg-via"
)
