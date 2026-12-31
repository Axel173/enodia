#!/bin/sh
# dns-intercept.sh — detects ISP interception/forging of plain DNS:53 on the router's direct upstream path.
#
# WHY (issue #6, BE3600 RD15; also measured on Dom.ru 30.10.2026). With encrypted DNS off in direct modes
# (Zapret, ByeDPI, VPN off, fail-open, fresh install), dnsmasq forwards plain UDP:53 to 1.1.1.1/8.8.8.8 or
# the ISP's stock resolver. Some ISPs answer UDP:53 themselves for blocked domains (NXDOMAIN, sinkhole/stub IP,
# or transparent hijacking even of non-DNS addresses), while DoH answers normally. Clients break while the
# panel stays green.
#
# SCOPE & PATH DECISION:
#  - Encrypted DNS ON (`src=doh` or `doh_upstream_set`): skip, no probe — upstream is already encrypted.
#  - Tunnel upstream (`via=tunnel`): skip, no probe — dnsmasq's upstream rides the VPN tunnel, so WAN-side
#    plain DNS:53 interception does not affect the router's resolution.
#  - Direct plain upstream (`via=direct`, `src=ours|stock`): probe a small fixed set of commonly forged names
#    over plain UDP:53 to the current upstream vs WAN-bound DoH (`dns-lib.sh::doh_ips` with `--interface`).
#  - Verdict `forged` ONLY on a clear mismatch (NXDOMAIN / NODATA / bogon stub / shared block-page IP across
#    two unrelated names vs real public DoH A records, or a valid DNS reply from a non-DNS host 198.51.100.53
#    after DoH confirmed live WAN). Never on timeout, error, or failed DoH (a failed probe is not a cause).
#  - Primary plain client is `dnsq` (direct UDP:53 to `$upstream`, bypassing dnsmasq cache/hosts, exact rcode).
#    When `dnsq` is not installed yet (fresh install + Zapret before the `doh` package is installed), falls back
#    to `nslookup` against our local dnsmasq gated by a healthy control name and double-checked negative replies.
#  - Read-only diagnostics only: NO DNS setter here (`doh-lib.sh` is the single upstream writer, C123/C146).
#    Quiet: no mail. Results cached in RAM (`$DNS_INT_CACHE`) with monotonic timestamp.
#
# Verbs:
#   dns-intercept.sh json [secs]      — cache-only JSON for cgi-bin/data (on miss, kicks detached probe and answers state:"checking")
#   dns-intercept.sh status           — cache/running-only JSON for poll requests (never kicks, never probes)
#   dns-intercept.sh kick [secs]      — invalidate cache, kick detached probe, answer state:"checking" immediately (for cgi-bin/action)
#   dns-intercept.sh probe [secs]     — run bounded probe, update RAM cache, print JSON (detached worker / CLI only)
#   dns-intercept.sh cached-forged    — 0-ms cache-only check for emit_tech: prints 1 if fresh forged cache matches now, else 0
#   dns-intercept.sh on-dns-change    — called after DNS upstream change / install: invalidates stale cache, kicks bg probe if direct
#   dns-intercept.sh clear            — drop cached verdict

ENODIA_DIR=${ENODIA_DIR:-/data/usr/app/enodia}
ENODIA_BIN=${ENODIA_BIN:-/data/usr/app/enodia-bin}
ENODIA_STATE=${ENODIA_STATE:-/data/usr/app/enodia-state}
DNS_INT_CACHE=${DNS_INT_CACHE:-/tmp/enodia-dns-intercept}
DNS_INT_LOCK=${DNS_INT_LOCK:-/tmp/enodia-dns-intercept.lock}
DNS_INT_PID=${DNS_INT_PID:-/tmp/enodia-dns-intercept.pid}
DNS_INT_KICK=${DNS_INT_KICK:-/tmp/enodia-dns-intercept.kicked}
DNS_INT_TTL=${DNS_INT_TTL:-1800}
DNS_INT_FAIL_TTL=${DNS_INT_FAIL_TTL:-60}
DNS_INT_LOCK_STALE=${DNS_INT_LOCK_STALE:-60}
DNS_INT_CAP=${DNS_INT_CAP:-30}
DNS_INT_WAIT=${DNS_INT_WAIT:-6}
DNS_INT_NAMES=${DNS_INT_NAMES:-"www.youtube.com rutracker.org instagram.com"}
DNS_INT_NON_DNS=${DNS_INT_NON_DNS:-198.51.100.53}
DNS_INT_CTRL=${DNS_INT_CTRL:-one.one.one.one}
DNS_INT_HOSTS=${DNS_INT_HOSTS:-/etc/hosts}
DNS_INT_CONF_DIRS=${DNS_INT_CONF_DIRS:-"/tmp/dnsmasq.d /etc/dnsmasq.d"}

# Fast path for clear: no libraries needed.
if [ "${DNS_INT_LIB_ONLY:-0}" != 1 ] && [ "${1:-}" = clear ]; then
	rm -f "$DNS_INT_CACHE" "$DNS_INT_KICK" 2>/dev/null
	exit 0
fi

di_ensure_uptime() {
	if ! command -v uptime_s >/dev/null 2>&1 && [ -f "$ENODIA_DIR/clock-lib.sh" ]; then . "$ENODIA_DIR/clock-lib.sh"; fi
	command -v uptime_s >/dev/null 2>&1 || uptime_s() { _cl_u=; { read -r _cl_u _cl_r < /proc/uptime || :; } 2>/dev/null; _cl_u=${_cl_u%%.*}; case "$_cl_u" in ''|*[!0-9]*) _cl_u=999999999 ;; esac; echo "$_cl_u"; }
}

di_sani() { printf '%s' "$1" | tr -cd 'A-Za-z0-9._:/ -'; }
# Fast sanitizer: zero forks on clean tokens (used per field in cache/JSON paths).
# Quoted backslash pattern is mandatory on router busybox 1.25.1 ash (see transport-byedpi.sh:174).
di_clean() {
	case "$1" in
		*[!A-Za-z0-9._:/\ -]*|*'\'*) DI_S=$(di_sani "$1") ;;
		*) DI_S=$1 ;;
	esac
}

