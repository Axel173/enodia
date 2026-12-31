#!/bin/sh
# AWG probe jobs share launch, liveness, status and cancellation. The owners
# choose their RAM paths and keep their own profiles and result formats.
WARP_JC_MIN=8
AWG_PROBE_JMIN=40
AWG_PROBE_JMAX=70

awg_probe_mask() {
    printf 'S1 = 0\nS2 = 0\nJc = %s\nJmin = %s\nJmax = %s\nH1 = 1\nH2 = 2\nH3 = 3\nH4 = 4\n' "$WARP_JC_MIN" "$AWG_PROBE_JMIN" "$AWG_PROBE_JMAX"
    [ -z "$1" ] || printf 'I1 = %s\n' "$1"
}

# Render only the current probe, keeping the uploaded private key in its file.
awg_probe_render() {   # source, port or -, own|mask, I1 or -, optional IP and peer
    _apr_mask=
    if [ "$3" = mask ]; then _apr_mask=$(awg_probe_mask "${4#-}"); fi
    awk -v port="$2" -v defaults="$_apr_mask" -v ip="${5:-}" -v peer="${6:-}" '
        $0=="" {next}
        /^\[Peer\]$/ {
            n=split(defaults,a,"\n")
            for(i=1;i<=n;i++) {
                split(a[i],pair," = "); k=pair[1]; v=pair[2]
                if (k=="Jmin" && "Jmax" in seen && seen["Jmax"]+0<v+0) v=seen["Jmax"]
                if (k=="Jmax" && "Jmin" in seen && seen["Jmin"]+0>v+0) v=seen["Jmin"]
                if (k!="" && !(k in seen)) print k " = " v
            }
            print ""
        }
        {
            if ($1=="Endpoint" && ip!="") $0="Endpoint = " ip ":" port
            else if ($1=="Endpoint" && port!="-") sub(/:[0-9]+$/,":" port)
            if ($1=="PublicKey" && peer!="") $0="PublicKey = " peer
            seen[$1]=$3; print
        }
    ' "$1"
}
awg_probe_plan() {  # packed plan file, candidate name
    awk -v name="${2##*/}" '"c" NR==name {print; found=1; exit} END {if(!found) exit 1}' "$1"
}
awg_probe_render_plan() (
    if [ -n "$2" ] && [ -n "${3:-}" ]; then
        _apr_plan=$(awg_probe_plan "$2" "$3") || exit 1
    else
        _apr_plan=$(cat "${2:-$3.meta}") || exit 1
    fi
    IFS="$(printf '\t')" read -r _apr_port _apr_mode _apr_i1 <<EOF
$_apr_plan
EOF
    awg_probe_render "$1" "$_apr_port" "$_apr_mode" "$_apr_i1"
)

