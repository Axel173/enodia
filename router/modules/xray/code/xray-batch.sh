#!/bin/sh
# One private panel ticket = at most 30 probes. Complex profiles and leaves
# of a failed startup split go back to the existing single-test action.
umask 077
ENODIA_DIR=${ENODIA_DIR:-/data/usr/app/enodia}
ENODIA_STATE=${ENODIA_STATE:-/data/usr/app/enodia-state}
if [ -f "$ENODIA_DIR/store-lib.sh" ]; then . "$ENODIA_DIR/store-lib.sh"; fi
for xb_lib in label-lib daemon-lib panel-job-lib xray-profile-lib; do
    [ -f "$ENODIA_DIR/$xb_lib.sh" ] || exit 1
    . "$ENODIA_DIR/$xb_lib.sh"
done

xb_config() {
    printf '{"log":{"loglevel":"none"},"inbounds":[{"listen":"127.0.0.1","port":10818,"protocol":"socks","settings":{"auth":"password","accounts":['
    _xb_sep=
    for _xb_i do
        printf '%s{"user":"s%s","pass":"%s"}' "$_xb_sep" "$_xb_i" "$xb_pass"
        _xb_sep=,
    done
    # Fail closed on unmatched users. Never default to another profile.
    printf ']}}],"outbounds":[{"protocol":"blackhole","tag":"deny"}'
    for _xb_i do printf ','; cat "$xb_work/ob.$_xb_i" || return 1; done
    printf '],"routing":{"rules":['
    _xb_sep=
    for _xb_i do
        printf '%s{"type":"field","user":["s%s"],"outboundTag":"out%s"}' "$_xb_sep" "$_xb_i" "$_xb_i"
        _xb_sep=,
    done
    printf ']}}\n'
}

xb_part() {
    [ "$#" -gt 0 ] || return 0
    [ ! -f "$PJ_JOB/stop" ] || return 0
    lbl_commit_out "$xb_work/config.json" xb_config "$@" || return 1
    printf '%s\n' "$@" > "$xb_work/ids" || return 1
    # A status poll or a watchdog tick can temporarily cost the last few
    # MiB on AX. Always re-enter the real admission path, never lower its floor.
    _xb_retry=0
    while :; do
        [ ! -f "$PJ_JOB/stop" ] && [ -d "$xb_work" ] || return 0
        XRAY_BATCH_OWNER="$$" XRAY_BATCH_START="$xb_start" XRAY_BATCH_LEASE="${fv_speed_lease_file:-}" \
            XRAY_BATCH_DIR="$xb_work" XRAY_TEST_SRC="$xb_work/config.json" \
            sh "$ENODIA_DIR/xray-test.sh" "${xb_test_mode:-egress}" batch 10818 </dev/null > "$xb_work/reply"
        _xb_reply=$(cat "$xb_work/reply")
        [ "${xb_test_mode:-egress}" != speed ] || break
        [ "$_xb_retry" -lt 3 ] && [ ! -f "$PJ_JOB/stop" ] || break
        case "$_xb_reply" in
            *'"routes":true'*) rm -rf "$xb_work"/claim.* "$xb_work"/r.* || break ;;
            *'"mem":true'*)
                daemon_ram_room "$(go_need_kb xray test "${xb_test_id:-}")" strict "$GO_TEST_RESERVE_KB" || break ;;
            *) break ;;
        esac
        _xb_retry=$((_xb_retry+1)); sleep 2
    done
    case "$_xb_reply" in
        ready)
            for _xb_j do
                if [ -s "$xb_work/r.$_xb_j" ]; then mv "$xb_work/r.$_xb_j" "$xb_work/v.$_xb_j"
                else echo single > "$xb_work/v.$_xb_j"; fi
            done ;;
        split)
            if [ "$#" = 1 ]; then echo single > "$xb_work/v.$1"; return; fi
            _xb_half=$(($#/2)); _xb_left=
            while [ "$_xb_half" -gt 0 ]; do
                _xb_left="$_xb_left $1"; shift; _xb_half=$((_xb_half-1))
            done
            xb_part $_xb_left
            xb_part "$@" ;;
        *'"mem":true'*) for _xb_j do echo mem > "$xb_work/v.$_xb_j"; done ;;
        *'"queue":true'*) for _xb_j do echo queue > "$xb_work/v.$_xb_j"; done ;;
        *)
            _xb_fallback=single
            case "$_xb_reply" in *'"busy":true'*) [ ! -f "$xb_work/free" ] || _xb_fallback=queue ;; esac
            for _xb_j do echo "$_xb_fallback" > "$xb_work/v.$_xb_j"; done ;;
    esac
}

