#!/bin/sh
# One registration, one session. Main and exits share the admission lock and dial loop.
ENODIA_DIR=${ENODIA_DIR:-/data/usr/app/enodia}
ENODIA_STATE=${ENODIA_STATE:-/data/usr/app/enodia-state}
ENODIA_BIN=${ENODIA_BIN:-/data/usr/app/enodia-bin}
umask 077
. "$ENODIA_DIR/store-lib.sh" || exit 1
. "$ENODIA_DIR/daemon-lib.sh" || exit 1
. "$ENODIA_DIR/ipt-lib.sh" || exit 1
. "$ENODIA_DIR/ct-lib.sh" || exit 1
. "$ENODIA_DIR/dns-lib.sh" || exit 1
if [ -f "$ENODIA_DIR/doh-lib.sh" ]; then . "$ENODIA_DIR/doh-lib.sh"; fi
command -v doh_apply_dns >/dev/null 2>&1 || doh_apply_dns() { return 1; }
. "$ENODIA_DIR/label-lib.sh" || exit 1
. "$ENODIA_DIR/clock-lib.sh" || exit 1
. "$ENODIA_DIR/ip-lib.sh" || exit 1
# A partial code update must not insert ACCEPT above the blocking rules.
command -v ipt_top >/dev/null 2>&1 || ipt_top() { return 1; }
command -v daemon_wait_dev >/dev/null 2>&1 || daemon_wait_dev() {
    DAEMON_WAIT_WHY=''; _dwi=0; while [ "$_dwi" -lt "$3" ]; do ip link show "$4" >/dev/null 2>&1 && return 0; sleep 1; _dwi=$((_dwi+1)); done
    ip link show "$4" >/dev/null 2>&1 && return 0
    DAEMON_WAIT_WHY="не появился за $3 с"; return 1; }
command -v uptime_s >/dev/null 2>&1 || uptime_s() { _cl_u=; { read -r _cl_u _cl_r < /proc/uptime || :; } 2>/dev/null; _cl_u=${_cl_u%%.*}; case "$_cl_u" in ''|*[!0-9]*) _cl_u=999999999 ;; esac; echo "$_cl_u"; }
APPLY_BYPASS="$ENODIA_DIR/apply-bypass.sh"
MQ=$(bin_path usque)
record="$ENODIA_STATE/.masque-profile"
flag=$ENODIA_STATE/.transport
session=/tmp/enodia-masque-session.lock
MQ_PID=/tmp/enodia-masque.pid
ref_alive() {
    { read -r mp ms < "$1/ref"; } 2>/dev/null && proc_ref_alive "$mp" "$ms"
}
cleanup_pending() {
    [ -e "$1/claim" ] || [ -L "$1/claim" ] || [ -e "$1/live" ] || [ -L "$1/live" ]
}
owned_slots() {
    for mq_dir in /tmp/enodia-masque-s[2-9] /tmp/enodia-masque-s1[0-3]; do
        cleanup_pending "$mq_dir" || continue
        [ "$1" != live ] || ref_alive "$mq_dir" || continue
        printf '%s\n' "${mq_dir##*-s}"
    done
}
slot_masque_pid() { echo "/tmp/enodia-masque-s$1.pid"; }
instance() {
    sid=$1
    slot_map "${sid:-0}" || return 1
    tun=$SM_MQ table=$SM_TABLE
    [ -n "$tun" ] || return 1
    if [ -n "$sid" ]; then
        ram=/tmp/enodia-masque-s$sid pidfile=$(slot_masque_pid "$sid")
        mq_role=exit mq_id=$sid
    else
        ram=/tmp/enodia-masque-main pidfile=$MQ_PID
        mq_role=main mq_id=-
    fi
}
case "$1" in
    owned-slots) owned_slots "$2"; exit 0 ;;
    slot-*|speed) case "$2" in [2-9]|1[0-3]) instance "$2" || exit 1 ;; *) exit 2 ;; esac ;;
    *) instance '' || exit 1 ;;
