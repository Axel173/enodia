#!/bin/sh
# Sourced only by dns-fwd.sh. RAM map columns: port, key, health, misses,
# restart deadline, last custom anchor, listener path.
# A pidfile is a hint, never permission to signal a different listener.
DF_MAP=/tmp/.enodia-dns-fwd.ports
DF_FW=/tmp/.enodia-dns-fwd.rules
DF_ACTIVE=/tmp/.enodia-dns-fwd.active
DF_DESYNC=/tmp/.enodia-dns-fwd.desync
DF_DIRECT=
DF_DIRECT_PORT=
DF_DNSQ=
DF_SCAN_INPUT=

df_direct_relevant() {
    [ -s "$DF_DESYNC" ] && { [ -f "$ENODIA_STATE/.zapret-on" ] ||
        slot_admitted '' zapret || slot_admitted '' byedpi; }
}
df_direct_status() {
    [ "$DF_INACTIVE" = 0 ] || return 0
    if [ -s "$ENODIA_STATE/.desync-ips" ]; then printf '"desyncDevice":true,'; fi
    df_direct_relevant || [ -s "$ENODIA_STATE/.desync-ips" ] || return 0
    if ! command -v doh_want >/dev/null 2>&1 || ! doh_want; then
        printf '"desync":"plain:53",'
    elif [ -s "$DF_DESYNC" ] && grep -qx '!limit' "$DF_DESYNC"; then
        printf '"desync":"limit",'
    else
        _dfs_listener=$(awk -F '\t' '$2 ~ /^desync[|]/ {print $1, $3; exit}' "$DF_TMP/ports")
        [ -n "$_dfs_listener" ] || return 0
        if grep -qsF "/127.0.0.1#${_dfs_listener% *}" "$DF_CONF"; then
            [ "${_dfs_listener#* }" = down ] || printf '"desync":"direct",'
        elif [ "${_dfs_listener#* }" = down ]; then
            printf '"desync":"down",'
        fi
    fi
}

# Only name-based rules can select a resolver in the shared dnsmasq.
# ENODIA_ZAPRET accepts before mark-core. Other slots win in admitted
# order, even when the competing set came from a parent suffix.
# In its awk program:
# - Feed the existing conflict scanner its normal seven columns.
df_destinations() {
    slot_rows_v admitted || return 1
    # A missing default can move a mark to another exit or the main VPN.
    # Snapshot the rule order once, never ask the kernel per suffix.
    _dd_paths=
    case "$SLOT_ROWS" in *"$DF_TAB"byedpi"$DF_TAB"*)
        if [ -f "$ENODIA_DIR/ct-lib.sh" ]; then . "$ENODIA_DIR/ct-lib.sh"; fi
        _dd_rules=$(slot_rules_show) || return 0
        while IFS="$DF_TAB" read -r _dd_id _dd_kind _dd_rest; do
            [ "$_dd_kind" != zapret ] || continue
            _dd_table=$(printf '%s\n' "$_dd_rules" | slot_rule_rows "$_dd_id" | slot_rule_path)
            if slot_from_table "$_dd_table"; then _dd_paths="$_dd_paths $_dd_id:$SM_ID"; fi
        done <<EOF