# Match the destination sets in mark-core's OUTPUT and slot chains. An
# idle profile may work through a VPN that activation will bypass.
xb_sets() {
    _xb_names=$(ipset list -n 2>/dev/null) || return 1
    printf '%s\n' "$_xb_names" | awk '/^(enodia_list|iplist_set|enodia_ip_vpn|(grp|geo)_vpn(_s[0-9]+)?)$/'
}

# Pref 82..87 routes every dial of the IP, including a non-rider. The
# launcher also records any 88 present before its stale-rule sweep.
xb_direct() {
    read -r _xb_host < "ip.$1" && [ -n "$_xb_host" ] || return 1
    case "$_xb_host" in
        *[!0-9.]*)
            dom_ok "$_xb_host" || return 1
            _xb_ips=$({ seed_ipv4_rows "$_xb_host" "" shared; ns_ips "$_xb_host" 2; } | sort -u)
            [ -n "$_xb_ips" ] || return 1 ;;
        *) _xb_ips=$_xb_host ;;
    esac
    for _xb_ip in $_xb_ips; do
        case " $_xb_paths " in *" $_xb_ip "*) return 1 ;; esac
        for _xb_set in $_xb_sets; do
            ipset test "$_xb_set" "$_xb_ip" >/dev/null 2>&1
            [ "$?" = 1 ] || return 1
        done
    done
    return 0
}

# A reset or a denied HTTP target can still have a good HTTPS exit.
# Retrying silent timeouts here held a lane for 17 s before the single.
xb_http() {
    printf 'proxy-user = "s%s:%s"\n' "$_xb_id" "$_xb_secret" |
        curl -q --config - -s --noproxy '' --socks5-hostname "127.0.0.1:${_xb_port:-10818}" "$@" 2>/dev/null
}
xb_measure() {
    _xb_http=$(xb_http --max-time 5 -o /dev/null -w '%{http_code} %{time_total}' http://cp.cloudflare.com/generate_204)
    case "$?:$_xb_http" in
        '0:204 '*) _xb_time=${_xb_http#* } ;;
        '0:403 '*|56:*|52:*)
            [ ! -f ../stop ] || return 1
            _xb_trace=$(xb_http -k --max-time 12 --max-filesize 4096 -w '|%{time_total}' "$IP_PROBE_TRACE") || return 1
            printf '%s\n' "${_xb_trace%|*}" | grep -Eq '^ip=([0-9]{1,3}\.){3}[0-9]{1,3}$' || return 1
            _xb_time=${_xb_trace##*|} ;;
        *) return 1 ;;
    esac
}

# A lost poll gets six seconds of lease. All owning processes must still exist.
xb_speed_live() {
    [ ! -f ../../stop ] && [ ! -f low-memory ] && proc_ref_alive "$_xbs_pid" "$_xbs_birth" &&
        proc_ref_alive "$xb_speed_owner" "$xb_speed_birth" &&
        { [ -z "${XRAY_BATCH_OWNER:-}" ] || proc_ref_alive "$XRAY_BATCH_OWNER" "$XRAY_BATCH_START"; } &&
        daemon_lease_live "$_xbs_lease" 6 && [ "$DAEMON_LEASE_NOW" -lt "$_xbs_deadline" ]
}