awg_probe_client_public() {   # profile, AWG binary
    awk 'tolower($0) ~ /^[ \t]*privatekey[ \t]*=/ {
        sub(/^[^=]*=[ \t]*/,""); sub(/[ \t\r#].*$/,""); print; exit
    }' "$1" | "$2" pubkey 2>/dev/null
}
awg_probe_client_holder() (   # AWG binary, client public key, excluded interface, optional caller
    _apc_rows=$("$1" show all public-key 2>/dev/null) || exit 4
    _apc_h=$(printf '%s\n' "$_apc_rows" | awk -v key="$2" -v self="$3" -v caller="${4:-}" '
        NF && NF!=2 {bad=1}
        caller=="carrier" && $1=="awgt0" {next}
        caller=="probe" && $1 ~ /^awg(0|[2-9]|1[0-3])$/ && $2=="(none)" {pending=1}
        $1!=self && $2==key && !holder {holder=$1}
        END {if(bad) exit 1; if(holder) print holder; else if(pending) print "-"}
    ') || exit 4
    [ "$_apc_h" != - ] || exit 5
    [ -n "$_apc_h" ] || exit 0
    printf '%s\n' "$_apc_h"
    exit 11
)
awg_probe_origin() { [ -f "$1" ] && grep -qxF '# enodia-origin: proton' "$1"; }
awg_probe_guard_origin() (   # profile, interface starting, AWG binary
    awg_probe_origin "$1" || exit 0
    _apc_pub=$(awg_probe_client_public "$1" "$3") && [ -n "$_apc_pub" ] || exit 4
    awg_probe_client_holder "$3" "$_apc_pub" "$2" carrier
)

probe_job_alive() {   # pidfile, script pattern → PID in _pja_pid
    _pja_pid=$(cat "$1" 2>/dev/null | tr -cd '0-9')
    [ -n "$_pja_pid" ] && pid_runs "$_pja_pid" "$2"
}

probe_job_take() {   # launch lock, start marker, worker pidfile, script pattern, script, busy predicate
    lbl_lock_take "$1" "$4" || return 1
    [ -f "$5" ] || { lbl_lock_drop "$1"; return 1; }
    if "$6"; then lbl_lock_drop "$1"; return 1; fi
    rm -f "$2" "$3"
    # The marker is in shared RAM. Never follow a planted name.
    ( set -C; echo $$ > "$2" ) 2>/dev/null || { lbl_lock_drop "$1"; return 1; }
    lbl_lock_drop "$1"
    _pjt_marker=$2
    trap 'rm -f "$_pjt_marker"' EXIT
    trap 'exit 1' INT TERM HUP PIPE
}

probe_job_start() {   # worker pidfile, script pattern, script and its arguments
    _pjs_file=$1; _pjs_match=$2; shift 2
    if [ -x /sbin/start-stop-daemon ]; then
        daemon_exec_nofile start-stop-daemon -S -b -m -p "$_pjs_file" -x /bin/sh -- "$@" >/dev/null 2>&1
    else daemon_fork_sh "$_pjs_file" "$@"; fi
    # Hold the start marker across the child's fork and pidfile write.
    _pjs_wait=0
    while ! probe_job_alive "$_pjs_file" "$_pjs_match" && [ "$_pjs_wait" -lt 20 ]; do
        if command -v usleep >/dev/null 2>&1; then usleep 100000; else sleep 1; _pjs_wait=$((_pjs_wait+9)); fi
        _pjs_wait=$((_pjs_wait+1))
    done
}

probe_job_status() {   # status file, busy predicate, interrupted-line rewrite
    _pjs_status=$(cat "$1" 2>/dev/null)
    case "$_pjs_status" in
        '{"state":"running",'*)
            if ! "$2"; then
                # The worker may have finished between the status and PID reads.
                _pjs_status=$(cat "$1" 2>/dev/null)
                case "$_pjs_status" in '{"state":"running",'*) _pjs_status=$(printf '%s\n' "$_pjs_status" | sed "$3") ;; esac
            fi ;;
    esac
    case "$_pjs_status" in '{'*'}') printf '%s\n' "$_pjs_status" ;; *) printf '%s\n' '{"state":"none"}' ;; esac
}

probe_job_cancel() {   # worker pidfile, script pattern, private work prefix, job token
    probe_job_alive "$1" "$2" && [ -n "$4" ] || return 1
    _pjc_dir=$3$_pja_pid
    [ "$(cat "$_pjc_dir/job" 2>/dev/null)" = "$4" ] || return 1
    ( set -C; echo cancel > "$_pjc_dir/decision" ) 2>/dev/null
}

# Decimal MB of response bodies. The shared sink is a safety stop for one attempt.
WARP_STREAMS=4
WARP_ATTEMPT_MB=600
WARP_WARMUP=1
WARP_WINDOW=2
WARP_MIN_WINDOW=1
WARP_CURL_CS=400  # Three seconds of warmup and measurement, plus up to 300 ms per dd report.
WARP_PROBE_TAIL=14