# Strict IPv4 check (four 0..255 octets, pure sh).
di_is_ipv4() {
	case "$1" in
		''|*[!0-9.]*|.*|*.|*..* ) return 1 ;;
	esac
	_di4_o=$IFS; IFS='.'
	set -- $1
	IFS=$_di4_o
	[ "$#" -eq 4 ] || return 1
	for _di4_x in "$1" "$2" "$3" "$4"; do
		case "$_di4_x" in ''|0[0-9]*|*[!0-9]*) return 1 ;; esac
		[ "$_di4_x" -le 255 ] || return 1
	done
	return 0
}

# Classify DNS path fields ($1 src, $2 via, $3 addr) into DI_SRC/DI_VIA/DI_ADDR/DI_UP/DI_PORT/DI_SKIP_WHY.
di_classify_path() {
	di_clean "$1"; DI_SRC=$DI_S
	di_clean "$2"; DI_VIA=$DI_S
	_dcp_addr=$3
	# Preserve '#' for ip#port parsing while stripping any unsafe/glob characters.
	case "$_dcp_addr" in
		*[!A-Za-z0-9._:#\ -]*|*'\'*) _dcp_addr=$(printf '%s' "$_dcp_addr" | tr -cd 'A-Za-z0-9._:# -') ;;
	esac
	DI_ADDR=$_dcp_addr; DI_UP=''; DI_PORT=53; DI_SKIP_WHY=''
	if [ "$DI_SRC" = doh ] || { command -v doh_upstream_set >/dev/null 2>&1 && doh_upstream_set; }; then
		DI_SKIP_WHY=encrypted; return 1
	fi
	if [ "$DI_VIA" = tunnel ]; then
		DI_SKIP_WHY=tunnel; return 1
	fi
	if [ "$DI_VIA" != direct ]; then
		DI_SKIP_WHY=unknown_path; return 1
	fi
	for _dcp_tok in $DI_ADDR; do
		_dcp_h=${_dcp_tok%%#*}
		_dcp_p=53
		case "$_dcp_tok" in *#*) _dcp_p=${_dcp_tok#*#} ;; esac
		if di_is_ipv4 "$_dcp_h"; then
			case "$_dcp_p" in
				''|0|*[!0-9]*) _dcp_p=invalid ;;
				*) [ "$_dcp_p" -le 65535 ] 2>/dev/null || _dcp_p=invalid ;;
			esac
			DI_UP=$_dcp_h; DI_PORT=$_dcp_p; break
		fi
	done
	if [ -z "$DI_UP" ]; then
		DI_SKIP_WHY=no_upstream; return 1
	fi
	if [ "$DI_PORT" != 53 ]; then
		DI_SKIP_WHY=non_53; return 1
	fi
	return 0
}

# Read cache safely without sourcing (C143). Returns 0 if fresh and matches current direct path.
di_cache_read_fresh() {
	[ -f "$DNS_INT_CACHE" ] && [ ! -L "$DNS_INT_CACHE" ] || return 1
	DI_STATE=''; DI_FORGED=0; DI_REASON=''; DI_KIND=''; DI_NAME=''; DI_PLAIN=''; DI_DOH=''
	DI_C_UP=''; DI_C_VIA=''; DI_C_SRC=''; DI_MONO=''; DI_TS=0
	while IFS='=' read -r _dcr_k _dcr_v; do
		case "$_dcr_k" in
			state)    di_clean "$_dcr_v"; DI_STATE=$DI_S ;;
			forged)   case "$_dcr_v" in 1) DI_FORGED=1 ;; *) DI_FORGED=0 ;; esac ;;
			reason)   di_clean "$_dcr_v"; DI_REASON=$DI_S ;;
			kind)     di_clean "$_dcr_v"; DI_KIND=$DI_S ;;
			name)     di_clean "$_dcr_v"; DI_NAME=$DI_S ;;
			plain)    di_clean "$_dcr_v"; DI_PLAIN=$DI_S ;;
			doh)      di_clean "$_dcr_v"; DI_DOH=$DI_S ;;
			upstream) di_clean "$_dcr_v"; DI_C_UP=$DI_S ;;
			via)      di_clean "$_dcr_v"; DI_C_VIA=$DI_S ;;
			src)      di_clean "$_dcr_v"; DI_C_SRC=$DI_S ;;
			mono)     case "$_dcr_v" in ''|*[!0-9]*) ;; *) DI_MONO=$_dcr_v ;; esac ;;
			ts)       case "$_dcr_v" in ''|*[!0-9]*) ;; *) DI_TS=$_dcr_v ;; esac ;;
		esac
	done < "$DNS_INT_CACHE"
	[ -n "$DI_STATE" ] && [ -n "$DI_MONO" ] || return 1
	[ "$DI_C_SRC" = "$DI_SRC" ] && [ "$DI_C_VIA" = "$DI_VIA" ] && [ "$DI_C_UP" = "$DI_UP" ] || return 1
	di_ensure_uptime
	_dcr_now=$(uptime_s)
	[ "$_dcr_now" -ne 999999999 ] && [ "$_dcr_now" -ge "$DI_MONO" ] || return 1
	DI_AGE=$((_dcr_now - DI_MONO))
	_dcr_ttl=$DNS_INT_TTL
	[ "$DI_STATE" = inconclusive ] && _dcr_ttl=$DNS_INT_FAIL_TTL
	[ "$DI_AGE" -lt "$_dcr_ttl" ]
}

di_format_json() {
	_dej_f=false; [ "$DI_FORGED" = 1 ] && _dej_f=true
	_dej_age=${DI_AGE:-0}
	case "$_dej_age" in ''|*[!0-9]*) _dej_age=0 ;; esac
	di_clean "$DI_STATE"; _dej_st=$DI_S
	di_clean "$DI_REASON"; _dej_rs=$DI_S
	di_clean "$DI_KIND"; _dej_kd=$DI_S
	di_clean "$DI_NAME"; _dej_nm=$DI_S
	di_clean "$DI_PLAIN"; _dej_pl=$DI_S
	di_clean "$DI_DOH"; _dej_dh=$DI_S
	di_clean "$DI_UP"; _dej_up=$DI_S
	DI_JSON="{\"state\":\"$_dej_st\",\"forged\":$_dej_f,\"reason\":\"$_dej_rs\",\"kind\":\"$_dej_kd\",\"name\":\"$_dej_nm\",\"plain\":\"$_dej_pl\",\"doh\":\"$_dej_dh\",\"upstream\":\"$_dej_up\",\"age\":$_dej_age}"
}

di_emit_json() {
	di_format_json
	printf '%s\n' "$DI_JSON"
}