xb_speed_clear() {
    ! probe_carrier_busy || { : > ../speed-yield; return 1; }
}
xb_speed_step() { if [ "$DAEMON_STEP_Q" = 5 ]; then daemon_step; else sleep 0.2; fi; }

# The curl's supervisor also covers source selection during TLS setup.
xb_speed_fetch() (
    xb_speed_live && xb_speed_clear || exit 1
    curl "$@" &
    _xbs_curl=$!; _xbs_cstart=$(proc_start_id "$_xbs_curl")
    trap 'proc_ref_alive "$_xbs_curl" "$_xbs_cstart" && kill "$_xbs_curl" 2>/dev/null; wait "$_xbs_curl" 2>/dev/null' EXIT
    trap 'exit 1' INT TERM HUP PIPE
    if [ -n "${_xbs_lane:-}" ]; then
        printf '%s %s\n' "$_xbs_curl" "$_xbs_cstart" > "curl.$_xbs_lane" && [ ! -f done ] || exit 1
    fi
    daemon_step_init
    _xbs_last=
    while kill -0 "$_xbs_curl" 2>/dev/null; do
        [ ! -f ../../stop ] && read -r _xbs_now _xbs_unused < /proc/uptime || exit 1  # raw-uptime: supervision tick
        if [ "${_xbs_now%.*}" != "$_xbs_last" ]; then
            xb_speed_live && { [ -n "${_xbs_lane:-}" ] || xb_speed_clear; } || exit 1
            daemon_ram_room 0 strict "$GO_TEST_RESERVE_KB" || { : > low-memory; exit 1; }
            _xbs_last=${_xbs_now%.*}
        fi
        xb_speed_step
    done
    if wait "$_xbs_curl"; then _xbs_rc=0; else _xbs_rc=$?; fi
    trap - EXIT
    exit "$_xbs_rc"
)

xb_speed_stop() {
    : > done
    for _xbs_ref in curl.[1-4]; do
        [ -f "$_xbs_ref" ] && read -r _xbs_child _xbs_tick < "$_xbs_ref" &&
            proc_ref_alive "$_xbs_child" "$_xbs_tick" && kill "$_xbs_child" 2>/dev/null
    done
    exec 7>&-
    wait
}

