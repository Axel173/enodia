#!/bin/sh
# One private intent file. Header = revision (kept even when empty), then
# id, enabled, resolver, protocol, address or -, name, sites (TSV).
# add/edit/on/off/del REV [ID] read a replacement row (without ID) on stdin
# for add/edit. The panel POST and restore use the same validator and renderer.
ENODIA_DIR=${ENODIA_DIR:-/data/usr/app/enodia}
ENODIA_STATE=${ENODIA_STATE:-/data/usr/app/enodia-state}
DF_REG=$ENODIA_STATE/.dns-fwd
DF_CONF=/tmp/dnsmasq.d/enodia-dns-fwd.conf
DF_PENDING=/tmp/.enodia-dns-fwd.pending
DF_BAD=/tmp/.enodia-dns-fwd.conflicts
DF_CACHE=/tmp/.enodia-dns-fwd.verdict
DF_SWITCH=/tmp/enodia-switching.lock
DF_LIMIT=5000
DF_WARN=1000
DF_TAB=$(printf '\t')
LC_ALL=C; export LC_ALL
umask 077
df_error() {
    # Restore already committed the registry. Let the next tick take a busy lock.
    if [ "$1:$DF_PHASE" = busy:restore ]; then : >> "$DF_PENDING" && exit 0; fi
    case "$1" in
        token) printf '{"ok":false,"error":"token","msg":"неверный токен"}\n' ;;
        *) printf '{"ok":false,"error":"%s","err":"%s"}\n' "$1" "$1" ;;
    esac
    exit 1
}
for _df_lib in label-lib json-lib daemon-lib ip-lib dns-lib; do
    [ -f "$ENODIA_DIR/$_df_lib.sh" ] || df_error storage
    . "$ENODIA_DIR/$_df_lib.sh"
done
if [ -f "$ENODIA_DIR/doh-lib.sh" ]; then
    . "$ENODIA_DIR/doh-lib.sh"
    DF_CATALOG=$DOH_CATALOG
else
    # The optional encrypted owner can be removed while a plain rule
    # is live. Keep the four public port-53 presets usable on their own.
    DF_CATALOG='cloudflare|Cloudflare (1.1.1.1)||US||1.1.1.1 1.0.0.1
google|Google (dns.google)||US||8.8.8.8 8.8.4.4
quad9|Quad9 (9.9.9.9)||CH||9.9.9.9 149.112.112.112
adguard|AdGuard DNS||CY||94.140.14.14 94.140.15.15'
fi
[ -f "$ENODIA_DIR/dns-fwd-proxy.sh" ] || df_error module_absent
. "$ENODIA_DIR/dns-fwd-proxy.sh"
# MemTotal excludes firmware reservations. Unknown RAM gets the lower cap.
DF_EXTRA=$(awk '$1=="MemTotal:" && $2>131072 {large=1} END{print (large?3:1)}' /proc/meminfo || echo 1)

df_domain() {
    dom_ok "$1" || return 1
    case "$1" in -*|*-|*.-*|*-.*|*[!a-z0-9.-]*) return 1 ;; esac
    case "${1##*.}" in [a-z]*) [ "$1" != "${1##*.}" ] ;; *) return 1 ;; esac
}
df_public() (
    case "$1" in ''|*[!0-9.]*|.*|*.|*..*|0.*|192.0.0.*|192.0.2.*|192.88.99.*|198.1[89].*|198.51.100.*|203.0.113.*) return 1 ;; esac
    is_private_ip "$1" && return 1
    IFS=.; set -- $1
    [ "$#" = 4 ] && [ "$1" -lt 224 ] || return 1
    for _df_oct do
        case "$_df_oct" in 0?*|????*) return 1 ;; esac
        [ "$_df_oct" -le 255 ] || return 1
    done
)
df_isp() {
    _df_file=$(dns_stock_file) && _df_dev=$(wan_iface) && [ -n "$_df_dev" ] || return 0
    # Ignore VPN and guest sections. An unlabelled singleton is accepted only
    # if its route leaves by the WAN. Never save a lease in the registry.
    _df_ips=$(awk '/^# Interface /{iface=$3; next} $1=="nameserver" {print iface ":" $2; if(++n==16) exit}' "$_df_file")
    _df_seen=''
    for _df_peer in $_df_ips; do
        case "$_df_peer" in wan:*|"$_df_dev":*|:*) ;; *) continue ;; esac
        _df_ip=${_df_peer#*:}
        case " $_df_seen " in *" $_df_ip "*) continue ;; esac
        df_public "$_df_ip" || continue
        # A road changes route-get itself. Keep that lease in the plan so
        # its sites are parked instead of falling through to general DNS.
        df_road_ip "$_df_ip" || [ "$(ip_route_dev "$_df_ip")" = "$_df_dev" ] || continue
        if [ -n "$_df_seen" ]; then printf '%s %s' "$_df_seen" "$_df_ip"; return; fi
        _df_seen=$_df_ip
    done
    printf '%s' "$_df_seen"
}
df_geo() {
    case "$1" in ''|.*|*[!a-z0-9._!-]*) df_error invalid ;; esac
    [ -f "$ENODIA_DIR/geo.sh" ] || df_error source
    _df_src=$(sh "$ENODIA_DIR/geo.sh" ready "$1" | awk -F '\t' '$2=="domain"{print $3;exit}')
    [ -s "$_df_src" ] || df_error source
    lbl_commit_out "$DF_TMP/source" head -n "$((DF_LIMIT+1))" "$_df_src" || df_error source
    _df_n=0
    while IFS= read -r _df_site || [ -n "$_df_site" ]; do
        df_domain "$_df_site" || df_error source
        _df_n=$((_df_n+1)); [ "$_df_n" -le "$DF_LIMIT" ] || df_error limit
    done < "$DF_TMP/source"
    [ "$_df_n" -gt 0 ] || df_error source
    awk -v lim="$DF_LIMIT" '
        !seen[$0]++ {
            if (++n>lim) exit
            a[n]=$0
        }
        END {if(n>lim) exit 1
            printf "{\"ok\":true,\"count\":%d,\"sites\":[",n
            for(i=1;i<=n;i++) printf "%s\"%s\"",(i>1?",":""),a[i]
            print "]}"
        }' "$DF_TMP/source" || df_error limit
}

