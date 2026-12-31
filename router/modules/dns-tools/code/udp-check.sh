#!/bin/sh
# Non-DNS UDP on the main carrier. The Overview reads status only, never
# probes. One RAM record, scoped to the same config revision as server checks.
ENODIA_DIR=${ENODIA_DIR:-/data/usr/app/enodia}
ENODIA_STATE=${ENODIA_STATE:-/data/usr/app/enodia-state}
ENODIA_BIN=${ENODIA_BIN:-/data/usr/app/enodia-bin}
CACHE=/tmp/enodia-udp-check
SWITCH=/tmp/enodia-switching.lock
umask 077

if [ -f "$ENODIA_DIR/clock-lib.sh" ]; then . "$ENODIA_DIR/clock-lib.sh"; fi
command -v uptime_s >/dev/null 2>&1 || uptime_s() { _cl_u=; { read -r _cl_u _cl_r < /proc/uptime || :; } 2>/dev/null; _cl_u=${_cl_u%%.*}; case "$_cl_u" in ''|*[!0-9]*) _cl_u=999999999 ;; esac; echo "$_cl_u"; }
for lib in label-lib ip-lib daemon-lib; do
    if [ ! -f "$ENODIA_DIR/$lib.sh" ]; then
        [ "$1" != same-revision ] || exit 1
        if [ "$1" = status-json ]; then
            printf '%s\n' '{"state":"unknown","kind":"","cfg":"","digest":"","age":0}'
        else
            echo 'state=unknown kind= cfg= digest= age=0'
        fi
        exit 0
    fi
    . "$ENODIA_DIR/$lib.sh"
done

# The short guard protects generation changes, helper admission and cache
# publication. Never hold it while waiting for the network or a switch.
generation() {
    if [ -f "$CACHE.gen" ]; then cat "$CACHE.gen"; else echo 0; fi
}
current_generation() { [ "$gen" = "$(generation)" ] && ! carrier_barred; }
current() { [ ! -e "$SWITCH" ] && current_generation; }
wait_post_up() {
    n=0
    while [ -e "$SWITCH" ] || ! flock -n 9; do
        current_generation || return 1
        n=$((n+1)); [ "$n" -lt 90 ] || return 1
        sleep 1
    done
}
stop_probe() {
    case "$1" in ''|*[!0-9]*|0|1) return ;; esac
    pid_runs "$1" '(^|/)stun-probe (awg0|xtun|tt0|socks) ' && kill "$1" 2>/dev/null
}
renew() (
    flock -x 8 || exit 1
    read -r next < /proc/sys/kernel/random/uuid && [ -n "$next" ] || exit 1
    lbl_commit "$CACHE.gen" "$next" || exit 1
    if [ -f "$CACHE.pid" ] && read -r old < "$CACHE.pid"; then stop_probe "$old"; fi
    echo "$next"
) 8>"$CACHE.guard"
publish() (
    flock -x 8 && current && lbl_commit "$CACHE" "$start $(uptime_s) $1"
) 8>"$CACHE.guard"

probe_path() (
    if [ -f "$ENODIA_DIR/store-lib.sh" ]; then
        . "$ENODIA_DIR/store-lib.sh"
        bin_path stun-probe
    else
        echo "$ENODIA_BIN/stun-probe"
    fi
)

owns_socks() (
    [ -f "$ENODIA_DIR/slot-tun-lib.sh" ] || exit 1
    . "$ENODIA_DIR/slot-tun-lib.sh"
    SOCKS_ADDR=127.0.0.1
    case "$kind" in
        xray) set -- /tmp/enodia-xray.pid xray ;;
        hy2) set -- /tmp/enodia-hysteria.pid hysteria ;;
    esac
    pid_runs "$(cat "$1" 2>/dev/null)" "$2" && slot_socks_is_ours 10808 "$1" strict
)

# The catalog can be ahead of the installed working copy after a rejected
# subscription refresh. Selection strips empty AWG options and renders Xray.
same_revision() (
    [ "$digest" != "$working" ] || exit 0
    case "$kind" in
        awg) canonical=$(sed '/^I[1-5][[:space:]]*=[[:space:]]*$/d' "$ENODIA_STATE/$rel") || exit 1 ;;
        xray)
            [ -f "$ENODIA_DIR/xray-profile-lib.sh" ] || exit 1
            . "$ENODIA_DIR/xray-profile-lib.sh"
            canonical=$(xp_runtime "$ENODIA_STATE/$rel" 10808) || exit 1 ;;
        *) exit 1 ;;
    esac
    [ -n "$canonical" ] && [ "$canonical" = "$(cat "$ENODIA_STATE/$live")" ]
)