esac
selected() { dl_read_state_word "$flag"; [ "$DL_STATE_WORD" = masque ]; }
admitted() {
    if [ -z "$sid" ]; then selected && ! carrier_barred
    else
        { ! selected || carrier_barred; } && ! main_owned &&
            [ "$(slot_rows admitted '' masque | cut -f1)" = "$sid" ] || return 1
        # A restore can move the same exit to a new id before the old TUN retires.
        case "$(owned_slots live)" in ''|"$sid") return 0 ;; *) return 1 ;; esac
    fi
}
main_dns() {
    if [ "$1" = tunnel ]; then
        if doh_apply_dns tunnel; then return 0; else [ "$?" = 1 ] || return 1; fi
        dns_marked_upstream 0x1 1.1.1.1 8.8.8.8
    else
        dns_direct_unmark 0x1 "$PBR_SUFFIX" 1.1.1.1 8.8.8.8
    fi
}
log() { echo "[MASQUE $sid] $*"; }

private_dir() {
    [ ! -L "$ram" ] && { mkdir "$ram" 2>/dev/null || [ -d "$ram" ]; } &&
        [ "$(stat -c '%u:%a' "$ram")" = "$(id -u):700" ] &&
        awk '$2=="/tmp" && ($3=="tmpfs" || $3=="ramfs") {ok=1} END {exit !ok}' /proc/mounts
}
main_owned() { ref_alive /tmp/enodia-masque-main; }
owns() {
    ref_alive "$ram" || return 1
    case "$(readlink "/proc/$mp/exe")" in */usque|*/'usque (deleted)') ;; *) return 1 ;; esac
    tr '\000' '\n' < "/proc/$mp/cmdline" | awk -v file="$ram/client" -v dev="$tun" '
        NR==2 {native=($0=="nativetun")} NR==3 {own=($0==file)} NR==4 {matchdev=($0==dev)}
        END {exit !(native && own && matchdev)}'
}
attached() {
    owns && [ -s "$ram/index" ] && [ "$(cat "$ram/index")" = "$(cat "/sys/class/net/$tun/ifindex" 2>/dev/null)" ]
}
current() {
    attached && lbl_cfg_matches "$record" "$(cat "$ram/digest" 2>/dev/null)"
}
running() { current && [ "$(carrier_iface "$sid")" = "$tun" ]; }

