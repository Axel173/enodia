#!/bin/sh
# RAM-only panel tickets and per-job receipts. The payload remains with its
# owner (VPN CGI verdict or subscription refresh row).
PJ_ROOT=/tmp/enodia-panel-jobs
PJ_FENCE=/tmp/enodia-panel-vpn-fence
PJ_LEGACY_SUBS=/tmp/enodia-subs-refresh
PJ_KEEP=900

pj_private() {
	[ -d "$1" ] && [ ! -L "$1" ] &&
		[ "$(stat -c '%u %a' "$1" 2>/dev/null)" = "$(id -u) 700" ]
}
pj_mkdir() {
	[ -e "$1" ] || ( umask 077; mkdir "$1" ) 2>/dev/null
	pj_private "$1"
}
pj_root() { pj_mkdir "$PJ_ROOT"; }
pj_regular() { [ -f "$1" ] && [ ! -L "$1" ]; }
pj_read() { pj_regular "$1" && cat "$1"; }
pj_write() ( umask 077; lbl_commit_out "$@" )
pj_id() {
	case "$1" in *[!A-Za-z0-9]*) return 1 ;; esac
	[ "${#1}" = 6 ]
}
pj_path() {
	pj_id "$2" && pj_private "$PJ_ROOT" || return 1
	PJ_JOB="$PJ_ROOT/$1.$2"
	pj_private "$PJ_JOB"
}
pj_subs_path() {
	pj_path subs "$1" && return 0
	pj_id "$1" || return 1
	PJ_JOB="$PJ_LEGACY_SUBS.$1"
	pj_private "$PJ_JOB"
}
pj_new() ( umask 077; mktemp -d "$PJ_ROOT/$1.XXXXXX" )
pj_subs_prefixes() {
	pj_private "$PJ_ROOT" && printf '%s\n' "$PJ_ROOT/subs"
	printf '%s\n' "$PJ_LEGACY_SUBS"
}
pj_subs_live() { pid_runs "$(pj_read "$PJ_JOB/pid")" 'subs-import\.sh.*refresh-job'; }
pj_subs_any_live() (
	for _pj_prefix in $(pj_subs_prefixes); do
		for PJ_JOB in "$_pj_prefix".??????; do
			pj_id "${PJ_JOB##*.}" && pj_private "$PJ_JOB" && pj_subs_live && exit 0
		done
	done
	exit 1
)
pj_fresh() {
	_pj_mtime=$(stat -c %Y "$1" 2>/dev/null) || return 1
	[ "$(age_since "$_pj_mtime")" -le "$PJ_KEEP" ]
}
pj_result() { pj_regular "$PJ_JOB/result" && pj_fresh "$PJ_JOB/result" && pj_read "$PJ_JOB/result"; }
pj_latest() {
	pj_private "$PJ_ROOT" && PJ_ID=$(pj_read "$PJ_ROOT/$1.latest") && pj_path "$1" "$PJ_ID"
}
pj_set_latest() {
	pj_path "$1" "$2" && pj_write "$PJ_ROOT/$1.latest" printf '%s\n' "$2"
}
pj_sweep() (
	for PJ_JOB in "$1".??????; do
		pj_id "${PJ_JOB##*.}" && pj_private "$PJ_JOB" || continue
		if pj_regular "$PJ_JOB/result"; then
			pj_fresh "$PJ_JOB/result" && continue
		else
			pj_fresh "$PJ_JOB" && continue
			"$2" && continue
		fi
		rm -rf "$PJ_JOB"
	done
)

pj_vpn_kind() {
	case "$1" in
		vpn_on|vpn_off|repair|zapret_off|switch_awg|switch_xray|switch_hy2|switch_trusttunnel|switch_masque|switch_byedpi|switch_zapret) return 0 ;;
		*) pj_selection_kind "$1" >/dev/null ;;
	esac
}
pj_selection_kind() {
	case "$1" in
		set_server) echo awg ;;
		set_xray_server|set_hy2_server|set_trusttunnel_server) _pj_kind=${1#set_}; echo "${_pj_kind%_server}" ;;
		*) return 1 ;;
	esac
}
pj_selection_status() { sh "$ENODIA_DIR/transport.sh" select-job "$1"; }
pj_op_id() { case "$1" in *[!0-9a-f]*) return 1 ;; esac; [ "${#1}" = 16 ]; }