# Decode one ASCII form, never shell escapes. Bound before parsing, reject
# incomplete bodies, duplicate fields and all record delimiters except site LF.
df_form() {
    awk -v bytes="$1" -v tok=/tmp/enodia-panel-token '
    function decode(x,   i,n,a,b,p,r) {
        gsub(/\+/," ",x)
        n=split(x,p,"%"); r=p[1]
        for(i=2;i<=n;i++) {
            a=index(hex,tolower(substr(p[i],1,1)))-1
            b=index(hex,tolower(substr(p[i],2,1)))-1
            if(length(p[i])<2 || a<0 || b<0 || a*16+b==0) exit 1
            r=r sprintf("%c",a*16+b) substr(p[i],3)
        }
        return r
    }
    BEGIN {hex="0123456789abcdef"; FS="&"; OFS="\t"}
    {
        if(NR!=1 || length($0)!=bytes || NF>10 || /[^ -~]/) exit 1
        for(j=1;j<=NF;j++) {
            k=$j; sub(/=.*/,"",k)
            if(k !~ /^(token|action|rev|id|ip|dns|name|proto|sites|enabled)$/ || k in f) exit 1
            raw=substr($j,length(k)+2)
            if(k=="sites") gsub(/%0[Aa]/," ",raw)
            v=decode(raw)
            if(k=="sites") {v=tolower(v); gsub(/\n/," ",v)}
            if(v ~ /[[:cntrl:]]/) exit 1
            f[k]=v
        }
        if((getline t < tok)!=1 || t=="" || "x" t != "x" f["token"]) {print "token"; exit}
        print f["action"], f["rev"], (f["id"]==""?"-":f["id"])
        print f["enabled"], f["dns"], f["proto"], (f["ip"]==""?"-":f["ip"]), f["name"], f["sites"]
    }'
}
df_change() {
    awk -F '\t' -v act="$DF_OP" -v id="$DF_ID" -v rev="$DF_REV" -v input="$DF_TMP/row" '
    BEGIN {
        OFS=FS
        if(act=="edit" || act=="add") {
            if((getline row < input)!=1 || (getline other < input)!=0) exit 1
        }
    }
    NR==1 {print rev; next}
    $1==id {
        found=1
        if(act=="del") next
        if(act=="edit") {print id,row; next}
        $2=(act=="on"?1:0)
    }
    {print}
    END {
        if(act=="add") print rev,row
        else if(!found) exit 1
    }' "$DF_TMP/current"
}
df_validate() {
    [ -f "$1" ] && [ ! -L "$1" ] && [ "$(stat -c %s "$1")" -le 524288 ] || return 1
    # Check row shape and UTF-8 before any field is used as a path or a key.
    awk -F '\t' "$_JL_AWK"'
        NR==1 {if($0 !~ /^(0|[1-9][0-9]*)$/ || length($0)>9) exit 1; rev=$0; next}
        NF!=7 || $1 !~ /^[1-9][0-9]*$/ || $1+0>rev+0 || ids[$1]++ ||
        $2 !~ /^[01]$/ || $3 !~ /^[a-z0-9]+$/ || $4 !~ /^(plain|dot|doh|doq|doh3|odoh)$/ ||
        $5 !~ /^[A-Za-z0-9.:_~%\/-]+$/ || length($5)>512 || $6 !~ /[^ ]/ || $6 ~ /[[:cntrl:]]/ ||
        j_utf8($6)!=$6 || $7 !~ /^[a-z0-9.-]+( [a-z0-9.-]+)*$/ {exit 1}
        {name=$6; gsub(/[\200-\277]/,"",name); if(length(name)>64) exit 1
         n=split($7,a," "); for(i=1;i<=n;i++) if(hit[a[i]]==NR) exit 1; else hit[a[i]]=NR}
        END {if(!NR) exit 1}' "$1" || return 1
    # NUL is not a shell character. Reject it before read can join two tokens.
    [ "$(tr -d '\000' < "$1" | wc -c)" -eq "$(stat -c %s "$1")" ] &&
        [ "$(tail -c 1 "$1" | wc -l)" -eq 1 ] || return 1
    while IFS="$DF_TAB" read -r _df_id _df_en _df_dns _df_proto _df_addr _df_name _df_sites; do
        [ -n "$_df_en" ] || continue
        if [ "$_df_id" = "$DF_ID" ] && [ "$_df_en" = 1 ]; then DF_PICK="$_df_dns|$_df_proto|$_df_addr"; fi
        for _df_s in $_df_sites; do df_domain "$_df_s" || return 1; done
        [ "$_df_dns" = own ] || [ "$_df_addr" = - ] || return 1
        case "$_df_dns:$_df_proto" in
            isp:plain|ya:plain|ya:dot|cloudflare:plain|google:plain|quad9:plain|adguard:plain) ;;
            own:plain)
                df_public "$_df_addr" && ! ip_is_self "$_df_addr" || df_error ip ;;
            own:*)
                case "$_df_proto:$_df_addr" in dot:tls://*/*) df_error ip ;; doh:https://*|dot:tls://*) ;; *) df_error ip ;; esac
                if command -v doh_custom_parse >/dev/null 2>&1; then
                    _df_parsed=$(doh_custom_parse "$_df_addr") || df_error ip
                    _df_host=${_df_parsed%"$DF_TAB"*}
                    _df_host=${_df_host##*"$DF_TAB"}
                    df_domain "$_df_host" || { [ "$_df_proto" = doh ] && df_public "$_df_host" && ! ip_is_self "$_df_host"; } || df_error ip
                fi ;;
            isp:*|nextdns:*|custom:*|*:plain|ya:doq|ya:doh3|ya:doh) return 1 ;;
            *) [ "$_df_proto" != odoh ] || [ "$_df_dns" = cloudflare ] || return 1
               if command -v doh_cat >/dev/null 2>&1; then [ -n "$(doh_cat "$_df_dns" 5)" ] || return 1; fi ;;
        esac
    done < "$1"
    return 0
}
df_capacity() {
    awk -F '\t' -v lim="$DF_LIMIT" 'NR>1{n=split($7,a," "); for(i=1;i<=n;i++) if(!seen[a[i]]++ && ++total>lim) exit 1}' "$1"
}
df_import() {
    df_validate "$1" && df_capacity "$1" || return 1
    # Restoring a backup must also invalidate any tabs opened before the import.
    _df_prev=0
    if [ -f "$DF_REG" ]; then read -r _df_prev < "$DF_REG" || return 1; fi
    case "$_df_prev" in ''|*[!0-9]*|0?*) return 1 ;; esac
    read -r _df_v < "$1" || return 1
    [ "$_df_v" -gt "$_df_prev" ] || _df_v=$((_df_prev+1))
    [ "$_df_v" -le 999999999 ] &&
        lbl_commit_out "$1" sed "1c\\$_df_v" "$1"
}