profile_identity() {
    rel=$(lbl_cfg_path "$kind" "$cfg") || { cfg=''; return 1; }
    digest=$(lbl_cfg_digest "$ENODIA_STATE/$rel") || return 1
    case "$kind" in
        awg) live=awg.conf ;;
        xray) live=xray.json ;;
        hy2) live=hysteria.yaml ;;
        trusttunnel) live=$rel ;;
    esac
    working=$(lbl_cfg_digest "$ENODIA_STATE/$live") || return 1
}

identity() {
    state=unknown age=0 cfg='' digest=''
    kind=$(head -n1 "$ENODIA_STATE/.transport" 2>/dev/null | tr -d ' \r\n')
    [ -n "$kind" ] || { [ ! -s "$ENODIA_STATE/awg.conf" ] || kind=awg; }
    case "$kind" in
        byedpi|zapret) state=na; return 1 ;;
        awg) dev=awg0; cfg=$(lbl_active_cfg) ;;
        xray|hy2|trusttunnel)
            dev=xtun; [ "$kind" != trusttunnel ] || dev=tt0
            cfg=$(head -n1 "$ENODIA_STATE/.$kind-active" 2>/dev/null | tr -d '\r\n') ;;
        *) kind=''; return 1 ;;
    esac
    profile_identity || return 1
    current && carrier_route_matches "$dev" || return 1
    [ "$dev" != xtun ] || owns_socks || return 1
    road='' proto=''
    if [ -s "$ENODIA_STATE/.cfg-via" ]; then
        [ -f "$ENODIA_DIR/road.sh" ] && road=$(sh "$ENODIA_DIR/road.sh" get "$kind" "$cfg") || return 1
    fi
    if [ "$kind" = trusttunnel ]; then
        [ -f "$ENODIA_DIR/transport-trusttunnel.sh" ] &&
            proto=$(sh "$ENODIA_DIR/transport-trusttunnel.sh" active-proto "$cfg" 2>/dev/null) || return 1
        case "$proto" in http2|http3) ;; *) return 1 ;; esac
    fi
    key="$gen/$kind/$cfg/$digest/$working/$road/$proto"
    probe=$(probe_path) && [ -x "$probe" ]
}

status() {
    gen=$(generation)
    if identity && [ -f "$CACHE" ] && read -r saved stamp verdict extra < "$CACHE" &&
       [ "$saved" = "$key" ] && [ -z "$extra" ] && current; then
        case "$stamp" in ''|*[!0-9]*|0?*) ;; *)
            elapsed=$(( $(uptime_s) - stamp ))
            case "$verdict" in ok|unknown|filtered)
                if [ "$elapsed" -ge 0 ]; then state=$verdict; age=$elapsed; fi ;;
            esac ;;
        esac
    fi
    if [ "${1:-}" = json ]; then
        . "$ENODIA_DIR/json-lib.sh" || return 1
        printf '{"state":"%s","kind":"%s","cfg":"%s","digest":"%s","age":%s}\n' \
            "$state" "$(printf '%s' "$kind" | jesc 20)" "$(printf '%s' "$cfg" | jesc 512)" \
            "$(printf '%s' "$digest" | jesc 128)" "$age"
    else
        printf 'state=%s kind=%s cfg=%s digest=%s age=%s\n' "$state" "$kind" "$cfg" "$digest" "$age"
    fi
}

same_path() { identity && [ "$start" = "$key" ] && current; }

# Read the rendered profile. Unused block outbounds alone do not split
# the probe path. Tags are data and never interpolated into a selector.
xray_path_ok() (
    file="$ENODIA_STATE/$live"
    default=$(jsonfilter -i "$file" -e '@.outbounds[0].protocol' 2>/dev/null) || exit 1
    case "$default" in ''|blackhole|block) exit 1 ;; esac
    if jsonfilter -i "$file" -e '@.routing.rules[*].network' 2>/dev/null |
       grep -Eiq '(^|[,[:space:]])(tcp|udp)([,[:space:]]|$)'; then exit 1; fi
    tags=$(jsonfilter -i "$file" -e '@.routing.rules[*].outboundTag' 2>/dev/null)
    [ -n "$tags" ] || exit 0
    outs=$(jsonfilter -i "$file" -e '@.outbounds[*]' 2>/dev/null) || exit 1
    while IFS= read -r out; do
        protocol=$(printf '%s' "$out" | jsonfilter -e '@.protocol' 2>/dev/null) || exit 1
        case "$protocol" in blackhole|block)
            tag=$(printf '%s' "$out" | jsonfilter -e '@.tag' 2>/dev/null)
            [ -n "$tag" ] && printf '%s\n' "$tags" | grep -Fxq -e "$tag" && exit 1 ;;
        esac
    done <<EOF