pj_vpn_load() {
	pj_path vpn "$1" && pj_regular "$PJ_JOB/ticket" || return 1
	read -r PJ_ID PJ_KIND PJ_PHASE PJ_PID PJ_START PJ_OP < "$PJ_JOB/ticket" &&
		[ "$PJ_ID" = "$1" ] && pj_vpn_kind "$PJ_KIND" &&
		{ [ -z "$PJ_OP" ] || pj_op_id "$PJ_OP"; }
}
pj_vpn_ticket() {
	pj_write "$PJ_JOB/ticket" printf '%s %s %s %s %s %s\n' "$PJ_ID" "$PJ_KIND" "$@" "$PJ_OP"
}
pj_vpn_live() {
	case "$PJ_PHASE" in
		starting)
			proc_ref_alive "$PJ_PID" "$PJ_START" && return 0
			_pj_mtime=$(stat -c %Y "$PJ_JOB/ticket" 2>/dev/null) || return 1
			[ "$(age_since "$_pj_mtime")" -le "$DAEMON_PID_GRACE" ] ;;
		running) proc_ref_alive "$PJ_PID" "$PJ_START" ;;
		*) return 1 ;;
	esac
}
pj_vpn_latest() {
	pj_private "$PJ_ROOT" && _pj_latest=$(pj_read "$PJ_ROOT/vpn.latest") &&
		pj_vpn_load "$_pj_latest"
}
pj_vpn_current() { pj_vpn_latest && ! pj_regular "$PJ_JOB/result" && pj_vpn_live; }
pj_vpn_error() { printf '{"ok":false,"code":1,"msg":"%s"}\n' "$1"; }
pj_vpn_cancel() { pj_write "$PJ_JOB/result" pj_vpn_error "$1"; }

pj_vpn_holds() {
	[ -n "$1" ] && pj_private "$PJ_FENCE" &&
		[ -d "$PJ_FENCE/claim" ] && [ ! -L "$PJ_FENCE/claim" ] &&
		[ "$(pj_read "$PJ_FENCE/claim/tok")" = "$1" ] &&
		proc_ref_alive "${1%%.*}" "${1#*.}"
}
# Hold a daemon admission claim for this shell's lifetime, separate from
# receipts. Routing children inherit the process reference, not a lock fd.
pj_vpn_fence() {
	pj_mkdir "$PJ_FENCE" || return 1
	read -r _pj_self _pj_stat < /proc/self/stat || return 1
	_pj_ref=$(proc_start_id "$_pj_self") || return 1
	_pj_token="$_pj_self.$_pj_ref"
	_pj_left=$1
	while ! daemon_admit_try "$PJ_FENCE/claim" '' "$_pj_token" nosleep proc-ref; do
		[ "$_pj_left" -gt 0 ] || return 1
		# Retry briefly during claim publication. Only a live owner warrants
		# waiting out the teardown budget.
		if [ -L "$PJ_FENCE/claim" ] || ! pj_vpn_holds "$(pj_read "$PJ_FENCE/claim/tok")"; then _pj_left=1; fi
		sleep 1
		_pj_left=$((_pj_left - 1))
	done
	trap 'daemon_admit_drop "$PJ_FENCE/claim" "$_pj_token" >/dev/null 2>&1' EXIT
	trap 'exit 1' INT TERM HUP PIPE
}
pj_vpn_invoke() (
	ENODIA_PANEL_VPN_FENCE=$_pj_token
	export ENODIA_PANEL_VPN_FENCE
	"$@"
)
pj_vpn_drain() {
	if pj_vpn_latest && [ "$PJ_PHASE" = starting ] && ! pj_regular "$PJ_JOB/result"; then
		pj_vpn_cancel "Операция VPN прервана деактивацией."
	fi
}
pj_vpn_teardown() (
	if pj_vpn_holds "${ENODIA_PANEL_VPN_FENCE:-}"; then "$@"; return; fi
	# Off records intent before it performs teardown. A live selection needs
	# to observe that intent while it can still restore the prior selection.
	if [ "$1" = cmd_off ] && pj_vpn_current && pj_selection_kind "$PJ_KIND" >/dev/null; then
		"$@"; return
	fi
	if pj_vpn_fence 75; then
		pj_vpn_drain
		pj_vpn_invoke "$@"
	else
		"$@"
	fi
)
pj_vpn_clear() {
	pj_vpn_holds "${ENODIA_PANEL_VPN_FENCE:-}" && pj_private "$PJ_ROOT" || return 0
	rm -rf "$PJ_ROOT/"* "$PJ_ROOT/".[!.]* "$PJ_ROOT/"..?*
}

