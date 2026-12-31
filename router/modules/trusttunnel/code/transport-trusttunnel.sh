#!/bin/sh
# Self-hosted H2 carrier. Enodia owns the persistent TUN, its addresses and
# forwarding. The stock client attaches without changing policy routes or DNS.
ENODIA_DIR=${ENODIA_DIR:-/data/usr/app/enodia}
ENODIA_BIN=${ENODIA_BIN:-/data/usr/app/enodia-bin}
ENODIA_STATE=${ENODIA_STATE:-/data/usr/app/enodia-state}
. "$ENODIA_DIR/store-lib.sh" || exit 1
. "$ENODIA_DIR/daemon-lib.sh" || exit 1
command -v daemon_exec_nofile >/dev/null 2>&1 || daemon_exec_nofile() { "$@"; }
. "$ENODIA_DIR/ipt-lib.sh" || exit 1
. "$ENODIA_DIR/ct-lib.sh" || exit 1
. "$ENODIA_DIR/dns-lib.sh" || exit 1
if [ -f "$ENODIA_DIR/doh-lib.sh" ]; then . "$ENODIA_DIR/doh-lib.sh"; fi
command -v doh_apply_dns >/dev/null 2>&1 || doh_apply_dns() { return 1; }
NOTIFY_EVENT="$ENODIA_DIR/events.sh"
notify_event() { [ -f "$NOTIFY_EVENT" ] && sh "$NOTIFY_EVENT" emit "$1" "$2" "$3" "$4" >/dev/null 2>&1; }
. "$ENODIA_DIR/label-lib.sh" || exit 1
. "$ENODIA_DIR/clock-lib.sh" || exit 1
# A partial code update must not insert ACCEPT above the blocking rules.
command -v ipt_top >/dev/null 2>&1 || ipt_top() { return 1; }
command -v daemon_wait_dev >/dev/null 2>&1 || daemon_wait_dev() {
    DAEMON_WAIT_WHY=''; _dwi=0; while [ "$_dwi" -lt "$3" ]; do ip link show "$4" >/dev/null 2>&1 && return 0; sleep 1; _dwi=$((_dwi+1)); done
    ip link show "$4" >/dev/null 2>&1 && return 0
    DAEMON_WAIT_WHY="не появился за $3 с"; return 1; }