xb_speed() (
    go_test_lanes 4096 4 && [ "$GO_TEST_LANES" -ge 4 ] || exit 1
    mkdir meter && cd meter || exit 1
    read -r _xbs_id _xbs_token _xbs_unused < ../../speed && [ "$_xbs_id" = "$_xb_id" ] || exit 1
    case "$_xbs_token" in ''|*[!0-9a-f]*) exit 1 ;; esac
    _xbs_lease=../../lease.$_xbs_token
    daemon_lease_live "$_xbs_lease" 6 || exit 1
    _xbs_deadline=$((DAEMON_LEASE_NOW+14))
    read -r _xbs_pid _xbs_unused < /proc/self/stat || exit 1
    _xbs_birth=$(proc_start_id "$_xbs_pid")
    printf 'proxy-user = "s%s:%s"\n' "$_xb_id" "$_xb_secret" > auth || exit 1
    set -- --config auth --socks5-hostname "127.0.0.1:${_xb_port:-10818}" --noproxy '' \
        --proto '=https' --proto-redir '=https' $_xb_ca
    SPEED_CUT_CURL=xb_speed_fetch
    _xbs_url=$(speed_source '' "$@" --max-time 2.5) || exit 1
    _xbs_cap=600000000 _xbs_lanes=
    speed_sink_start body "$_xbs_cap" && exec 7>body || exit 1
    trap xb_speed_stop EXIT
    trap 'exit 1' INT TERM HUP PIPE
    for _xbs_lane in 1 2 3 4; do
        xb_speed_fetch -q -sLfN --max-redirs 2 --max-time 7 -o /proc/self/fd/7 "$@" "$_xbs_url" &
        _xbs_lanes="$_xbs_lanes $!"
    done
    _xbs_flows= _xbs_reports=0
    set --
    daemon_step_init
    sleep 1  # a USR1 that comes before dd has its handler kills it
    while xb_speed_live && xb_speed_clear; do
        _xbs_reports=$((_xbs_reports+1))
        _xbs_sample=$(speed_sink_snapshot "$_xbs_reports" "$SPEED_SINK_PID" body.dd) || break
        if [ "${_xbs_sample%% *}" != 0 ]; then
            # The first second after the first body is TCP's run-up: with it a far server read 156 for 271 Mbit/s
            # (709 ms, BE7000, 30.12.2026). It also gives the slower lanes time to join.
            if [ -n "$_xbs_flows" ]; then set -- "$@" "$_xbs_sample"; else _xbs_flows=1; fi
            [ "$#" -lt 3 ] || break
            sleep 1; continue
        fi
        for _xbs_fetch in $_xbs_lanes; do
            kill -0 "$_xbs_fetch" 2>/dev/null && { xb_speed_step; continue 2; }
        done
        break
    done
    xb_speed_stop
    trap - EXIT
    xb_speed_live && xb_speed_clear || exit 1
    _xbs_total=$(speed_sink_read 0 body.dd) || exit 1
    [ "${_xbs_total%% *}" != "$_xbs_cap" ] || { echo limit; exit 0; }
    [ "$#" = 3 ] && speed_sink_read "$((_xbs_reports+1))" body.dd >/dev/null || exit 1
    printf '%s\n' "$@" | LC_ALL=C awk -v source="$(speed_source_id "$_xbs_url")" '
        NR==1 {first=$1; start=$2; next}
        NR==2 {half=$1; mid=$2; next}
        first<=0 || half<=first || $1<=half || mid-start<0.9 || $2-mid<0.9 || $2-start>3 {exit 1}
        {printf "speed %.6f%s\n", 8*($1-first)/($2-start)/1000000, source==""?"":" " source}'
)