pj_vpn_status() (
	pj_vpn_latest || return 1
	if pj_selection_kind "$PJ_KIND" >/dev/null; then
		# Cached panels infer ownership from the verb. Only the initiating poll gets the receipt.
		[ -n "$PJ_OP" ] && [ "$PJ_OP" = "${1-}" ] || return 1
		if ! pj_regular "$PJ_JOB/result" && _pj_selection=$(pj_selection_status "$PJ_ID"); then
			printf '{"op":"%s",%s' "$PJ_OP" "${_pj_selection#\{}"
			return
		fi
	fi
	if ! pj_regular "$PJ_JOB/result" && ! pj_vpn_live; then
		pj_fresh "$PJ_JOB/ticket" || return 1
		# A late worker must see the same atomic cancellation that the
		# client sees. Recheck the latest generation under the worker fence.
		if pj_vpn_fence 0; then
			pj_vpn_latest || return 1
			if ! pj_regular "$PJ_JOB/result" && ! pj_vpn_live; then
				pj_vpn_cancel "Операция VPN прервана." || return 1
			fi
		fi
	fi
	if pj_regular "$PJ_JOB/result"; then
		_pj_verdict=$(pj_result) && [ -n "$_pj_verdict" ] || return 1
		_pj_finished=$(stat -c %Y "$PJ_JOB/result" 2>/dev/null) || return 1
		printf '{"id":"%s","kind":"%s","op":"%s","phase":"done","verdict":%s,"finished_at":%s}' \
			"$PJ_ID" "$PJ_KIND" "$PJ_OP" "$_pj_verdict" "$_pj_finished"
	else
		case "$PJ_PHASE" in starting|running) ;; *) return 1 ;; esac
		printf '{"id":"%s","kind":"%s","op":"%s","phase":"%s","verdict":null,"finished_at":null}' "$PJ_ID" "$PJ_KIND" "$PJ_OP" "$PJ_PHASE"
	fi
)