# In-process cache-only check for web/cgi-bin/data::emit_tech (zero forks, zero library loads).
# Caller already ran dns_now and gated on direct plain DNS.
di_tech_forged() {   # $1 dsrc, $2 dvia, $3 dadr
	[ "$1" != doh ] && [ "$2" = direct ] && [ -f "$DNS_INT_CACHE" ] && [ ! -L "$DNS_INT_CACHE" ] || return 1
	_dtf_up=''
	for _dtf_t in $3; do
		_dtf_h=${_dtf_t%%#*}
		case "$_dtf_h" in *.*.*.*)
			case "$_dtf_t" in *#53) ;; *#*) return 1 ;; esac
			_dtf_up=$_dtf_h; break ;;
		esac
	done
	[ -n "$_dtf_up" ] || return 1
	_dtf_f=0; _dtf_src=''; _dtf_via=''; _dtf_cup=''; _dtf_m=''
	while IFS='=' read -r _dtf_k _dtf_v; do
		case "$_dtf_k" in
			forged)   _dtf_f=$_dtf_v ;;
			src)      _dtf_src=$_dtf_v ;;
			via)      _dtf_via=$_dtf_v ;;
			upstream) _dtf_cup=$_dtf_v ;;
			mono)     _dtf_m=$_dtf_v ;;
		esac
	done < "$DNS_INT_CACHE"
	[ "$_dtf_f" = 1 ] && [ "$_dtf_src" = "$1" ] && [ "$_dtf_via" = "$2" ] && [ "$_dtf_cup" = "$_dtf_up" ] || return 1
	case "$_dtf_m" in ''|*[!0-9]*) return 1 ;; esac
	di_ensure_uptime
	_dtf_now=$(uptime_s)
	[ "$_dtf_now" -ne 999999999 ] && [ "$_dtf_now" -ge "$_dtf_m" ] && [ $((_dtf_now - _dtf_m)) -lt "$DNS_INT_TTL" ]
}

# In-process cache/status reader for web/cgi-bin/data::emit_doh (zero forks on skip, cache hit,
# or idle lan=0 poll). Sets DI_JSON and returns 0 when answered in-process; returns 1 when the
# caller needs to fork dns-intercept.sh (full-load cache miss or lan=0 with live lock/pid/kick).
di_doh_cache_json() {   # $1 src, $2 via, $3 addr, $4 lan0 (1|0)
	_ddcj_lan0=${4:-0}; DI_JSON=''
	if ! di_classify_path "$1" "$2" "$3"; then
		DI_STATE=skipped; DI_FORGED=0; DI_REASON=$DI_SKIP_WHY; DI_KIND=''; DI_NAME=''; DI_PLAIN=''; DI_DOH=''; DI_AGE=0
		di_format_json
		return 0
	fi
	if di_cache_read_fresh; then
		di_format_json
		return 0
	fi
	if [ "$_ddcj_lan0" = 1 ] && [ ! -d "$DNS_INT_LOCK" ] && [ ! -f "$DNS_INT_PID" ] && [ ! -f "$DNS_INT_KICK" ]; then
		DI_STATE=inconclusive; DI_FORGED=0; DI_REASON=probe_failed; DI_KIND=''; DI_NAME=''; DI_PLAIN=''; DI_DOH=''; DI_AGE=0
		di_format_json
		return 0
	fi
	return 1
}
if [ "${DNS_INT_LIB_ONLY:-0}" = 1 ]; then return 0; fi

if [ -f "$ENODIA_DIR/clock-lib.sh" ]; then . "$ENODIA_DIR/clock-lib.sh"; fi
if [ -f "$ENODIA_DIR/label-lib.sh" ]; then . "$ENODIA_DIR/label-lib.sh"; fi
if [ -f "$ENODIA_DIR/daemon-lib.sh" ]; then . "$ENODIA_DIR/daemon-lib.sh"; fi
if [ -f "$ENODIA_DIR/dns-lib.sh" ]; then . "$ENODIA_DIR/dns-lib.sh"; fi
if [ -f "$ENODIA_DIR/doh-lib.sh" ]; then . "$ENODIA_DIR/doh-lib.sh"; fi

# Load heavy probe-only libraries lazily so cache/status/kick verbs avoid extra sourcing.
di_load_probe_libs() {
	if [ -f "$ENODIA_DIR/store-lib.sh" ]; then . "$ENODIA_DIR/store-lib.sh"; fi
	if [ -f "$ENODIA_DIR/ip-lib.sh" ]; then . "$ENODIA_DIR/ip-lib.sh"; fi
}

command -v bin_path >/dev/null 2>&1 || bin_path() { printf '%s' "$ENODIA_BIN/$1"; }
command -v uptime_s >/dev/null 2>&1 || uptime_s() { _cl_u=; { read -r _cl_u _cl_r < /proc/uptime || :; } 2>/dev/null; _cl_u=${_cl_u%%.*}; case "$_cl_u" in ''|*[!0-9]*) _cl_u=999999999 ;; esac; echo "$_cl_u"; }
command -v wan_iface >/dev/null 2>&1 || wan_iface() { ip route show default 2>/dev/null | awk '/^default/{d=""; for(i=1;i<=NF;i++) if($i=="dev") d=$(i+1); if(d!="" && d !~ /^(awg|xtun|tt[0-9])/){print d; exit}}'; }
command -v daemon_exec_nofile >/dev/null 2>&1 || daemon_exec_nofile() { "$@"; }
command -v pid_runs >/dev/null 2>&1 || pid_runs() { [ -n "$1" ] && [ -r "/proc/$1/cmdline" ] && tr '\000' ' ' 2>/dev/null < "/proc/$1/cmdline" | grep -qE "$2"; }
command -v lbl_commit_out >/dev/null 2>&1 || lbl_commit_out() { _lcf=$1; shift; "$@" > "$_lcf.$$.new" && mv -f "$_lcf.$$.new" "$_lcf" && return 0; rm -f "$_lcf.$$.new"; return 1; }   # write-blind: shim for missing label-lib

# Whole-tree time ceiling (same detached pattern as lan-dns.sh::ld_cap).
di_cap() {   # $1 seconds
	case "$1" in ''|0|*[!0-9]*) return 0 ;; esac
	command -v proc_tree_kill >/dev/null 2>&1 || return 0
	_dic_me=$$
	( ( sleep "$1"; pid_runs "$_dic_me" 'dns-intercept\.sh probe' && proc_tree_kill "$_dic_me" ) & ) </dev/null >/dev/null 2>&1
	return 0
}