command -v uptime_s >/dev/null 2>&1 || uptime_s() { _cl_u=; { read -r _cl_u _cl_r < /proc/uptime || :; } 2>/dev/null; _cl_u=${_cl_u%%.*}; case "$_cl_u" in ''|*[!0-9]*) _cl_u=999999999 ;; esac; echo "$_cl_u"; }
. "$ENODIA_DIR/ip-lib.sh" || exit 1
command -v probe_egress_ok >/dev/null 2>&1 || probe_egress_ok() { [ -n "$(probe_ext_ip "$1" "$2")" ]; }
TT=$(bin_path trusttunnel-client)
TT_PID=/tmp/enodia-trusttunnel.pid
SWITCH_LOCK=/tmp/enodia-switching.lock
TT_DOWNGRADE_LOCK=/tmp/enodia-tt-downgrade.lock
FWMARK=0x1
APPLY_BYPASS="$ENODIA_DIR/apply-bypass.sh"
TRANSPORT_FLAG="$ENODIA_STATE/.transport"
selection="$ENODIA_STATE/.trusttunnel-active"
profiles="${ENODIA_SELECTION_INPUT:-$ENODIA_STATE}/trusttunnel-configs"
parser="$ENODIA_DIR/trusttunnel-profile.sh"
slot_tt_pid() { echo "/tmp/enodia-trusttunnel-s$1.pid"; }
log() { printf '[TrustTunnel] %s\n' "$*"; }
valid_name() { case "$1" in ''|.|..|*[!A-Za-z0-9_.-]*) return 1 ;; esac; [ "${#1}" -le 80 ]; }
selected() {
    if [ -n "${ENODIA_SELECTION_INPUT:-}" ]; then
        head -n1 "$ENODIA_SELECTION_INPUT/.trusttunnel-active" 2>/dev/null
    else head -n1 "$selection" 2>/dev/null; fi
}
proc_alive() { _tt_pid=$(cat "$1" 2>/dev/null); case "$_tt_pid" in ''|*[!0-9]*) return 1 ;; esac; kill -0 "$_tt_pid" 2>/dev/null; }
owns() {   # pidfile, exact configuration argument, executable basename
    proc_alive "$1" || return 1
    tr '\000' '\n' < "/proc/$_tt_pid/cmdline" | grep -Fxq "$2" || return 1
    case "$(readlink "/proc/$_tt_pid/exe")" in */"$3"|*/"$3 (deleted)") return 0 ;; esac
    return 1
}
ram_dir() {
    # No reusable secret in a public directory. An existing instance directory
    # must still be an owner-only directory on the router RAM filesystem.
    [ ! -L "$ram" ] && { (umask 077; mkdir "$ram" 2>/dev/null) || [ -d "$ram" ]; } &&
        [ "$(stat -c '%u:%a' "$ram")" = "$(id -u):700" ] &&
        awk -v p="$(cd "$ram" && pwd -P)" '
            ($2=="/" || p==$2 || index(p,$2 "/")==1) && length($2)>=n {n=length($2); fs=$3}
            END {exit !(fs=="tmpfs" || fs=="ramfs")}' /proc/mounts
}
instance() {
    tt_slot=$1
    case "$1" in
        '') ram=/tmp/enodia-trusttunnel-main; pidfile=$TT_PID ;;
        [2-9]|1[0-3]) ram="/tmp/enodia-trusttunnel-s$1"; pidfile=$(slot_tt_pid "$1") ;;
        *) return 1 ;;
    esac
    slot_map "${tt_slot:-0}" || return 1
    tt_tun=$SM_TT; tt_table=$SM_TABLE; tt_mark=$SM_MARK
}
lock_instance() {
    instance "$1" && ram_dir || return 1
    tt_guard="$ram/lock"
    if ! lbl_lock_take "$tt_guard" 'transport-trusttunnel[.]sh'; then
        # A concurrent down may have removed the empty parent just before mkdir.
        [ ! -d "$ram" ] && ram_dir && lbl_lock_take "$tt_guard" 'transport-trusttunnel[.]sh' || return 1
    fi
    trap 'if [ "$(cat "$tt_guard/pid" 2>/dev/null)" = "$$" ]; then lbl_lock_drop "$tt_guard"; fi; rmdir "${tt_guard%/*}" 2>/dev/null || :' EXIT
    trap 'exit 1' HUP INT TERM PIPE
}
tt_start_allowed() {
    if [ -d "$TT_DOWNGRADE_LOCK" ] && lbl_lock_live "$TT_DOWNGRADE_LOCK" '(gh-update|pkg-install)\.sh'; then
        return 1
    fi
    # A queued shell can wake after the handover already replaced its plugin.
    grep -qE '^[[:space:]]*owned\)' "$ENODIA_DIR/transport-trusttunnel.sh" 2>/dev/null
}
write_config() {   # normalized endpoint, device, optional resolved address array
    printf '%s\n' 'loglevel = "error"' 'vpn_mode = "general"' 'exclusions = []' 'killswitch_enabled = false' '[endpoint]' || return 1
    awk -v resolved="$3" '
        /^upstream_fallback_protocol = / {next}
        /^addresses = / && resolved!="" {print "addresses = [" resolved "]"; next}
        {print}' "$1" || return 1
    printf '[listener.tun]\ndevice_name = "%s"\n' "$2" || return 1
    printf '%s\n' 'use_existing = true' 'included_routes = []' 'excluded_routes = []' 'change_system_dns = false' || return 1
    # With the upstream 1350-byte TUN, a fragmented LAN UDP datagram can be truncated.
    printf '%s\n' 'mtu_size = 1500'
}
tt_budget() {   # SEL_TRIAL_SEC: a reserve of the walk gets less, counted from ITS start, not from the teardown of the one before
    tt_end=$(( $(uptime_s) + ${SEL_TRIAL_SEC:-60} ))
    if [ -n "${IP_PROBE_END:-}" ] && [ "$IP_PROBE_END" -lt "$tt_end" ]; then tt_end=$IP_PROBE_END; fi
    DAEMON_WAIT_END=$tt_end
    IP_PROBE_END=$tt_end
}
tt_publish_addr() {   # workspace, IPv4, port, optional hostname
    is_ipv4 "$2" || return 1
    if [ -n "$4" ]; then printf '%s\n' "$4" >> "$1/hosts" || return 1; fi
    printf '%s\n' "$2" >> "$1/ips" || return 1
    case "$tt_csv" in *\""$2:$3"\"*) return 0 ;; esac
    tt_csv="$tt_csv${tt_csv:+, }\"$2:$3\""
}
prepare() (   # workspace, source, device. Publish exactly what the client dials.
    lbl_commit_out "$1/endpoint" sh "$parser" normalize "$2" || return 1
    lbl_commit_out "$1/addresses" sh "$parser" addresses "$1/endpoint" || return 1
    : > "$1/ips" && : > "$1/hosts" || return 1
    tt_csv=; pending=
    while IFS= read -r addr; do
        host=${addr%:*}; p=${addr##*:}
        if is_ipv4 "$host"; then tt_publish_addr "$1" "$host" "$p" '' || return 1
        else
            cached=$(seed_cache_get "$host") || cached=
            if is_ipv4 "$cached"; then tt_publish_addr "$1" "$cached" "$p" "$host" || return 1; fi
            pending="$pending $addr"
        fi
    done < "$1/addresses"
    dns_end=$(( $(uptime_s) + 12 ))
    [ "$dns_end" -lt "$tt_end" ] || dns_end=$((tt_end - 1))
    if lbl_commit_out "$1/fresh" dns_resolve_rows "$dns_end" $pending; then
        while read -r addr ip4; do
            tt_publish_addr "$1" "$ip4" "${addr##*:}" "${addr%:*}" || return 1
        done < "$1/fresh"
    fi
    [ -n "$tt_csv" ] && [ "$(uptime_s)" -lt "$tt_end" ] || return 1
    write_config "$1/endpoint" "$3" "$tt_csv" > "$1/client.toml"
)
stop_client() {
    if owns "$pidfile" "$ram/client.toml" trusttunnel-client; then
        kill "$_tt_pid" 2>/dev/null
        daemon_wait_gone "$_tt_pid" 5 || {
            owns "$pidfile" "$ram/client.toml" trusttunnel-client && kill -9 "$_tt_pid" 2>/dev/null
            daemon_wait_gone "$_tt_pid" 3 || return 1
        }
    fi
    # A recycled PID belongs to another program. Retire only our pidfile.
    rm -f "$pidfile" "$ram/pid"
}
publish_endpoint() {
    carrier_endpoint "$tt_slot" "$(sort -u "$ram/ips")" "trusttunnel/$tt_name" '' "$(sort -u "$ram/hosts")"
}
tt_ifindex() { cat "/sys/class/net/$1/ifindex" 2>/dev/null; }
tt_carrier() { cat "/sys/class/net/$1/carrier" 2>/dev/null; }   # not-wan: attachment of the owned TrustTunnel device.
tt_owns_tun() {
    tt_index=$(tt_ifindex "$tt_tun") || return 1
    [ -n "$tt_index" ] && [ "$tt_index" = "$(cat "$ram/tun-index" 2>/dev/null)" ]
}
tt_pending_stage() (
    [ -f "$ram/claim" ] || return 1
    stage=$(cat "$ram/tun-pending" 2>/dev/null) || return 1
    case "$stage" in "$tt_tun"-*) ;; *) return 1 ;; esac
    case "${stage#*-}" in ''|*[!0-9]*) return 1 ;; esac
    printf '%s\n' "$stage"
)
tt_stage_ip() {
    [ -r "/proc/$1/cmdline" ] || return 1
    tr '\000' '\n' 2>/dev/null < "/proc/$1/cmdline" | {
        IFS= read -r cmd || return 1
        case "${cmd##*/}" in
            ip) ;;
            busybox) IFS= read -r cmd && [ "$cmd" = ip ] || return 1 ;;
            *) return 1 ;;
        esac
        IFS= read -r verb && IFS= read -r action && IFS= read -r key &&
            [ "$verb $action $key" = 'tuntap add dev' ] &&
            IFS= read -r dev && [ "$dev" = "$2" ]
    }
}
tt_stage_pids() (
    stage=$(tt_pending_stage) || return 1
    found=1
    for proc in /proc/[0-9]*; do
        p=${proc##*/}
        tt_stage_ip "$p" "$stage" || continue
        printf '%s\n' "$p"; found=0
    done
    return "$found"
)
tt_stop_stage() (
    stage=$(tt_pending_stage) || return 0
    for p in $(tt_stage_pids); do
        tt_stage_ip "$p" "$stage" || continue
        kill "$p" 2>/dev/null
        daemon_wait_gone "$p" 5 && continue
        tt_stage_ip "$p" "$stage" || continue
        kill -9 "$p" 2>/dev/null
        daemon_wait_gone "$p" 3 || ! tt_stage_ip "$p" "$stage" || return 1
    done
)
tt_owned_stage() (
    stage=$(tt_pending_stage) || return 1
    index=$(tt_ifindex "$stage") || return 1
    [ -n "$index" ] || return 1
    [ ! -e "$ram/tun-index" ] || [ "$index" = "$(cat "$ram/tun-index" 2>/dev/null)" ] || return 1
    printf '%s\n' "$stage"
)
tt_ready() {
    owns "$pidfile" "$ram/client.toml" trusttunnel-client && tt_owns_tun &&
        [ "$(tt_carrier "$tt_tun")" = 1 ]
}
tt_routed() { tt_ready && [ "$(carrier_iface "$tt_slot")" = "$tt_tun" ]; }
tt_ipv6_enabled() { [ "$(cat "/proc/sys/net/ipv6/conf/$tt_tun/disable_ipv6" 2>/dev/null)" = 0 ]; }
tt_make_tun() {
    # Journal a private staging name before creation. The public name is never
    # eligible for deletion until its exact kernel ifindex has been recorded.
    tt_stage="$tt_tun-$$"
    [ ! -e "/sys/class/net/$tt_tun" ] && [ ! -e "/sys/class/net/$tt_stage" ] || return 1
    rm -f "$ram/tun-index" && lbl_commit "$ram/tun-pending" "$tt_stage" || return 1
    # An interruptible wait lets teardown acquire the instance lock while
    # the child is still stalled. The journal is its recovery handle.
    ip tuntap add dev "$tt_stage" mode tun &
    wait "$!" || {
        # The child may have set TUNSETPERSIST before it was interrupted.
        if [ -e "/sys/class/net/$tt_stage" ]; then ip link del dev "$tt_stage" 2>/dev/null || :; fi
        [ -e "/sys/class/net/$tt_stage" ] || rm -f "$ram/tun-pending"
        return 1
    }
    tt_new=$(tt_ifindex "$tt_stage") && lbl_commit "$ram/tun-index" "$tt_new" || return 1
    ip link set dev "$tt_stage" name "$tt_tun" || return 1
    rm -f "$ram/tun-pending" || return 1
    tt_addr=$((10+${tt_slot:-0}))
    ip -4 addr add "172.16.219.$tt_addr/32" dev "$tt_tun" || return 1
    if tt_ipv6_enabled; then
        ip -6 addr add "fd01::$tt_addr/128" dev "$tt_tun" nodad || return 1
    fi
    ip link set dev "$tt_tun" up
}
tt_drop_tun() {
    # The tool can still set TUNSETPERSIST even after its parent shell exits.
    tt_stop_stage || return 1
    if tt_retiring_dev=$(tt_owned_stage); then
        tt_retiring=$(tt_ifindex "$tt_retiring_dev") || return 1
    elif tt_owns_tun; then
        tt_retiring_dev=$tt_tun; tt_retiring=$tt_index
    else
        # During staging a competing owner may have taken the public name.
        [ -s "$ram/tun-pending" ] || ! tt_ifindex "$tt_tun" >/dev/null
        return $?
    fi
    ip link del dev "$tt_retiring_dev" && [ "$(tt_ifindex "$tt_retiring_dev")" != "$tt_retiring" ]
}
tt_profile_matches() {
    (umask 077; lbl_commit_out "$ram/compare" sh "$parser" normalize "$profiles/$tt_name.toml") || return 2
    tt_hash=$(lbl_sha256 < "$ram/compare") || return 2
    if [ "$tt_hash" = "$(cat "$ram/profile-sha256" 2>/dev/null)" ] ||
        { [ ! -e "$ram/profile-sha256" ] && cmp -s "$ram/compare" "$ram/endpoint"; }; then
        rm -f "$ram/compare"
        return 0
    fi
    rm -f "$ram/compare"
    return 1
}
tt_refresh_name() {
    [ -e "$ram/profile-sha256" ] || lbl_commit "$ram/profile-sha256" "$tt_hash" || return 1
    [ "$(cat "$ram/name" 2>/dev/null)" = "$tt_name" ] ||
        { publish_endpoint && lbl_commit "$ram/name" "$tt_name"; }
}
start_client() {
    valid_name "$tt_name" && [ -s "$profiles/$tt_name.toml" ] && [ -x "$TT" ] || return 1
    ram_dir || return 1
    if tt_ready; then
        tt_profile_matches
        case "$?" in
            0) tt_refresh_name; return $? ;;
            1) ;;
            *) return 1 ;;
        esac
    fi
    if [ -e "$ram/claim" ]; then
        tt_stop_legacy && stop_client && tt_drop_tun || return 1
    fi
    [ ! -L "$pidfile" ] || return 1
    [ ! -e "/sys/class/net/$tt_tun" ] || { log "$tt_tun occupied"; return 1; }
    # Primary starts are advisory in the panel. Additional exits retain their admission check.
    if [ -n "$tt_slot" ]; then daemon_ram_room "$DAEMON_TT_NEED_KB" || { log "$DAEMON_RAM_WHY"; return 1; }; fi
    (umask 077; : > "$ram/claim") || return 1
    (umask 077; prepare "$ram" "$profiles/$tt_name.toml" "$tt_tun" && printf '%s\n' "$tt_name" > "$ram/name") || return 1
    tt_hash=$(lbl_sha256 < "$ram/endpoint") && lbl_commit "$ram/profile-sha256" "$tt_hash" || return 1
    publish_endpoint && tt_make_tun || return 1
    tt_launch || tt_try_fallback
}
tt_launch() {
    # The client can print endpoint settings on failure. Only Enodia emits diagnostics.
    # packages.sh reads the conventional pidfile. The daemon writes into the verified RAM directory.
    if [ -e "$pidfile" ]; then [ -f "$pidfile" ] && rm -f "$pidfile" || return 1; fi
    (umask 077; : > "$ram/pid") && ln "$ram/pid" "$pidfile" || return 1
    daemon_exec_nofile start-stop-daemon -S -b -m -p "$ram/pid" -x "$TT" -- -c "$ram/client.toml" >/dev/null 2>&1 ||
        { log "client start failed"; return 1; }
    daemon_wait_dev "$pidfile" trusttunnel-client 15 "$tt_tun" tt_ready || { log "$tt_tun attach failed"; return 1; }
}
tt_fallback_protocol() {
    [ -f "$ram/endpoint" ] || return 1
    awk -F '"' '/^upstream_protocol = / {p=$2} /^upstream_fallback_protocol = / {f=$2}
        END {if (p==f || f!~/^(http2|http3)$/) exit 1; print f}' "$ram/endpoint"
}
tt_client_proto() {
    sed -n 's/^upstream_protocol = "\([^"]*\)"$/\1/p' "$ram/client.toml" 2>/dev/null | head -n 1
}
tt_switch_proto() {
    stop_client && (umask 077; lbl_commit_out "$ram/client.toml" sed \
        -e '/^upstream_fallback_protocol = /d' -e "s/^upstream_protocol = .*/upstream_protocol = \"$1\"/" \
        "$ram/client.toml") || return 1
    tt_launch && tt_trial_track
}
tt_try_fallback() {
    local fallback prior
    fallback=$(tt_fallback_protocol) || return 1
    prior=$(tt_client_proto)
    [ -n "$prior" ] && [ "$prior" != "$fallback" ] || return 1
    [ "$(uptime_s)" -lt "$tt_end" ] && tt_start_allowed && [ -f "$ram/claim" ] && tt_owns_tun || return 1
    # Keep the resolved addresses, persistent TUN, routes and saved profile digest.
    log "$tt_tun retrying with $fallback"
    if tt_switch_proto "$fallback"; then return 0; fi
    log "$tt_tun fallback $fallback failed, restoring $prior"
    tt_switch_proto "$prior" >/dev/null 2>&1 || true
    return 1
}
tt_loose_rpf() { printf '2\n' > "/proc/sys/net/ipv4/conf/$tt_tun/rp_filter"; }
tt_firewall() {
    tt_ready || return 1
    tt_loose_rpf || return 1
    ipt_top FORWARD -o "$tt_tun" -j ACCEPT && ipt_top FORWARD -i "$tt_tun" -j ACCEPT || return 1
    iptables -t nat -C POSTROUTING -o "$tt_tun" -j MASQUERADE 2>/dev/null ||
        iptables -t nat -A POSTROUTING -o "$tt_tun" -j MASQUERADE || return 1
    mss_clamp "$tt_tun"
}
tt_trial_track() {
    [ -z "${ENODIA_SELECTION_TOKEN:-}" ] ||
        carrier_trial_track trusttunnel "${tt_slot:-0}" "$tt_tun" "$(cat "$pidfile" 2>/dev/null)" trusttunnel-client
}
apply_route() {
    tt_trial_track && tt_firewall || return 1
    slot_install_default "$tt_tun" "$tt_table"
}
tt_remove_rules() (
    if [ -e "/sys/class/net/$tt_tun" ] && ! tt_owns_tun; then
        [ -s "$ram/tun-pending" ]
        return $?
    fi
    rc=0
    # A stale claim can outlive a carrier switch. Delete only our own default.
    if ! ip route del default dev "$tt_tun" table "$tt_table" 2>/dev/null; then
        if command -v ip_routes_absent >/dev/null 2>&1; then
            ip_routes_absent "$tt_table" "$tt_tun" || rc=1
        else
            _tt_rt=$(LC_ALL=C ip route show table "$tt_table" 2>&1)
            case "$?:$_tt_rt" in
                0:|[1-9]*:*'FIB table does not exist'*) ;;
                0:*) printf '%s\n' "$_tt_rt" | awk -v d="$tt_tun" '$1=="default" && $2=="dev" && $3==d {exit 1}' || rc=1 ;;
                *) rc=1 ;;
            esac
        fi
    fi
    ipt_delete_all filter FORWARD -o "$tt_tun" -j ACCEPT || rc=1
    ipt_delete_all filter FORWARD -i "$tt_tun" -j ACCEPT || rc=1
    ipt_delete_all nat POSTROUTING -o "$tt_tun" -j MASQUERADE || rc=1
    ipt_delete_all mangle POSTROUTING -o "$tt_tun" -p tcp -m tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu || rc=1
    return "$rc"
)
tt_dns() {
    if [ "$1" = tunnel ]; then
        if doh_apply_dns tunnel; then return 0; else [ "$?" = 1 ] || return 1; fi
        dns_marked_upstream "$FWMARK" 1.1.1.1 8.8.8.8
        return $?
    fi
    for d in 1.1.1.1 8.8.8.8; do
        ipt_delete_all mangle OUTPUT -d "$d" -j MARK --set-mark "$FWMARK" || return 1
        ipt_delete_all mangle OUTPUT -d "$d" -j MARK --set-mark "$FWMARK/0x7" || return 1
        ipt_delete_all mangle OUTPUT -d "$d" -j MARK --set-mark "$FWMARK$PBR_SUFFIX" || return 1
    done
    if doh_apply_dns direct; then return 0; else [ "$?" = 1 ] || return 1; fi
    dns_upstream_put 1.1.1.1 8.8.8.8
}
# Retire a running pre-native instance on an in-place update. Its old shared
# interface may already belong to Xray or another exit. Require the saved PID
# generation or an ifindex journal from the old stop path before touching it.
tt_legacy_hev_claim() {
    [ -s "$ram/hev-id" ] || [ -s "$ram/stopping-tun" ] ||
        grep -Fxq '[listener.socks]' "$ram/client.toml" 2>/dev/null
}
tt_legacy_hev_current() {
    generation=$(awk -v pid="$_tt_pid" '{sub(/^.*\) /,""); if ($20 ~ /^[0-9]+$/) print pid ":" $20}' "/proc/$_tt_pid/stat")
    [ -n "$generation" ] && [ "$generation" = "$(cat "$ram/hev-id" 2>/dev/null)" ]
}
tt_stop_legacy() (
    tt_legacy_hev_claim || return 0
    [ -f "$ENODIA_DIR/slot-tun-lib.sh" ] || return 1
    . "$ENODIA_DIR/slot-tun-lib.sh" || return 1
    old_tun=xtun$tt_slot
    old_pid=/tmp/enodia-hev.pid
    old_cfg="$ENODIA_DIR/hev.yaml"
    if [ -n "$tt_slot" ]; then old_pid=$(slot_hev_pid "$tt_slot"); old_cfg=$(slot_hev_yaml "$tt_slot"); fi
    if owns "$old_pid" "$old_cfg" hev; then
        tt_legacy_hev_current || return 1
        if old_index=$(tt_ifindex "$old_tun"); then
            lbl_commit "$ram/stopping-tun" "$old_index" || return 1
        fi
        ip route del default dev "$old_tun" table "$tt_table" 2>/dev/null || :
        hev_stop "$old_pid" || return 1
    fi
    if [ -s "$ram/stopping-tun" ] && ! proc_alive "$old_pid"; then
        if [ "$(tt_ifindex "$old_tun")" = "$(cat "$ram/stopping-tun")" ]; then
            hev_remove_tun "$old_tun" || return 1
        fi
    fi
    if [ ! -e "/sys/class/net/$old_tun" ]; then
        ipt_delete_all filter FORWARD -o "$old_tun" -j ACCEPT &&
            ipt_delete_all filter FORWARD -i "$old_tun" -j ACCEPT || return 1
    fi
    rm -f "$ram/hev-id" "$ram/stopping-tun"
)
tt_main_release_pids() (
    instance '' && [ ! -L "$ram" ] && [ -f "$ram/claim" ] || return 0
    if tt_legacy_hev_claim && owns /tmp/enodia-hev.pid "$ENODIA_DIR/hev.yaml" hev; then
        tt_legacy_hev_current || return 1
        printf '%s\n' "$_tt_pid"
    fi
    if owns "$pidfile" "$ram/client.toml" trusttunnel-client; then printf '%s\n' "$_tt_pid"; fi
)
stop_instance() {
    [ -e "$ram" ] || return 2
    ram_dir || return 1
    [ -f "$ram/claim" ] || return 2
    tt_down_rc=0
    # Withdraw routing even when the process or link needs a later stop retry.
    tt_remove_rules || tt_down_rc=1
    tt_stop_legacy && stop_client && tt_drop_tun || tt_down_rc=1
    carrier_endpoint "$tt_slot" '' '' || tt_down_rc=1
    [ "$tt_down_rc" = 0 ] || return 3
    rm -f "$ram/compare" "$ram/client.toml" "$ram/addresses" "$ram/fresh" "$ram/ips" "$ram/hosts" "$ram/name" "$ram/endpoint" "$ram/profile-sha256" "$ram/tun-index" "$ram/tun-pending"
}
cmd_down() {
    instance '' || return 1
    stop_instance; tt_down_rc=$?
    case "$tt_down_rc" in 0|3) ;; 2) return 0 ;; *) return 1 ;; esac
    [ "$1" = preserve-dns ] || tt_dns direct || tt_down_rc=1
    ct_flush_route "$FWMARK" "$tt_table" || tt_down_rc=1
    [ "$tt_down_rc" = 0 ] && rm -f "$ram/claim"
}
activate_main() {
    if [ "$1" = verify ] || tt_fallback_protocol >/dev/null; then cmd_health '' "$tt_name" || return 1; fi
    tt_prior=$(cat "$TRANSPORT_FLAG" 2>/dev/null)
    # Encrypted DNS keys its path verdict to the selected carrier. Publish only
    # after validation and restore the selection if DNS cannot use the new path.
    if [ "$tt_prior" != trusttunnel ]; then lbl_commit "$TRANSPORT_FLAG" trusttunnel || return 1; fi
    tt_dns tunnel && return 0
    [ "$tt_prior" = trusttunnel ] || lbl_commit "$TRANSPORT_FLAG" "$tt_prior" || log "transport selection restore failed"
    return 1
}
cmd_up() {
    tt_budget
    instance ''; tt_name=$(selected)
    valid_name "$tt_name" || return 1
    tt_start_allowed || return 1
    if start_client && tt_answers "$1" && apply_route && activate_main "$1"; then
        carrier_up_mark; ct_flush; return 0
    fi
    cmd_down preserve-dns; return 1
}
cmd_slot_down() {
    instance "$1" && [ -n "$tt_slot" ] || return 1
    stop_instance; tt_down_rc=$?
    case "$tt_down_rc" in 0|3) ;; 2) return 0 ;; *) return 1 ;; esac
    ct_flush_slot "$1" || tt_down_rc=1
    # The claim lets a later down retry any remaining firewall work.
    [ "$tt_down_rc" = 0 ] && rm -f "$ram/claim"
}
cmd_slot_up() {
    tt_budget
    instance "$1" && [ -n "$tt_slot" ] || return 1
    tt_name=$2
    tt_start_allowed || return 1
    if start_client && tt_answers && apply_route && { ! tt_fallback_protocol >/dev/null || cmd_health "$1" "$tt_name"; }; then
        ct_flush_slot "$1"; return 0
    fi
    cmd_slot_down "$1"; return 1
}
tt_health_identity() {
    # tt_routed has just verified ownership and read the live PID and ifindex.
    local tt_start tt_digest tt_label
    tt_start=$(proc_start_id "$_tt_pid") && [ -n "$tt_start" ] || return 1
    if [ -e "$ram/profile-sha256" ]; then
        tt_digest=$(cat "$ram/profile-sha256") || return 1
    else
        # Clients started before the digest journal still have the normalized endpoint.
        tt_digest=$(lbl_sha256 < "$ram/endpoint") || return 1
    fi
    tt_label=$(cat "$ram/name") && valid_name "$tt_label" && [ -n "$tt_digest" ] || return 1
    printf '%s\n' "$tt_index:$_tt_pid:$tt_start:$tt_digest:$tt_label"
}
tt_health_local() (
    # The subshell's EXIT trap releases only the lock taken by standalone health.
    # An up or failover retains its outer lock through verification and commit.
    if [ "$3" = standalone ]; then lock_instance "$1" || return 1; fi
    tt_name=${2:-}
    [ -n "$tt_name" ] || [ -n "$tt_slot" ] || tt_name=$(selected)
    tt_live_name=$(cat "$ram/name" 2>/dev/null)
    tt_name=${tt_name:-$tt_live_name}
    valid_name "$tt_name" || return 1
    tt_routed || { log "$tt_tun egress failed" >&2; return 1; }
    if [ "$tt_name" != "$tt_live_name" ]; then
        tt_profile_matches || return 1
        # The matching client can still carry traffic during a failed metadata write.
        tt_refresh_name || log "$tt_tun profile name refresh failed" >&2
    fi
    if [ "$3" = standalone ]; then tt_health_identity; fi
)
# The TUN is attached before the client has reached its server, and until then it REFUSES every connection at once. The only probe
# fell into that gap: a live server was turned down in under a second, its fallback protocol too (AX3600: HTTP/2 connects in
# 0.4 s, HTTP/3 in 6-7 s). With another protocol to try the wait is shorter: the pair has to fit into the 30 s of a reserve.
tt_dialing() {
    tt_born=$(proc_start_id "$(cat "$pidfile" 2>/dev/null)") && [ -n "$tt_born" ] || return 1
    tt_patience=15; if tt_fallback_protocol >/dev/null; then tt_patience=8; fi
    [ "$(($(uptime_s) - tt_born / 100))" -lt "$tt_patience" ]   # start time in USER_HZ, 100 on every Linux
}
tt_probe() {
    while :; do
        probe_wait=$((tt_end - $(uptime_s))); [ "$probe_wait" -gt 0 ] || return 1
        [ "$probe_wait" -le 8 ] || probe_wait=8
        if [ "${ENODIA_CLIENT_CHECK:-0}" = 1 ]; then
            probe_client_path "$tt_tun" "$tt_table" "$tt_mark" && return 0
        else
            # Interface-only binding also fails closed if a concurrent down removes the TUN.
            probe_egress_ok "--interface if!$tt_tun" "$probe_wait" "${HEALTH_ALT:-1}" && return 0
        fi
        tt_dialing || return 1
        sleep 1
    done
}
# THE SERVER ANSWERS FIRST, THEN THE CLIENTS GET ITS ROUTE, wherever this raise is judged by a probe anyway: a dead one held the house in
# a tunnel to nowhere for ~16 s, once per protocol and once per reserve (AX3600). The device alone is enough to ask, once rp_filter is loose.
tt_answers() {   # $1 = verify
    # a selection (a choice by hand, a reserve of the walk) is probed by its owner right after `up`
    [ "$1" = verify ] || [ "${ENODIA_CLIENT_CHECK:-0}" = 1 ] || [ -n "${ENODIA_SELECTION_TOKEN:-}" ] || tt_fallback_protocol >/dev/null || return 0
    tt_loose_rpf || return 1
    ( ENODIA_CLIENT_CHECK=0; tt_probe ) && return 0
    log "$tt_tun: no answer from the server"
    tt_try_fallback && ( ENODIA_CLIENT_CHECK=0; tt_probe )
}
tt_lock_probed_instance() {
    lock_instance "$1" && tt_routed && tt_after=$(tt_health_identity) &&
        [ "$tt_after" = "$tt_before" ]
}
cmd_health() (
    [ -n "${tt_end:-}" ] || tt_budget
    if [ "${ENODIA_CLIENT_CHECK:-0}" = 1 ]; then IP_PROBE_END=$(probe_attempt_end); fi
    instance "${1:-}" && tt_before=$(tt_health_local "$@") || return 1
    if ! tt_probe; then
        log "$tt_tun egress failed"
        # A standalone probe runs unlocked. Replace only the client we probed,
        # then release the writer lock again while testing the replacement.
        tt_prior_proto=''
        tt_switched=$(
            if [ "$3" = standalone ]; then
                tt_lock_probed_instance "$1" && ! carrier_run_barred "$1" "${1:+trusttunnel}" || exit 1
            fi
            _p=$(tt_client_proto)
            tt_try_fallback >&2 && tt_routed || exit 1
            printf '%s\n' "$_p"
            if [ "$3" = standalone ]; then tt_health_identity; fi
        ) || return 1
        tt_prior_proto=$(printf '%s\n' "$tt_switched" | sed -n '1p')
        tt_before=$(printf '%s\n' "$tt_switched" | sed -n '2p')
        IP_PROBE_END=$tt_end   # the fallback is a new attempt: not what the first protocol left
        if ! tt_probe; then
            if [ -n "$tt_prior_proto" ]; then
                (
                    if [ "$3" = standalone ]; then
                        tt_lock_probed_instance "$1" && ! carrier_run_barred "$1" "${1:+trusttunnel}" || exit 0
                    fi
                    log "$tt_tun fallback egress failed, restoring $tt_prior_proto" >&2
                    tt_switch_proto "$tt_prior_proto" >&2 || true
                )
            fi
            return 1
        fi
    fi
    if [ "$3" = standalone ]; then
        tt_lock_probed_instance "$1" || return 1
        if [ -z "$1" ] && [ -n "${tt_prior_proto:-}" ] && command -v udp_post_up >/dev/null 2>&1; then udp_post_up; fi
    fi
)
tt_health_down() (
    # carrier_run detected a concurrent disable. Recheck after acquiring the
    # writer lock since a subsequent enable may already have won it.
    lock_instance "$1" || return 1
    if [ -n "$1" ]; then
        carrier_run_barred "$1" trusttunnel && cmd_slot_down "$1"
    else
        carrier_barred && cmd_down
    fi
)
cmd_failover() (
    HEALTH_ALT=1
    ENODIA_CLIENT_CHECK=1
    tt_start_allowed || return 4
    # The dispatcher holds the shared switch lock across the candidate sweep.
    [ -n "${ENODIA_SWITCH_HOLDER:-}" ] &&
        [ "$(cat "$SWITCH_LOCK" 2>/dev/null)" = "$ENODIA_SWITCH_HOLDER" ] || return 4
    lock_instance '' || return 4
    tt_budget
    IP_PROBE_END=$(probe_attempt_end)
    dl_read_state_word "$TRANSPORT_FLAG"
    [ "$DL_STATE_WORD" = trusttunnel ] || return 4
    old_name=$(selected); valid_name "$old_name" || return 1
    # Health reconciles a metadata-only rename before any restart or candidate.
    if cmd_health '' "$old_name"; then tt_dns tunnel; return $?; fi
    # Rebuild a dead local carrier before trying another endpoint.
    if ! tt_routed; then
        tt_name=$old_name
        IP_PROBE_END=$tt_end   # the repair has the rest of its own budget, not what the check above left
        if start_client && tt_answers && apply_route && cmd_health '' "$tt_name"; then tt_dns tunnel; return $?; fi
        cmd_down || return 1
    fi
    # The journal's worker invokes up/down, which own this instance lock.
    # Release the local lease while the outer dispatcher still owns switching.
    lbl_lock_drop "$tt_guard"
    candidates=$(server_candidates trusttunnel "$profiles"/*.toml)
    tt_cursor="$TT_PID.reserve-cursor"
    candidates=$(probe_reserve_order "$tt_cursor" "$candidates")
    reserve_walk_begin "$tt_cursor" "$candidates"
    for cand in $candidates; do
        reserve_walk_see "$cand"
        carrier_barred && return 1
        [ "$(selected)" = "$old_name" ] || return 1
        [ -f "$cand" ] || continue
        tt_name=${cand##*/}; tt_name=${tt_name%.toml}
        [ "$tt_name" != "$old_name" ] && valid_name "$tt_name" || continue
        reserve_walk_room || { [ "$RESERVE_ROUND_OVER" = 1 ] && return 1; return 5; }
        reserve_walk_try "$cand"
        tt_rc=0
        SEL_TRIAL_SEC=30 sh "$ENODIA_DIR/transport.sh" select-try trusttunnel "$tt_name" "$cand" || tt_rc=$?
        if [ "$tt_rc" = 0 ]; then
            rm -f "$tt_cursor"
            tt_failover_told "$old_name" "$tt_name"
            return 0
        fi
        [ "$tt_rc" != 4 ] || return 4
    done
    return 1
)
tt_failover_told() {   # old, new server: the journal and the mail, as the other carriers' failovers tell it
    if ! command -v nf_lang >/dev/null 2>&1 && [ -f "$ENODIA_DIR/nf-i18n.sh" ]; then . "$ENODIA_DIR/nf-i18n.sh"; fi
    command -v nf_lang >/dev/null 2>&1 || nf_lang() { echo ru; }
    IP_PROBE_END=   # past the walk's deadline: the address is only for the message
    _tf_ip=$(probe_ext_ip "--interface if!$tt_tun" 8)
    if [ "$(nf_lang)" = en ]; then
        notify_event "trusttunnel-failover-ok" 1800 "BE7000: TrustTunnel failover -> $2" \
"TrustTunnel server $1 stopped responding. The router switched to a backup
TrustTunnel config: $2 — VPN works again. External IP: ${_tf_ip:-unknown}.

Change manually: panel :8088 -> the VPN card -> pick the TrustTunnel server."
    else
        notify_event "trusttunnel-failover-ok" 1800 "BE7000: TrustTunnel-failover -> $2" \
"TrustTunnel-сервер $1 перестал отвечать. Роутер переключился на резервный
TrustTunnel-конфиг: $2 — VPN снова работает. Внешний IP: ${_tf_ip:-неизвестен}.

Сменить вручную: панель :8088 -> карточка VPN -> выбрать TrustTunnel-сервер."
    fi
}
tt_failover_down() {
    if [ "$(cat "$tt_guard/pid" 2>/dev/null)" = "$$" ]; then cmd_down
    else sh "$ENODIA_DIR/transport-trusttunnel.sh" down; fi
}
test_config() (
    valid_name "$1" && [ -x "$TT" ] || exit 1
    umask 077
    ram=$(mktemp -d /tmp/enodia-tt-test.XXXXXX) && ram_dir || exit 1
    trap 'rm -f "$ram/client.toml" "$ram/endpoint"; rmdir "$ram"' EXIT
    trap 'exit 1' HUP INT TERM PIPE
    lbl_commit_out "$ram/endpoint" sh "$parser" normalize "$profiles/$1.toml" &&
        write_config "$ram/endpoint" tt0 > "$ram/client.toml" || exit 1
    # Upstream parses all settings and exits before opening a listener. Its output contains credentials.
    "$TT" -c "$ram/client.toml" --export-deeplink >/dev/null 2>&1
)
case "$1" in
    up|down|cold) lock_instance '' || exit 1 ;;
    slot-up|slot-down|slot-firewall) case "$2" in [2-9]|1[0-3]) lock_instance "$2" || exit 1 ;; *) exit 2 ;; esac ;;
    slot-health) case "$2" in [2-9]|1[0-3]) ;; *) exit 2 ;; esac ;;
    selection-release) case "$2" in 0) lock_instance '' || exit 1 ;; [2-9]|1[0-3]) lock_instance "$2" || exit 1 ;; *) exit 2 ;; esac ;;