$SLOT_ROWS
EOF
    esac
    _dd_pool=0
    [ ! -f "$ENODIA_STATE/.zapret-on" ] || _dd_pool=1
    awk -F '\t' -v pool="$_dd_pool" -v slots="$SLOT_ROWS" -v paths="$_dd_paths" -v isp="$DF_ISP" '
    BEGIN {
        n=split(slots,rows,"\n")
        for(i=1;i<=n;i++){
            split(rows[i],a,FS)
            rank[a[1]]=(a[2]=="zapret"?1:i+1)
            if(a[2]=="byedpi") dpi[a[1]]=1
        }
        n=split(paths,rows," ")
        for(i=1;i<=n;i++){
            split(rows[i],a,":")
            if(a[2] in dpi) direct[rank[a[1]]]=1
        }
        direct[1]=1
    }
    FILENAME==ARGV[1] {
        if(FNR>1 && $2 && ($3!="isp" || isp!="")){
            n=split($7,a," ")
            for(i=1;i<=n;i++) manual[a[i]]=1
        }
        next
    }
    $1=="!limit" {full=1; exit}
    {
        d=$1; k=$2
        if(sub(/^(grp|geo)_vpn_s/,"",k)) r=(k in rank?rank[k]:0)
        else r=pool
        if(!r || d !~ /^[a-z0-9_-]+(\.[a-z0-9_-]+)+$/ || length(d)>253 || d ~ /(^|\.)example\.com$/) next
        if(!(d in best)) names[++count]=d
        if(!best[d] || r<best[d]) best[d]=r
    }
    END {
        if(full) exit
        for(i=1;i<=count;i++){
            d=names[i]; p=d; r=best[d]; parent=0
            if(d in manual) continue
            while(sub(/^[^.]+\./,"",p)){
                if(p in manual) break
                if(p in best && (!parent || best[p]<parent)) parent=best[p]
            }
            if(p in manual || (parent && parent<=r) || (direct[r]+0)==(direct[parent]+0)) continue
            if(!out++) print 0
            print (direct[r]?"wan":"house") FS 1 FS "-" FS "-" FS "-" FS "-" FS d
        }
    }' "$DF_TMP/next" "$DF_DESYNC"
}
df_direct_conflicts() (
    DF_SCAN_INPUT=$DF_TMP/names
    DF_CACHE=$DF_CACHE.desync
    DF_OP=replay
    df_conflicts
)
# In its awk program:
# - A skipped exception invalidates every covering WAN suffix, whatever the reason.
df_direct_plan() {
    # Admission already checked the live sockets and the house anchors.
    # Never rebuild the category index or update its cache on a read.
    [ "$DF_OP" != road ] || return 0
    df_direct_relevant && [ "$DF_INACTIVE" = 0 ] && [ "$DF_DOH" = true ] &&
        [ ! -f "$ENODIA_STATE/.vpn-off" ] && [ -n "$DOH_DESYNC_GROUP" ] && doh_enabled && doh_upstream_set &&
        [ ! -e "$DOH_UNTUNNELED" ] && ! doh_direct_regime || return 0
    lbl_commit_out "$DF_TMP/names" df_destinations || return 1
    [ -s "$DF_TMP/names" ] || return 0
    lbl_commit_out "$DF_TMP/skip" df_direct_conflicts || return 1
    lbl_commit_out "$DF_TMP/sites" awk -F '\t' '
        FILENAME==ARGV[1]{p=$1; do {bad[p]=1} while(sub(/^[^.]+\./,"",p)); next}
        FNR>1 && !("strict" in bad) && !($7 in bad){print $7 FS $1}' "$DF_TMP/skip" "$DF_TMP/names" || return 1
    grep -q 'wan$' "$DF_TMP/sites" || return 0
    _dd_res=$(doh_eff); _dd_proto=$(doh_proto_now)
    _dd_ips=$(doh_resolver_ips "$_dd_res")
    _dd_wan=$(wan_iface)
    [ -n "$_dd_wan" ] && [ -n "$_dd_ips" ] || return 0
    # A destination route (including a road) can beat even an unmarked socket.
    for _dd_ip in $_dd_ips; do
        [ "$(ip_route_dev "$_dd_ip")" = "$_dd_wan" ] || return 0
    done
    _dd_sig=$( { printf '%s\n' "$_dd_res" "$_dd_ips"; doh_resolver_spec "$_dd_res"
        doh_proto_sni "$_dd_proto" "$_dd_res"; doh_proto_port "$_dd_proto" "$_dd_res"
        doh_odoh_config_sig; } | md5sum) || return 1
    DF_DIRECT="desync|$_dd_proto|${_dd_sig%% *}"
}
df_direct_render() {
    [ -n "$DF_DIRECT_PORT" ] || return 0
    # At most 5,000 suffixes and 128 KiB of input, plus 24 bytes each.
    lbl_commit_out "$DF_TMP/extra" awk -F '\t' -v port="$DF_DIRECT_PORT" '
        {print "server=/" $1 "/" ($2=="wan"?"127.0.0.1#" port:"#")}' "$DF_TMP/sites" &&
        cat "$DF_TMP/extra" >> "$DF_TMP/conf"
}
if [ -f "$ENODIA_DIR/ipt-lib.sh" ]; then . "$ENODIA_DIR/ipt-lib.sh"; fi
df_paths() {
    # Keep the signal and log-rotation namespace closed even on damaged RAM state.
    case "$1" in
        5054)
            DF_PID=/tmp/enodia-dnsfwd-5054.pid DF_LOG=/tmp/enodia-dnsfwd-5054.log ;;
        5055)
            DF_PID=/tmp/enodia-dnsfwd-5055.pid DF_LOG=/tmp/enodia-dnsfwd-5055.log ;;
        5056)
            DF_PID=/tmp/enodia-dnsfwd-5056.pid DF_LOG=/tmp/enodia-dnsfwd-5056.log ;;
        *) df_error storage ;;
    esac
    DF_PIN=enodia-dnsfwd-$1
}
df_owned() {
    if [ -s "$DF_PID" ]; then
        IFS= read -r DF_OWNER < "$DF_PID" || :
        doh_proxy_owned "$DF_OWNER" 127.0.0.1 "$1" "$DF_LOG" && return 0
    fi
    [ -s "$DF_MAP" ] || return 1
    for DF_OWNER in $(pidof https-dns-proxy dot-proxy quic-dns-proxy 2>/dev/null); do
        doh_proxy_owned "$DF_OWNER" 127.0.0.1 "$1" "$DF_LOG" || continue
        # Admission is read-only. Adopt an orphan only during publication.
        [ "$2" != inspect ] || return 0
        lbl_commit "$DF_PID" "$DF_OWNER"; return
    done
    return 1
}
df_stop_port() {
    df_paths "$1"
    if df_owned "$1"; then
        doh_proxy_owned "$DF_OWNER" 127.0.0.1 "$1" "$DF_LOG" || return 1
        kill "$DF_OWNER" 2>/dev/null || return 1
        if ! daemon_wait_gone "$DF_OWNER" 2; then
            doh_proxy_owned "$DF_OWNER" 127.0.0.1 "$1" "$DF_LOG" || return 1
            kill -9 "$DF_OWNER" 2>/dev/null && daemon_wait_gone "$DF_OWNER" 1 || return 1
        fi
    fi
    rm -f "$DF_PID"
    seed_hosts_clear "$DF_PIN" >/dev/null 2>&1 || :
}
df_free() {
    set -- "$1" /proc/net/udp /proc/net/tcp
    [ ! -e /proc/net/udp6 ] || set -- "$@" /proc/net/udp6
    [ ! -e /proc/net/tcp6 ] || set -- "$@" /proc/net/tcp6
    _df_hex=$(printf ':%04X' "$1"); shift
    awk -v p="$_df_hex" 'substr($2,length($2)-4)==p {exit 1}' "$@"
}
# In its awk program:
# - A derived key never reserves a port ahead of a personal one.
df_assign() {
    # Reserve surviving keys first. Adding an older, previously disabled rule
    # cannot move or evict another key. Zero means local-only until recovery.
    awk -F '\t' -v limit="$DF_EXTRA" -v old="$DF_TMP/old" -v direct="$DF_DIRECT" '
    BEGIN {
        OFS=FS
        while((getline < old)>0) {prev[$2]=$1; state[$2]=$3 FS $4 FS $5 FS $6 FS $7}
        close(old)
    }
    NR>1 && $2==1 && $4!="plain" {
        key=$3 "|" $4 "|" $5
        if(!seen[key]++) keys[++n]=key
    }
    END {
        for(i=1;i<=n;i++) {
            k=keys[i]
            if(prev[k]>=5054 && prev[k]<=5053+limit) {assigned[k]=prev[k]; taken[prev[k]]=1}
        }
        if(direct!="" && n<limit) keys[++n]=direct
        for(i=1;i<=n;i++){
            k=keys[i]
            if(k==direct && prev[k]>=5054 && prev[k]<=5053+limit && !taken[prev[k]]) {
                assigned[k]=prev[k]; taken[prev[k]]=1
            }
            if(!assigned[k]) for(p=5054;p<=5053+limit;p++) if(!taken[p]) {taken[p]=1; assigned[k]=p; break}
            p=assigned[k]+0
            print p,k,(p && p==prev[k]?state[k]:"starting" FS 0 FS 0 FS "-")
        }
    }' "$DF_TMP/next"
}
df_road_ip() {
    case "$LBL_NL$DF_ROADS$LBL_NL" in *"$LBL_NL$1$LBL_NL"*) return 0 ;; esac
    return 1
}
df_plan() {
    if [ -f "$DF_MAP" ]; then lbl_commit_out "$DF_TMP/old" cat "$DF_MAP" || df_error storage
    else : > "$DF_TMP/old"; fi
    lbl_commit_out "$DF_TMP/want" df_assign || df_error storage
    : > "$DF_TMP/ports"
    while IFS="$DF_TAB" read -r _df_p _df_key _df_tail; do
        _df_reason=
        _df_pr=${_df_key#*|}; _df_pr=${_df_pr%%|*}
        if [ "$_df_p" = 0 ]; then _df_reason=enc
        elif [ "$DF_OP" != road ]; then
            df_paths "$_df_p"
            if [ "$DF_DOH" != true ] || [ ! -x "$(doh_bin_for "$_df_pr")" ] ||
                { [ "$_df_pr" = odoh ] && ! doh_odoh_capable; }; then _df_reason=doh
            elif ! df_owned "$_df_p" inspect && ! df_free "$_df_p"; then _df_reason=port; fi
        fi
        if [ -n "$_df_reason" ]; then
            [ "$_df_key" != "$DF_DIRECT" ] || continue
            # Parked backup rows must not prevent reuse of a working listener.
            [ "$DF_PICK" != "$_df_key" ] || df_error "$_df_reason"
            _df_state=down; [ "$_df_reason" != enc ] || _df_state=capacity
            printf '0\t%s\t%s\t0\t0\t-\n' "$_df_key" "$_df_state" >> "$DF_TMP/ports" || df_error storage
        elif [ -n "$DF_ROADS" ]; then
            # Freeze the exact custom address checked here through launch.
            # Port zero retires the old listener and all of its wire tuples.
            DF_KEY=$_df_key; df_key
            IFS="$DF_TAB" read -r DF_STATE DF_MISS DF_RETRY DF_ANCHOR DF_PREV <<EOF
$_df_tail
EOF
            if [ "$DF_DNS:$DF_ANCHOR" != own:- ] || [ "$DF_NOW" -ge "$DF_RETRY" ]; then
                _df_guard=$(df_endpoint guard) || _df_guard=-
                if [ "$_df_guard" = road ]; then
                    # Unlike a manual rule, a derived row has no owner to
                    # park. Omit it entirely and let household DNS answer.
                    [ "$DF_DNS" != desync ] || continue
                    _df_p=0; DF_STATE=road
                else DF_ANCHOR=$_df_guard; fi
            fi
            printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$_df_p" "$DF_KEY" "$DF_STATE" "$DF_MISS" "$DF_RETRY" "$DF_ANCHOR" "$DF_PREV" >> "$DF_TMP/ports" || df_error storage
        else
            printf '%s\t%s\t%s\n' "$_df_p" "$_df_key" "$_df_tail" >> "$DF_TMP/ports" || df_error storage
        fi
    done < "$DF_TMP/want"
}
df_fw_sync() {
    # A journal of old + requested tuples also covers a worker killed midway.
    [ -s "$DF_TMP/fw" ] || [ -s "$DF_FW" ] || return 0
    if [ -s "$DF_FW" ]; then
        lbl_commit_out "$DF_TMP/drop" awk 'FILENAME==ARGV[1]{keep[$0]=1;next} !($0 in keep)' "$DF_TMP/fw" "$DF_FW" || return 1
    else : > "$DF_TMP/drop"; fi
    _df_slots=0
    if [ -s "$ENODIA_STATE/.slots" ] && [ -f "$ENODIA_DIR/mark-core.sh" ] &&
        { [ -s "$DF_TMP/drop" ] || ! cmp -s "$DF_FW" "$DF_TMP/fw" || [ "$DF_DIRTY" = true ]; }; then _df_slots=1; fi
    lbl_commit_out "$DF_FW" cat "$DF_TMP/drop" "$DF_TMP/fw" || return 1
    for _df_opfile in fw drop; do
        _df_how=add; [ "$_df_opfile" != drop ] || _df_how=del
        while read -r _df_dst _df_l4 _df_num _df_way; do
            df_rule "$_df_how" "$_df_dst" "$_df_l4" "$_df_num" "$_df_way" || return 1
        done < "$DF_TMP/$_df_opfile"
    done
    if [ -s "$DF_TMP/fw" ]; then mv -f "$DF_TMP/fw" "$DF_FW"; else rm -f "$DF_FW"; fi || return 1
    [ "$_df_slots" = 0 ] || sh "$ENODIA_DIR/mark-core.sh" slot-dns < "$DF_TMP/drop"
}
df_plain_routes() {
    # Only the winners in the live plan have an upstream. One pair of
    # exact rules per address even for a thousand repeated site lines.
    awk -F/ -v way="$DF_WAY" -v direct="$DF_PAIR $DF_ISP" '
    BEGIN {n=split(direct,d," "); for(i=1;i<=n;i++) wan[d[i]]=1}
    $3 ~ /^[0-9.]+$/ && !seen[$3]++ {
        how=($3 in wan?"direct":way)
        print $3,"udp",53,how
        print $3,"tcp",53,how
    }' "$DF_TMP/conf"
}
df_endpoint() (
    # A private resolver context lets the launch owner parse custom addresses
    # without reading or writing any global resolver/relay preferences.
    _df_res=$DF_DNS
    case "$DF_DNS:$DF_PROTO" in
        ya:dot)
            # Site-only. No HTTPS endpoint and no general resolver admission.
            DOH_CATALOG="$DOH_CATALOG
ya|Yandex DNS||RU||${DF_PAIR%% *}|common.dot.dns.yandex.net|" ;;
        own:*)
            _df_spec=$(doh_custom_parse "$DF_ADDR") || return 1
            _df_url=${_df_spec%%"$DF_TAB"*}
            _df_host=${_df_spec%"$DF_TAB"*}; _df_host=${_df_host##*"$DF_TAB"}
            _df_dot=${_df_spec##*"$DF_TAB"}
            if [ "$DF_ANCHOR" = - ]; then
                [ -z "$DF_ROADS" ] || [ "$1" = guard ] || return 1
                if df_public "$_df_host"; then DF_ANCHOR=$_df_host
                else
                    # The normal lookup would just read our own pin. Refresh
                    # through the encrypted anchor owner, including after failure.
                    DF_ANCHOR=$(doh_anchor_ips "$_df_host" | head -1)
                fi
            fi
            df_public "$DF_ANCHOR" && ! ip_is_self "$DF_ANCHOR" || return 1
            ENODIA_STATE=$DF_TMP
            printf '%s\n' "$_df_url" > "$DF_TMP/.doh-custom-url" &&
            printf '%s\n' "$_df_host" > "$DF_TMP/.doh-custom-sni" &&
            printf '%s\n' "$_df_dot" > "$DF_TMP/.doh-custom-dot-port" &&
            printf '%s\n' "$DF_ANCHOR" > "$DF_TMP/.doh-custom-ips" || return 1
            _df_res=custom ;;
        cloudflare:odoh) ENODIA_STATE=$DF_TMP; _df_res=odoh ;;
        desync:*)
            # Keep custom URLs, NextDNS ids and ODoH relay choices in
            # their owner's context. Never copy them to the port map.
            _df_res=$(doh_eff) ;;
    esac
    _df_anchors=$(doh_resolver_ips "$_df_res")
    [ -n "$_df_anchors" ] || return 1
    if [ "$1" = guard ]; then
        if [ "$DF_PROTO" = doh ]; then _df_anchors="$_df_anchors $(doh_bootstrap_ip "$_df_res" any)"; fi
        for _df_a in $_df_anchors; do
            if df_road_ip "$_df_a"; then echo road; return; fi
        done
        printf '%s\n' "$DF_ANCHOR"
        return
    fi
    if [ "$1" = routes ]; then
        _df_route=$DF_WAY; [ "$DF_PATH" != direct ] || _df_route=direct
        [ "$DF_DNS" != desync ] || _df_route=desync
        _df_remote=$(doh_proto_port "$DF_PROTO" "$_df_res")
        _df_transport=$(doh_wire_l4 "$DF_PROTO")
        for _df_a in $_df_anchors; do
            printf '%s %s %s %s\n' "$_df_a" "$_df_transport" "$_df_remote" "$_df_route" || return 1
        done
        printf '%s\n' "$DF_ANCHOR" > "$DF_TMP/anchor"
        return
    fi
    if [ "$DF_PROTO" = doh ] && [ "$DF_DNS" != desync ]; then
        _df_pin=$(doh_proto_sni doh "$_df_res")
        if [ -n "$_df_pin" ]; then
            seed_hosts_put "$_df_pin" "$_df_anchors" "$DF_PIN" || return 1
            grep -qF "$_df_pin$DF_TAB$(_seed_tag "$DF_PIN")" "$SEED_HOSTS" || return 1
        fi
    fi
    # start-stop-daemon must never hand a long-lived proxy the writer locks.
    doh_proxy_start 127.0.0.1 "$DF_PORT" "$_df_res" "$DF_PROTO" "$DF_PID" "$DF_LOG" "$DF_DNS" 5>&- 7>&- 8>&-
)