# Bogon / sinkhole / private / documentation addresses that can never be a valid public A record for our probe names.
di_is_stub_ip() {
	case "$1" in
		0.*|127.*|10.*|192.168.*|169.254.*|198.18.*|198.19.*|198.51.100.*|203.0.113.*|192.0.2.*|224.*|240.*|255.*) return 0 ;;
		172.1[6-9].*|172.2[0-9].*|172.3[0-1].*) return 0 ;;
		100.6[4-9].*|100.[7-9][0-9].*|100.1[0-1][0-9].*|100.12[0-7].*) return 0 ;;
	esac
	return 1
}

# True when every IPv4 in $1 is a stub/bogon address (empty list returns 1).
di_all_stub() {
	_dias_n=0
	for _dias_i in $1; do
		di_is_ipv4 "$_dias_i" || continue
		_dias_n=$((_dias_n + 1))
		di_is_stub_ip "$_dias_i" || return 1
	done
	[ "$_dias_n" -gt 0 ]
}

# Read current effective DNS mode via the single owner (dns-lib.sh::dns_now).
# Populates: DI_SRC, DI_VIA, DI_ADDR, DI_UP, DI_PORT, DI_SKIP_WHY.
di_current_path() {
	DI_SRC=''; DI_VIA=''; DI_ADDR=''; DI_UP=''; DI_PORT=53; DI_SKIP_WHY=''
	if ! command -v dns_now >/dev/null 2>&1; then
		DI_SKIP_WHY=unknown_path; return 1
	fi
	_dcp_out=$(dns_now 2>/dev/null)
	_dcp_src=''; _dcp_via=''; _dcp_addr=''
	while IFS='=' read -r _dcp_k _dcp_v; do
		case "$_dcp_k" in
			src)  [ -z "$_dcp_src" ] && _dcp_src=$_dcp_v ;;
			via)  [ -z "$_dcp_via" ] && _dcp_via=$_dcp_v ;;
			addr) [ -z "$_dcp_addr" ] && _dcp_addr=$_dcp_v ;;
		esac
	done <<EOF
$_dcp_out
EOF
	di_classify_path "$_dcp_src" "$_dcp_via" "$_dcp_addr"
}

# Query DoH over WAN for public IPv4 A records of $1 (reuses dns-lib.sh::doh_ips + curl_ca_opt).
# Sets DI_DOH_IPS and remembers the working DoH URL first for subsequent domains in this probe run.
di_doh_pub() {
	DI_DOH_IPS=''
	if ! command -v doh_ips >/dev/null 2>&1; then return 1; fi
	for _ddp_u in $_di_doh_urls; do
		_ddp_raw=$(DNS_DOH_URLS=$_ddp_u; doh_ips "$1" "--connect-timeout 2 --max-time 4 --interface $_di_wan" bound 2>/dev/null) || continue
		_ddp_out=''
		for _ddp_i in $_ddp_raw; do
			di_is_ipv4 "$_ddp_i" || continue
			di_is_stub_ip "$_ddp_i" && continue
			_ddp_out="$_ddp_out${_ddp_out:+ }$_ddp_i"
		done
		if [ -n "$_ddp_out" ]; then
			if [ "$_ddp_u" != "${_di_doh_urls%% *}" ]; then
				_di_doh_urls="$_ddp_u ${_di_doh_urls%% *}"
			fi
			DI_DOH_IPS=$_ddp_out
			return 0
		fi
	done
	return 1
}

# Query UDP:53 directly via dnsq and return "<status> <rcode> <a_count> <ip1> <ip2> ...".
di_dnsq_ask() {   # $1 server_ip, $2 domain, $3 timeout_ms
	_dda_j=$("$_di_dnsq" --json --timeout-ms "$3" --expect response "$1" 53 "$2" 2>/dev/null)
	[ -n "$_dda_j" ] || { echo "io_error -1 0"; return 1; }
	printf '%s\n' "$_dda_j" | awk '
		{
			st = ""; rc = -1; ac = 0; ips = ""
			if (match($0, /"status":"[^"]*"/)) { st = substr($0, RSTART + 10, RLENGTH - 11) }
			if (match($0, /"rcode":[0-9-]+/)) { rc = substr($0, RSTART + 8, RLENGTH - 8) + 0 }
			if (match($0, /"a_count":[0-9]+/)) { ac = substr($0, RSTART + 10, RLENGTH - 10) + 0 }
			if (match($0, /"a":\[[^]]*\]/)) {
				s = substr($0, RSTART + 5, RLENGTH - 6)
				gsub(/"/, "", s); gsub(/,/, " ", s); ips = s
			}
			if (st == "") st = "malformed"
			if (ips != "") print st, rc, ac, ips
			else print st, rc, ac
		}'
}

# Check whether $1 has a local override in dns-hosts, dnsmasq conf-dirs (08-dns-hosts, adblock, geo-block,
# custom, split-runet), or /etc/hosts using dnsmasq's parent-domain suffix matching (used by no-dnsq fallback).
di_local_host_override() {
	_dlho_d=$1
	if [ -s "$ENODIA_STATE/.dns-hosts" ] && awk -v q="$_dlho_d" '
		BEGIN { q = tolower(q) }
		{
			sub(/#.*/, "")
			p = tolower($1); sub(/^\./, "", p)
			if (p != "" && (q == p || (length(q) > length(p) && substr(q, length(q) - length(p)) == "." p))) { f = 1; exit }
		}
		END { exit !f }' "$ENODIA_STATE/.dns-hosts" 2>/dev/null; then
		return 0
	fi
	if [ -s "$DNS_INT_HOSTS" ] && awk -v q="$_dlho_d" '
		BEGIN { q = tolower(q) }
		{
			sub(/#.*/, "")
			for (i = 2; i <= NF; i++) if (tolower($i) == q) { f = 1; exit }
		}
		END { exit !f }' "$DNS_INT_HOSTS" 2>/dev/null; then
		return 0
	fi
	for _dlho_dir in $DNS_INT_CONF_DIRS; do
		[ -d "$_dlho_dir" ] || continue
		for _dlho_cf in "$_dlho_dir"/*.conf; do
			[ -s "$_dlho_cf" ] || continue
			awk -v q="$_dlho_d" '
				BEGIN { q = tolower(q) }
				function dmatch(dom, pat) {
					pat = tolower(pat); sub(/^\./, "", pat)
					if (pat == "#") return 1
					if (pat == "") return 0
					return (dom == pat) || (length(dom) > length(pat) && substr(dom, length(dom) - length(pat)) == "." pat)
				}
				/^[[:space:]]*(address|local|server)=\// {
					line = $0; sub(/[[:space:]]+#.*/, "", line); sub(/^[[:space:]]*(address|local|server)=/, "", line)
					n = split(line, a, "/")
					for (i = 2; i < n; i++) if (dmatch(q, a[i])) { f = 1; exit }
					next
				}
				/^[[:space:]]*host-record=/ {
					line = $0; sub(/#.*/, "", line); sub(/^[[:space:]]*host-record=/, "", line)
					n = split(line, a, ",")
					for (i = 1; i <= n; i++) {
						gsub(/^[[:space:]]+|[[:space:]]+$/, "", a[i])
						if (tolower(a[i]) == q) { f = 1; exit }
					}
				}
				END { exit !f }' "$_dlho_cf" 2>/dev/null && return 0
		done
	done
	return 1
}

# Extract IPv4 lines from nslookup output after `Name:`.
di_ns_extract() {
	printf '%s\n' "$1" | awk '/^Name:/{f=1} f{for(i=1;i<=NF;i++) if($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) print $i}' | tr '\n' ' ' | sed 's/ *$//'
}

# Check if any public plain IP in $1 already appeared on an earlier probe name (shared ISP block-page IP),
# while not matching DoH's answers $2. Sets DI_SHARED_IP on hit.
di_check_shared_stub() {   # $1 plain_ips, $2 doh_ips
	DI_SHARED_IP=''
	_dcs_add=''
	for _dcs_pi in $1; do
		di_is_ipv4 "$_dcs_pi" || continue
		di_is_stub_ip "$_dcs_pi" && continue
		case " $2 " in *" $_dcs_pi "*) continue ;; esac
		case " $_di_seen_pub " in
			*" $_dcs_pi "*) DI_SHARED_IP=$_dcs_pi; return 0 ;;
		esac
		case " $_dcs_add " in
			*" $_dcs_pi "*) ;;
			*) _dcs_add="$_dcs_add $_dcs_pi" ;;
		esac
	done
	_di_seen_pub="$_di_seen_pub$_dcs_add"
	return 1
}

