#!/bin/sh
# One manual search, one private RAM result, and no subscription lifecycle.
umask 077
ENODIA_DIR=${ENODIA_DIR:-/data/usr/app/enodia}
ENODIA_STATE=${ENODIA_STATE:-/data/usr/app/enodia-state}
for fv_lib in store-lib label-lib daemon-lib panel-job-lib http-fetch-lib json-lib; do
    [ -r "$ENODIA_DIR/$fv_lib.sh" ] || exit 1
    . "$ENODIA_DIR/$fv_lib.sh"
done
if ! command -v uptime_s >/dev/null 2>&1 && [ -f "$ENODIA_DIR/clock-lib.sh" ]; then . "$ENODIA_DIR/clock-lib.sh"; fi
command -v uptime_s >/dev/null 2>&1 || uptime_s() { _cl_u=; { read -r _cl_u _cl_r < /proc/uptime || :; } 2>/dev/null; _cl_u=${_cl_u%%.*}; case "$_cl_u" in ''|*[!0-9]*) _cl_u=999999999 ;; esac; echo "$_cl_u"; }
command -v daemon_wait_port >/dev/null 2>&1 || daemon_wait_port() {
    DAEMON_WAIT_WHY=''; _dwi=0; while [ "$_dwi" -lt "$3" ]; do netstat -ltn 2>/dev/null | grep -q "$4:$5 " && return 0; sleep 1; _dwi=$((_dwi+1)); done
    netstat -ltn 2>/dev/null | grep -q "$4:$5 " && return 0
    DAEMON_WAIT_WHY="не появился за $3 с"; return 1; }

# id | publisher | HTTPS index | HTTPS mirror | format
FV_SOURCES='nova|Nova · confeden|https://raw.githubusercontent.com/confeden/nova_updates/main/Github%20list/pages/index.json|https://cdn.jsdelivr.net/gh/confeden/nova_updates@main/Github%20list/pages/index.json|nova'
FV_LIMIT=524288
FV_MAX_NODES=800
FV_BATCH=24
# After carrier roads (82–88), before mark-based Enodia tables (90–99).
FV_PREF=89
FV_CONTROL=cp.cloudflare.com
FV_HY_PORT=10829
FV_LOCK="$PJ_ROOT/free.lock"
FV_TAB=$(printf '\t')

fv_error() { printf '{"ok":false,"code":"%s"}\n' "$1"; }
fv_ok() { printf '{"ok":true}\n'; }
fv_components() {
    [ -r "$ENODIA_DIR/subs-import.sh" ] && [ -r "$ENODIA_DIR/xray-batch.sh" ] &&
        [ -x "$(bin_path xray)" ] && command -v jsonfilter >/dev/null 2>&1
}
fv_lock() {
    pj_root || return 1
    fv_lock_ref="$$.$(proc_start_id "$$")"
    daemon_admit_try "$FV_LOCK" '' "$fv_lock_ref" nosleep proc-ref || return 1
    trap 'daemon_admit_drop "$FV_LOCK" "$fv_lock_ref"' EXIT
    trap 'exit 1' INT TERM HUP PIPE
}
fv_live() {
    if read -r fv_pid fv_tick 2>/dev/null < "$PJ_JOB/owner"; then
        proc_ref_alive "$fv_pid" "$fv_tick"
    elif fv_mtime=$(stat -c %Y "$PJ_JOB/input" 2>/dev/null); then
        [ "$(age_since "$fv_mtime")" -le 8 ]
    else
        return 1
    fi
}
fv_launch() {
    rm -f "$PJ_JOB/pid"
    start-stop-daemon -S -b -m -p "$PJ_JOB/pid" -x /bin/sh -- "$0" worker "$PJ_ID" "$1" </dev/null >/dev/null 2>&1
}
fv_current() { pj_latest free && [ "$PJ_ID" = "$1" ]; }
fv_source_row() {
    printf '%s\n' "$FV_SOURCES" | awk -F '|' -v id="$1" '$1==id{print; found=1} END{exit !found}'
}
fv_url_shape() {
    [ "${#1}" -le 2048 ] || return 1
    sub_https_authority "$1" >/dev/null
}
fv_start() {
    fv_components || { fv_error components; return; }
    fv_start_url=
    case "$1" in
        own)
            pj_regular "$2" && fv_start_url=$(head -c 2050 "$2"; printf .) || { fv_error source; return; }
            fv_start_url=${fv_start_url%?}
            fv_start_url=${fv_start_url%"${LBL_NL}"}
            fv_url_shape "$fv_start_url" || { fv_error source; return; } ;;
        *) fv_source_row "$1" >/dev/null || { fv_error source; return; } ;;
    esac
    fv_lock || { fv_error busy; return; }
    fv_old=
    if pj_latest free; then
        fv_live && { fv_error busy; return; }
        fv_work_reap "$PJ_JOB/work" || { fv_error busy; return; }
        fv_old=$PJ_JOB
    fi
    PJ_JOB=$(pj_new free) && PJ_ID=${PJ_JOB##*.} &&
        printf '%s\n' "$1" > "$PJ_JOB/source" &&
        printf '%s\n%s\n' "$1" "$fv_start_url" > "$PJ_JOB/input" &&
        printf 'download 0 0 0 0 0 0 0 0 0 0\n' > "$PJ_JOB/state" &&
        pj_set_latest free "$PJ_ID" || { fv_error failed; return; }
    [ -z "$fv_old" ] || rm -rf "$fv_old"
    fv_launch search || { fv_error failed; return; }
    fv_ok
}
fv_saved_stamp() {
    # Config writers publish by rename. Include ctime and the directory inode
    # so replacing either store invalidates its snapshot as well.
    stat -c '%n %d:%i:%y:%z' "$ENODIA_STATE/xray-configs" "$ENODIA_STATE/hy2-configs" 2>/dev/null | tr '\n' '|'
}
fv_saved_index() {
    fv_index_stamp=$1
    printf '%s\n' "$fv_index_stamp"
    set --
    for fv_cfg in "$ENODIA_STATE"/xray-configs/*.json "$ENODIA_STATE"/hy2-configs/*.yaml; do
        [ ! -f "$fv_cfg" ] || set -- "$@" "$fv_cfg"
    done
    if [ "$#" -gt 0 ]; then
        openssl dgst -sha256 "$@" 2>/dev/null | awk 'length($NF)==64 && $NF !~ /[^0-9a-f]/ {print $NF}'
    fi
    [ "$fv_index_stamp" = "$(fv_saved_stamp)" ]
}
fv_status_rows() {
    [ -s "$PJ_JOB/rows" ] || return 0
    fv_stamp=$(fv_saved_stamp)
    fv_index="$PJ_JOB/saved"
    fv_cached_stamp=missing
    IFS= read -r fv_cached_stamp 2>/dev/null < "$fv_index" || fv_cached_stamp=missing
    if [ "$fv_cached_stamp" != "$fv_stamp" ]; then
        pj_write "$fv_index" fv_saved_index "$fv_stamp" || fv_index=/dev/null
    fi
    LC_ALL=C awk -F '\t' '
        function row_speed(row) {
            sub(/,"speed":[0-9]+[.][0-9]+/, "", row) # Discard the old short-file measurement on upgrade.
            sub(/,"speed_window":/, ",\"speed\":", row)
            return row
        }
        BEGIN {
            idx=ARGV[1]; ARGV[1]=""
            if ((getline key < idx)>0) while ((getline key < idx)>0) saved[key]=1
            close(idx)
        }
        NF==1 { printf "%s", row_speed($0); next } # Jobs made before the saved field.
        { printf "%s%s,\"saved\":%s}", sep, row_speed($2), ($1 in saved ? "true" : "false"); sep="," }
    ' "$fv_index" "$PJ_JOB/rows" 2>/dev/null
}
fv_status() {
    fv_components || { fv_error components; return; }
    if [ -n "$2" ] && fv_current "$1" && fv_speed_matches "$2"; then
        [ ! -f "$PJ_JOB/lease.$2" ] || pj_write "$PJ_JOB/lease.$2" uptime_s
    fi
    printf '{"ok":true,"sources":['
    printf '%s\n' "$FV_SOURCES" | awk -F '|' '
        function host(url){sub(/^https:\/\//,"",url); sub(/\/.*/,"",url); return url}
        {if(NR>1)printf ","; printf "{\"id\":\"%s\",\"publisher\":\"%s\",\"host\":\"%s\",\"mirror\":\"%s\",\"format\":\"%s\"}",$1,$2,host($3),host($4),$5}'
    printf ']'
    if pj_latest free && read -r fv_state fv_total fv_checked fv_good fv_unsupported fv_skipped fv_duplicate fv_cut fv_seen fv_h1 fv_any fv_not_direct 2>/dev/null < "$PJ_JOB/state"; then
        fv_status_source=nova
        if IFS= read -r fv_source_value 2>/dev/null < "$PJ_JOB/source" && [ "$fv_source_value" = own ]; then
            fv_status_source=own
        fi
        printf ',"source":"%s"' "$fv_status_source"
        if ! fv_live; then
            case "$fv_state" in download|running) fv_state=interrupted ;; esac
        fi
        printf ',"job":"%s","state":"%s","total":%s,"checked":%s,"answered":%s,"unsupported":%s,"skipped":%s,"duplicate":%s,"cut":%s' \
            "$PJ_ID" "$fv_state" "$fv_total" "$fv_checked" "$fv_good" "$fv_unsupported" "$fv_skipped" "$fv_duplicate" "$fv_cut"
        printf ',"seen":%s,"hysteria":%s,"anytls":%s,"not_direct":%s' "$fv_seen" "$fv_h1" "$fv_any" "${fv_not_direct:-0}"
        if IFS= read -r fv_updated 2>/dev/null < "$PJ_JOB/updated"; then
            case "$fv_updated" in ''|*[!0-9T:Z+-]*) ;; *) printf ',"updated":"%s"' "$fv_updated" ;; esac
        fi
        if read -r fv_speed_id fv_attempt fv_speed_rest 2>/dev/null < "$PJ_JOB/speed" && fv_id "$fv_speed_id" && fv_live; then
            printf ',"speed_running":true,"speed_id":%s' "$fv_speed_id"
            [ "$PJ_ID:$fv_attempt" != "$1:$2" ] || printf ',"speed_owned":true'
        fi
        printf ',"rows":['
        fv_status_rows
        printf ']'
    else
        printf ',"source":"nova","state":"idle"'
    fi
    printf '}\n'
}
fv_state() {
    pj_write "$PJ_JOB/state" printf '%s %s %s %s %s %s %s %s %s %s %s %s\n' \
        "$1" "$fv_total" "$fv_checked" "$fv_good" "$fv_unsupported" "$fv_skipped" "$fv_duplicate" "$fv_cut" "$fv_n" "$fv_h1" "$fv_any" "$fv_not_direct"
}
fv_stop() {
    fv_current "$1" || { fv_error stale; return; }
    if [ -f "$PJ_JOB/speed" ] || [ -n "$2" ]; then
        fv_lock || { fv_error busy; return; }
        fv_current "$1" || { fv_error stale; return; }
        [ -z "$2" ] || fv_live || { fv_ok; return; }
        fv_speed_matches "$2" || { fv_error stale; return; }
    fi
    fv_live && : > "$PJ_JOB/stop" || { fv_error stale; return; }
    fv_ok
}
fv_id() { case "$1" in ''|*[!0-9]*|0*) return 1 ;; esac; [ "${#1}" -le 3 ]; }
fv_speed_matches() {
    probe_speed_key "$1" && read -r fv_key_id fv_attempt fv_speed_rest 2>/dev/null < "$PJ_JOB/speed" && [ "$fv_attempt" = "$1" ]
}
fv_speed_start() {
    fv_lock || { fv_error waiting; return; }
    fv_current "$1" && fv_id "$2" && [ -f "$PJ_JOB/ok.$2" ] || { fv_error stale; return; }
    [ -n "$3" ] || { printf '{"ok":false,"msg":"Обновите страницу, чтобы измерить скорость"}\n'; return; }
    probe_speed_key "$3" || { fv_error stale; return; }
    if read -r fv_sp fv_rate 2>/dev/null < "$PJ_JOB/perf.$2" && [ "$fv_sp" = window ]; then
        fv_ok; return
    fi
    if fv_live || probe_carrier_busy; then fv_error waiting; return; fi
    fv_work_reap "$PJ_JOB/work" || { fv_error busy; return; }
    if read -r fv_key_id fv_attempt fv_speed_rest 2>/dev/null < "$PJ_JOB/speed" && probe_speed_key "$fv_attempt"; then
        rm -f "$PJ_JOB/lease.$fv_attempt"
    fi
    rm -f "$PJ_JOB/owner" "$PJ_JOB/stop"
    pj_write "$PJ_JOB/lease.$3" uptime_s && printf '%s %s\n' "$2" "$3" > "$PJ_JOB/speed" &&
        : > "$PJ_JOB/input" && fv_launch speed || { rm -f "$PJ_JOB/speed" "$PJ_JOB/lease.$3"; fv_error failed; return; }
    fv_ok
}
fv_load_parsers() {
    SUBS_PARSE_LIB=1
    . "$ENODIA_DIR/subs-import.sh"
    [ "$(command -v parse_link)" = parse_link ] && [ "$(command -v emit_cfg)" = emit_cfg ] || return 1
    XB_AS_LIB=1
    . "$ENODIA_DIR/xray-batch.sh"
    TMPD="$PJ_JOB"
    xb_start=$fv_birth
    fv_hy=$(bin_path hysteria)
    fv_ca=$(curl_ca_opt)
    [ -n "$fv_ca" ] || fv_ca=$(sub_ca_fallback)
}
fv_j() { printf '%s\n' "$fv_item" | "$JF" -e "$1" 2>/dev/null; }
fv_san() { san "$(fv_j "$1")"; }