esac
case "$1" in
    up) carrier_run cmd_down cmd_up "$2" ;;
    down) cmd_down ;;
    main-release-pids) tt_main_release_pids ;;
    selection-release)
        if [ "$2" = 0 ]; then
            carrier_trial_down "$(cat "$pidfile" 2>/dev/null)" trusttunnel-client "$tt_table" cmd_down "$3"
        else
            carrier_trial_down "$(cat "$pidfile" 2>/dev/null)" trusttunnel-client "$tt_table" cmd_slot_down "$3" "$2"
        fi ;;
    cold) cmd_down ;;
    health) carrier_run tt_health_down cmd_health '' "$2" standalone ;;
    failover) carrier_run -l "$SWITCH_LOCK" tt_failover_down cmd_failover ;;
    dns) if carrier_barred; then tt_dns direct; else tt_dns tunnel; fi ;;
    status) instance ''; if tt_ready; then log "native TUN $tt_tun"; else log "offline ($tt_tun)"; fi ;;
    running) instance '' && tt_routed ;;
    active-proto) instance '' && tt_ready && [ "$(cat "$ram/name" 2>/dev/null)" = "$2" ] && tt_client_proto ;;
    slot-running) instance "$2" && [ -n "$tt_slot" ] && tt_ready ;;
    test) test_config "$2" ;;
    slot-up) case "$2" in [2-9]|1[0-3]) carrier_run -s trusttunnel cmd_slot_down cmd_slot_up "$2" "$3" ;; *) exit 2 ;; esac ;;
    slot-down) cmd_slot_down "$2" ;;
    slot-health) [ "$3" != --expect ] || set -- "$1" "$2" "$4"; carrier_run -s trusttunnel tt_health_down cmd_health "$2" "$3" standalone ;;
    slot-iface) instance "$2" && [ -n "$tt_slot" ] && printf '%s\n' "$tt_tun" ;;
    slot-firewall) tt_firewall ;;
    owned) instance "${2:-}" && { tt_owned_stage >/dev/null || tt_owns_tun || tt_stage_pids >/dev/null; } ;;
    *) exit 2 ;;
esac