# Public profiles have a separate contract. The original saved-server sweep
# keeps its HTTP fallback, while here only verified HTTPS produces a result. 403 is one too: Cloudflare denies many public exits,
# and six of seven such servers opened Google and YouTube (BE7000, 31.12.2026).
xb_verified() {
    if [ -f speed ]; then
        xb_speed
        return
    fi
    _xb_value=$(xb_http $_xb_ca --proto '=https' --connect-timeout 4 --max-time 6 \
        -o /dev/null -w '%{http_code} %{time_pretransfer} %{time_starttransfer}' https://cp.cloudflare.com/generate_204) || return 1
    # One trip through the server: from the request sent on the ready TLS connection to its first byte (ping + 3..8 ms on hardware,
    # 31.12.2026). The connect ends at our own socks, and the whole request is four or five trips.
    _xb_ms=$(printf '%s\n' "$_xb_value" | LC_ALL=C awk '($1==204 || $1==403) && $2~/^[0-9.]+$/ && $3~/^[0-9.]+$/ && $3+0>=$2+0 {
        ms=($3-$2)*1000; printf "%.0f", ms<1 ? 1 : ms}')
    [ -n "$_xb_ms" ] || return 1
    # Country is the HTTPS target's estimate for the exit IP, when available.
    _xb_cc=$({ xb_http $_xb_ca --proto '=https' --max-time 3 --max-filesize 2048 -w '\n%{http_code}\n' \
        https://www.cloudflare.com/cdn-cgi/trace && printf 'complete\n'; } | head -c 2049 |
        awk '/^loc=[A-Z][A-Z]$/{cc=substr($0,5)} $0=="200"{ok=1} $0=="complete" && ok{print cc; exit}')
    printf 'ok %s %s\n' "$_xb_ms" "$_xb_cc"
}

# Invoked by xray-test only after the admitted child owns the listener.
xb_probe() {
    cd "$1" || return 1
    IFS= read -r _xb_secret < pass || return 1
    if [ -f "$ENODIA_DIR/dns-lib.sh" ]; then . "$ENODIA_DIR/dns-lib.sh"; fi
    . "$ENODIA_DIR/ip-lib.sh" || return 1
    _xb_rules=$(ip rule show 2>/dev/null) || return 1
    _xb_free=0
    if [ -f free ]; then
        _xb_free=1
        _xb_ca=$(cat ca)
    else
        _xb_sets=$(xb_sets) || return 1
        _xb_paths=$({ printf '%s\n' "$_xb_rules"; [ ! -f roads ] || cat roads; } |
            awk '/^([78][2-7]|88):/{for(i=2;i<NF;i++) if($i=="to"){ip=$(i+1); sub(/\/32$/,"",ip); printf "%s ",ip}}')
    fi
    # Post-launch MemAvailable excludes the loaded engine. Keep an
    # extra 4 MiB for growth under TLS load.
    if [ "$_xb_free" = 1 ] && [ -f speed ]; then
        xb_speed_owner=$$; xb_speed_birth=$(proc_start_id "$$")
        _xb_width=1
    else
        go_test_lanes 4096 || { echo '{"busy":true,"mem":true}'; return 1; }
        _xb_width=$GO_TEST_LANES
    fi
    [ "$_xb_width" -le 30 ] || _xb_width=30
    # Take the next unclaimed probe as soon as a lane is free. Independent
    # cursors avoid shell read-ahead, mkdir arbitrates simultaneous claims.
    _xb_count=$(wc -l < ids)
    _xb_lane=0
    while [ "$_xb_lane" -lt "$_xb_width" ] && [ "$_xb_lane" -lt "$_xb_count" ]; do
        (
            while read -r _xb_id; do
                [ ! -f ../stop ] || break
                [ ! -d "claim.$_xb_id" ] && mkdir "claim.$_xb_id" 2>/dev/null || continue
                if [ "$_xb_free" = 1 ]; then
                    _xb_result=$(xb_verified) || _xb_result=dead
                    printf '%s\n' "$_xb_result" > "r.$_xb_id"
                    continue
                fi
                xb_direct "$_xb_id" || continue
                _xb_before=$_xb_ips
                [ ! -f ../stop ] || break
                _xb_result=dead
                if xb_measure; then _xb_result=ok; fi
                [ ! -f ../stop ] || break
                # DNS rotation or a pool update makes the result ambiguous.
                xb_direct "$_xb_id" && [ "$_xb_before" = "$_xb_ips" ] || continue
                if [ "$_xb_result" = ok ]; then
                    awk -v t="$_xb_time" 'BEGIN {printf "ok %.0f\n",t*1000}' > "r.$_xb_id"
                else
                    echo dead > "r.$_xb_id"
                fi
            done < ids
        ) </dev/null &
        _xb_lane=$((_xb_lane+1))
    done
    wait
    # Keep no success if a live road was rewired during this probe.
    if ! _xb_after=$(ip rule show 2>/dev/null) || [ "$_xb_after" != "$_xb_rules" ]; then
        [ ! -f speed ] || : > speed-yield
        [ "$_xb_free" != 1 ] || echo '{"busy":true,"queue":true,"routes":true}'
        return 1
    fi
    [ "$_xb_free" = 1 ] || { _xb_after=$(xb_sets) && [ "$_xb_after" = "$_xb_sets" ]; }
}

xb_run() {
    xb_format=$1
    xb_start=$(proc_start_id "$$") && [ -n "$xb_start" ] || return 1
    xb_work="$PJ_JOB/work"
    mkdir "$xb_work" || return 1
    trap 'rm -rf "$xb_work"' EXIT
    trap 'exit 1' HUP TERM INT PIPE
    # The detached job may be OOM-killed even before the launcher starts.
    (
        while [ -d "$xb_work" ]; do
            if ! proc_ref_alive "$$" "$xb_start"; then
                : > "$PJ_JOB/stop"
                rm -rf "$xb_work"
                break
            fi
            sleep 1
        done
    ) </dev/null >/dev/null 2>&1 &
    xb_pass=$(cat /proc/sys/kernel/random/uuid | tr -d '-') || return 1
    [ "${#xb_pass}" = 32 ] && printf '%s\n' "$xb_pass" > "$xb_work/pass" || return 1
    set --
    xb_i=0
    while read -r xb_name xb_rev; do
        xb_i=$((xb_i+1))
        if sub_premium_parts "$xb_name"; then echo manual > "$xb_work/v.$xb_i"; continue; fi
        xb_src="$ENODIA_STATE/xray-configs/$xb_name.json"
        [ -f "$xb_src" ] && head -c 16385 "$xb_src" > "$xb_work/source" || continue
        if [ "$(wc -c < "$xb_work/source")" -gt 16384 ]; then
            echo single > "$xb_work/v.$xb_i"; continue
        fi
        lbl_cfg_matches "$xb_work/source" "$xb_rev" || continue
        # A sweep need not retry complex profiles. Report a destructive
        # rewrite here too, before any probe or saved verdict.
        if grep -qiE 'geo(ip|site):|ext(-ip|-domain|-site)?:' "$xb_work/source"; then
            xp_runtime "$xb_work/source" 10808 >/dev/null
            if [ "$?" = 42 ]; then echo geo > "$xb_work/v.$xb_i"; continue; fi
        fi
        if [ "$(sc_road "$xb_name")" != direct ]; then
            echo single > "$xb_work/v.$xb_i"
        elif [ -f "$xb_work/key.$xb_rev" ] && read -r xb_key < "$xb_work/key.$xb_rev" &&
             cmp -s "$xb_work/source" "$xb_work/src.$xb_key"; then
            echo "$xb_key" > "$xb_work/alias.$xb_i"
        elif [ -f "$xb_work/key.$xb_rev" ] || [ "$#" -ge 30 ] ||
           xp_file_unsupported_transport "$xb_work/source" ||
           ! xp_batch_outbound "$xb_i" "$xb_work/ip.$xb_i" < "$xb_work/source" > "$xb_work/ob.$xb_i"; then
            echo single > "$xb_work/v.$xb_i"
        else
            # Only direct, byte-identical profiles can share a positive
            # measurement. The writer still checks every named revision.
            mv "$xb_work/source" "$xb_work/src.$xb_i" && echo "$xb_i" > "$xb_work/key.$xb_rev"
            set -- "$@" "$xb_i"
        fi
    done < "$PJ_JOB/items"
    xb_part "$@"
    # Size the panel's fallback queue after teardown. This is only a
    # scheduling hint. Each single still needs its own go_admit grant.
    xb_lanes=1
    xb_need=$(go_need_kb xray test 10812)
    if daemon_ram_room "$xb_need" strict "$DAEMON_RAM_RESERVE_KB"; then
        xb_lanes=$(( (_drm - DAEMON_RAM_RESERVE_KB) / xb_need ))
    fi
    # Keep the atomic writer pipeline out of the launch/probe RAM peak.
    pj_write "$PJ_JOB/result" sc_batch "$PJ_JOB/items" "$xb_work" "$xb_lanes" "$xb_format"
}

[ "${XB_AS_LIB:-0}" != 1 ] || return 0
case "$1" in
    probe) xb_probe "$2" ;;
    job)
        [ -f "$ENODIA_DIR/server-checks-lib.sh" ] || exit 1
        . "$ENODIA_DIR/server-checks-lib.sh"
        pj_path xcheck "$2" || exit 1
        # Detached workers take their own share after the CGI returns.
        if [ "$3" != ranking ] && ! sc_probe_take -s; then
            pj_write "$PJ_JOB/result" sc_probe_busy; exit
        fi
        xb_run "$3" || pj_write "$PJ_JOB/result" echo '{"ok":false}' ;;
    *) exit 1 ;;
esac