$outs
EOF
    exit 0
)

tcp_alive() {
    same_path || return 1
    code=$(curl -q -s $ca $bind --connect-timeout 2 --max-time 2 --max-filesize 32768 \
        -o /dev/null -w '%{http_code}' "$IP_PROBE_TRACE" 2>/dev/null) || return 1
    case "$code" in 2[0-9][0-9]) return 0 ;; *) return 1 ;; esac
}

run_probe() (
    exec 8>"$CACHE.guard"
    flock -x 8 && current || exit 1
    "$probe" "$path" 8>&- 9>&- > "$CACHE.reply" 2>/dev/null &
    child=$!
    lbl_commit "$CACHE.pid" "$child" || { stop_probe "$child"; exit 1; }
    exec 8>&-
    trap 'rm -f "$CACHE.pid" "$CACHE.reply"' EXIT
    daemon_step_init
    while kill -0 "$child" 2>/dev/null; do
        abort=0
        if ! current_generation; then abort=1
        elif [ -e "$SWITCH" ]; then abort=2; fi
        if [ "$abort" != 0 ]; then
            stop_probe "$child" || abort=1
            wait "$child"
            exit "$abort"
        fi
        daemon_step
    done
    wait "$child" && cat "$CACHE.reply" || exit 1
)

measure() {
    identity || return 0
    start=$key
    publish unknown || return 1
    path=$dev bind="--interface if!$dev"
    same_revision || return 0
    if [ "$kind" = xray ]; then
        xray_path_ok || return 0
        path=socks; bind='--socks5-hostname 127.0.0.1:10808'
    fi
    [ -f "$ENODIA_DIR/dns-lib.sh" ] || return 0
    . "$ENODIA_DIR/dns-lib.sh"
    ca=$(curl_ca_opt)
    if [ -z "$ca" ]; then
        cert=$(curl_ca_candidates | head -1)
        [ -z "$cert" ] || ca="--cacert $cert"
    fi
    # Never count silence during a cold start. A detached post-up may
    # retry readiness, but an on-demand run has a single 2 + 6 + 2 s budget.
    unset IP_PROBE_END
    if ! tcp_alive; then
        [ "$1" = post-up ] || return 0
        for delay in 5 15; do
            left=$delay
            while [ "$left" -gt 0 ]; do current || return 0; sleep 1; left=$((left-1)); done
            same_path || return 0
            if tcp_alive; then break; fi
            [ "$delay" != 15 ] || return 0
        done
    fi
    # The helper's alarm covers both DNS lookups, both targets and SOCKS.
    same_path || return 0
    if pair=$(run_probe); then :
    else
        # A metadata edit may take the switch lock without changing the path.
        [ "$?" = 2 ] && [ "$1" = post-up ] || return 0
        wait_post_up && tcp_alive && same_path && pair=$(run_probe) || return 0
    fi
    case "$pair" in
        'timeout timeout') result=filtered ;;
        'ok ok'|'ok timeout'|'ok error'|'timeout ok'|'error ok') result=ok ;;
        *) return 0 ;;
    esac
    # DNS-free TCP confirmation. Even two silent peers say nothing if
    # the carrier went away in the meantime, or this revision lost the race.
    [ "$result" != filtered ] || tcp_alive || return 0
    same_path && publish "$result"
}

case "$1" in
    same-revision)
        kind=$2 cfg=$3
        case "$kind" in awg|xray) ;; *) exit 1 ;; esac
        profile_identity && [ "$digest" = "$4" ] && same_revision ;;
    renew) renew ;;
    status) status ;;
    status-json) status json ;;
    run|post-up)
        # A selection can still be committing the new files after the
        # plugin returns. Only the detached caller waits for settlement.
        exec 9>"$CACHE.lock"
        if [ "$1" = post-up ]; then
            gen=$2
            wait_post_up || exit 0
            # Generation was already renewed. Leave the verdict unknown,
            # never turn a skipped automatic probe into a failed one.
            if command -v daemon_bg_room >/dev/null 2>&1; then daemon_bg_room || exit 0; fi
        else
            flock -n 9 || { status; exit 0; }
            gen=$(generation)
        fi
        measure "$1"
        [ "$1" != run ] || status ;;
    *) echo 'usage: udp-check.sh status|run' >&2; exit 2 ;;
esac
