#!/bin/sh
# Device watch. One CGI batch serves up to eight rows from RAM and resolves ONE
# miss. RIPEstat with a country retry or the three-source fallback each take
# at most three requests (9 s). PTR is per address, only on tap.
ENODIA_DIR=${ENODIA_DIR:-/data/usr/app/enodia}
if [ -f "$ENODIA_DIR/lists-lib.sh" ]; then . "$ENODIA_DIR/lists-lib.sh"; fi
if [ -f "$ENODIA_DIR/json-lib.sh" ]; then . "$ENODIA_DIR/json-lib.sh"; fi
if [ -f "$ENODIA_DIR/label-lib.sh" ]; then . "$ENODIA_DIR/label-lib.sh"; fi

ii_stop() { printf '{"rows":{},"error":"unavailable"}\n'; exit 0; }
for ii_cmd in strip_bogon jesc jsonfilter curl flock lbl_commit_out; do command -v "$ii_cmd" >/dev/null 2>&1 || ii_stop; done
umask 077
ii_dir=/tmp/enodia-ipinfo
mkdir "$ii_dir" 2>/dev/null || {
    [ ! -L "$ii_dir" ] && [ -d "$ii_dir" ] && [ "$(stat -c '%u:%a' "$ii_dir" 2>/dev/null)" = "$(id -u):700" ] || ii_stop
}
exec 9>"$ii_dir/lock"
flock -x -n 9 || { printf '{"rows":{},"busy":true}\n'; exit 0; }
ii_cache="$ii_dir/owners-v2" # older prefixes could contain one tenant's name
[ "$2" = 1 ] && ii_cache="$ii_dir/hosts"
ii_now=$(date +%s)

# Reject ambiguous literals (notably octal) before strip_bogon. Documentation
# ranges also stay local: these are valid fixtures for rules, never for a lookup.
ii_public() {
    case "$1" in ''|*[!0-9.,]*) return ;; esac
    printf '%s\n' "$1" | tr ',' '\n' | awk -F. '
        NR>8 {exit}
        NF==4 && !seen[$0]++ {
            for(i=1;i<=4;i++) if($i=="" || length($i)>3 || $i+0>255 || $i~/^0[0-9]/) next
            if ($0 ~ /^(192\.0\.(0|2)|192\.88\.99|198\.51\.100|203\.0\.113)\./) next
            print
        }' | strip_bogon
}