live_read() {
    mq_live= mq_peer_addr= mq_peer_dev=
    { read -r mq_live mq_peer_addr mq_peer_dev < "$ram/live"; } 2>/dev/null || [ ! -e "$ram/live" ]
}
# Permit only ACK-bearing H2 replies from the pinned peer. Excluding SYN and
# RST keeps this from admitting new connections or unauthenticated resets.
peer_rule() {
    "$@" INPUT -s "$mq_peer_addr/32" -i "$mq_peer_dev" -p tcp -m tcp --sport 443 \
        --tcp-flags SYN,RST,ACK ACK -m comment --comment "enodia-masque-$tun" -j ACCEPT
}
peer_clear() {
    [ -z "$mq_peer_addr" ] || peer_rule ipt_delete_all filter
}
peer_firewall() {
    _ct_have_tool || return 0
    live_read || return 1
    mq_peer_want=${1:-$mq_peer_addr}
    if [ -z "$mq_peer_want" ] && [ "$mq_live" = h2 ]; then
        mq_peer_digest=$(cat "$ram/digest") &&
            lbl_cfg_matches "$record" "$mq_peer_digest" &&
            mq_peer_want=$(sh "$ENODIA_DIR/road.sh" masque-peer) &&
            lbl_cfg_matches "$record" "$mq_peer_digest" || return 1
    fi
    [ -n "$mq_peer_want" ] || return 0   # H3 uses an unconnected UDP socket and QUIC loss recovery.
    mq_peer_path=$(ip_route_dev "$mq_peer_want") || return 1
    case "$mq_peer_path" in ''|*[!a-zA-Z0-9_.-]*) return 1 ;; esac
    if [ "$mq_peer_addr $mq_peer_dev" != "$mq_peer_want $mq_peer_path" ]; then
        # Journal before inserting so a failed or interrupted launch can remove it.
        peer_clear && lbl_commit "$ram/live" "h2 $mq_peer_want $mq_peer_path" || return 1
        mq_peer_addr=$mq_peer_want mq_peer_dev=$mq_peer_path
    fi
    peer_rule ipt_top
}
firewall() {
    attached && printf '2\n' > "/proc/sys/net/ipv4/conf/$tun/rp_filter" &&
        ipt_top FORWARD -o "$tun" -j ACCEPT && ipt_top FORWARD -i "$tun" -j ACCEPT || return 1
    iptables -t nat -C POSTROUTING -o "$tun" -j MASQUERADE 2>/dev/null ||
        iptables -t nat -A POSTROUTING -o "$tun" -j MASQUERADE || return 1
    mss_clamp "$tun" || return 1
    # A launch needs the permit before flushing. A replay keeps the session
    # up if the permit cannot be restored yet and retries on the next replay.
    peer_firewall "${1:-}" || [ "$#" = 0 ]
}
peer_flush_ready() {
    attached || return 0
    live_read || return 1
    [ "$mq_live" = h2 ] || return 0
    [ -n "$mq_peer_addr" ] && [ -n "$mq_peer_dev" ] &&
        [ "$(ip_route_dev "$mq_peer_addr")" = "$mq_peer_dev" ] && peer_rule iptables -C
}
stop_client() {
    if ref_alive "$ram"; then
        kill "$mp" 2>/dev/null || :
        daemon_step_init
        mq_i=0
        # The kernel can still be detaching the TUN after the PID is a zombie.
        while ref_alive "$ram" || [ -e "/sys/class/net/$tun" ]; do
            [ "$mq_i" -lt $((4*DAEMON_STEP_Q)) ] || return 1
            daemon_step
            mq_i=$((mq_i+1))
        done
    fi
    [ ! -e "/sys/class/net/$tun" ] || return 1
}
client_cleanup() {
    live_read && peer_clear && rm -f "$pidfile" "$ram/ref" "$ram/index" "$ram/live"
}
down() {
    rm -f "$ram/trying"
    cleanup_pending "$ram" || return 0
    mq_main_route=0
    if [ -z "$sid" ] && { selected || [ "$(carrier_iface)" = "$tun" ]; }; then mq_main_route=1; fi
    # A nonpersistent TUN takes its own routes with it. Never delete a foreign link.
    stop_client || return 1
    mq_rc=0
    client_cleanup || mq_rc=1
    ipt_delete_all filter FORWARD -o "$tun" -j ACCEPT || mq_rc=1
    ipt_delete_all filter FORWARD -i "$tun" -j ACCEPT || mq_rc=1
    ipt_delete_all nat POSTROUTING -o "$tun" -j MASQUERADE || mq_rc=1
    ipt_delete_all mangle POSTROUTING -o "$tun" -p tcp -m tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu || mq_rc=1
    carrier_endpoint "$sid" '' '' || mq_rc=1
    if [ -n "$sid" ]; then ct_flush_slot "$sid" || mq_rc=1
    elif [ "$mq_main_route" = 1 ]; then
        ct_flush_route 0x1 "$table" || mq_rc=1
        main_dns direct || mq_rc=1
    fi
    rm -f "$ram/client" "$ram/digest"
    [ "$mq_rc" = 0 ] && rm -f "$ram/claim"
}
bound_trace() {
    curl -q -fsS $mq_ca --noproxy '*' --interface "if!$tun" --max-time 8 --max-filesize 4096 \
        https://1.1.1.1/cdn-cgi/trace 2>/dev/null
}
trace() {
    mq_ca=$(curl_ca_opt)
    mq_trace=$(bound_trace) || {
        case "$?" in 60|77) ;; *) return 1 ;; esac
        # The CA cache can be cold after boot. Only a trust error needs discovery.
        mq_ca=$(curl_ca_opt https://1.1.1.1/cdn-cgi/trace --interface "if!$tun" --noproxy '*')
        [ -n "$mq_ca" ] || return 1
        mq_trace=$(bound_trace) || return 1
    }
    printf '%s\n' "$mq_trace" | grep -Eq "$WARP_TRACE_ERE" && attached || return 1
    mq_city=$(printf '%s\n' "$mq_trace" | sed -n 's/^colo=\([A-Z][A-Z][A-Z]\)$/\1/p' | head -n1)
    lbl_commit_out "$ram/check" printf '%s %s\n' "$(uptime_s)" "$mq_city"
}
install_route() {
    if [ -z "$sid" ]; then ip route replace default dev "$tun" table "$table"
    else slot_install_default "$tun" "$table" strict || slot_default_refused "$table"; fi
}
launch() {
    go_admit_log masque "$mq_role" "$mq_id" "MASQUE $mq_id" || return 7
    mq_cap=$(sh "$ENODIA_DIR/net-tune.sh" memlimit-env masque "$mq_role" "$mq_id" 2>/dev/null | grep -E '^GOMEMLIMIT=[0-9]+MiB$')
    # Publish the child ref before checking that the worker is still alive.
    # Recovery can then stop it even if interrupted before exec or TUN setup.
    go_launch start-stop-daemon -S -b -m -p "$pidfile" -x /bin/sh -- -c "$(go_handoff_code)"'
        [ -n "$3" ] && export "$3"
        . "$1" || exit 1
        printf "%s %s\n" "$$" "$(proc_start_id "$$")" > "$4/ref" &&
            proc_ref_alive "$5" "$6" || exit 1
        shift 6
        exec "$@" </dev/null >/dev/null 2>&1' enodia-go "$ENODIA_DIR/daemon-lib.sh" "$GO_RANK" \
        "$mq_cap" "$ram" "$$" "$claim_start" "$MQ" nativetun "$ram/client" "$tun" "$1" "$sni" --no-iproute2 || { go_release; return 1; }
    go_release_pidfile "$pidfile" usque
    daemon_wait_dev "$pidfile" usque 8 "$tun" && owns || return 1
    rm -f "$ram/client" || return 1   # parsed before CONNECT, never needed again
    cat "/sys/class/net/$tun/ifindex" > "$ram/index" && attached || return 1
    ip link set dev "$tun" mtu 1280 up && ip addr add "$inside/32" dev "$tun" &&
        printf '2\n' > "/proc/sys/net/ipv4/conf/$tun/rp_filter" || return 1
    trace && admitted && current || return 1
    mq_h2_peer=; [ "$1" != h2 ] || mq_h2_peer=$h2
    firewall "$mq_h2_peer" && install_route && running &&
        sh "$ENODIA_DIR/road.sh" wire >/dev/null &&
        { [ -s "$ram/live" ] || lbl_commit "$ram/live" "$1"; } || return 1
    if [ -n "$sid" ]; then ct_flush_slot "$sid"
    else carrier_rule_present && main_dns tunnel && { carrier_up_mark; ct_flush; }; fi || return 1
    owns || return 8   # The liveness verdict before the flush cannot cover the flush.
}
# Only this loop dials. Heal, road activation and watchdog all see the same
# cooldown, even when the previous attempt happened during boot grace.
policy() {
    mq_opts=$(sh "$ENODIA_DIR/masque.sh" options) || return 1
    mode=${mq_opts%% *} sni=${mq_opts#* }
}
dial_attempt() {
    admitted || return 4
    # CONNECT can succeed before the bound trace fails. The first client
    # has already consumed and unlinked its stripped profile in that case.
    if [ ! -f "$ram/client" ]; then
        lbl_cfg_matches "$record" "$(cat "$ram/digest")" &&
            "$MQ" prepare "$record" "$ram/client" >/dev/null 2>&1 || return 1
    fi
    printf '%s %s %s\n' "$1" "$$" "$claim_start" > "$ram/trying" || return 1
    launch "$1"; mq_rc=$?
    rm -f "$ram/trying"
    return 0
}
dial() {
    mq_order=$mode
    if [ "$mode" = auto ]; then
        mq_order='h3 h2'
        # H3 that did not pass is asked again after six hours: a failed try costs 8 s and a second memory verdict (AX3600, 28.12.2026).
        if [ -s "$ram/prefer" ] && read -r mq_when mq_proto < "$ram/prefer" &&
            [ "$mq_proto" = h2 ] && [ "$(up_age "$mq_when")" -lt 21600 ]; then mq_order='h2 h3'; fi
    fi
    case "$mq_next" in h2) mq_order='h2 h3' ;; h3) mq_order='h3 h2' ;; esac
    mq_tried_h3=0 mq_restarted=0
    for mq_proto in $mq_order; do
        dial_attempt "$mq_proto" || return "$?"
        if [ "$mq_rc" = 8 ] && [ "$mq_restarted" = 0 ]; then
            stop_client && client_cleanup || return 1
            mq_restarted=1
            dial_attempt "$mq_proto" || return "$?"
        fi
        case "$mq_rc" in
            0) rm -f "$ram/retry" "$ram/switched" "$ram/rate"
               if [ "$mq_proto:$mq_tried_h3" = h2:1 ]; then : > "$ram/switched"; fi
               printf '%s %s\n' "$(uptime_s)" "$mq_proto" > "$ram/prefer"
               return 0 ;;
            7) return 7 ;;
        esac
        [ "$mq_proto" != h3 ] || mq_tried_h3=1
        stop_client && client_cleanup || return 1
    done
    [ "$mq_delay" -gt 0 ] && mq_delay=$((mq_delay*2)) || mq_delay=120
    [ "$mq_delay" -le 1800 ] || mq_delay=1800
    printf '%s %s\n' "$(uptime_s)" "$mq_delay" > "$ram/retry"
    return 1
}
cooldown() {
    mq_delay=0
    [ "${ENODIA_MASQUE_MANUAL:-}" != 1 ] && [ -s "$ram/retry" ] &&
        read -r mq_when mq_delay < "$ram/retry" &&
        [ "$(cat "$ram/options" 2>/dev/null)" = "$mode $sni" ] || { mq_delay=0; return 1; }
    case "$mq_delay" in ''|*[!0-9]*) mq_delay=0; return 1 ;; esac
    [ "$(up_age "$mq_when")" -lt "$mq_delay" ]
}
up() {
    [ "$2" = WARP-MASQUE ] && [ -x "$MQ" ] && [ -f "$APPLY_BYPASS" ] || return 1
    admitted || return 1
    [ -z "$sid" ] || slot_install_default "$tun" "$table" check || { slot_default_refused "$table"; return 1; }
    policy || return 1
    if running && [ "$(cat "$ram/options" 2>/dev/null)" = "$mode $sni" ] && trace; then
        if firewall && { [ -n "$sid" ] || { carrier_rule_present && main_dns tunnel; }; }; then return 0; fi
        down
        return 1
    fi
    if cooldown; then [ -n "$sid" ] || return 1; return 4; fi
    printf '%s %s\n' "$mode" "$sni" > "$ram/options" || return 1
    down && [ ! -e "/sys/class/net/$tun" ] && [ ! -L "$pidfile" ] || return 1
    [ -f "$record" ] && [ ! -L "$record" ] && [ "$(stat -c %a "$record")" = 600 ] || return 1
    claim_token=${ENODIA_SELECTION_TOKEN:--}
    claim_start=$(proc_start_id "$$") && [ -n "$claim_start" ] &&
        lbl_cfg_digest "$record" > "$ram/digest" && printf '%s\n' "$claim_token" > "$ram/claim" || return 1
    mq_info=$("$MQ" prepare "$record" "$ram/client" 2>/dev/null) || { down; return 1; }
    read -r inside h3 h2 <<EOF
$mq_info
EOF
    if [ -n "$h2" ] && carrier_endpoint "$sid" "$h3" '' "$h2"; then
        dial; mq_result=$?
        [ "$mq_result" != 0 ] || return 0
    else mq_result=1; fi
    down || return 1
    return "$mq_result"
}
cmd_up() {
    admitted || return 1
    # Retire even an orphan from a deleted/renumbered row before the next CONNECT.
    for mq_old in $(owned_slots); do
        (instance "$mq_old" && private_dir && down) || return 1
    done
    up '' WARP-MASQUE
}
cmd_failover() {
    selected || return 4
    # Auto has exactly two candidates. Try the other protocol first on a failed live path.
    if policy && [ "$mode" = auto ] && live_read; then
        case "$mq_live" in h3) mq_next=h2 ;; h2) mq_next=h3 ;; esac
    fi
    down && cmd_up
}
case "$1" in
    running|status) running; exit $? ;;
    owned) main_owned; exit $? ;;
    main-claimed) cleanup_pending "$ram"; exit $? ;;
    flush-ready)
        _ct_have_tool || exit 0
        peer_flush_ready || exit 8
        for mq_owner in $(owned_slots live); do
            instance "$mq_owner" && peer_flush_ready || exit 8
        done
        exit 0 ;;
    slot-owned) ref_alive "$ram"; exit $? ;;
    main-release-pids) owns && echo "$mp"; exit 0 ;;
    dns) if ! carrier_barred && running; then main_dns tunnel; else main_dns direct; fi; exit $? ;;
    slot-iface) echo "$tun"; exit 0 ;;
    slot-running) running; exit $? ;;
    slot-age) owns && up_age "$((ms/100))"; exit $? ;;
    slot-up|slot-probe|slot-down|slot-pending-down|slot-firewall|slot-health|speed|main-speed|up|down|pending-down|cold|health|failover|selection-release) ;;
    *) exit 2 ;;