# Mihomo maps are data, never runtime configs. Only scalar fields from known
# protocols reach the same emitters used for links. Detours and plugins fail closed.
fv_map() {
    p_reset
    P_PROTO=$(fv_j '@.type')
    case "$P_PROTO" in ss) P_PROTO=shadowsocks ;; hysteria2) P_PROTO=hy2 ;; vless|trojan|http) ;; *) return 2 ;; esac
    [ -z "$(fv_j '@["dialer-proxy"]')" ] && [ -z "$(fv_j '@.plugin')" ] || return 2
    case "$(fv_j '@["skip-cert-verify"]')" in ''|false|0) ;; true|1) P_INSECURE=true ;; *) return 1 ;; esac
    P_REMARK=$(fv_j '@.name')
    P_HOST=$(fv_j '@.server')
    P_PORT=$(fv_j '@.port')
    P_SEC=none; P_TYPE=tcp
    case "$P_PROTO" in
        shadowsocks) P_METHOD=$(fv_san '@.cipher'); P_PASS=$(fv_san '@.password') ;;
        http) P_USER=$(fv_san '@.username'); P_PASS=$(fv_san '@.password') ;;
        trojan|hy2) P_PASS=$(fv_san '@.password'); P_SEC=tls; P_TYPE=$(fv_san '@.network') ;;
        vless)
            P_UUID=$(fv_san '@.uuid')
            P_ENC=$(fv_san '@.encryption')
            P_FLOW=$(fv_san '@.flow')
            P_TYPE=$(fv_san '@.network')
            P_PBK=$(fv_san '@["reality-opts"]["public-key"]')
            P_SID=$(fv_san '@["reality-opts"]["short-id"]')
            [ -z "$P_PBK" ] || P_SEC=reality ;;
    esac
    [ "$P_PROTO" != shadowsocks ] || return 0
    [ "$P_SEC" != none ] || [ "$(fv_j '@.tls')" != true ] || P_SEC=tls
    P_SNI=$(fv_san '@.servername')
    [ -n "$P_SNI" ] || P_SNI=$(fv_san '@.sni')
    P_FP=$(fv_san '@["client-fingerprint"]')
    P_ALPN=$(fv_j '@.alpn[*]' | awk '/^[A-Za-z0-9._\/-]+$/{printf "%s%s", sep, $0; sep=","}')
    case "$P_TYPE" in
        xhttp)
            [ -z "$(fv_j '@["xhttp-opts"].extra')" ] || return 2
            P_PATH=$(fv_san '@["xhttp-opts"].path')
            P_HHDR=$(fv_san '@["xhttp-opts"].host')
            P_MODE=$(fv_san '@["xhttp-opts"].mode') ;;
        ws) P_PATH=$(fv_san '@["ws-opts"].path'); P_HHDR=$(fv_san '@["ws-opts"].headers.Host') ;;
        grpc) P_SVC=$(fv_san '@["grpc-opts"]["grpc-service-name"]') ;;
    esac
    if [ "$P_PROTO" = hy2 ]; then
        P_OBFS=$(fv_san '@.obfs')
        P_OBFSPASS=$(fv_san '@["obfs-password"]')
    fi
}
fv_link() {
    fv_uri=$fv_item fv_head=${fv_item%%#*}
    fv_query=
    case "$fv_head" in *\?*) fv_query=${fv_head#*\?} ;; esac
    case "$fv_head" in
        http://*\?*|https://*\?*)
            if printf '%s\n' "$fv_query" | grep -Eq '^(insecure|allowInsecure)=(true|false|1|0)(&(insecure|allowInsecure)=(true|false|1|0))*$'; then
                fv_uri=${fv_head%%\?*}${fv_item#"$fv_head"}
            fi ;;
    esac
    case "$fv_item" in
        hy2://*|hysteria2://*) parse_hy2 "${fv_item#*://}" ;;
        ss://*\?*) return 2 ;; # A SIP002 plugin cannot be silently ignored.
        ss://*|vless://*|trojan://*|http://*|https://*) parse_link "$fv_uri" ;;
        *://*) return 2 ;;
        *) return 1 ;;
    esac || return "$?"
    case "&$fv_query&" in *'&insecure=true&'*|*'&insecure=1&'*|*'&allowInsecure=true&'*|*'&allowInsecure=1&'*) P_INSECURE=true ;; esac
}
fv_pin() {
    case "$1" in
        *[!A-Za-z0-9.-]*|''|.|..) return 1 ;;
    esac
    [ "${#1}" -le 200 ] || return 1
    if IFS= read -r fv_cached 2>/dev/null < "$TMPD/pin.$1"; then
        [ -n "$fv_cached" ] && printf '%s\n' "$fv_cached"
    else
        fv_cached=$(sub_pin_ipv4 "$1") || fv_cached=
        printf '%s\n' "$fv_cached" > "$TMPD/pin.$1"
        [ -n "$fv_cached" ] && printf '%s\n' "$fv_cached"
    fi
}
fv_profile() {
    [ "${#fv_item}" -le 4096 ] || return 1
    case "$fv_item" in '{'*) fv_map || return "$?" ;; *) fv_link || return "$?" ;; esac
    case "$P_PROTO" in
        hy2) [ -x "$fv_hy" ] || return 2
             case "$P_OBFS" in ''|salamander) ;; *) return 2 ;; esac
             [ -n "$P_PASS" ] || return 1 ;;
        shadowsocks) [ -n "$P_METHOD" ] && [ -n "$P_PASS" ] || return 1 ;;
        vless) [ -n "$P_UUID" ] || return 1 ;;
        trojan) [ -n "$P_PASS" ] || return 1 ;;
        http) ;;
        *) return 2 ;;
    esac
    [ -z "$P_FM$P_EXTRA" ] || return 2
    P_TYPE=${P_TYPE:-tcp}
    P_SEC=${P_SEC:-none}
    case "$P_TYPE:$P_SEC" in
        :none|:tls|:reality|tcp:none|tcp:tls|tcp:reality|raw:none|raw:tls|raw:reality|\
        ws:none|ws:tls|grpc:none|grpc:tls|grpc:reality|xhttp:none|xhttp:tls|xhttp:reality|\
        splithttp:none|splithttp:tls|splithttp:reality|httpupgrade:none|httpupgrade:tls|udp:tls) ;;
        *) return 2 ;;
    esac
    case "$P_PORT" in ''|0*|*[!0-9]*) return 1 ;; esac
    [ "${#P_PORT}" -le 5 ] && is_port "$P_PORT" || return 1
    fv_ip=$(fv_pin "$P_HOST") || return 1
    [ "$P_SEC" = none ] || [ -n "$P_SNI" ] || P_SNI=$P_HOST
    case "$P_TYPE" in ws|httpupgrade) [ -n "$P_HHDR" ] || P_HHDR=$P_HOST ;; esac
    P_HOST=$fv_ip
    fv_name=$(printf '%s' "$P_REMARK" | LC_ALL=C tr -d '\000-\037\177' | head -c 200 | jtrim)
    [ -n "$fv_name" ] || fv_name="$P_PROTO $P_HOST"
    case "$P_PROTO" in
        hy2) fv_kind=hy2; fv_emitter=emit_hy2 ;;
        *) fv_kind=xray; fv_emitter=emit_cfg ;;
    esac
    fv_mark=${P_INSECURE:-false}
    [ "$fv_mark:$fv_kind:$P_SEC" != true:xray:tls ] || fv_mark=pin
    lbl_commit_out "$TMPD/next" "$fv_emitter" || return 1
    # The canonical emitter has no label. Hash the entire emitted config,
    # including transport details, to coalesce only equivalent probes.
    fv_key=$(lbl_sha256 < "$TMPD/next") || return 1
    [ -n "$fv_key" ] || return 1
    [ ! -f "$TMPD/key.$fv_key.$fv_mark" ] || return 3
    : > "$TMPD/key.$fv_key.$fv_mark"
    mv "$TMPD/next" "$PJ_JOB/cfg.$fv_n" || return 1
    fv_name64=$(printf '%s' "$fv_name" | base64 | tr -d '\r\n')
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$fv_kind" "$fv_ip" "$P_PROTO" "$fv_name" "$fv_key" "$fv_name64" "$fv_mark" "$P_PORT" "$P_SNI" "$P_ALPN" > "$PJ_JOB/meta.$fv_n"
}