# Execute the bounded probe and populate DI_* result fields.
di_run_probe() {
	di_load_probe_libs
	DI_STATE=inconclusive; DI_FORGED=0; DI_REASON=probe_failed
	DI_KIND=''; DI_NAME=''; DI_PLAIN=''; DI_DOH=''
	DI_MONO=$(uptime_s); DI_TS=$(date +%s 2>/dev/null); case "$DI_TS" in ''|*[!0-9]*) DI_TS=0 ;; esac
	if ! di_current_path; then
		DI_STATE=skipped; DI_FORGED=0; DI_REASON=$DI_SKIP_WHY
		return 0
	fi
	_di_wan=$(wan_iface 2>/dev/null)
	if [ -z "$_di_wan" ]; then
		DI_STATE=inconclusive; DI_FORGED=0; DI_REASON=no_wan
		return 0
	fi
	# Unset DNS_SEED_DEADLINE so dns-lib.sh::_dns_seed_curl does not append a trailing --max-time 8
	# after our --max-time 4 (which would starve 8.8.8.8 on a 1.1.1.1 TLS stall); di_cap bounds total runtime.
	unset DNS_SEED_DEADLINE
	_di_doh_urls='https://1.1.1.1/dns-query https://8.8.8.8/resolve'
	_di_doh_ok=0; _di_clean_n=0; _di_plain_ok=0
	_di_seen_pub=' '; _di_doh_list=''
	_di_dnsq=$(bin_path dnsq)

	if [ -x "$_di_dnsq" ]; then
		for _di_n in $DNS_INT_NAMES; do
			_di_ans=$(di_dnsq_ask "$DI_UP" "$_di_n" 2500)
			read -r _di_pst _di_prc _di_pac _di_pips <<EOF
$_di_ans
EOF
			case "$_di_pst" in
				nxdomain)
					di_doh_pub "$_di_n"; _di_dips=$DI_DOH_IPS
					if [ -n "$_di_dips" ]; then
						DI_STATE=forged; DI_FORGED=1; DI_REASON=''; DI_KIND=nxdomain
						DI_NAME=$_di_n; DI_PLAIN=NXDOMAIN; DI_DOH=${_di_dips%% *}
						break
					fi
					DI_REASON=doh_failed ;;
				answered)
					_di_plain_ok=$((_di_plain_ok + 1))
					di_doh_pub "$_di_n"; _di_dips=$DI_DOH_IPS
					if [ -z "$_di_dips" ]; then DI_REASON=doh_failed; continue; fi
					_di_doh_ok=$((_di_doh_ok + 1))
					_di_d1=${_di_dips%% *}
					_di_doh_list="$_di_doh_list${_di_doh_list:+
}$_di_n|$_di_dips"
					if [ "${_di_pac:-0}" = 0 ] || [ -z "$_di_pips" ]; then
						DI_STATE=forged; DI_FORGED=1; DI_REASON=''; DI_KIND=empty
						DI_NAME=$_di_n; DI_PLAIN=empty; DI_DOH=$_di_d1
						break
					fi
					if di_all_stub "$_di_pips"; then
						DI_STATE=forged; DI_FORGED=1; DI_REASON=''; DI_KIND=stub
						DI_NAME=$_di_n; DI_PLAIN=${_di_pips%% *}; DI_DOH=$_di_d1
						break
					fi
					if di_check_shared_stub "$_di_pips" "$_di_dips"; then
						DI_STATE=forged; DI_FORGED=1; DI_REASON=''; DI_KIND=stub
						DI_NAME=$_di_n; DI_PLAIN=$DI_SHARED_IP; DI_DOH=$_di_d1
						break
					fi
					_di_clean_n=$((_di_clean_n + 1)) ;;
				*)
					# Timeout / SERVFAIL / IO error / malformed — never treated as forgery.
					;;
			esac
		done
		# Transparent UDP:53 hijacking proof: a reply from an unrouted non-DNS address is forged ONLY when
		# that reply is itself forged (NXDOMAIN, empty, stub, or a non-DoH IP shared across >=2 unrelated names);
		# a different valid public IP on one CDN domain is GeoDNS behind a clean transparent redirect = clean.
		if [ "$DI_FORGED" = 0 ] && [ "$_di_doh_ok" -gt 0 ] && [ -n "$DNS_INT_NON_DNS" ] && [ "$DNS_INT_NON_DNS" != "$DI_UP" ]; then
			_di_seen_pub=' '
			_di_hbad=0; _di_hname=''; _di_hval=''; _di_hdoh=''
			while IFS='|' read -r _di_hn _di_hdips; do
				[ -n "$_di_hn" ] || continue
				_di_hans=$(di_dnsq_ask "$DNS_INT_NON_DNS" "$_di_hn" 1000)
				read -r _di_hst _di_hrc _di_hac _di_hips <<EOF