df_context() {
    DF_ROADS=
    if [ -f "$ENODIA_DIR/road.sh" ]; then
        case "$DF_OP:$DF_PHASE" in
            import:*|*:carrier) ;;
            list:*|status:*) [ ! -s "$DF_BAD" ] || DF_ROADS=$(awk -F '\t' '$2=="road" && $4!="" && !seen[$4]++{print $4}' "$DF_BAD") ;;
            *) if [ "$DF_PHASE" != tick ] || [ -s "$ENODIA_STATE/.cfg-via" ] || [ -s "$DF_BAD" ]; then
                DF_ROADS=$(sh "$ENODIA_DIR/road.sh" dns-ips "$DF_RIDER" "$DF_RIDER_PROFILE") || df_error apply
            fi ;;
        esac
    fi
    DF_ISP=$(df_isp)
    DF_PAIR=$(dns_yandex_pair) || df_error apply
    DF_DOH=false; DF_QUIC=false; DF_SPLIT=false; DF_BUSY=false; DF_DIRTY=false
    [ ! -f "$ENODIA_STATE/.split-runet" ] || DF_SPLIT=true
    [ ! -f "$DF_SWITCH" ] || DF_BUSY=true
    [ ! -f "$DF_PENDING" ] || [ "$DF_PAUSED" = 1 ] || DF_DIRTY=true
    [ ! -x "$DOH_BIN" ] || DF_DOH=true
    [ ! -x "$QUIC_BIN" ] || DF_QUIC=true
    case "$DF_OP" in list|status) ;; *) return 0 ;; esac
    # The panel can start before heal has installed the saved rules.
    if [ "$DF_INACTIVE" != 1 ] && [ ! -s "$DF_ACTIVE" ] && [ "$DF_PAUSED" != 1 ] && grep -q '^[0-9][0-9]*	1	' "$DF_TMP/current"; then DF_DIRTY=true; fi
    DF_GENERAL=$(dns_now | sed -n 's/^addr=//p')
    case "$DF_GENERAL" in *[!0-9a-fA-F.:#\ ]*) DF_GENERAL='' ;; esac
    if [ "$DF_GENERAL" = "$DOH_UPSTREAM" ] && [ -n "$DF_GENERAL" ]; then DF_GENERAL=$(doh_named); fi
}
# Project both the list and the wire view from the same ordered set. dnsmasq
# owns suffix priority, but equal suffixes would otherwise pool upstreams.
# In its awk program:
# - A released name may still be parked until replay. It needs
#   application, never removal from the user’s list.
# - A fully shadowed key has no winning suffix to park.
# - Even a released conflict waits for reactivation.
df_render() {
    awk -F '\t' -v view="$1" -v pick="$DF_ID" -v isp="$DF_ISP" -v ya="$DF_PAIR" -v lim="$DF_LIMIT" -v extra="$DF_EXTRA" \
        -v busy="$DF_BUSY" -v pending="$DF_DIRTY" -v inactive="$DF_INACTIVE" -v general="$DF_GENERAL" -v roads="$DF_ROADS" \
        -v doh="$DF_DOH" -v quic="$DF_QUIC" -v splitOn="$DF_SPLIT" -v ports="$DF_TMP/ports" \
        -v refused="$DF_PENDING" -v conflicts="$DF_BAD" -v fresh="$DF_TMP/bad" -v warn="$DF_WARN" -v catrows="$DF_CATALOG" "$_JL_AWK"'
    function q(s) {return "\"" j_esc(s) "\""}
    function reasons(file) {
        while((getline < file)>0) bad[$1]=($2==""?"rule":$2)
        close(file)
    }
    function details(   j,sep) {
        printf "\"conflicts\":{"
        for(j=1;j<=n;j++) if(a[j] in bad && (!(a[j] in owner) || owner[a[j]]==$1)){
            printf "%s%s:%s",sep,q(a[j]),q(bad[a[j]])
            sep=","
        }
        printf "}"
    }
    function arr(s,   i,n,a,r) {
        n=split(s,a," "); r="["
        for(i=1;i<=n;i++) r=(r) (i>1?",":"") q(a[i])
        return r "]"
    }
    BEGIN {
        if(view=="conflict") reasons(fresh)
        if(view=="roads"){nr=split(roads,rs,"\n"); for(i=1;i<=nr;i++) if(rs[i]!="") road[rs[i]]=1}
        ip["ya"]=ya; ip["isp"]=isp
        while ((getline < ports)>0) {port[$2]=$1; health[$2]=$3}
        close(ports)
        if(view=="list") {
            reasons(fresh)
            while((getline < conflicts)>0) if(!($1 in bad) && !("strict" in bad)){
                if($2=="road") {bad[$1]=$2; owner[$1]=$3}
                else {pending="true"; parked[$1]=1}
            }
            close(conflicts)
            while((getline s < refused)>0) failed[s]=1
        }
        nr=split(catrows,rs,"\n")
        for(i=1;i<=nr;i++){
            split(rs[i],col,"[|]"); k=col[1]
            if(k=="ya" || k=="custom" || k=="nextdns" || k=="") continue
            if(k ~ /^(cloudflare|google|quad9|adguard)$/) ip[k]=col[6]
            modes=(doh=="true"?"doh dot":"")
            if(quic=="true") modes=modes " doq doh3"
            if(doh=="true" && k=="cloudflare") modes=modes " odoh"
            if(k in ip) modes=modes " plain"
            if(modes!="") catalog=(catalog) (catalog?",":"") "{\"k\":" q(k) ",\"n\":" q(col[2]) ",\"op\":" q(col[3]) ",\"cc\":" q(col[4]) ",\"protos\":" arr(modes) "}"
        }
        for(k in ip) ips=(ips) (ips?",":"") q(k) ":" arr(ip[k])
    }
    NR==1 {rev=$1; next}
    view=="conflict" {
        if($1!=pick) next
        n=split($7,a," ")
        for(i=1;i<=n;i++) if(a[i] in bad){
            printf "{\"ok\":false,\"error\":\"conflict\",\"err\":\"conflict\","
            details()
            print "}"
            break
        }
        exit
    }
    {
        key=$3 "|" $4 "|" $5
        p=0; dest=""; st="ok"
        if(!$2) st="off"
        else if($4=="plain"){
            dest=($3=="own"?$5:ip[$3])
            if(dest=="") {if($3=="isp") st="isp"; else if(view=="conf") exit 2}
        } else {
            p=port[key]+0
            if(p && !usedKey[key]++) enc++
            st=(health[key]?health[key]:"down")
            if(st=="road" && view=="list") st="ok"
            dest=(p?"127.0.0.1#" p:"local")
        }
        n=split($7,a," "); m=split(dest,b," ")
        if(view=="roads"){
            clash=(st=="road")
            hit=""
            for(j=1;j<=m;j++) if(b[j] in road){clash=1; hit=b[j]}
        }
        for(i=1;i<=n;i++){
            s=a[i]
            if(!seen[s]++) used++
            if(st=="ok" && (s in parked || "strict" in parked)) st="starting"
            if(dest!="" && s in bad && (!(s in owner) || owner[s]==$1) && st!="refused") st="conflict"
            if(dest!="" && "strict" in bad && st!="refused") st="strict"
            if($2 && s in failed) st="refused"
            if(dest!="" && !won[s]++){
                if(view=="roads" && clash) print s "\troad\t" $1 "\t" hit
                lines+=m; winners++
                if(view=="conf") for(j=1;j<=m;j++) print "server=/" s "/" (b[j]=="local"?"":b[j])
            }
        }
        if(view=="list"){
            printf "%s{\"id\":%s,\"name\":%s,\"enabled\":%s,\"dns\":%s,\"proto\":%s,\"ip\":%s,",(NR>2?",":""),q($1),q($6),$2?"true":"false",q($3),q($4),q($5=="-"?"":$5)
            printf "\"state\":%s,\"port\":%d,\"count\":%d,\"sites\":[",q(st),p,n
            for(i=1;i<=n;i++) printf "%s\"%s\"",(i>1?",":""),a[i]
            printf "]"
            if(st=="conflict"){printf ","; details()}
            printf "}"
        }
    }
    END {
        if(view=="list"){
            if(lines>lim) lines=winners
            if(inactive==1) pending="false"
            printf "],\"rev\":%d,\"used\":%d,\"limit\":%d,\"encUsed\":%d,\"encLimit\":%d,",rev,used,lim,enc,extra
            printf "\"paused\":%s,",inactive==1?"true":"false"
            printf "\"lines\":%d,\"warn\":%d,\"busy\":%s,\"pending\":%s,\"split\":%s,\"doh\":%s,\"quic\":%s,",lines,warn,busy,pending,splitOn,doh,quic
            printf "\"general\":%s,\"ips\":{%s},\"catalog\":[%s]}\n",q(general),ips,catalog
        }
    }' "$DF_TMP/next"
}
df_files() {
    # The generated snippet is output, never a competing rule.
    _dw_files=$(IFS=$_df_ifs; set +f; dnsmasq_conf_files) || return 1
    IFS=$LBL_NL; set -f
    DF_FILES=
    for _dw_f in $_dw_files; do
        [ "$_dw_f" = "$DF_CONF" ] || DF_FILES="$DF_FILES$LBL_NL$_dw_f"
    done
    if [ -f /etc/hosts ]; then DF_FILES="$DF_FILES$LBL_NL/etc/hosts"; fi
}
df_world() {
    df_files || return 1
    _dw_stats=
    if [ -n "$DF_FILES" ]; then
        _dw_stats=$(stat -L -c '%Y %Z %d:%i:%s %n' $DF_FILES) || return 1
    fi
    # 1-second stat resolution. Recheck recent files by content even on
    # the first read AFTER that second, then retire the expensive part.
    _dw_hot= _dw_recent=0
    while IFS=' ' read -r _dw_m _dw_c _dw_id _dw_f; do
        [ -n "$_dw_f" ] || continue
        if [ "$_dw_m" -ge "$DF_SINCE" ] || [ "$_dw_c" -ge "$DF_SINCE" ]; then
            _dw_hot="$_dw_hot$LBL_NL$_dw_f"
            if [ "$_dw_m" -ge "$DF_NOW_SEC" ] || [ "$_dw_c" -ge "$DF_NOW_SEC" ]; then _dw_recent=1; fi
        fi
    done <<EOF
$_dw_stats
EOF
    DF_META=$(printf '%s\n%s\n%s\n%s\n' 3 "$DF_ISP" "$_df_check" "$_dw_stats" | md5sum) || return 1
    DF_META=${DF_META%% *}
    DF_HASH=-
    if [ -n "$_dw_hot" ]; then
        _dw_hash=$(md5sum $_dw_hot) || return 1
        DF_HASH=$(printf '%s\n' "$_dw_hash" | md5sum) || return 1
        DF_HASH=${DF_HASH%% *}
    fi
}
df_rescan() {
    # A dnsmasq restart can replace inputs even between enumeration and stat.
    # Take one uncached pass over the current files, with no stability gate.
    df_files || return 1
    _df_retry=1
    df_scan $DF_FILES || return 1
    if [ -s "$DF_TMP/unread" ]; then
        while IFS= read -r _df_file; do [ ! -f "$_df_file" ] || return 1; done < "$DF_TMP/unread"
    fi
}
df_conflicts() (
    # Validate a proposed row even when saved off. Other disabled rows
    # neither own suffixes nor prevent editing the rest of the registry.
    _df_check=
    case "$DF_OP" in
        add|edit|on) [ -n "$DF_PICK" ] || _df_check=$DF_ID ;;
        list|status) [ -s "$DF_CONF" ] || return 0 ;;
        *) [ -n "$DF_SCAN_INPUT" ] || [ -s "$DF_TMP/conf" ] || return 0 ;;
    esac
    if command -v flock >/dev/null 2>&1; then
        exec 9>>"$DF_CACHE.lock" || return 1
        flock -x 9 || return 1
    fi
    _df_reg=$(lbl_cfg_digest "${DF_SCAN_INPUT:-$DF_TMP/next}") || return 1
    DF_NOW_SEC=$(date +%s) || return 1
    DF_NOW_SEC=$((DF_NOW_SEC-1))
    _df_old=
    # Without flock a concurrent writer can replace the file after the header.
    if [ -f "$DF_CACHE" ]; then
        exec 7<"$DF_CACHE"
        read -r _df_old _df_meta _df_hash _df_since <&7 || _df_old=
    fi
    DF_SINCE=$DF_NOW_SEC
    if [ "$_df_old" = "$_df_reg" ] && [ "$_df_hash" != - ] && [ "$_df_since" -lt "$DF_SINCE" ]; then DF_SINCE=$_df_since; fi
    _df_ifs=$IFS _df_retry=
    df_world || { df_rescan; return; }
    if [ "$_df_old:$_df_meta:$_df_hash" = "$_df_reg:$DF_META:$DF_HASH" ]; then
        if [ "$DF_HASH" = - ] || [ "$_dw_recent" = 1 ]; then cat <&7; return; fi
        cat <&7 > "$DF_TMP/hits" || return 1
        DF_HASH=-
    else
        _df_before=$DF_META:$DF_HASH
        lbl_commit_out "$DF_TMP/hits" df_scan $DF_FILES &&
            df_world && [ "$_df_before" = "$DF_META:$DF_HASH" ] || { df_rescan; return; }
    fi
    printf '%s %s %s %s\n' "$_df_reg" "$DF_META" "$DF_HASH" "$DF_SINCE" > "$DF_TMP/verdict" &&
        cat "$DF_TMP/hits" >> "$DF_TMP/verdict" && mv -f "$DF_TMP/verdict" "$DF_CACHE" || return 1
    cat "$DF_TMP/hits"
)
# In its awk program:
# - A null address can only block a parent or the name itself.
#   Allow the optional "*." or "." prefix and the final dot.
# - Avoid the general directive parser and suffix walk for generated blocks.
# - getline tolerates a second disappearance without aborting the other files.
df_scan() {
    # Keep only candidate suffixes, even with a six-figure block list.
    awk -F/ -v check="$_df_check" -v isp="$DF_ISP" -v retry="$_df_retry" -v unread="$DF_TMP/unread" -v derived="$DF_SCAN_INPUT" '
    BEGIN {
        if(retry){files=ARGC; ARGC=2}
        zero["0.0.0.0"]=zero["::"]=1
    }
    function covers(s,why){
        s=tolower(s); sub(/\.$/,"",s)
        do {if(s in exact){if(!(s in bad)) bad[s]=why; return}} while(sub(/^[^.]+\./,"",s))
    }
    FILENAME==ARGV[1] {
        if(FNR==1) next
        split($0,row,"\t")
        if(row[1]!=check && (!row[2] || (row[3]=="isp" && !isp))) next
        n=split(row[7],sites," ")
        for(i=1;i<=n;i++){
            s=sites[i]
            if(s in exact) continue
            exact[s]=1; if(s=="example.com") bad[s]="reserved"
            do {
                parent[s]=1; len=length(s)
                width[len]=width[len+1]=width[len+2]=width[len+3]=1
            } while(sub(/^[^.]+\./,"",s))
        }
        next
    }
    function ownfile(file){return file ~ /\/(08-dns-hosts|enodia-hosts)\.conf$/}
    $3 in zero && NF==3 && $1=="address=" {
        if(!(length($2) in width)) next
        if($2 ~ /^\*?\.|\.$/){directive(FILENAME); next}
        s=tolower($2)
        if(s in parent) blocked[s]=(ownfile(FILENAME)?"own":"block")
        next
    }
    {directive(FILENAME)}
    function directive(file){
        if(file=="/etc/hosts"){
            sub(/#.*/,""); n=split($0,h," ")
            for(i=2;i<=n;i++) covers(h[i],"reserved")
            return
        }
        if(/^[ \t]*strict-order([ \t#]|$)/) strict=1
        if(!/^[ \t]*(address|server|local)=\//) return
        nullip=($1 ~ /address/ && $NF ~ /^(0\.0\.0\.0|::|#)?$/)
        kind=($1 ~ /address/ && ownfile(file)?"own":nullip?"block":
            $1 ~ /local/?"reserved":$1 ~ /server/ && $NF=="#"?"allow":"rule")
        for(i=2;i<NF;i++){
            s=tolower($i); sub(/^\*?\./,"",s); sub(/\.$/,"",s)
            why=(s=="miwifi.com" || s=="lan" || s=="local"?"reserved":kind)
            if((derived!="" || $1 !~ /server/ || $NF=="") && s in parent) blocked[s]=why
            if(!nullip) covers(s,why)
        }
    }
    END {
        for(f=2;f<files;f++){
            while((rc=getline < ARGV[f])>0) directive(ARGV[f])
            if(rc<0) print ARGV[f] > unread
            close(ARGV[f])
        }
        if(strict) print "strict"
        else for(k in exact){
            s=k
            do {
                if(k in bad || s in blocked){
                    print k "\t" (k in bad?bad[k]:blocked[s])
                    break
                }
            } while(sub(/^[^.]+\./,"",s))
        }
    }' "${DF_SCAN_INPUT:-$DF_TMP/next}" "$@"
}
df_road_plan() {
    [ -n "$DF_ROADS" ] || return 0
    # Outside the dnsmasq conflict cache: the lease, pins and road can
    # rotate independently of both the registry and the include graph.
    lbl_commit_out "$DF_TMP/roads" df_render roads || df_error apply
    [ -s "$DF_TMP/roads" ] || return 0
    case "$DF_OP" in
        road) exit 3 ;;
        add|edit|on) if grep -q "$DF_TAB$DF_ID$DF_TAB" "$DF_TMP/roads"; then df_error road; fi ;;
    esac
}
df_live_road() {
    # DHCP can change before dnsmasq reloads. The old upstream still owns
    # traffic in that interval, even when it is absent from the next plan.
    [ -n "$DF_ROADS" ] || return 1
    # An encrypted listener can still own the old address after a resolver
    # edit. Its DNS snippet contains only loopback, not that address.
    if [ -s "$DF_FW" ]; then
        while read -r _dfl_ip _dfl_l4 _dfl_port _dfl_way; do
            if [ "$_dfl_port" != 53 ] && df_road_ip "$_dfl_ip"; then return 0; fi
        done < "$DF_FW"
    fi
    [ -s "$DF_CONF" ] || return 1
    awk -F/ -v ips="$DF_ROADS" '
        BEGIN {n=split(ips,a,"\n"); for(i=1;i<=n;i++) if(a[i]!="") road[a[i]]=1}
        $3 in road {hit=1; exit} END{exit !hit}' "$DF_CONF"
}
df_check_plan() {
    lbl_commit_out "$DF_TMP/conf" df_render conf || df_error apply
    if [ "$(wc -l < "$DF_TMP/conf")" -gt "$DF_LIMIT" ]; then
        # Removing a winner or renewing a lease may expose second addresses.
        # Keep every suffix before spending any space on redundancy.
        case "$DF_OP" in del|off|replay) ;; *) df_error limit ;; esac
        lbl_commit_out "$DF_TMP/conf" awk -F/ '!seen[$2]++' "$DF_TMP/conf" || df_error apply
    fi
    lbl_commit_out "$DF_TMP/bad" df_conflicts || df_error apply
    [ -s "$DF_TMP/bad" ] || [ -s "$DF_TMP/roads" ] || return 0
    # Reject only the offending new selection. Never strand existing rows.
    case "$DF_OP" in
        add|edit|on)
            grep -qx strict "$DF_TMP/bad" && df_error strict
            lbl_commit_out "$DF_TMP/reply" df_render conflict || df_error apply
            if [ -s "$DF_TMP/reply" ]; then cat "$DF_TMP/reply"; exit 1; fi ;;
    esac
    if [ -s "$DF_TMP/roads" ]; then cat "$DF_TMP/roads" >> "$DF_TMP/bad" || df_error apply; fi
    lbl_commit_out "$DF_TMP/conf" awk -F/ 'FILENAME==ARGV[1]{split($0,a,"\t"); b[a[1]]=1;next}
        $2=="example.com"{next} !("strict" in b) && !($2 in b){print;next} !seen[$2]++ {print "server=/" $2 "/"}' "$DF_TMP/bad" "$DF_TMP/conf" || df_error apply
}
df_reload() {
    DNS_STRICT_TEST=1
    dns_restart_checked /etc/init.d/dnsmasq restart 8>&-
}
df_restore_conf() {   # an empty snapshot argument keeps the current file
    if [ "${1-$DF_TMP/before}" != "" ]; then lbl_restore_file "${1-$DF_TMP/before}" "$DF_CONF" || return 1; fi
    # Never bounce a running daemon again. Recover only a missing one.
    pidof dnsmasq >/dev/null || dns_restart_checked /etc/init.d/dnsmasq start 8>&-
}
# No tick will retire verdicts for a plan that is no longer live.
df_clear_issues() { rm -f "$DF_BAD" "$DF_PENDING"; }
df_refuse() {
    # A slot, pin or listener change can alter the plan at revision zero.
    if [ "$DF_OP" = replay ] || [ -s "$DF_ACTIVE" ] || [ -s "$DF_CONF" ]; then
        # Attribute the failure to changed suffixes only.
        _df_before=$DF_CONF; [ -f "$_df_before" ] || _df_before=/dev/null
        _df_sig=$(lbl_cfg_digest "$DF_TMP/conf") || return 1
        lbl_commit_out "$DF_PENDING" awk -F/ -v sig="$_df_sig" '
            BEGIN{print "refused " sig}
            FILENAME==ARGV[1]{old[$2]=old[$2] FS $3; next}
            {want[$2]=want[$2] FS $3}
            END{for(s in want) if(want[s]!=old[s]) print s
                for(s in old) if(!(s in want)) print s}' "$_df_before" "$DF_TMP/conf" ||
            echo "refused $_df_sig" > "$DF_PENDING"
        DF_PAUSED=1
    fi
    return 1
}
df_keep_live() {
    # Restore the routes and listeners for the accepted snippet. Never
    # publish a new snippet or restart dnsmasq while the revision is paused.
    : > "$DF_TMP/ports"
    [ ! -s "$DF_MAP" ] || cp "$DF_MAP" "$DF_TMP/ports" || return 1
    : > "$DF_TMP/conf"
    [ ! -f "$DF_CONF" ] || cp "$DF_CONF" "$DF_TMP/conf" || return 1
    df_instances && df_launch
}
df_same() {
    cmp -s "$DF_TMP/conf" "$DF_CONF" || { [ ! -s "$DF_TMP/conf" ] && [ ! -e "$DF_CONF" ]; }
}
df_withdraw() {
    # Keep a port reserved until dnsmasq has released it. For reuse, verify
    # the reload even if an interrupted writer already replaced the snippet.
    [ -s "$1" ] || return 0
    _dfw_from=$DF_CONF; [ -f "$_dfw_from" ] || _dfw_from=/dev/null
    # A personal suffix goes to the household resolver by name: just dropped, it would fall to a parent's direct rule meanwhile.
    lbl_commit_out "$DF_TMP/withdraw" awk -F/ '
        FILENAME==ARGV[1]{split($0,a,"\t"); port["127.0.0.1#" a[1]]=1
            if(a[2] ~ /^desync[|]/) derived=1; next}
        $3 in port {if(!derived) print "server=/" $2 "/#"; next}
        !(derived && $3=="#")' "$1" "$_dfw_from" || return 1
    if [ "$2" != reuse ] && [ "$DF_DIRTY" != true ] && cmp -s "$DF_TMP/withdraw" "$_dfw_from"; then return 0; fi
    DF_SAFETY=1
    # A safety reload is urgent even if the writer dies after the rename.
    lbl_commit "$DF_PENDING" reload || return 1
    DF_PAUSED=0
    if [ -e "$DF_CONF" ]; then lbl_commit_out "$1.before" cat "$DF_CONF" || return 1; fi
    if [ -s "$DF_TMP/withdraw" ]; then mv -f "$DF_TMP/withdraw" "$DF_CONF" || return 1
    else rm -f "$DF_CONF" || return 1; fi
    if ! df_reload; then df_restore_conf "$1.before"; return 1; fi
    : > "$DF_PENDING" || return 1
    _df_due=
    DF_SAFETY=0
    if [ "$DF_PHASE" = merge ]; then echo reloaded; fi
}
df_direct_lost() {   # did the refused snippet take a suffix off the direct listener? The live file is restored by now.
    awk -F/ 'FILENAME==ARGV[1]{split($0,a,"\t"); if(a[2] ~ /^desync[|]/) port["127.0.0.1#" a[1]]=1; next}
        FILENAME==ARGV[2]{live[$0]=1; next}
        ($3 in port) && !($0 in live) {lost=1; exit}
        END{exit !lost}' "$DF_TMP/old" "$DF_TMP/conf" "$DF_CONF" 2>/dev/null
}
df_publish() {
    DNS_STRICT_TEST=1
    # A first publish has no registry to recover from if it dies half way.
    if [ ! -e "$DF_REG" ] && [ ! -e "$DF_ACTIVE" ]; then DF_FIRST=1; lbl_commit "$DF_ACTIVE" 0 || return 1; fi
    if [ ! -e "$DF_PENDING" ]; then : > "$DF_PENDING" || return 1; DF_ARMED=1; fi
    df_retire || return 1
    if [ -n "$DF_DIRECT" ]; then
        DF_STAGED=1
        df_instances && df_launch && df_direct_render || return 1
        if [ -z "$DF_DIRECT_PORT" ] && [ -s "$DF_MAP" ]; then
            # A dead listener's withdrawal has its own checked reload,
            # regardless of whether the proposed suffixes were refused.
            lbl_commit_out "$DF_TMP/dead" awk -F '\t' '$2 ~ /^desync[|]/ && $3=="down"' "$DF_MAP" &&
                df_withdraw "$DF_TMP/dead" || return 1
        fi
    fi
    if [ "$DF_PAUSED" = 1 ]; then
        if [ "$DF_OP" = replay ] && lbl_cfg_matches "$DF_TMP/conf" "${_df_due#refused }"; then
            [ "$DF_PHASE" != road ] || exit 1
            if [ "$DF_STAGED" = 1 ]; then DF_PHASE=rollback; fi
            if [ "$DF_STAGED" = 1 ] || [ -s "$DF_MAP" ]; then df_keep_live; fi
            exit
        fi
        DF_PAUSED=0
    fi
    DF_CHANGED=0
    df_same || DF_CHANGED=1
    if [ "$DF_CHANGED" = 1 ] || [ "$DF_DIRTY" = true ]; then
        dns_local_ok || { [ "$_df_due" = reload ] && ! pidof dnsmasq >/dev/null && df_restore_conf ""; } || return 1
    fi
    mkdir -p "${DF_CONF%/*}" || return 1
    if [ "$DF_CHANGED" = 1 ] && [ -e "$DF_CONF" ]; then
        lbl_commit_out "$DF_TMP/before" cat "$DF_CONF" || return 1
    fi
    if [ "$DF_CHANGED" = 1 ] && [ -s "$DF_TMP/conf" ]; then
        dns_config_ok "$DF_TMP/conf" || { [ "$_df_due" = reload ] || df_refuse; return 1; }
        lbl_commit_out "$DF_TMP/live" cat "$DF_TMP/conf" || return 1
    fi
    [ "$DF_STAGED" = 1 ] || { df_instances && df_launch; } || return 1
    if [ "$DF_CHANGED" = 1 ]; then
        lbl_commit "$DF_PENDING" reload && lbl_restore_file "$DF_TMP/live" "$DF_CONF" || return 1
    fi
    if [ "$DF_CHANGED" = 1 ] || [ "$_df_due" = reload ]; then
        # dns_restart_checked tests the actual include graph before restart.
        if ! df_reload || ! df_same; then
            if [ "$DF_CHANGED" = 0 ]; then df_restore_conf ""
            elif df_restore_conf && [ "$_df_due" != reload ] && ! df_direct_lost; then df_refuse
            else DF_SAFETY=1; fi
            DF_PHASE=rollback; return 1
        fi
        if [ "$DF_OP" = replay ]; then
            # A bookkeeping failure can retry without another verified reload.
            : > "$DF_PENDING" || return 1
            _df_due=
        fi
        if [ "$DF_PHASE" = merge ]; then echo reloaded; fi
    fi
    if [ "$DF_OP" != replay ] && ! lbl_commit_out "$DF_REG" cat "$DF_TMP/next"; then
        # A successful restart followed by a flash failure needs an actual rollback.
        if [ "$DF_CHANGED" = 1 ] && ! { lbl_restore_file "$DF_TMP/before" "$DF_CONF" && df_reload; }; then DF_SAFETY=1; fi
        return 1
    fi
    # From here the registry is authoritative even if runtime bookkeeping
    # runs out of space. The pending marker tells the tick to finish replay.
    DF_COMMITTED=1
    if [ -s "$DF_TMP/bad" ]; then mv -f "$DF_TMP/bad" "$DF_BAD" || return 1
    else rm -f "$DF_BAD"; fi
    if df_direct_relevant || grep -q '^[0-9][0-9]*	1	' "$DF_TMP/next"; then
        # The private RAM snapshot also lets polls and ticks reuse validation
        # only for byte-identical input (including after a backup import).
        cmp -s "$DF_TMP/next" "$DF_ACTIVE" || lbl_commit_out "$DF_ACTIVE" cat "$DF_TMP/next" || return 1
    else rm -f "$DF_ACTIVE"; fi
    rm -f "$DF_PENDING"
}
df_finish() {
    if [ "$DF_MINE" = 1 ] && [ "$(cat "$DF_SWITCH" 2>/dev/null)" = "$$" ]; then rm -f "$DF_SWITCH"; fi
    rm -f "$DF_TMP"/* "$DF_TMP"/.doh-custom-*
    rmdir "$DF_TMP"
}
df_lock() {
    # Held replays may overlap a merge or another writer. BusyBox flock has no
    # timed wait. Both locks share one budget, spent only on contention.
    while ! "$@"; do
        [ "$DF_LOCK_WAIT" -gt 0 ] || return 1
        DF_LOCK_WAIT=$((DF_LOCK_WAIT - 1))
        sleep 1
    done
}
DF_OP=$1 DF_RIDER=
DF_PHASE=
case "$DF_OP" in tick) DF_OP=replay; DF_PHASE=tick ;; replay) DF_PHASE=$3 ;; esac
DF_LOCK_WAIT=0
[ "$DF_OP:$2" != replay:held ] || DF_LOCK_WAIT=5
case "$DF_OP" in
    validate) df_validate "$2"; exit ;;
    dormant)
        exec 8>>/tmp/.enodia-dns-fwd.lock || exit 1
        # Adoption forgets the parked copy as soon as the live file exists.
        flock -nx 8 && [ ! -e "$DF_REG" ] && df_validate "$2" && df_capacity "$2" &&
            lbl_durable "$DF_REG" 600 awk -F '\t' -v OFS='\t' 'NR>1 {$2=0} {print}' "$2"
        exit $? ;;
esac
DF_TMP=$(mktemp -d /tmp/.enodia-dns-fwd.XXXXXX) || df_error storage
DF_MINE=0
trap df_finish EXIT
trap 'exit 1' HUP INT TERM PIPE
case "$DF_OP" in
    import)
        df_import "$2" && lbl_commit_out "$DF_TMP/next" cat "$2" || exit 1
        df_context
        : > "$DF_TMP/old"
        lbl_commit_out "$DF_TMP/ports" df_assign || df_error storage
        # A smaller target parks overflow locally at replay, preserving the rest of the backup.
        df_check_plan
        exit ;;
    geo) df_geo "$2"; exit ;;
    post)
        lbl_commit_out "$DF_TMP/form" df_form "$2" || df_error invalid
        IFS="$DF_TAB" read -r DF_OP DF_OLD DF_ID < "$DF_TMP/form" || df_error invalid
        case "$DF_OP" in token) df_error token ;; add|edit|del|on|off) ;; *) df_error invalid ;; esac
        lbl_commit_out "$DF_TMP/row" sed -n 2p "$DF_TMP/form" || df_error storage ;;
    add|edit|del|on|off)
        DF_OLD=$2; DF_ID=${3:--}
        case "$DF_OP" in add|edit) lbl_commit_out "$DF_TMP/row" cat || df_error storage ;; esac ;;
    road) DF_RIDER=$2 DF_RIDER_PROFILE=$3 ;;
    list|status|replay|stop) ;;
    *) df_error invalid ;;
esac
# A cold registry has no upstream sockets to protect. Its own replay
# checks every address before publishing, regardless of boot order.
if [ "$DF_PHASE" = road ] && [ ! -s "$DF_CONF" ] && [ ! -s "$DF_MAP" ]; then exit 0; fi
case "$DF_OP" in
    list|status) ;;
    *)
        if [ "$DF_OP" != stop ] && [ "$DF_OP" != road ] && { [ "$DF_OP" != replay ] || [ "$2" != held ]; }; then
            switch_hold "$DF_SWITCH" 0 0 || df_error busy
            DF_MINE=1
        fi
        if [ "$DF_OP" != stop ] && [ -f "$ENODIA_DIR/modules-lib.sh" ]; then
            . "$ENODIA_DIR/modules-lib.sh"
            df_lock mod_leaf_admit mod-dns-tools || df_error busy
            mod_code_installed mod-dns-tools || df_error module_absent
        fi
        exec 8>>/tmp/.enodia-dns-fwd.lock || df_error storage
        df_lock flock -nx 8 || df_error busy ;;
esac
if [ "$DF_OP" = stop ]; then
    # Keep listeners alive until dnsmasq has released their ports.
    if [ "$2" = rollback ]; then
        if [ -e "$DF_CONF" ]; then
            dns_local_ok && mv "$DF_CONF" "$DF_TMP/before" || exit 1
            df_reload || { df_restore_conf; exit 1; }
        fi
    fi
    df_stop_all && df_clear_issues
    exit
fi
DF_INACTIVE=0
if dns_deactivated; then
    [ "$DF_OP" != replay ] || exit 0
    DF_INACTIVE=1
fi
if [ "$DF_PHASE" = carrier ]; then
    # No registry scan, validation, dnsmasq reload or refusal state change.
    dns_seed_window 0; DF_NOW=$DNS_SEED_START
    df_context
    df_keep_live
    exit
fi
if [ -e "$DF_REG" ]; then
    lbl_commit_out "$DF_TMP/current" cat "$DF_REG" || df_error storage
    cmp -s "$DF_TMP/current" "$DF_ACTIVE" || df_validate "$DF_TMP/current" || df_error storage
else
    # Late or missing storage is not a request to erase an active plan.
    printf '0\n' > "$DF_TMP/current" || df_error storage
    if [ -e "$DF_ACTIVE" ] || [ -e "$DF_CONF" ] || [ -e "$DF_MAP" ]; then
        cmp -s "$DF_TMP/current" "$DF_ACTIVE" || df_error storage
    fi
fi
read -r DF_REV < "$DF_TMP/current" || df_error storage
if [ "$DF_OP" = replay ] && [ ! -s "$DF_DESYNC" ] && [ ! -e "$DF_CONF" ] && [ ! -e "$DF_PENDING" ] &&
    [ ! -e "$DF_ACTIVE" ] && [ ! -e "$DF_MAP" ] && ! grep -q '^[0-9][0-9]*	1	' "$DF_TMP/current"; then exit 0; fi
case "$DF_OP" in list|status) ;; *) dns_seed_window 8; DF_NOW=$DNS_SEED_START ;; esac
DF_PAUSED=0 _df_due=
if [ -s "$DF_PENDING" ]; then
    read -r _df_due < "$DF_PENDING"
    case "$_df_due" in
        "refused "*) DF_PAUSED=1 ;;
        ''|*[!0-9]*) ;;
        *) [ "$DF_PHASE" != tick ] || [ "$DF_NOW" -ge "$_df_due" ] || exit 0 ;;
    esac
fi
DF_PICK=
df_context
case "$DF_PHASE" in
    dnsfwd-505[456])
        # Restart the approved port on the accepted plan, even during a refusal.
        df_keep_live || exit 1
        df_paths "${DF_PHASE#dnsfwd-}"
        df_owned "${DF_PHASE#dnsfwd-}"
        exit ;;
esac
case "$DF_OP" in
    list|status|replay|road) mv "$DF_TMP/current" "$DF_TMP/next" || df_error storage ;;
    *)
        [ "$DF_OLD" = "$DF_REV" ] || df_error stale
        case "$DF_OP:$DF_ID" in add:-) ;; add:*|*:-|*:*[!0-9]*|*:) df_error invalid ;; esac
        DF_REV=$((DF_REV+1))
        lbl_commit_out "$DF_TMP/next" df_change || df_error stale
        [ "$DF_OP" != add ] || DF_ID=$DF_REV
        case "$DF_OP" in del|off) ;; *) df_validate "$DF_TMP/next" || df_error invalid ;; esac
        if [ "$DF_PICK" = "isp|plain|-" ] && [ -z "$DF_ISP" ]; then df_error isp; fi ;;
esac
if [ "$DF_OP" = list ] || [ "$DF_OP" = status ]; then
    # Only current conflicts are actionable.
    df_conflicts > "$DF_TMP/bad" || df_error storage
    if [ -s "$DF_MAP" ]; then lbl_commit_out "$DF_TMP/ports" cat "$DF_MAP" || df_error storage; else : > "$DF_TMP/ports"; fi
    printf '{"ok":true,'
    df_direct_status
    printf '"rules":['
    df_render list
    exit
fi
if [ "$DF_OP" = road ]; then
    [ -n "$DF_ROADS" ] || exit 0
    df_live_road && exit 3
fi
df_capacity "$DF_TMP/next" || df_error limit
df_direct_plan || df_error storage
df_plan
df_road_plan
if [ "$DF_OP" = road ]; then exit 0; fi
if [ "$DF_PHASE" = road ]; then
    [ -s "$DF_TMP/roads" ] || df_live_road || exit 0
fi
df_check_plan
DF_STAGED=0 DF_COMMITTED=0 DF_ARMED=0 DF_SAFETY=0 DF_FIRST=0
if [ "$DF_INACTIVE" = 1 ]; then
    # Reactivation replays the saved revision under the carrier lock.
    lbl_commit_out "$DF_REG" cat "$DF_TMP/next" || df_error storage
    df_clear_issues || df_error storage
elif ! df_publish; then
    if [ "$DF_FIRST$DF_COMMITTED" = 10 ] && [ -z "$DF_DIRECT" ]; then
        # A first rule that did not make it leaves nothing: a listener without a registry would read as broken storage.
        if df_stop_all; then df_clear_issues; else : > "$DF_PENDING"; fi
        df_error apply
    fi
    if [ "$DF_COMMITTED" != 1 ] && { [ "$DF_STAGED" = 1 ] || [ "$DF_PHASE" = rollback ]; }; then
        DF_PHASE=rollback
        df_keep_live
    fi
    if [ "$DF_SAFETY" != 1 ] && [ "$DF_PAUSED" != 1 ] && [ "$_df_due" != reload ]; then
        if [ "$DF_OP" = replay ] || [ "$DF_COMMITTED" = 1 ]; then echo "$((DF_NOW+120))" > "$DF_PENDING"
        elif [ "$DF_ARMED" = 1 ]; then rm -f "$DF_PENDING"; fi
    fi
    [ "$DF_COMMITTED" = 1 ] && [ "$DF_OP" != replay ] || df_error apply
fi
printf '{"ok":true,"rev":%s}\n' "$DF_REV"