fv_wan() {
    fv_dev=$(wan_iface)
    case "$fv_dev" in ''|*[!A-Za-z0-9_.-]*) return 1 ;; esac
    fv_src=$(ip -4 addr show dev "$fv_dev" 2>/dev/null | awk '$1=="inet" && /scope global/ {sub(/\/.*/,"",$2); print $2; exit}')
    [ -n "$fv_src" ] || return 1
    fv_control_ip=$(fv_pin "$FV_CONTROL")
}
fv_rule() (
    if [ "$1" = add ]; then
        # Publish this PID before checking the guard, then keep it through exec.
        read -r fv_ap fv_unused < /proc/self/stat || exit 1
        fv_at=$(proc_start_id "$fv_ap") && [ -n "$fv_at" ] || exit 1
        printf '%s %s\n' "$fv_ap" "$fv_at" > "$xb_work/route-add" || exit 1
        proc_ref_alive "$fv_gp" "$fv_gt" || exit 1
    fi
    exec ip -4 rule "$1" from "$2/32" to "$3/32" iif lo lookup main pref "$FV_PREF" 2>/dev/null
)
# Print only exact claimed rules, with the two addresses normalized.
fv_rule_matches() {
    awk -v pref="$FV_PREF:" '
        FNR==NR {wanted[$1,$2]=1; next}
        NF==9 && $1==pref && $2=="from" && $4=="to" && $6=="iif" && $7=="lo" && $8=="lookup" && ($9=="main" || $9=="254") {
            sub(/\/32$/,"",$3); sub(/\/32$/,"",$5)
            if (($3,$5) in wanted) print $3, $5
        }' "$1" -
}
fv_route_cleanup() (
    fv_cert_stop "$1"
    if read -r fv_hp fv_ht 2>/dev/null < "$1/hy-pid" && proc_ref_alive "$fv_hp" "$fv_ht"; then
        kill "$fv_hp" 2>/dev/null
    fi
    [ -s "$1/claims" ] || exit 0
    if read -r fv_ap fv_at 2>/dev/null < "$1/route-add" && proc_ref_alive "$fv_ap" "$fv_at"; then exit 1; fi
    fv_rules=$(ip -4 rule show 2>/dev/null) || exit 1
    fv_matches=$(printf '%s\n' "$fv_rules" | fv_rule_matches "$1/claims") || exit 1
    printf '%s\n' "$fv_matches" | while read -r fv_from fv_to; do
        [ -z "$fv_to" ] || fv_rule del "$fv_from" "$fv_to" || :
    done
    fv_rules=$(ip -4 rule show 2>/dev/null) || exit 1
    fv_matches=$(printf '%s\n' "$fv_rules" | fv_rule_matches "$1/claims") || exit 1
    [ -z "$fv_matches" ] && rm -f "$1/claims"
)
fv_cert_stop() {
    command : > "$1/cert-stop" || :
    for fv_ref in "$1"/cert-pid.*; do
        if [ -f "$fv_ref" ] && read -r fv_cp fv_ct < "$fv_ref" && proc_ref_alive "$fv_cp" "$fv_ct"; then
            kill -KILL "$fv_cp" 2>/dev/null || :
        fi
    done
}
fv_cert_deadline() (
    # A separate fuse also covers simultaneous loss of the search and route guard.
    while [ ! -f "$xb_work/cert-stop" ] && [ "$(uptime_s)" -lt "$fv_cert_until" ]; do daemon_step; done
    fv_cert_stop "$xb_work"
    # The locked reaper, in its own shell: a late delete here took the control rule of a search started meanwhile.
    proc_ref_alive "$$" "$fv_birth" || sh "$ENODIA_DIR/free-vless.sh" reap
)
fv_cert_read() (
    # Register before checking the guard, then keep the same PID through exec.
    read -r fv_cp fv_unused < /proc/self/stat || exit 1
    fv_ct=$(proc_start_id "$fv_cp") && [ -n "$fv_ct" ] || exit 1
    printf '%s %s\n' "$fv_cp" "$fv_ct" > "$xb_work/cert-pid.$1" || exit 1
    read -r fv_gp fv_gt < "$xb_work/route-owner" &&
        proc_ref_alive "$fv_gp" "$fv_gt" && proc_ref_alive "$$" "$fv_birth" &&
        [ ! -f "$xb_work/cert-stop" ] && [ ! -f "$PJ_JOB/stop" ] || exit 1
    set -- -bind "$fv_src:0" -connect "$fv_mip:$fv_mport"
    case "$fv_msni" in *[!0-9.]*) set -- "$@" -servername "$fv_msni" ;; esac
    [ -z "$fv_malpn" ] || set -- "$@" -alpn "$fv_malpn"
    ulimit -f 64
    exec openssl s_client "$@"
)
fv_cert_wait() {
    while [ "$#" -gt 0 ] && [ ! -f "$PJ_JOB/stop" ] &&
        kill -0 "$fv_guard" 2>/dev/null && [ "$(uptime_s)" -lt "$fv_cert_until" ] && [ ! -f "$xb_work/cert-stop" ]; do
        fv_running=
        for fv_reader do
            if kill -0 "$fv_reader" 2>/dev/null; then fv_running="$fv_running $fv_reader"; fi
        done
        set -- $fv_running
        [ "$#" -eq 0 ] || daemon_step
    done
    fv_cert_stop "$xb_work"
    for fv_reader in $fv_readers; do wait "$fv_reader" 2>/dev/null || :; done
    wait "$fv_fuse" 2>/dev/null || :
}
fv_cert_pin() {
    # OpenSSL fingerprints the first PEM certificate's DER encoding.
    fv_digest=$(openssl x509 -in "$xb_work/leaf.$1" -noout -fingerprint -sha256 2>/dev/null |
        LC_ALL=C awk -F= 'tolower($1)=="sha256 fingerprint" && NF==2 {gsub(/:/,"",$2); if(length($2)==64 && $2!~/[^0-9A-Fa-f]/) print tolower($2)}')
    case "$fv_digest" in ''|*[!0-9a-f]*) return 1 ;; esac
    lbl_commit_out_as "$xb_work/pinned.$1" "$PJ_JOB/cfg.$1" awk -v pin="$fv_digest" '
        /^        "tlsSettings": \{$/ { $0=$0 " \"pinnedPeerCertSha256\": \"" pin "\","; pinned++ }
        { print } END { exit pinned!=1 }
    ' "$PJ_JOB/cfg.$1" &&
        lbl_sha256 < "$PJ_JOB/cfg.$1" > "$PJ_JOB/hash.$1"
}
fv_route_reap() {
    [ -d "$1" ] || return 0
    if read -r fv_gp fv_gt 2>/dev/null < "$1/route-owner" && proc_ref_alive "$fv_gp" "$fv_gt"; then return 1; fi
    fv_route_cleanup "$1"
}
fv_test_live() {   # A killed run leaves its lock: only a living holder counts, or the next search says «busy» until a reboot.
    [ -d "$1" ] || return 1
    lbl_lock_live "$1" xray-test && return 0
    if read -r fv_tp fv_ts 2>/dev/null < "$1/guard" && proc_ref_alive "$fv_tp" "$fv_ts"; then return 0; fi
    fv_tp=$(cat "$1/xray.pid" 2>/dev/null | tr -cd '0-9')
    [ -n "$fv_tp" ] && pid_runs "$fv_tp" xray
}
fv_work_reap() {
    [ -d "$1" ] || return 0
    pj_private "$1" && fv_route_reap "$1" && ! fv_test_live /tmp/enodia-xray-test.10818.lock || return 1
    if read -r fv_reap_pid fv_reap_ref 2>/dev/null < "$1/hy-pid" && proc_ref_alive "$fv_reap_pid" "$fv_reap_ref"; then return 1; fi
    rm -rf "$1"
}
fv_reap_idle() {
    pj_latest free && [ -d "$PJ_JOB/work" ] && ! fv_live && fv_lock || return 0
    pj_latest free && ! fv_live && fv_work_reap "$PJ_JOB/work"
}
fv_route_is_wan() {
    fv_route_line=$(ip -4 route get "$1" from "$fv_src" 2>/dev/null) || return 1 # not-wan: check one endpoint against the known uplink.
    printf '%s\n' "$fv_route_line" | awk -v ip="$1" -v dev="$fv_dev" '
        NR==1 && $1==ip {for(i=2;i<NF;i++) if($i=="dev" && $(i+1)==dev) ok=1} END{exit !ok}'
}
fv_route_guard() (
    read -r fv_gp fv_unused < /proc/self/stat || exit 1
    fv_gt=$(proc_start_id "$fv_gp") && [ -n "$fv_gt" ] || exit 1
    pj_write "$xb_work/route-owner" printf '%s %s\n' "$fv_gp" "$fv_gt" || exit 1
    trap 'fv_route_cleanup "$xb_work"' EXIT
    trap 'exit 1' HUP TERM INT PIPE
    fv_routes=$(ip -4 rule show 2>/dev/null) || exit 1
    if printf '%s\n' "$fv_routes" | grep -q "^$FV_PREF:"; then : > "$xb_work/route-busy"; exit 1; fi
    for fv_ri do
        proc_ref_alive "$$" "$fv_birth" && [ ! -f "$PJ_JOB/stop" ] || exit 1
        # Record intent before add so SIGKILL cannot leave an unknown rule.
        printf '%s %s\n' "$fv_src" "$fv_ri" >> "$xb_work/claims" || exit 1
        fv_rule add "$fv_src" "$fv_ri" || continue
        if fv_route_is_wan "$fv_ri"; then
            printf '%s %s\n' "$fv_src" "$fv_ri" >> "$xb_work/route-candidates"
        else
            fv_rule del "$fv_src" "$fv_ri"
        fi
    done
    fv_routes=$(ip -4 rule show 2>/dev/null) || exit 1
    if [ -s "$xb_work/route-candidates" ]; then
        printf '%s\n' "$fv_routes" | fv_rule_matches "$xb_work/route-candidates" | cut -d ' ' -f 2 > "$xb_work/wan-ips"
    fi
    : > "$xb_work/routed"
    daemon_step_init
    while proc_ref_alive "$$" "$fv_birth" && [ -d "$xb_work" ] && [ ! -f "$xb_work/release" ]; do daemon_step; done
)
fv_control() {
    grep -qxF "$fv_control_ip" "$xb_work/wan-ips" 2>/dev/null &&
    fv_direct=$(curl -q -4 -sS --noproxy '*' --proto '=https' --interface "$fv_src" \
        --resolve "$FV_CONTROL:443:$fv_control_ip" $fv_ca --max-time 5 \
        -o /dev/null -w '%{http_code} %{local_ip}' "https://$FV_CONTROL/generate_204" 2>/dev/null) &&
        [ "$fv_direct" = "204 $fv_src" ]
}
fv_hy_probe() {
    fv_hid=$1
    daemon_bin_memory hysteria
    GO_NO_RELAX=1
    fv_hgrant=0
    daemon_ram_room "$_dbm_need" strict "$DAEMON_RAM_RESERVE_KB" && go_admit hy2 exit free && fv_hgrant=1
    GO_NO_RELAX=0
    [ "$fv_hgrant" = 1 ] ||
        { echo mem > "$xb_work/v.$fv_hid"; return; }
    {
        cat "$PJ_JOB/cfg.$fv_hid"
        printf '  username: s%s\n  password: "%s"\n  disableUDP: true\n' "$fv_hid" "$xb_pass"
        printf 'quic:\n  sockopts:\n    bindInterface: "%s"\nlazy: true\n' "$fv_dev"
    } | sed "s/listen: 127\.0\.0\.1:10808\$/listen: 127.0.0.1:$FV_HY_PORT/" > "$xb_work/hy.yaml"
    fv_hcap=$(sh "$ENODIA_DIR/net-tune.sh" memlimit-env hy2 exit free 2>/dev/null | grep -E '^GOMEMLIMIT=[0-9]+MiB$')
    fv_speed_room || { go_release; return; }
    [ -z "$GO_LEASE" ] || GO_LAUNCHING=1
    sh -c "$(go_handoff_code)"'
        [ -f "$1" ] && . "$1"
        fv_ht=$(proc_start_id "$$") && [ -n "$fv_ht" ] || exit 1
        printf "%s %s\n" "$$" "$fv_ht" > "$3/hy-pid" || exit 1
        proc_ref_alive "$4" "$5" || exit 1
        [ -z "$7" ] || export "$7"
        exec env HYSTERIA_LOG_LEVEL=error "$6" client -c "$3/hy.yaml"
    ' enodia-go "$ENODIA_DIR/daemon-lib.sh" "${GO_RANK:-0}" "$xb_work" "$$" "$fv_birth" "$fv_hy" "$fv_hcap" </dev/null >/dev/null 2>&1 &
    fv_hp=$!
    printf '%s\n' "$fv_hp" > "$xb_work/hy.pid"
    fv_hout=dead
    if daemon_wait_port "$xb_work/hy.pid" hysteria 5 127.0.0.1 "$FV_HY_PORT" &&
        daemon_owns_tcp "$xb_work/hy.pid" 127.0.0.1 "$FV_HY_PORT" &&
        [ ! -f "$PJ_JOB/stop" ]; then
        fv_hout=$(cd "$xb_work" || exit 1
            _xb_secret=$xb_pass _xb_id=$fv_hid _xb_port=$FV_HY_PORT _xb_ca=$fv_ca
            xb_speed_owner=$$ xb_speed_birth=$fv_birth
            xb_verified) || fv_hout=dead
        daemon_owns_tcp "$xb_work/hy.pid" 127.0.0.1 "$FV_HY_PORT" || fv_hout=dead
    fi
    if read -r fv_hp fv_ht 2>/dev/null < "$xb_work/hy-pid" && proc_ref_alive "$fv_hp" "$fv_ht"; then kill "$fv_hp" 2>/dev/null; fi
    wait "$!" 2>/dev/null
    rm -f "$xb_work/hy-pid"
    go_release
    printf '%s\n' "$fv_hout" > "$xb_work/v.$fv_hid"
}
fv_meta() { IFS="$FV_TAB" read -r fv_mkind fv_mip fv_mproto fv_mname fv_mkey fv_mname64 fv_mmark fv_mport fv_msni fv_malpn < "$PJ_JOB/meta.$1"; }
fv_result_rows() {
    for fv_okr in "$PJ_JOB"/ok.*; do
        [ -f "$fv_okr" ] || continue
        fv_rid=${fv_okr##*.}
        read -r fv_ms fv_cc < "$fv_okr"
        fv_meta "$fv_rid" || continue
        case "$fv_cc" in [A-Z][A-Z]) ;; *) fv_cc= ;; esac
        if [ -z "$fv_mkey" ]; then
            fv_mkey=$(lbl_sha256 < "$PJ_JOB/cfg.$fv_rid") || continue
            fv_mname=$(printf '%s' "$fv_mname" | jtrim)
            fv_mname64=$(printf '%s' "$fv_mname" | base64 | tr -d '\r\n')
        fi
        fv_perf=
        if read -r fv_sp fv_rate fv_service 2>/dev/null < "$PJ_JOB/perf.$fv_rid"; then
            case "$fv_sp" in
                busy) fv_perf=',"speed_busy":true' ;;
                paused) fv_perf=',"speed_paused":true' ;;
                limit) fv_perf=',"speed_limited":true' ;;
                0) fv_perf=',"speed":0' ;;
                window) fv_perf=",\"speed_window\":$fv_rate${fv_service:+,\"speed_source\":\"$fv_service\"}" ;;
            esac
        fi
        case "$fv_mmark" in true|pin) fv_perf="$fv_perf,\"insecure\":true" ;; esac
        if [ -f "$PJ_JOB/hash.$fv_rid" ]; then read -r fv_mkey < "$PJ_JOB/hash.$fv_rid" || continue; fi
        printf '%s\t{"id":%s,"name_b64":"%s","country":"%s","proto":"%s","ms":%s%s\n' \
            "$fv_mkey" "$fv_rid" "$fv_mname64" "$fv_cc" "$fv_mproto" "$fv_ms" "$fv_perf"
    done
}
fv_batch_results() {
    if [ "$fv_mode" = speed ]; then
        [ ! -f "$PJ_JOB/stop" ] || return
        if [ "$fv_end" = paused ] || [ -f "$xb_work/speed-yield" ] || probe_carrier_busy; then fv_end=paused; return; fi
    fi
    for fv_idnum do
        if ! read -r fv_result fv_metric fv_country 2>/dev/null < "$xb_work/v.$fv_idnum"; then
            [ -f "$PJ_JOB/stop" ] || fv_end=direct
            continue
        fi
        if [ "$fv_result" = queue ]; then fv_end=busy; continue; fi
        if [ "$fv_mode" = speed ]; then
            case "$fv_result" in
                speed) printf 'window %s%s\n' "$fv_metric" "${fv_country:+ $fv_country}" ;;
                limit) echo limit ;;
                *) echo 0 ;;
            esac > "$PJ_JOB/perf.$fv_idnum"
            continue
        fi
        case "$fv_result" in
            ok) fv_checked=$((fv_checked+1)); fv_good=$((fv_good+1))
                printf '%s %s\n' "$fv_metric" "$fv_country" > "$PJ_JOB/ok.$fv_idnum" ;;
            dead) fv_checked=$((fv_checked+1)); rm -f "$PJ_JOB/cfg.$fv_idnum" ;;
            not_direct) fv_not_direct=$((fv_not_direct+1)); rm -f "$PJ_JOB/cfg.$fv_idnum" ;;
            single) [ -f "$PJ_JOB/stop" ] || fv_skipped=$((fv_skipped+1)); rm -f "$PJ_JOB/cfg.$fv_idnum" ;;
            mem) fv_end=memory ;;
        esac
    done
    pj_write "$PJ_JOB/rows" fv_result_rows
}
fv_speed_room() {
    [ "$fv_mode" = speed ] || return 0
    [ ! -f "$PJ_JOB/stop" ] || return 1
    [ "$fv_end" != paused ] && ! probe_carrier_busy || { fv_end=paused; return 1; }
    daemon_lease_live "$fv_speed_lease_file" 6
}
fv_batch() {
    [ "$#" -gt 0 ] && [ ! -f "$PJ_JOB/stop" ] || return 0
    if [ ! -f "$ENODIA_DIR/server-checks-lib.sh" ]; then fv_batch_probe "$@"; return; fi
    . "$ENODIA_DIR/server-checks-lib.sh" && sc_probe_take -s || { exec 6>&-; fv_end=busy; return 1; }
    fv_batch_probe "$@"
    fv_batch_rc=$?
    exec 6>&-
    return "$fv_batch_rc"
}
fv_batch_probe() {
    xb_test_mode=egress xb_test_id=10818
    [ "$fv_mode" != speed ] || { xb_test_mode=speed; xb_test_id=speed-10818; }
    daemon_ram_room "$(go_need_kb xray test "$xb_test_id")" strict "$GO_TEST_RESERVE_KB" ||
        { fv_end=memory; return 1; }
    xb_work="$PJ_JOB/work"
    mkdir "$xb_work" || { fv_end=failed; return 1; }
    fv_xids= fv_hids= fv_targets=$fv_control_ip
    for fv_idnum do
        fv_meta "$fv_idnum" || continue
        if [ "$fv_mkind" = xray ]; then
            if [ "$fv_mode:$fv_mmark" != search:pin ] && ! xp_batch_outbound "$fv_idnum" "$xb_work/ip.$fv_idnum" "$fv_dev" "$fv_src" \
                < "$PJ_JOB/cfg.$fv_idnum" > "$xb_work/ob.$fv_idnum"; then
                echo single > "$xb_work/v.$fv_idnum"
                continue
            fi
            fv_xids="$fv_xids $fv_idnum"
        else
            fv_hids="$fv_hids $fv_idnum"
        fi
        case " $fv_targets " in *" $fv_mip "*) ;; *) fv_targets="$fv_targets $fv_mip" ;; esac
    done
    xb_pass=$(tr -d '-' < /proc/sys/kernel/random/uuid)
    [ "${#xb_pass}" = 32 ] || { rm -rf "$xb_work"; fv_end=failed; return 1; }
    printf '%s\n' "$xb_pass" > "$xb_work/pass"
    printf '%s\n' "$fv_ca" > "$xb_work/ca"
    : > "$xb_work/free"
    [ "$fv_mode" != speed ] || : > "$xb_work/speed"
    fv_route_guard $fv_targets </dev/null >/dev/null 2>&1 &
    fv_guard=$!
    fv_wait=0
    daemon_step_init
    while [ ! -f "$xb_work/routed" ] && kill -0 "$fv_guard" 2>/dev/null && [ "$fv_wait" -lt "$((5*DAEMON_STEP_Q))" ]; do
        [ ! -f "$PJ_JOB/stop" ] || break
        daemon_step
        fv_wait=$((fv_wait+1))
    done
    if [ -f "$xb_work/routed" ] && { [ "$fv_control_ok" = 1 ] || fv_control; }; then
        fv_control_ok=1
        fv_direct_xids= fv_cert_ids= fv_readers= fv_fuse=
        for fv_idnum in $fv_xids; do
            fv_meta "$fv_idnum" || continue
            if ! grep -qxF "$fv_mip" "$xb_work/wan-ips" 2>/dev/null; then
                echo not_direct > "$xb_work/v.$fv_idnum"
            elif [ "$fv_mode:$fv_mmark" = search:pin ]; then
                if [ -z "$fv_cert_bind" ]; then
                    fv_cert_bind=no
                    openssl s_client -help 2>&1 | grep -qE '^[[:space:]]+-bind[[:space:]]' && fv_cert_bind=yes
                fi
                if [ "$fv_cert_bind" = yes ]; then
                    if [ -z "$fv_fuse" ]; then
                        fv_cert_until=$(($(uptime_s)+2))
                        fv_cert_deadline </dev/null >/dev/null 2>&1 &
                        fv_fuse=$!
                    fi
                    fv_cert_read "$fv_idnum" </dev/null > "$xb_work/leaf.$fv_idnum" 2>/dev/null &
                    fv_readers="$fv_readers $!"
                    fv_cert_ids="$fv_cert_ids $fv_idnum"
                else
                    echo not_direct > "$xb_work/v.$fv_idnum"
                fi
            else
                fv_direct_xids="$fv_direct_xids $fv_idnum"
            fi
        done
        if [ -n "$fv_readers" ]; then
            fv_cert_wait $fv_readers
            for fv_idnum in $fv_cert_ids; do
                [ ! -f "$PJ_JOB/stop" ] && kill -0 "$fv_guard" 2>/dev/null || break
                if fv_cert_pin "$fv_idnum" && xp_batch_outbound "$fv_idnum" "$xb_work/ip.$fv_idnum" "$fv_dev" "$fv_src" \
                    < "$PJ_JOB/cfg.$fv_idnum" > "$xb_work/ob.$fv_idnum"; then
                    fv_direct_xids="$fv_direct_xids $fv_idnum"
                else
                    echo dead > "$xb_work/v.$fv_idnum"
                fi
            done
        fi
        if ! kill -0 "$fv_guard" 2>/dev/null; then fv_end=direct; fv_direct_xids= fv_hids=; fi
        XT_ADMIT_MAX=4; export XT_ADMIT_MAX
        fv_speed_room && xb_part $fv_direct_xids
        for fv_idnum in $fv_hids; do
            [ ! -f "$PJ_JOB/stop" ] && fv_speed_room || break
            fv_meta "$fv_idnum" || continue
            if grep -qxF "$fv_mip" "$xb_work/wan-ips" 2>/dev/null; then
                fv_hy_probe "$fv_idnum"
            else
                echo not_direct > "$xb_work/v.$fv_idnum"
            fi
        done
        fv_batch_results "$@"
    elif [ -f "$xb_work/route-busy" ]; then
        fv_end=busy
    elif [ -f "$xb_work/routed" ]; then
        fv_end=direct
    else
        fv_end=failed
    fi
    : > "$xb_work/release"
    wait "$fv_guard" 2>/dev/null
    if fv_route_reap "$xb_work"; then rm -rf "$xb_work"; else fv_end=${fv_end:-busy}; fi
    [ -z "$fv_end" ]
}
fv_read_items() {
    fv_pending= fv_size=0
    while IFS= read -r fv_item || [ -n "$fv_item" ]; do
        [ ! -f "$PJ_JOB/stop" ] && [ -z "$fv_end" ] || return 0
        [ "$fv_n" -lt "$FV_MAX_NODES" ] || { fv_cut=1; break; }
        fv_n=$((fv_n+1))
        P_PROTO=
        if fv_profile; then
            fv_pending="$fv_pending $fv_n"
            fv_size=$((fv_size+1))
        else
            case "$?" in
                2) fv_unsupported=$((fv_unsupported+1))
                   case "${P_PROTO:-${fv_item%%://*}}" in
                       hysteria) fv_h1=$((fv_h1+1)) ;;
                       anytls) fv_any=$((fv_any+1)) ;;
                   esac ;;
                3) fv_duplicate=$((fv_duplicate+1)) ;;
                *) fv_skipped=$((fv_skipped+1)) ;;
            esac
        fi
        if [ "$fv_size" -ge "$FV_BATCH" ]; then
            fv_batch $fv_pending || return 0
            fv_state running
            fv_pending= fv_size=0
        fi
    done < "$PJ_JOB/items"
    fv_batch $fv_pending || return 0
    fv_state running
}
fv_download() {
    fv_fetch_rc=0
    sub_get_prefix "$1" "$PJ_JOB/feed" "$fv_remaining" || fv_fetch_rc=$?
    case "$fv_fetch_rc" in
        0) fv_remaining=$((fv_remaining-$(wc -c < "$PJ_JOB/feed"))) ;;
        2) fv_cut=1; fv_remaining=0 ;;
        *) return 1 ;;
    esac
}
fv_json_items() { "$JF" -i "$PJ_JOB/feed" -e '@.proxies[*]' > "$PJ_JOB/items" 2>/dev/null; }
fv_publish_date() {
    # grep validates a line. Reject a multi-line value before looking for a date.
    case "$1" in *"$LBL_NL"*) return 0 ;; esac
    if printf '%s\n' "$1" | grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(Z|[+-][0-9]{2}:[0-9]{2})$'; then
        pj_write "$PJ_JOB/updated" printf '%s\n' "$1"
    fi
}
# Only complete objects from a truncated top-level proxies array are parsed.
# The standard JSON decoder still validates each emitted object and its fields.
fv_json_prefix() {
    LC_ALL=C awk '
        {
            line=$0 "\n"
            for(i=1;i<=length(line);i++) {
                c=substr(line,i,1)
                if(item && length(obj)<=4096) obj=obj c
                if(quoted) {
                    if(escaped) escaped=0
                    else if(c=="\\") escaped=1
                    else if(c=="\"") {
                        quoted=0
                        key=(depth==1 && word=="proxies")
                    } else if(depth==1 && length(word)<=7) word=word c
                    continue
                }
                if(c ~ /[ \t\r\n]/) continue
                if(c=="\"") {quoted=1; word=""; continue}
                if(c=="[" && depth==1 && key) array=1
                if(c=="{" || c=="[") {
                    if(array && depth==2 && c=="{") {item=1; obj="{"}
                    depth++
                } else if(c=="}" || c=="]") {
                    depth--
                    if(item && depth==2) {
                        if(length(obj)<=4096) {gsub(/\n/," ",obj); print obj}
                        item=0; obj=""
                    }
                    if(array && depth<2) exit
                }
                if(c!=":") key=0
            }
        }' "$PJ_JOB/feed" > "$PJ_JOB/items"
}
fv_load_list() {
    fv_remaining=$FV_LIMIT
    [ ! -f "$PJ_JOB/stop" ] || return 0
    fv_download "$fv_url" || {
        [ -n "$fv_mirror" ] || return 1
        fv_url=$fv_mirror
        fv_download "$fv_url" || return 1
    }
    fv_pages=$("$JF" -i "$PJ_JOB/feed" -e '@.files[*]' 2>/dev/null)
    if [ -n "$fv_pages" ]; then
        [ "$fv_fetch_rc" = 0 ] || return 1
        [ "$("$JF" -i "$PJ_JOB/feed" -e '@.nova_list_pages.version' 2>/dev/null)" = 1 ] || return 1
        fv_snapshot=$("$JF" -i "$PJ_JOB/feed" -e '@.nova_list_pages.checked_at' 2>/dev/null) || return 1
        fv_total=$("$JF" -i "$PJ_JOB/feed" -e '@.nova_list_pages.count' 2>/dev/null)
        case "$fv_total" in ''|0*|*[!0-9]*) return 1 ;; esac
        [ "${#fv_total}" -le 6 ] || return 1
        set -f; set -- $fv_pages; set +f
        [ "$#" -le 100 ] || return 1
        fv_page_count=$#
        [ "$("$JF" -i "$PJ_JOB/feed" -e '@.nova_list_pages.pages' 2>/dev/null)" = "$fv_page_count" ] || return 1
        fv_nums=''; fv_index=0
        for fv_page do
            fv_index=$((fv_index+1))
            [ "$fv_page" = "$(printf 'page-%03d.json' "$fv_index")" ] || return 1
            fv_nums="$fv_nums $fv_page"
        done
        fv_publish_date "$fv_snapshot"
        fv_state running
        fv_index=0
        for fv_page in $fv_nums; do
            [ ! -f "$PJ_JOB/stop" ] && [ -z "$fv_end" ] || return 0
            [ "$fv_remaining" -gt 0 ] || { fv_cut=1; break; }
            fv_index=$((fv_index+1))
            fv_download "${fv_url%/*}/$fv_page" || return 1
            if [ "$fv_fetch_rc" = 0 ]; then
                [ "$("$JF" -i "$PJ_JOB/feed" -e '@.nova_list.checked_at' 2>/dev/null)" = "$fv_snapshot" ] &&
                [ "$("$JF" -i "$PJ_JOB/feed" -e '@.nova_list.page' 2>/dev/null)" = "$fv_index" ] &&
                [ "$("$JF" -i "$PJ_JOB/feed" -e '@.nova_list.pages' 2>/dev/null)" = "$fv_page_count" ] &&
                [ "$("$JF" -i "$PJ_JOB/feed" -e '@.nova_list.complete' 2>/dev/null)" = true ] &&
                fv_json_items || return 1
            else
                fv_json_prefix
            fi
            fv_read_items
            [ "$fv_n" -lt "$FV_MAX_NODES" ] || { [ "$fv_n" -ge "$fv_total" ] || fv_cut=1; break; }
        done
        [ "$fv_cut" = 1 ] || [ -n "$fv_end" ] || [ "$fv_n" = "$fv_total" ]
    else
        [ "$fv_format" != nova ] || return 1
        fv_first=$(head -c 512 "$PJ_JOB/feed" | tr -d ' \t\r\n' | cut -c1)
        if [ "$fv_first" = '{' ]; then
            if [ "$fv_fetch_rc" = 0 ]; then
                fv_json_items || return 1
                fv_publish_date "$("$JF" -i "$PJ_JOB/feed" -e '@.nova_list.checked_at' 2>/dev/null)"
            else
                fv_json_prefix
            fi
        else
            {
                if [ "$fv_cut" = 1 ]; then sed '$d' "$PJ_JOB/feed"; else cat "$PJ_JOB/feed"; fi
            } | awk '{sub(/\r$/,""); if ($0 ~ /^[[:space:]]*#/ || $0 ~ /^[[:space:]]*$/) next; print}' > "$PJ_JOB/items"
        fi
        fv_total=$(wc -l < "$PJ_JOB/items" | tr -d ' ')
        fv_state running
        fv_read_items
    fi
}
fv_worker_exit() {
    [ -z "${fv_sid_attempt:-}" ] || rm -f "$PJ_JOB/lease.$fv_sid_attempt"
    rm -f "$PJ_JOB/input" "$PJ_JOB/speed" "$PJ_JOB/"pin.* "$PJ_JOB/"key.* \
        "$PJ_JOB/items" "$PJ_JOB/feed" "$PJ_JOB/feed.status" "$PJ_JOB/next" "$PJ_JOB/b64.in"
}
fv_worker() {
    fv_current "$1" || exit 1
    fv_birth=$(proc_start_id "$$") && [ -n "$fv_birth" ] || exit 1
    pj_write "$PJ_JOB/owner" printf '%s %s\n' "$$" "$fv_birth" || exit 1
    trap fv_worker_exit EXIT
    trap 'exit 1' HUP INT TERM PIPE
    fv_mode=$2
    fv_load_parsers || exit 1
    fv_n=0 fv_total=0 fv_checked=0 fv_good=0 fv_unsupported=0 fv_skipped=0 fv_duplicate=0 fv_cut=0 fv_h1=0 fv_any=0
    fv_end= fv_control_ok=0 fv_not_direct=0 fv_cert_bind=
    if [ "$fv_mode" = speed ]; then
        read -r fv_sid fv_sid_attempt fv_sid_rest < "$PJ_JOB/speed" && fv_id "$fv_sid" && probe_speed_key "$fv_sid_attempt" || exit 1
        fv_speed_lease_file=$PJ_JOB/lease.$fv_sid_attempt
        DAEMON_WAIT_CHECK=fv_speed_room
        rm -f "$PJ_JOB/perf.$fv_sid"
        fv_speed_room && fv_wan && fv_batch "$fv_sid" || :
        if [ ! -s "$PJ_JOB/perf.$fv_sid" ]; then
            [ ! -f "$PJ_JOB/stop" ] || return
            case "$fv_end" in busy|paused) fv_speed_result=$fv_end ;; *) fv_speed_result=0 ;; esac
            printf '%s\n' "$fv_speed_result" > "$PJ_JOB/perf.$fv_sid"
            pj_write "$PJ_JOB/rows" fv_result_rows
        fi
        return
    fi
    { IFS= read -r fv_source; IFS= read -r fv_url; } < "$PJ_JOB/input" || exit 1
    rm -f "$PJ_JOB/input"
    fv_mirror= fv_format=auto
    if [ "$fv_source" != own ]; then
        IFS='|' read -r fv_source fv_pub fv_url fv_mirror fv_format <<EOF