$_di_hans
EOF
				case "$_di_hst" in
					nxdomain)
						_di_hbad=1; _di_hname=$_di_hn; _di_hval=NXDOMAIN; _di_hdoh=${_di_hdips%% *}; break ;;
					answered)
						if [ "${_di_hac:-0}" = 0 ] || [ -z "$_di_hips" ]; then
							_di_hbad=1; _di_hname=$_di_hn; _di_hval=empty; _di_hdoh=${_di_hdips%% *}; break
						elif di_all_stub "$_di_hips"; then
							_di_hbad=1; _di_hname=$_di_hn; _di_hval=${_di_hips%% *}; _di_hdoh=${_di_hdips%% *}; break
						elif di_check_shared_stub "$_di_hips" "$_di_hdips"; then
							_di_hbad=1; _di_hname=$_di_hn; _di_hval=$DI_SHARED_IP; _di_hdoh=${_di_hdips%% *}; break
						fi ;;
					*)
						break ;;
				esac
			done <<EOF
$_di_doh_list
EOF
			if [ "$_di_hbad" = 1 ]; then
				DI_STATE=forged; DI_FORGED=1; DI_REASON=''; DI_KIND=hijack
				DI_NAME=$_di_hname; DI_PLAIN="$DNS_INT_NON_DNS:$_di_hval"; DI_DOH=$_di_hdoh
			fi
		fi
	else
		# Fallback without dnsq (e.g. Zapret installed before the doh component).
		# Gated on a live unblocked control name so a dead dnsmasq or timeout never looks like NXDOMAIN.
		_di_ctrl_ips=''
		if command -v ns_ips >/dev/null 2>&1; then
			_di_ctrl_ips=$(ns_ips "$DNS_INT_CTRL" 3 2>/dev/null)
		fi
		_di_ctrl_ok=0
		for _di_ci in $_di_ctrl_ips; do
			if di_is_ipv4 "$_di_ci" && ! di_is_stub_ip "$_di_ci"; then _di_ctrl_ok=1; break; fi
		done
		if [ "$_di_ctrl_ok" = 0 ]; then
			DI_STATE=inconclusive; DI_FORGED=0; DI_REASON=plain_failed
			return 0
		fi
		for _di_n in $DNS_INT_NAMES; do
			di_local_host_override "$_di_n" && continue
			_di_nsout=$(timeout -t 3 nslookup "$_di_n" 2>&1); _di_nsrc=$?
			if [ "$_di_nsrc" = 0 ]; then
				_di_pips=$(di_ns_extract "$_di_nsout")
				[ -n "$_di_pips" ] || continue
				_di_plain_ok=$((_di_plain_ok + 1))
				di_doh_pub "$_di_n"; _di_dips=$DI_DOH_IPS
				if [ -z "$_di_dips" ]; then DI_REASON=doh_failed; continue; fi
				_di_doh_ok=$((_di_doh_ok + 1)); _di_d1=${_di_dips%% *}
				if di_all_stub "$_di_pips"; then
					DI_STATE=forged; DI_FORGED=1; DI_REASON=''; DI_KIND=stub
					DI_NAME=$_di_n; DI_PLAIN=${_di_pips%% *}; DI_DOH=$_di_d1
					break
				fi
				if di_check_shared_stub "$_di_pips" "$_di_dips"; then
					DI_STATE=forged; DI_FORGED=1; DI_REASON=''; DI_KIND=stub
					DI_NAME=$_di_n; DI_PLAIN=$DI_SHARED_IP; DI_DOH=$_di_d1
					break
				fi
				_di_clean_n=$((_di_clean_n + 1))
			elif [ "$_di_nsrc" = 1 ] && command -v doh_nslookup_nx >/dev/null 2>&1 && doh_nslookup_nx "$_di_nsout"; then
				# Confirmed negative reply via dns-lib.sh::doh_nslookup_nx (SERVFAIL/REFUSED "Try again" also exits 1 and stays inconclusive).
				di_doh_pub "$_di_n"; _di_dips=$DI_DOH_IPS
				if [ -z "$_di_dips" ]; then DI_REASON=doh_failed; continue; fi
				_di_doh_ok=$((_di_doh_ok + 1)); _di_d1=${_di_dips%% *}
				_di_nsout2=$(timeout -t 3 nslookup "$_di_n" 2>&1); _di_nsrc2=$?
				_di_ctrl2=$(ns_ips "$DNS_INT_CTRL" 3 2>/dev/null)
				if [ "$_di_nsrc2" = 1 ] && doh_nslookup_nx "$_di_nsout2" && [ -n "$_di_ctrl2" ]; then
					DI_STATE=forged; DI_FORGED=1; DI_REASON=''; DI_KIND=nxdomain
					DI_NAME=$_di_n; DI_PLAIN=NXDOMAIN; DI_DOH=$_di_d1
					break
				fi
			fi
		done
	fi

	if [ "$DI_FORGED" = 0 ]; then
		if [ "$_di_clean_n" -gt 0 ]; then
			DI_STATE=clean; DI_FORGED=0; DI_REASON=''
		elif [ "$_di_plain_ok" = 0 ] && [ "$DI_REASON" != doh_failed ]; then
			DI_STATE=inconclusive; DI_FORGED=0; DI_REASON=plain_failed
		fi
	fi
	return 0
}