# Cron starts on even local minutes. Return the probe before waiting.
awg_probe_tick_lead() {
    _wtlead=0
    _wtclock=$(date +%M%S) || return 0
    case "$_wtclock" in [0-5][0-9][0-5][0-9]) ;; *) return 0 ;; esac
    _wtphase=$((1$_wtclock / 100 % 2 * 60 + 1$_wtclock % 100))
    if [ "$_wtphase" -ge $((120-WARP_PROBE_TAIL)) ]; then _wtlead=$((122-_wtphase))
    elif [ "$_wtphase" -lt 2 ]; then _wtlead=$((2-_wtphase)); fi
}
awg_probe_measure_snapshot() {
    read -r _wmtime _wmrest < /proc/uptime &&  # raw-uptime: align the curl traces with the body samples
        _wmsample=$(speed_sink_snapshot "$1" "$_wmsink" "$_wmb.pipe.dd")
}
awg_probe_measure_clock() {
    read -r _wmlaunch _wmrest < /proc/uptime || return 1  # raw-uptime: anchors curl's relative clock
    _wmcs=$((${_wmlaunch%.*}*100 + 1${_wmlaunch#*.} - 100))
}
# Reopen a file that finished in the window. Every request in a lane shares one
# deadline. The parent watches the lane, whose TERM handler also stops its curl.
awg_probe_measure_lane() {
    _wmlprev=$!
    trap 'if [ "$!" != "$_wmlprev" ]; then kill "$!" 2>/dev/null; wait "$!" 2>/dev/null; fi' EXIT
    trap 'exit 1' TERM
    while awg_probe_measure_clock; do
        _wmlleft=$((_wmstop-_wmcs))
        [ "$_wmlleft" -gt 0 ] && [ ! -f "$TRY_CANCEL" ] || return 0
        _wmmax=$(printf '%d.%02d' "$((_wmlleft/100))" "$((_wmlleft%100))")
        # shellcheck disable=SC2086
        curl -q -sLf $_wmca --interface "if!$_wmif" --max-time "$_wmmax" --max-redirs 2 \
            -o /proc/self/fd/8 -w "%{http_code} %{time_starttransfer} %{time_total} $_wmlaunch\n" "$_wmurl" &
        wait "$!"
        _wmlrc=$?; _wmlprev=$!
        # The recorded HTTP and timing data decide how much of the window was valid.
        [ "$_wmlrc" = 0 ] || return 0
    done
    return 1
}
# All four lanes feed the same capped body counter.
awg_probe_measure() (
    _wmif=$1; _wmb=$2; _wmca=$3
    [ -n "$TRY_CANCEL" ] && [ -f "${4:-$_wmb.out}" ] || exit 1
    awg_probe_tick_lead
    [ "$_wtlead" = 0 ] || exit 8
    _wmpad=$(((WARP_CURL_CS+99)/100))
    probe_time_left "$TRY_WARP_DEADLINE" && [ "$_ptleft" -gt "$_wmpad" ] || exit 1
    # AWG is already held. Never wait here: ranking takes the opposite order.
    if [ -f "$ENODIA_DIR/server-checks-lib.sh" ]; then
        . "$ENODIA_DIR/server-checks-lib.sh"
        sc_probe_take -s || exit 5
    fi
    go_test_lanes 4096 "$WARP_STREAMS" && [ "$GO_TEST_LANES" -ge "$WARP_STREAMS" ] || exit 7
    [ -n "$_wmca" ] || _wmca=$(curl_ca_opt)
    _wmsrc=${_wmb%/*}/../speed-source
    _wmsaved=${_wmb%/*}/source.${_wmb##*/}
    _wmcache=$(cat "$_wmsaved" "$_wmsrc" 2>/dev/null | uniq)
    # Give all source checks a share of the time left before opening the four lanes.
    set -- $_wmcache $CURL_SPEED_URLS
    [ "$#" -gt 0 ] || exit 1
    probe_time_left "$TRY_WARP_DEADLINE" || exit 1
    _wmsourcecs=$(((_ptleft-_wmpad)*100/$#))
    [ "$_wmsourcecs" -gt 0 ] || exit 1
    [ "$_wmsourcecs" -le 300 ] || _wmsourcecs=300
    _wmsourcemax=$(printf '%d.%02d' "$((_wmsourcecs/100))" "$((_wmsourcecs%100))")
    # shellcheck disable=SC2086
    _wmurl=$(speed_source "$_wmcache" $_wmca --interface "if!$_wmif" --max-time "$_wmsourcemax") || exit 1
    [ ! -f "$TRY_CANCEL" ] && probe_time_left "$TRY_WARP_DEADLINE" && [ "$_ptleft" -ge "$_wmpad" ] || exit 1
    wd_tick_alive && exit 8
    echo "$_wmurl" > "$_wmsaved"
    echo "$_wmurl" > "$_wmsrc"
    _wmcap=${TRY_PROTON_BYTES_LEFT:-$((WARP_ATTEMPT_MB * 1000000))}
    _wmfifo=$_wmb.pipe
    : > "$_wmb.count" || exit 1
    _wmpids=; _wmrefs=; _wmn=0
    awg_probe_measure_clock || exit 1
    _wmstop=$((_wmcs+WARP_CURL_CS))
    speed_sink_start "$_wmfifo" "$_wmcap" || exit 1
    _wmsink=$SPEED_SINK_PID
    exec 8>"$_wmfifo" || exit 1
    while [ "$_wmn" -lt "$WARP_STREAMS" ]; do
        _wmn=$((_wmn+1))
        awg_probe_measure_lane > "$_wmb.stat$_wmn" 2>/dev/null &
        _wmp=$!; _wmpids="$_wmpids $_wmp"
        _wmrefs="$_wmrefs $_wmp:$(proc_start_id "$_wmp")"
    done
    (
        daemon_step_init
        _wmyield=0
        _wmticks=$((6*DAEMON_STEP_Q))
        while [ ! -f "$TRY_CANCEL" ] && [ ! -f "$_wmb.end" ] && [ "$_wmticks" -gt 0 ]; do
            # A new curl can block opening the FIFO if the sink already hit the cap.
            kill -0 "$_wmsink" 2>/dev/null || break
            if wd_tick_alive; then _wmyield=8; break; fi
            [ -d "/proc/$TRY_JOB_PID" ] && [ -d "/proc/$TRY_PROBE_PID" ] || break
            daemon_step; _wmticks=$((_wmticks-1))
        done
        [ ! -f "$_wmb.end" ] || exit 0
        for _wmref in $_wmrefs; do
            proc_ref_alive "${_wmref%%:*}" "${_wmref#*:}" && kill "${_wmref%%:*}" 2>/dev/null
        done
        exit "$_wmyield"
    ) 8>&- &
    _wmwatch=$!
    _wmok=1
    sleep "$WARP_WARMUP"
    awg_probe_measure_snapshot 1 || _wmok=0
    _wmfirst=$_wmtime; _wmbody0=$_wmsample
    # Keep both one-second windows in case a lane starts late or ends early.
    sleep "$WARP_MIN_WINDOW"
    [ "$_wmok" = 0 ] || awg_probe_measure_snapshot 2 || _wmok=0
    _wmmid=$_wmtime; _wmbodymid=$_wmsample
    sleep "$((WARP_WINDOW-WARP_MIN_WINDOW))"
    [ "$_wmok" = 0 ] || awg_probe_measure_snapshot 3 || _wmok=0
    for _wmp in $_wmpids; do
        wait "$_wmp" || _wmok=0
    done
    : > "$_wmb.end"
    wait "$_wmwatch"; _wmwatchrc=$?
    exec 8>&-
    wait "$_wmsink" || exit 1
    _wmtotal=$(speed_sink_read 0 "$_wmfifo.dd") || exit 1
    _wmused=${_wmtotal%% *}
    printf '%s\n' "$_wmused" > "$_wmb.count"
    if [ "$_wmused" -ge "$_wmcap" ]; then
        [ -z "${TRY_PROTON_SPEED:-}" ] || exit 16
        exit 1
    fi
    if [ "$_wmwatchrc:$_wmused" = 8:0 ]; then
        rm -f "$_wmb.end"
        exit 8
    fi
    [ "$_wmwatchrc:$_wmok" = 0:1 ] && [ "$_wmused" -gt 0 ] && [ "$_wmused" -lt "$_wmcap" ] &&
        [ ! -f "$TRY_CANCEL" ] && speed_sink_read 4 "$_wmfifo.dd" >/dev/null || exit 1
    _wmrate=$(LC_ALL=C awk -v start="$_wmfirst" -v body0="$_wmbody0" -v middle="$_wmmid" -v bodymid="$_wmbodymid" \
        -v finish="$_wmtime" -v body1="$_wmsample" -v streams="$WARP_STREAMS" \
        -v seconds="$WARP_WINDOW" -v minimum="$WARP_MIN_WINDOW" '
        function number(n) { return n ~ /^[0-9]+([.][0-9]+)?$/ }
        function mbps(a, b, length_s, elapsed, bytes) {
            elapsed=b[2]-a[2]; bytes=b[1]-a[1]
            if (a[1]<=0 || bytes<65536 || elapsed<length_s-0.01) return 0
            return 8*bytes/elapsed/1000000
        }
        FNR==1 { lanes++; lane_done=0; reached_middle=0; begins=$4+$2 }
        lane_done { next }
        $1 !~ /^2[0-9][0-9]$/ || !number($2) || !number($3) || !number($4) || $2<=0 || $3<$2 { lane_done=1; next }
        begins<=start && !reached_middle && $4+$3>=middle { early++; reached_middle=1 }
        $4+$3>=finish {
            if (begins<=start) full++
            if (begins<=middle) late++
            lane_done=1
        }
        END {
            if (lanes!=streams) exit 1
            split(body0,a," "); split(bodymid,b," "); split(body1,c," ")
            if (full==streams && b[1]>a[1] && c[1]>b[1]) rate=mbps(a,c,seconds)
            if (!rate && early==streams) rate=mbps(a,b,minimum)
            if (!rate && late==streams) rate=mbps(b,c,minimum)
            if (rate<0.0005) exit 1
            printf "%.3f\n", rate
        }' "$_wmb".stat*) || exit 1
    _wmservice=$(speed_source_id "$_wmurl")
    printf '%s%s\n' "$_wmrate" "${_wmservice:+ $_wmservice}" > "$_wmb.rate"
)

# Normalize once before either staging or probing. Output is a private profile;
# public errors are selected by exit code and never include a supplied value.
awg_probe_proton_normalize() {
	_pn_defaults=$(awg_probe_mask '') || return 1
	LC_ALL=C awk -v defaults="$_pn_defaults" -v given="${1:-}" '
		function trim(s) { sub(/^[[:space:]]+/, "", s); sub(/[[:space:]]+$/, "", s); return s }
		function uint(s,lo,hi) { return s ~ /^(0|[1-9][0-9]*)$/ && s+0 >= lo && s+0 <= hi }
		function ipv4(s, a,i) {
			if (split(s, a, /\./) != 4) return 0
			for (i=1; i<=4; i++) if (!uint(a[i],0,255)) return 0
			return 1
		}
		function ipv6(s, a,i,groups,short,tail) {
			if (s !~ /:/ || s ~ /:::|^:[^:]|[^:]:$/) return 0
			if (s ~ /\./) {
				tail=s; sub(/^.*:/,"",tail)
				if (!ipv4(tail)) return 0
				s=substr(s,1,length(s)-length(tail)) "0:0"
			}
			short=index(s,"::")
			if (short) {
				if (index(substr(s,short+2),"::")) return 0
				s=substr(s,1,short-1) ":" substr(s,short+2)
				sub(/^:/,"",s); sub(/:$/,"",s)
			}
			groups=split(s,a,":")
			if ((!short && groups!=8) || (short && groups>=8)) return 0
			for (i=1; i<=groups; i++) if (length(a[i])>4 || a[i] !~ /^[0-9a-fA-F]+$/) return 0
			return 1
		}
		function cidr(s, v4,a,n) {
			n=split(s,a,"/")
			return n==2 && (ipv4(a[1]) ? uint(a[2],0,32) : (!v4 && ipv6(a[1]) && uint(a[2],0,128)))
		}
		function key(s) { return length(s)==44 && s !~ /^A+=$/ && s ~ /^[A-Za-z0-9+\/]+[AEIMQUYcgkosw048]=$/ }
		function fields(section,names, a,n,i) {
			n=split(names,a," "); for (i=1; i<=n; i++) canon[section,tolower(a[i])]=a[i]
		}
		BEGIN {
			fields(1,"PrivateKey Address DNS MTU ListenPort Jc Jmin Jmax S1 S2 S3 S4 H1 H2 H3 H4 I1 I2 I3 I4 I5")
			fields(2,"PublicKey PresharedKey AllowedIPs Endpoint PersistentKeepalive")
			n=split(defaults, def, "\n")
			for (i=1; i<=n; i++) {
				split(def[i], pair, " = "); field=pair[1]
				if (field ~ /^H[1-4]$/) hmin[field]=hmax[field]=pair[2]+0
			}
		}
		{
			if (NR==1 && index($0,"# enodia-proton-name: ")==1) filename=substr($0,23)
			sub(/#.*/, ""); line=trim($0)
			if (line=="") next
			if (tolower(line)=="[interface]" && !section) { section=1; out[++lines]="[Interface]"; next }
			if (tolower(line)=="[peer]" && section==1) { section=2; out[++lines]="\n[Peer]"; next }
			if (!(eq=index(line,"="))) { stray=1; next }
			field=canon[section,tolower(trim(substr(line,1,eq-1)))]; value=trim(substr(line,eq+1))
			if (field=="") { stray=1; next }
			if (used[field]++ || value=="") { bad=1; next }
			# The site shows a key once, at creation. A file downloaded later carries asterisks.
			if (field=="PrivateKey" && value ~ /^[*]+$/) hidden=1
			if (field ~ /Key$/ && !key(value)) bad=1
			if (field=="Endpoint" && (split(value,ep,":")!=2 || !ipv4(ep[1]) || !uint(ep[2],1,65535))) bad=1
			if (field=="Address" || field=="AllowedIPs" || field=="DNS") {
				n=split(value,items,",")
				for (i=1; i<=n; i++) {
					item=trim(items[i]); if (item=="0.0.0.0/0" && field=="AllowedIPs") default4=1
					if (field=="DNS" ? !(ipv4(item)||ipv6(item)) : !cidr(item,field=="Address" && i==1)) bad=1
					items[i]=item
				}
				value=items[1]; for (i=2; i<=n; i++) value=value ", " items[i]
			}
			if ((field=="ListenPort" || field=="PersistentKeepalive") && value!="off" && !uint(value,0,65535)) bad=1
			if (field=="ListenPort" && value=="off") bad=1
			if (field=="MTU" && !uint(value,576,65535)) bad=1
			if (field ~ /^(Jc|Jmin|Jmax|S[1-4])$/ && !uint(value,0,65535)) bad=1
			if (field ~ /^H[1-4]$/) {
				n=split(value,range,"-"); hmin[field]=range[1]+0; hmax[field]=range[n]+0
				if (n>2 || !uint(range[1],0,4294967295) || !uint(range[n],hmin[field],4294967295)) bad=1
			}
			if (field ~ /^I[1-5]$/ && value !~ /^(<(b 0x([0-9a-fA-F][0-9a-fA-F])+|(r|rc|rd) [0-9]+|c|t)>)+$/) bad=1
			if (field=="Jmin") jmin=value+0
			if (field=="Jmax") jmax=value+0
			out[++lines]=field " = " value
		}
		END {
			if (hidden) exit 3
			if (stray) exit 2
			if (bad || !used["PrivateKey"] || !used["PublicKey"] || !used["Address"] || !used["Endpoint"] || !default4 ||
			    (used["Jmin"] && used["Jmax"] && jmin>jmax)) exit 1
			for (h=1; h<=4; h++) for (k=h+1; k<=4; k++) {
				a="H" h; b="H" k
				if (hmin[a]<=hmax[b] && hmin[b]<=hmax[a]) exit 1
			}
			if (given!="") filename=given
			if (length(filename)<=1020 && filename!="" && filename!~/[\/\\[:cntrl:]]/)
				print "# enodia-proton-name: " filename
			for (i=1; i<=lines; i++) print out[i]
		}
	'
}