df_key() {
    DF_DNS=${DF_KEY%%|*}
    DF_PROTO=${DF_KEY#*|}; DF_PROTO=${DF_PROTO%%|*}
    DF_ADDR=${DF_KEY##*|}
}
df_port_probe() {  # dnsq, loopback port, timeout in ms
	_dpp_reply=$("$1" --timeout-ms "$3" --expect response 127.0.0.1 "$2" "$(doh_probe_name)" 2>/dev/null) || return 1
	case "$_dpp_reply" in *'status=nxdomain'*|*'status=answered'*) return 0 ;; esac
	return 1
}
df_probe_result() {
    _df_wait=$(_dns_time_left 2) || return 1
    [ -n "$DF_DNSQ" ] || DF_DNSQ=$(bin_path dnsq)
    if df_port_probe "$DF_DNSQ" "$1" "${_df_wait}000"; then DF_PROBE=ok; else DF_PROBE=miss; fi
}
df_backoff() {
    DF_STATE=down
    [ "$DF_MISS" -gt 0 ] || DF_MISS=1
    DF_RETRY=$((DF_NOW+(30<<DF_MISS)))
}
df_observe() {
    DF_START=0 DF_PATH=$DF_CARRIER
    [ "$DF_PORT" != 0 ] || return 0
    df_key
    case "$DF_DNS" in ya|desync) DF_PATH=direct ;; esac
    if [ "$DF_PHASE:$DF_DNS:$DF_ANCHOR" = carrier:own:- ]; then return 0; fi
    DF_LIVE=0
    df_paths "$DF_PORT"
    if df_owned "$DF_PORT"; then
        if [ "$DF_STATE" != starting ] || grep -qsF "$DF_PORT$DF_TAB$DF_KEY$DF_TAB" "$DF_MAP"; then DF_LIVE=1
        else df_stop_port "$DF_PORT" || return 1; fi
    fi
    ( DOH_LOG=$DF_LOG; doh_log_rotate )
    if [ "$DF_LIVE" = 1 ] && { [ "$DF_PHASE" = moved ] || [ "$DF_PHASE" = "dnsfwd-$DF_PORT" ] ||
        { [ -n "$DF_PREV" ] && [ "$DF_PREV" != "$DF_PATH" ]; }; }; then
        DF_START=1; DF_STATE=starting; DF_MISS=0; DF_RETRY=0
    elif [ "$DF_LIVE" = 1 ] && [ "$DF_PHASE" = tick ] && [ "$DF_NOW" -ge "$DF_RETRY" ] &&
        df_probe_result "$DF_PORT"; then
        if [ "$DF_PROBE" = ok ]; then
            DF_STATE=ok; DF_MISS=0; DF_RETRY=0
        else
            [ "$DF_MISS" -ge 6 ] || DF_MISS=$((DF_MISS+1))
            if [ "$DF_MISS" -ge 2 ]; then
                DF_STATE=down; DF_START=1
                DF_ANCHOR=-
            fi
        fi
    elif [ "$DF_LIVE" = 0 ] && [ "$DF_NOW" -ge "$DF_RETRY" ]; then
        DF_START=1
        if [ "$DF_STATE" != starting ] || grep -qF "$DF_PORT$DF_TAB$DF_KEY$DF_TAB" "$DF_MAP" 2>/dev/null; then
            DF_STATE=down
            [ "$DF_MISS" -ge 6 ] || DF_MISS=$((DF_MISS+1))
        fi
    fi
    if [ "$DF_START" = 1 ]; then
        if [ "$DF_LIVE" = 1 ]; then df_stop_port "$DF_PORT" || return 1; fi
        if [ "$DF_MISS" -gt 0 ]; then df_backoff; fi
    fi
    # A missing custom anchor is itself a failed attempt. No network
    # until its retry, even when there is no process to probe.
    if [ "$DF_DNS:$DF_ANCHOR" = own:- ] && [ "$DF_START" = 0 ] && [ "$DF_NOW" -lt "$DF_RETRY" ]; then return 0; fi
    if df_endpoint routes >> "$DF_TMP/routes"; then
        read -r DF_ANCHOR < "$DF_TMP/anchor" || return 1
    else
        DF_START=0; df_backoff
    fi
}
df_retire() {
    lbl_commit_out "$DF_TMP/retire" awk -F '\t' 'FILENAME==ARGV[1]{keep[$1]=$2;next} $1>5053 && keep[$1]!=$2' \
        "$DF_TMP/ports" "$DF_TMP/old" || return 1
    [ -s "$DF_TMP/retire" ] || return 0
    df_withdraw "$DF_TMP/retire" reuse || return 1
    while IFS="$DF_TAB" read -r _df_retire _df_retired; do
        case "$_df_retire" in 505[456]) df_stop_port "$_df_retire" || return 1 ;; *) return 1 ;; esac
    done < "$DF_TMP/retire"
    # A worker killed during staging must leave no old key for a new socket.
    lbl_commit_out "$DF_MAP" awk -F '\t' 'FILENAME==ARGV[1]{drop[$1]=1;next} !($1 in drop)' \
        "$DF_TMP/retire" "$DF_TMP/old"
}
df_instances() {
    DF_WAY=mark DF_CARRIER=
    if [ -f "$ENODIA_STATE/.vpn-off" ] || [ -f "$DOH_UNTUNNELED" ] || doh_direct_regime; then
        DF_WAY=direct DF_CARRIER=direct
    else
        { read -r DF_CARRIER < "$ENODIA_STATE/.transport" || :; } 2>/dev/null
        DF_CARRIER=${DF_CARRIER:-awg}
        # A rebuilt awg0 can have the same name and even the same start second.
        if [ -s "$DF_TMP/ports" ] && { read -r _df_idx < "/sys/class/net/$DOH_CARRIER_IFACE/ifindex"; } 2>/dev/null; then
            DF_CARRIER=$DF_CARRIER:$_df_idx
        fi
    fi
    lbl_commit_out "$DF_TMP/routes" df_plain_routes || return 1
    : > "$DF_TMP/launch"
    while IFS="$DF_TAB" read -r DF_PORT DF_KEY DF_STATE DF_MISS DF_RETRY DF_ANCHOR DF_PREV; do
        df_observe || return 1
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$DF_PORT" "$DF_KEY" "$DF_STATE" "$DF_MISS" "$DF_RETRY" "$DF_ANCHOR" "$DF_START" "$DF_PATH" >> "$DF_TMP/launch" || return 1
    done < "$DF_TMP/ports"
    lbl_commit_out "$DF_TMP/fw" sort -u "$DF_TMP/routes" && df_fw_sync
}
df_direct_bound() {
    # A background start can succeed before bind, or even before exec.
    df_paths "$DF_PORT"
    if [ "$DF_START" = 1 ]; then
        doh_wait_listen 45 "$DF_PROTO" "$DF_PID" "$DF_PORT" || return 1
    else
        daemon_uport_listens 127.0.0.1 "$DF_PORT" || return 1
    fi
    df_owned "$DF_PORT"
}
df_launch() {
    : > "$DF_TMP/newmap"
    while IFS="$DF_TAB" read -r DF_PORT DF_KEY DF_STATE DF_MISS DF_RETRY DF_ANCHOR DF_START DF_PATH; do
        if [ "$DF_START" = 1 ]; then
            df_key
            df_paths "$DF_PORT"
            if ! df_free "$DF_PORT" || ! df_endpoint launch >/dev/null 2>&1; then
                df_backoff
            fi
        fi
        if [ "$DF_KEY" = "$DF_DIRECT" ] && [ "$DF_STATE" != down ]; then
            if df_direct_bound; then DF_DIRECT_PORT=$DF_PORT; else df_backoff; fi
        fi
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$DF_PORT" "$DF_KEY" "$DF_STATE" "$DF_MISS" "$DF_RETRY" "$DF_ANCHOR" "$DF_PATH" >> "$DF_TMP/newmap" || return 1
    done < "$DF_TMP/launch"
    if [ -s "$DF_TMP/newmap" ]; then mv -f "$DF_TMP/newmap" "$DF_MAP"; else rm -f "$DF_MAP"; fi
}
df_stop_all() {
    for _df_port in 5054 5055 5056; do df_stop_port "$_df_port" || return 1; done
    : > "$DF_TMP/fw"
    df_fw_sync && rm -f "$DF_MAP" "$DF_ACTIVE"
}