di_cache_lines() {
	printf 'state=%s\nforged=%s\nreason=%s\nkind=%s\nname=%s\nplain=%s\ndoh=%s\nupstream=%s\nvia=%s\nsrc=%s\nmono=%s\nts=%s\n' \
		"$(di_sani "$DI_STATE")" "$DI_FORGED" "$(di_sani "$DI_REASON")" "$(di_sani "$DI_KIND")" \
		"$(di_sani "$DI_NAME")" "$(di_sani "$DI_PLAIN")" "$(di_sani "$DI_DOH")" \
		"$(di_sani "$DI_UP")" "$(di_sani "$DI_VIA")" "$(di_sani "$DI_SRC")" "$DI_MONO" "$DI_TS"
}

di_cache_write() {
	lbl_commit_out "$DNS_INT_CACHE" di_cache_lines >/dev/null 2>&1 || :
}

di_write_inconclusive() {   # $1 reason
	DI_STATE=inconclusive; DI_FORGED=0; DI_REASON=$1; DI_KIND=''; DI_NAME=''; DI_PLAIN=''; DI_DOH=''
	DI_MONO=$(uptime_s); DI_TS=$(date +%s 2>/dev/null); case "$DI_TS" in ''|*[!0-9]*) DI_TS=0 ;; esac
	DI_AGE=0
	di_cache_write
}

di_lock_reap() { rm -f "$DNS_INT_LOCK/pid" "$DNS_INT_LOCK/mono" 2>/dev/null; rmdir "$DNS_INT_LOCK" 2>/dev/null; }
# Only release the lock if we still own it (a reaped aged worker's EXIT trap must never delete a new worker's lock).
di_lock_release_own() {
	[ -d "$DNS_INT_LOCK" ] || return 0
	_dlro_p=$(cat "$DNS_INT_LOCK/pid" 2>/dev/null)
	[ "$_dlro_p" = "$$" ] && di_lock_reap
}

di_lock_aged() {
	_dla_m=$(cat "$DNS_INT_LOCK/mono" 2>/dev/null)
	case "$_dla_m" in
		''|*[!0-9]*) ;;
		*) _dla_now=$(uptime_s)
		   if [ "$_dla_now" -ne 999999999 ] && [ "$_dla_now" -ge "$_dla_m" ]; then
			   [ $((_dla_now - _dla_m)) -ge "$DNS_INT_LOCK_STALE" ]
			   return $?
		   fi ;;
	esac
	_dla_mt=$(stat -c %Y "$DNS_INT_LOCK" 2>/dev/null)
	case "$_dla_mt" in ''|*[!0-9]*) return 1 ;; esac
	command -v age_since >/dev/null 2>&1 && [ "$(age_since "$_dla_mt")" -ge "$DNS_INT_LOCK_STALE" ]
}

# True when $DNS_INT_LOCK belongs to a live probe worker within the age ceiling (C115 cmdline check).
# Reaps empty/dead/recycled-pid or aged locks; $1=wait allows a brief grace for an empty pidfile mid-acquire.
di_lock_held() {
	[ -d "$DNS_INT_LOCK" ] || return 1
	_dlh_p=$(cat "$DNS_INT_LOCK/pid" 2>/dev/null)
	case "$_dlh_p" in
		''|*[!0-9]*|0)
			if [ "${1:-}" = wait ]; then
				usleep 200000 2>/dev/null || sleep 1
				_dlh_p=$(cat "$DNS_INT_LOCK/pid" 2>/dev/null)
			fi ;;
	esac
	case "$_dlh_p" in
		''|*[!0-9]*|0)
			if [ "${1:-}" = wait ] || di_lock_aged; then di_lock_reap; fi
			return 1 ;;
	esac
	if ! pid_runs "$_dlh_p" 'dns-intercept\.sh probe'; then
		di_lock_reap
		return 1
	fi
	if di_lock_aged; then
		command -v proc_tree_kill >/dev/null 2>&1 && proc_tree_kill "$_dlh_p" 2>/dev/null || :
		di_lock_reap
		return 1
	fi
	return 0
}

# Serialize probes with a mkdir lock (reaps empty/dead/recycled/aged locks via di_lock_held).
di_lock_run() (
	if ! mkdir "$DNS_INT_LOCK" 2>/dev/null; then
		di_lock_held wait && return 2
		mkdir "$DNS_INT_LOCK" 2>/dev/null || return 2
	fi
	printf '%s\n' "$$" > "$DNS_INT_LOCK/pid"
	printf '%s\n' "$(uptime_s)" > "$DNS_INT_LOCK/mono"
	trap 'di_lock_release_own' EXIT
	trap 'exit 1' INT TERM HUP PIPE
	"$@"
)

di_probe_and_save() {
	di_run_probe
	DI_AGE=0
	if [ "$(cat "$DNS_INT_LOCK/pid" 2>/dev/null)" = "$$" ]; then
		di_cache_write
		rm -f "$DNS_INT_KICK" 2>/dev/null
	fi
	di_emit_json
}

cmd_probe() {
	di_cap "${1:-$DNS_INT_CAP}"
	if ! di_current_path; then
		DI_STATE=skipped; DI_FORGED=0; DI_REASON=$DI_SKIP_WHY; DI_KIND=''; DI_NAME=''; DI_PLAIN=''; DI_DOH=''; DI_AGE=0
		rm -f "$DNS_INT_CACHE" "$DNS_INT_KICK" 2>/dev/null
		di_emit_json
		return 0
	fi
	di_lock_run di_probe_and_save
	_cp_rc=$?
	if [ "$_cp_rc" = 2 ]; then
		# Another probe is already running — wait briefly for its cached result instead of duplicating traffic.
		# Never write $DNS_INT_CACHE from a losing contender: the live winner owns the cache, and an unlocked
		# `busy` write would abort UI polling or overwrite a fresh verdict.
		_cp_w=0
		while [ "$_cp_w" -lt "$DNS_INT_WAIT" ]; do
			sleep 1
			if di_cache_read_fresh; then di_emit_json; return 0; fi
			di_lock_held || break
			_cp_w=$((_cp_w + 1))
		done
		if di_cache_read_fresh; then di_emit_json; return 0; fi
		DI_STATE=inconclusive; DI_FORGED=0; DI_REASON=busy; DI_KIND=''; DI_NAME=''; DI_PLAIN=''; DI_DOH=''; DI_AGE=0
		di_emit_json
	fi
	return 0
}