# Same longest-prefix test for a new answer and an existing entry. An unrelated
# or malformed provider prefix must never become the answer for other addresses.
ii_match() {
    awk -v ip="$1" -v now="$ii_now" '
        function num(s, a,i,n) {
            if(split(s,a,".")!=4) return -1
            for(i=1;i<=4;i++) {
                if(a[i]!~/^[0-9]+$/ || length(a[i])>3 || a[i]+0>255 || a[i]~/^0[0-9]/) return -1
                n=n*256+a[i]
            }
            return n
        }
        BEGIN {x=num(ip)}
        $2>now && split($1,p,"/")==2 && p[2]~/^[0-9][0-9]?$/ && p[2]+0>=8 && p[2]+0<=32 {
            y=num(p[1]); size=2^(32-p[2])
            # A failed /32 is only an absence of evidence. A subsequent
            # successful prefix from a neighbour supersedes it immediately.
            rank=($3=="{\"found\":false}" ? 1 : p[2]+0)
            if(y>=0 && y==int(x/size)*size && rank>=best) {
                best=rank; sub(/^[^ ]+ [0-9]+ /,""); answer=$0
            }
        }
        END {if(best) print answer}'
}
ii_prefix_ok() {
    case "$1" in ''|*[!0-9./]*) return 1 ;; esac
    [ "$(printf '%s %s ok\n' "$1" "$((ii_now+1))" | ii_match "$ii_ip")" = ok ]
}
ii_append() {
    if [ -f "$1" ]; then tail -n 255 "$1" || return 1; fi
    printf '%s %s %s\n' "$2" "$((ii_now+$3))" "$4"
}
ii_save() { lbl_commit_out "$1" ii_append "$@"; }
ii_get() {
    ii_ca=; ii_flags=-fs
    case "$1" in
        http://*) ii_flags=-is ;; # ip-api headers share the body cap, including on HTTP 429
        *)
            ii_ca=$(curl_ca_opt)
            if [ -z "$ii_ca" ] && command -v curl_ca_candidates >/dev/null 2>&1; then
                ii_cert=$(curl_ca_candidates | head -1)
                [ -z "$ii_cert" ] || ii_ca="--cacert $ii_cert"
            fi ;;
    esac
    # Older curl only checks Content-Length. Bound the pipe too and keep
    # curl's timeout code for the one permitted country retry.
    ii_rc=$( { { curl -q "$ii_flags" $ii_ca --connect-timeout 2 --max-time 3 --max-filesize 32768 "$1" 2>/dev/null
                  echo "$?" >&3; } | head -c 32769 > "$ii_dir/body"; } 3>&1 ) || return 1
    case "$ii_rc" in 0) ;; 28) return 28 ;; *) return 1 ;; esac
    [ "$(wc -c < "$ii_dir/body")" -le 32768 ] || return 1
    [ "$ii_flags" = -is ] || ii_body=$(cat "$ii_dir/body")
}
trap 'rm -f "$ii_dir/body"' EXIT
ii_field() { printf '%s' "$ii_body" | jsonfilter -e "$1" 2>/dev/null; }
ii_text() { ii_field "$1" | jesc 160; }
ii_asn_ok() {
    case "$ii_asn" in ''|*[!0-9]*|0*) return 1 ;; esac
    [ "${#ii_asn}" -le 10 ] && [ -n "$ii_owner" ] && [ "$ii_owner" != null ]
}
ii_save_host() {
    case "$1" in ''|null) return 0 ;; esac
    ii_save "$ii_dir/hosts" "$ii_ip/32" 86400 "$(printf '{"host":"%s","source":"%s"}' "$1" "$ii_src")" || :
}
ii_ripe() {
    ii_get "https://stat.ripe.net/data/prefix-overview/data.json?resource=$ii_ip" || return 1
    ii_prefix=$(ii_field '@.data.resource')
    ii_prefix_ok "$ii_prefix" || return 1
    ii_asn=$(ii_field '@.data.asns[0].asn')
    ii_net=$(ii_text '@.data.asns[0].holder')
    ii_owner=${ii_net#* - }
    ii_net=${ii_net%% - *}
    ii_asn_ok || return 1
    ii_src=RIPEstat
    ii_cc=
    # A slow response would suppress the country for the whole prefix
    # for a day. Retry a timeout once, never an HTTP refusal.
    ii_country_url="https://stat.ripe.net/data/rir-stats-country/data.json?resource=$ii_ip"
    if ii_get "$ii_country_url" || { [ "$?" = 28 ] && ii_get "$ii_country_url"; }; then
        ii_cc=$(ii_field '@.data.located_resources[0].location')
    fi
}
ii_backup() {
    ii_get "https://api.ipapi.is/?q=$ii_ip" || return 1
    ii_src=ipapi.is
    ii_asn=$(ii_field '@.asn.asn')
    ii_prefix=$(ii_field '@.asn.route')
    ii_cc=$(ii_field '@.asn.country')
    if [ -n "$ii_asn" ]; then
        ii_net=$(ii_text '@.asn.org')
        ii_owner=$(ii_text '@.company.name')
    else
        # Free flat reply ("AS15169 Google LLC") has neither route nor registry
        # country. Its top-level country is geolocation, not registration.
        ii_flat=$(ii_text '@.asn')
        ii_asn=${ii_flat%% *}; ii_asn=${ii_asn#AS}
        ii_net=${ii_flat#* }
        ii_owner=$(ii_text '@.company')
    fi
    case "$ii_owner" in ''|null) ii_owner=$ii_net ;; esac
    if [ -n "$ii_prefix" ]; then ii_prefix_ok "$ii_prefix" || return 1; fi
    ii_asn_ok || return 1
    # A fallback may already have the PTR. Keep it even if RIPEstat is
    # down, but never let a neighbour inherit it through the network.
    ii_save_host "$(ii_text '@.hostname')"
}
# All CGI callers share the lock above. Use uptime so a wall-clock change
# cannot release the quota early. Keep one extra second for rounding.
ii_quota_emit() {
    awk -v now="$ii_uptime" '/^[0-9]+$/ && $1+61>now {print; n++}
        END {if(n>=45) exit 1; print now}' "${1:-/dev/null}"
}
ii_ipapi_reply() {
    read -r ii_proto ii_status ii_rest || return 1
    case "$ii_proto" in HTTP/*) ;; *) return 1 ;; esac
    ii_cr=$(printf '\r'); ii_left=; ii_wait=
    while IFS=': ' read -r ii_header ii_value; do
        case "$ii_header" in ''|"$ii_cr") break ;; esac
        case "$ii_header" in
            [Xx]-[Rr][Ll]) ii_left=${ii_value%"$ii_cr"} ;;
            [Xx]-[Tt][Tt][Ll]) ii_wait=${ii_value%"$ii_cr"} ;;
        esac
    done
    if [ "$ii_status" = 429 ] || [ "$ii_left" = 0 ]; then
        case "$ii_wait" in [0-9]|[1-9][0-9]) ;; *) ii_wait=60 ;; esac
        [ "$ii_wait" -le 60 ] || ii_wait=60
        # The clock was sampled before the request. Include its full budget and rounding.
        lbl_commit_out "$ii_dir/ip-api-pause" printf '%s\n' "$((ii_uptime+ii_wait+4))" || :
    fi
    case "$ii_status" in 200) ii_body=$(cat) ;; 429) return 2 ;; *) return 1 ;; esac
}
ii_last() {
    if [ -f "$ENODIA_DIR/clock-lib.sh" ]; then . "$ENODIA_DIR/clock-lib.sh"; fi
    command -v uptime_s >/dev/null 2>&1 || uptime_s() { _cl_u=; { read -r _cl_u _cl_r < /proc/uptime || :; } 2>/dev/null; _cl_u=${_cl_u%%.*}; case "$_cl_u" in ''|*[!0-9]*) _cl_u=999999999 ;; esac; echo "$_cl_u"; }
    ii_uptime=$(uptime_s)
    case "$ii_uptime" in ''|999999999|*[!0-9]*) return 2 ;; esac
    if [ -f "$ii_dir/ip-api-pause" ]; then
        read -r ii_until < "$ii_dir/ip-api-pause" || return 2
        [ "$ii_uptime" -ge "$ii_until" ] || return 2
    fi
    ii_quota=; [ ! -f "$ii_dir/ip-api-quota" ] || ii_quota="$ii_dir/ip-api-quota"
    lbl_commit_out "$ii_dir/ip-api-quota" ii_quota_emit "$ii_quota" || return 2
    ii_get "http://ip-api.com/json/$ii_ip?fields=status,countryCode,isp,org,as,asname,reverse" || return 1
    ii_ipapi_reply < "$ii_dir/body" || return "$?"
    [ "$(ii_field '@.status')" = success ] || return 1
    ii_flat=$(ii_field '@.as')
    case "$ii_flat" in AS*' '*) ;; *) return 1 ;; esac
    ii_asn=${ii_flat%% *}; ii_asn=${ii_asn#AS}
    ii_name=${ii_flat#* }
    case "$ii_name" in ''|null|[[:space:]]*|*[[:cntrl:]]*) return 1 ;; esac
    ii_name=$(printf '%s' "$ii_name" | jesc 160)
    ii_owner=$ii_name
    ii_asn_ok || return 1
    ii_net=$(ii_text '@.asname')
    case "$ii_net" in ''|null) ii_net=$ii_name ;; esac
    ii_owner=$(ii_text '@.org')
    case "$ii_owner" in ''|null) ii_owner=$(ii_text '@.isp') ;; esac
    case "$ii_owner" in ''|null) ii_owner=$ii_name ;; esac
    ii_src=ip-api.com; ii_prefix=
    ii_cc=$(ii_field '@.countryCode')
    ii_save_host "$(ii_text '@.reverse')"
}
ii_owner_row() {
    printf '{"found":true,"at":%s,"source":"%s","prefix":"%s","asn":%s,"owner":"%s","network":"%s","cc":"%s"}' \
        "$ii_now" "$ii_src" "$ii_prefix" "$ii_asn" "$1" "$ii_net" "$ii_cc"
}
ii_fetch() {
    ii_key="$ii_ip/32"; ii_ttl=3600
    if [ "$ii_ptr" = 1 ]; then
        ii_host=—
        if ii_get "https://stat.ripe.net/data/reverse-dns-ip/data.json?resource=$ii_ip"; then
            ii_host=$(ii_text '@.data.result[0]')
            [ -z "$ii_host" ] || ii_ttl=86400
        fi
        ii_row=$(printf '{"host":"%s"}' "$ii_host")
    elif ii_ripe || ii_backup || ii_last; then
        [ -z "$ii_prefix" ] || ii_key=$ii_prefix
        case "$ii_cc" in [A-Z][A-Z]) ;; *) ii_cc= ;; esac
        ii_ttl=86400
        # A company is evidence for one address. Only the AS holder may
        # answer for neighbouring tenants, even within the same CGI batch.
        if [ "$ii_src" = ipapi.is ] && [ "$ii_key" != "$ii_ip/32" ] && [ "$ii_owner" != "$ii_net" ]; then
            case "$ii_net" in ''|null) ;; *) ii_save "$ii_cache" "$ii_key" "$ii_ttl" "$(ii_owner_row "$ii_net")" || : ;; esac
            ii_key="$ii_ip/32"
        fi
        ii_row=$(ii_owner_row "$ii_owner")
    else
        ii_result=$?
        ii_row='{"found":false}'
        # A rate limit is temporary and says nothing about this address.
        [ "$ii_result" != 2 ] || return 0
    fi
    ii_save "$ii_cache" "$ii_key" "$ii_ttl" "$ii_row"
}

ii_ptr=$2
ii_done=0
ii_sep=
printf '{"rows":{'
for ii_ip in $(ii_public "$1"); do
    # Own interfaces and directly attached LANs can also have public numbers.
    ii_route=$(ip route get "$ii_ip" 2>/dev/null) || ii_route= # not-wan: exclude local destinations and LAN bridges
    case "$ii_route" in
        '') ii_row='{"found":false}' ;;
        local\ *|broadcast\ *|*" dev br-"*) ii_row='{"local":true}' ;;
        *)
            ii_row=
            if [ -s "$ii_cache" ]; then ii_row=$(ii_match "$ii_ip" < "$ii_cache"); fi
            if [ -z "$ii_row" ]; then
                [ "$ii_done" = 0 ] || continue
                ii_done=1
                ii_fetch
            fi ;;
    esac
    printf '%s"%s":%s' "$ii_sep" "$ii_ip" "$ii_row"
    ii_sep=,
done
printf '}}\n'