esac
case "$1" in down|cold|slot-down|pending-down|slot-pending-down|selection-release) [ -e "$ram" ] || exit 0 ;; esac
# Ranking owns the WAN sample. Refuse before taking the MASQUE session lock.
case "$1" in speed|main-speed)
    if [ -f "$ENODIA_DIR/server-checks-lib.sh" ]; then
        . "$ENODIA_DIR/server-checks-lib.sh"
        sc_probe_take -s || { echo 'идёт групповая проверка — дождитесь окончания'; exit 4; }
    fi ;;
esac
private_dir && lbl_lock_take "$session" 'transport-masque[.]sh' || exit 4
trap 'go_release; lbl_lock_drop_owned "$session"' EXIT
trap 'exit 1' HUP INT TERM
case "$1" in
    up) carrier_run down cmd_up ;;
    down|cold) down ;;
    pending-down|slot-pending-down) ! ref_alive "$ram" && down ;;
    selection-release)
        [ "$2" = 0 ] || exit 2
        [ -f "$ram/claim" ] || exit 0
        case "$3" in
            *' '*) ;; # A trial record written by an older plugin.
            *) [ "$(cat "$ram/claim")" = "$3" ] || exit 2; down; exit $? ;;
        esac
        carrier_trial_down "$(cat "$pidfile" 2>/dev/null)" usque "$table" down "$3" ;;
    failover) carrier_run -l /tmp/enodia-switching.lock down cmd_failover ;;
    health) running && trace && { [ "${ENODIA_CLIENT_CHECK:-}" != 1 ] || carrier_rule_present; } ;;
    slot-up|slot-probe) carrier_run -s masque down up "$sid" "$3" ;;
    slot-down) down ;;
    slot-health)
        if running; then trace; elif policy && cooldown; then exit 4; else exit 1; fi ;;
    slot-firewall) running && firewall ;;
    speed|main-speed)
        # One explicit bounded sample. Never fetch a speed payload on a tick.
        running && trace || exit 1
        mq_rate=
        mq_url=$(speed_source '' $mq_ca --noproxy '*' --interface "if!$tun") &&
            mq_rate=$(curl_cut 2000000 $mq_ca --noproxy '*' --interface "if!$tun" --max-time 10 "$mq_url")
        running || exit 1
        mq_mbps=$(printf '%s\n' "$mq_rate" | awk '$1==200 && $2>=2000000 && $3+0>0 {printf "%.1f\n",$3*8/1000000; ok=1} END{exit !ok}') ||
            { echo 'Канал работает, но файл для замера скорости не скачался. Повторите позже.'; exit 1; }
        mq_service=$(speed_source_id "$mq_url")
        lbl_commit_out "$ram/rate" printf '%s\n' "$mq_mbps" "$mq_service" || exit 1
        if [ "$3" = json ]; then
            printf '{"ok":true,"code":0,"msg":"%s"%s}\n' "$mq_mbps" "${mq_service:+,\"speed_source\":\"$mq_service\"}"
        else echo "$mq_mbps"; fi ;;
esac