# True when a detached probe worker is currently running (lock holder or just-spawned pidfile, judged by pid_runs).
di_probe_running() {
	di_lock_held && return 0
	if [ -f "$DNS_INT_PID" ]; then
		_dpr_p=$(cat "$DNS_INT_PID" 2>/dev/null)
		case "$_dpr_p" in ''|*[!0-9]*|0) rm -f "$DNS_INT_PID" 2>/dev/null ;; *)
			if pid_runs "$_dpr_p" 'dns-intercept\.sh probe'; then
				_dpr_mt=$(stat -c %Y "$DNS_INT_PID" 2>/dev/null)
				case "$_dpr_mt" in ''|*[!0-9]*) return 0 ;; esac
				if ! command -v age_since >/dev/null 2>&1 || [ "$(age_since "$_dpr_mt")" -lt "$DNS_INT_LOCK_STALE" ]; then
					return 0
				fi
			fi
			rm -f "$DNS_INT_PID" 2>/dev/null ;;
		esac
	fi
	return 1
}

# Single detached-launch helper shared by on-dns-change, json (cache miss), and kick (action recheck).
# Returns 0 if a probe is running (already or newly spawned), 1 if detached launch is unavailable.
di_kick_bg() {   # $1 optional cap secs (default $DNS_INT_CAP)
	if di_probe_running; then
		: > "$DNS_INT_KICK" 2>/dev/null || :
		return 0
	fi
	rm -f "$DNS_INT_PID" 2>/dev/null
	_dk_ssd=${DNS_INT_SSD:-/sbin/start-stop-daemon}
	if [ -x "$_dk_ssd" ]; then
		daemon_exec_nofile "$_dk_ssd" -S -b -m -p "$DNS_INT_PID" -x /bin/sh -- "$ENODIA_DIR/dns-intercept.sh" probe "${1:-$DNS_INT_CAP}" </dev/null >/dev/null 2>&1 || return 1
		: > "$DNS_INT_KICK" 2>/dev/null || :
		return 0
	fi
	return 1
}

# Cache-only JSON for cgi-bin/data (never runs a synchronous network probe inside a CGI — uhttpd SIGKILLs on client close).
# On a cache miss, kicks the detached probe via di_kick_bg and answers state:"checking" immediately.
cmd_json() {
	if ! di_current_path; then
		DI_STATE=skipped; DI_FORGED=0; DI_REASON=$DI_SKIP_WHY; DI_KIND=''; DI_NAME=''; DI_PLAIN=''; DI_DOH=''; DI_AGE=0
		di_emit_json
		return 0
	fi
	if di_cache_read_fresh; then
		di_emit_json
		return 0
	fi
	DI_FORGED=0; DI_KIND=''; DI_NAME=''; DI_PLAIN=''; DI_DOH=''; DI_AGE=0
	if di_kick_bg "${1:-$DNS_INT_CAP}"; then
		DI_STATE=checking; DI_REASON=''
	else
		di_write_inconclusive launch_failed
	fi
	di_emit_json
}

# Poll-safe cache/running-only JSON for lan=0 refreshes: never spawns a new probe, so a dead worker cannot re-kick forever.
# Only caches short-TTL probe_failed when a kicked worker vanished without writing a verdict ($DNS_INT_KICK); an unrelated
# poll on an expired cache (e.g. during a >60s doh component install) never poisons $DNS_INT_CACHE.
cmd_status() {
	if ! di_current_path; then
		DI_STATE=skipped; DI_FORGED=0; DI_REASON=$DI_SKIP_WHY; DI_KIND=''; DI_NAME=''; DI_PLAIN=''; DI_DOH=''; DI_AGE=0
		di_emit_json
		return 0
	fi
	if di_cache_read_fresh; then
		di_emit_json
		return 0
	fi
	DI_FORGED=0; DI_KIND=''; DI_NAME=''; DI_PLAIN=''; DI_DOH=''; DI_AGE=0
	if di_probe_running; then
		DI_STATE=checking; DI_REASON=''
	elif [ -f "$DNS_INT_KICK" ]; then
		rm -f "$DNS_INT_KICK" 2>/dev/null
		di_write_inconclusive probe_failed
	else
		DI_STATE=inconclusive; DI_REASON=probe_failed
	fi
	di_emit_json
}

# On-demand recheck from cgi-bin/action: clears cache, kicks detached probe via di_kick_bg, returns state:"checking" at once.
cmd_kick() {
	if ! di_current_path; then
		DI_STATE=skipped; DI_FORGED=0; DI_REASON=$DI_SKIP_WHY; DI_KIND=''; DI_NAME=''; DI_PLAIN=''; DI_DOH=''; DI_AGE=0
		rm -f "$DNS_INT_CACHE" "$DNS_INT_KICK" 2>/dev/null
		di_emit_json
		return 0
	fi
	rm -f "$DNS_INT_CACHE" 2>/dev/null
	DI_FORGED=0; DI_KIND=''; DI_NAME=''; DI_PLAIN=''; DI_DOH=''; DI_AGE=0
	if di_kick_bg "${1:-$DNS_INT_CAP}"; then
		DI_STATE=checking; DI_REASON=''
	else
		di_write_inconclusive launch_failed
	fi
	di_emit_json
}

cmd_cached_forged() {
	if ! di_current_path; then
		echo 0; return 0
	fi
	if di_cache_read_fresh && [ "$DI_FORGED" = 1 ]; then
		echo 1; return 0
	fi
	echo 0
}

cmd_on_dns_change() {
	if ! di_current_path; then
		rm -f "$DNS_INT_CACHE" "$DNS_INT_KICK" 2>/dev/null
		return 0
	fi
	# Already have a fresh definitive verdict for this exact direct upstream — do not storm probes.
	if di_cache_read_fresh && [ "$DI_STATE" != inconclusive ]; then
		return 0
	fi
	rm -f "$DNS_INT_CACHE" 2>/dev/null
	di_kick_bg "$DNS_INT_CAP" || :
	return 0
}

case "$1" in
	json)          cmd_json "${2:-}" ;;
	status)        cmd_status ;;
	kick)          cmd_kick "${2:-}" ;;
	probe)         cmd_probe "${2:-}" ;;
	cached-forged) cmd_cached_forged ;;
	on-dns-change) cmd_on_dns_change ;;
	clear)         rm -f "$DNS_INT_CACHE" "$DNS_INT_KICK" 2>/dev/null ;;
	*) echo "usage: dns-intercept.sh json [secs]|status|kick [secs]|probe [secs]|cached-forged|on-dns-change|clear" >&2; exit 2 ;;
esac