$(fv_source_row "$fv_source")
EOF
    fi
    daemon_ram_room 4096 strict "$DAEMON_RAM_RESERVE_KB" || { fv_state memory; return; }
    [ ! -f "$PJ_JOB/stop" ] || { fv_state stopped; return; }
    fv_wan || { fv_state direct; return; }
    fv_load_list || fv_end=${fv_end:-source}
    if [ -f "$PJ_JOB/stop" ]; then fv_end=stopped; fi
    fv_state "${fv_end:-done}"
}

# The file name is a Latin slug with a digest; the person picked «🇩🇪 SS_#7975» and must find that on «Серверы». The servers are already
# saved, so a failed label is no failed save. The name is a stranger's: general punctuation (it holds the direction marks) goes.
fv_save_names() {
    [ -f "$ENODIA_DIR/cfg-names.sh" ] || return 0
    fv_marks=$(printf '\342[\200\201][\200-\277]')
    while IFS="$FV_TAB" read -r fv_sid fv_name fv_hash; do
        fv_meta "$fv_sid" && read -r fv_unused fv_cc < "$PJ_JOB/ok.$fv_sid" || continue
        fv_label=$(printf '%s' "$fv_mname" | LC_ALL=C sed "s/$fv_marks/ /g")
        [ -n "$fv_label" ] || continue
        case "$fv_label" in $(printf '\360\237\207')*) fv_cc= ;; esac   # the list already put a flag there
        case "$fv_cc" in
            [A-Z][A-Z]) fv_flag=$(printf '%s' "$fv_cc" | awk '{ a="ABCDEFGHIJKLMNOPQRSTUVWXYZ"
                for (i=1; i<=2; i++) printf "\\360\\237\\207\\%o", 165+index(a, substr($0,i,1)) }')
                fv_label="$(printf "$fv_flag") $fv_label" ;;
        esac
        fv_name=${fv_name#*/}
        printf '%s/%s\t%s\n' "$fv_mkind" "${fv_name%.*}" "$fv_label"
    done < "$PJ_JOB/save.plan" > "$PJ_JOB/save.names" &&
        sh "$ENODIA_DIR/cfg-names.sh" merge "$PJ_JOB/save.names" >/dev/null 2>&1
}
fv_save_exit() {
    lbl_free_save_reap
    cfg_row_unlock "$$"
    rm -f "$PJ_JOB/save.plan"
    daemon_admit_drop "$FV_LOCK" "$fv_lock_ref"
}
fv_save() {
    fv_lock || { fv_error busy; return; }
    fv_current "$1" || { fv_error stale; return; }
    fv_live && { fv_error busy; return; }
    cfg_row_edit_lock "$$" || { fv_error busy; return; }
    trap fv_save_exit EXIT
    lbl_free_save_reap || { fv_error failed; return; }
    case "$2" in *[!0-9,]*|'') fv_error stale; return ;; esac
    fv_ids=$(printf '%s\n' "$2" | tr ',' '\n' | sort -nu)
    set -- $fv_ids
    [ "$#" -gt 0 ] && [ "$#" -le "$FV_MAX_NODES" ] || { fv_error stale; return; }
    fv_xneed=0 fv_hneed=0
    for fv_sid do
        fv_id "$fv_sid" && [ -f "$PJ_JOB/ok.$fv_sid" ] && [ -s "$PJ_JOB/cfg.$fv_sid" ] && fv_meta "$fv_sid" ||
            { fv_error stale; return; }
        fv_kb=$((($(wc -c < "$PJ_JOB/cfg.$fv_sid")+1023)/1024 + 8))
        case "$fv_mkind" in
            xray) fv_xneed=$((fv_xneed+fv_kb)) ;;
            hy2) fv_hneed=$((fv_hneed+fv_kb)) ;;
            *) fv_error failed; return ;;
        esac
    done
    # Reserve a filesystem block plus metadata per file. Check the entire
    # choice against each backing store before creating the first flash file.
    fv_xfs= fv_hfs= fv_xspace=0 fv_hspace=0
    for fv_kind in xray hy2; do
        case "$fv_kind" in xray) [ "$fv_xneed" -gt 0 ] || continue ;; hy2) [ "$fv_hneed" -gt 0 ] || continue ;; esac
        fv_dir="$ENODIA_STATE/$fv_kind-configs"
        [ -d "$fv_dir" ] || fv_dir=$ENODIA_STATE
        fv_fs=$(df -Pk "$fv_dir" 2>/dev/null | awk 'NR==2 && $4~/^[0-9]+$/{print $1, $4}')
        [ -n "$fv_fs" ] || { fv_error space; return; }
        case "$fv_kind" in
            xray) fv_xfs=${fv_fs% *}; fv_xspace=${fv_fs##* } ;;
            hy2) fv_hfs=${fv_fs% *}; fv_hspace=${fv_fs##* } ;;
        esac
    done
    if [ -n "$fv_xfs" ] && [ "$fv_xfs" = "$fv_hfs" ]; then
        [ "$fv_xspace" -ge "$((fv_xneed+fv_hneed+1024))" ] || { fv_error space; return; }
    else
        { [ "$fv_xneed" = 0 ] || [ "$fv_xspace" -ge "$((fv_xneed+1024))" ]; } &&
        { [ "$fv_hneed" = 0 ] || [ "$fv_hspace" -ge "$((fv_hneed+1024))" ]; } ||
            { fv_error space; return; }
    fi
    : > "$PJ_JOB/save.plan" || { fv_error failed; return; }
    for fv_sid do
        fv_meta "$fv_sid" || { fv_error stale; return; }
        case "$fv_mkind" in xray) fv_ext=json ;; hy2) fv_ext=yaml ;; *) fv_error failed; return ;; esac
        read -r fv_unused fv_cc < "$PJ_JOB/ok.$fv_sid"
        fv_stem=$(printf '%s' "$fv_mname" | LC_ALL=C sed 's/[^A-Za-z0-9._-][^A-Za-z0-9._-]*/-/g; s/^[.-]*//; s/[.-]*$//' | cut -c1-36)
        [ -n "$fv_stem" ] || fv_stem="${fv_cc:-${fv_mproto}}"
        fv_hash=$(lbl_sha256 < "$PJ_JOB/cfg.$fv_sid") || { fv_error failed; return; }
        fv_name="$fv_mkind-configs/Free-$fv_stem-$(printf '%.12s' "$fv_hash").$fv_ext"
        lbl_free_save_paths "$fv_sid" "$fv_name" || { fv_error failed; return; }
        if [ -f "$LBL_FREE_FINAL" ] && [ ! -L "$LBL_FREE_FINAL" ] && cmp -s "$PJ_JOB/cfg.$fv_sid" "$LBL_FREE_FINAL"; then continue; fi
        [ ! -e "$LBL_FREE_FINAL" ] && [ ! -L "$LBL_FREE_FINAL" ] &&
        [ ! -e "$LBL_FREE_STAGE" ] && [ ! -L "$LBL_FREE_STAGE" ] &&
            printf '%s\t%s\t%s\n' "$fv_sid" "$fv_name" "$fv_hash" >> "$PJ_JOB/save.plan" || { fv_error failed; return; }
    done
    if [ -s "$PJ_JOB/save.plan" ]; then
        fv_plan="$ENODIA_STATE/.free-save"
        awk -F "$FV_TAB" 'seen[$2]++ {exit 1}' "$PJ_JOB/save.plan" &&
            lbl_durable "$fv_plan" 600 cat "$PJ_JOB/save.plan" || { fv_error failed; return; }
        while IFS="$FV_TAB" read -r fv_sid fv_name fv_hash; do
            lbl_free_save_paths "$fv_sid" "$fv_name" && mkdir -p "${LBL_FREE_STAGE%/*}" &&
                (set -C; cat "$PJ_JOB/cfg.$fv_sid" > "$LBL_FREE_STAGE") &&
                cmp -s "$PJ_JOB/cfg.$fv_sid" "$LBL_FREE_STAGE" || { fv_error failed; return; }
        done < "$fv_plan"
        sync && mv "$fv_plan" "$fv_plan.publish" && sync || { fv_error failed; return; }
        while IFS="$FV_TAB" read -r fv_sid fv_name fv_hash; do
            lbl_free_save_paths "$fv_sid" "$fv_name" && [ ! -e "$LBL_FREE_FINAL" ] && [ ! -L "$LBL_FREE_FINAL" ] &&
                mv "$LBL_FREE_STAGE" "$LBL_FREE_FINAL" || { fv_error failed; return; }
        done < "$fv_plan.publish"
        sync && rm -f "$fv_plan.publish" && sync || { fv_error failed; return; }
        fv_save_names || :
    fi
    rm -f "$PJ_JOB/saved"
    fv_ok
}

case "$1" in
    reap) fv_reap_idle ;;
    status) fv_status "${2:-}" "${3:-}" ;;
    start) fv_start "$2" "$3" ;;
    stop) fv_stop "$2" "$3" ;;
    speed) fv_speed_start "$2" "$3" "$4" ;;
    save) fv_save "$2" "$3" ;;
    worker) fv_worker "$2" "$3" ;;
    *) exit 1 ;;
esac