pj_vpn_admit() (
	pj_vpn_kind "$1" || return 1
	[ -z "${2-}" ] || pj_op_id "$2" || { pj_vpn_error "Не удалось запустить операцию VPN. Обновите страницу и повторите."; return; }
	if ! { pj_vpn_fence 0 && ! uninstall_alive; }; then
		[ "$1" != vpn_off ] || return 2
		pj_vpn_error "Операция VPN уже выполняется."; return
	fi
	if [ "$1" = vpn_off ]; then pj_vpn_drain; fi
	if pj_vpn_current; then
		[ "$1" != vpn_off ] || return 2
		pj_vpn_error "Операция VPN уже выполняется."; return
	fi
	if ! { pj_root && [ -x /sbin/start-stop-daemon ]; }; then
		[ "$1" != vpn_off ] || return 2
		pj_vpn_error "Не удалось подготовить операцию VPN."; return
	fi
	pj_sweep "$PJ_ROOT/vpn" pj_vpn_sweep_live
	PJ_KIND=$1 PJ_OP=${2-}
	if ! { PJ_JOB=$(pj_new vpn) && PJ_ID=${PJ_JOB##*.}; }; then
		[ "$1" != vpn_off ] || return 2
		pj_vpn_error "Не удалось подготовить операцию VPN."; return
	fi
	if ! { pj_vpn_ticket starting "$_pj_self" "$_pj_ref" &&
		pj_write "$PJ_ROOT/vpn.latest" printf '%s\n' "$PJ_ID"; }; then
		[ "$1" != vpn_off ] || return 2
		pj_vpn_error "Не удалось подготовить операцию VPN."; return
	fi
	if _pj_select=$(pj_selection_kind "$PJ_KIND"); then
		_pj_prc=0
		_pj_detail=$(pj_vpn_invoke vpn_action_prepare "$_pj_select" 2>/dev/null) || _pj_prc=$?
		if [ "$_pj_prc" != 0 ] || ! pj_vpn_ticket starting "$_pj_self" "$_pj_ref"; then
			# rc 4 = transport.sh::selection_locked: another switch holds the carrier — the list is fine, only the moment is not.
			if [ "$_pj_prc" = 4 ]; then _pj_message='Роутер занят другой операцией — попробуйте через минуту'
			elif [ "$_pj_prc" = 1 ] && [ -n "$_pj_detail" ]; then _pj_message=$_pj_detail
			else _pj_message='Не удалось подготовить выбор сервера. Обновите список и повторите.'; fi
			pj_selection_cancel "$_pj_message"
			pj_vpn_error "$_pj_message"; return
		fi
	fi
	# The pidfile is also SSD's match selector. Only the fenced transition
	# of the worker itself can authorize execution.
	if ! ENODIA_VPN_ACTION_WORKER=1 REQUEST_METHOD= start-stop-daemon -S -b -m -p "$PJ_JOB/pid" \
		-x /bin/sh -- "$0" "$PJ_ID" </dev/null >/dev/null 2>&1; then
		case "$1:$_pj_select" in
			vpn_off:*) pj_vpn_record ;;
			*:) pj_vpn_cancel "Не удалось запустить операцию VPN." ;;
			*) pj_selection_cancel "Не удалось запустить операцию VPN." ;;
		esac
	fi
	printf '{"ok":true,"pending":true,"job":"%s","phase":"starting"}\n' "$PJ_ID"
)
pj_selection_cancel() {
	pj_vpn_cancel "$1" || return 1
	# The cancelled ticket lets the same locked recovery gate retire preparation.
	sh "$ENODIA_DIR/transport.sh" select-recover >/dev/null 2>&1
}
pj_vpn_start() {
	pj_vpn_admit "$@"
	[ "$?" != 2 ] || pj_vpn_run "$1"
}
pj_vpn_sweep_live() { pj_vpn_load "${PJ_JOB##*.}" && pj_vpn_live; }
pj_vpn_guard() { pj_vpn_fence 0 && ! uninstall_alive && pj_root && ! pj_vpn_current; }
pj_vpn_run() (
	# vpn-toggle owns fail-open off, including the synchronous CGI path.
	if [ "$1" = vpn_off ]; then vpn_action_execute "$1"; return; fi
	pj_vpn_guard || { pj_vpn_error "Операция VPN уже выполняется."; return; }
	pj_vpn_invoke vpn_action_execute "$1"
)
pj_vpn_owner() (
	if pj_vpn_holds "${ENODIA_PANEL_VPN_FENCE:-}"; then "$@"; return; fi
	pj_vpn_guard ||
		{ echo "Операция VPN уже выполняется."; return 1; }
	pj_vpn_invoke "$@"
)
pj_vpn_record() {
	( umask 077; : > "$PJ_JOB/output" ) || return 1
	pj_vpn_invoke vpn_action_execute "$PJ_KIND" > "$PJ_JOB/output" &&
		[ -s "$PJ_JOB/output" ] && pj_write "$PJ_JOB/result" cat "$PJ_JOB/output"
	_pj_rc=$?
	rm -f "$PJ_JOB/output"
	return "$_pj_rc"
}
pj_vpn_work() (
	pj_vpn_fence 5 && pj_vpn_latest && [ "$PJ_ID" = "$1" ] && [ "$PJ_PHASE" = starting ] &&
		! pj_regular "$PJ_JOB/result" && pj_fresh "$PJ_JOB/ticket" || return 1
	[ "$PJ_KIND" = vpn_off ] || ! uninstall_alive || return 1
	pj_vpn_ticket running "$_pj_self" "$_pj_ref" && pj_vpn_record
)
