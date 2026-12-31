#!/bin/sh
# Shared bounded HTTP fetch for lists and subscriptions.
if [ -f "$ENODIA_DIR/ip-lib.sh" ]; then . "$ENODIA_DIR/ip-lib.sh"; fi
command -v wan_iface >/dev/null 2>&1 || wan_iface() { ip route show default 2>/dev/null | awk '/^default/{d=""; for(i=1;i<=NF;i++) if($i=="dev") d=$(i+1); if(d!="" && d !~ /^(awg|xtun|tt[0-9])/){print d; exit}}'; }
if ! command -v curl_ca_opt >/dev/null 2>&1 && [ -f "$ENODIA_DIR/dns-lib.sh" ]; then . "$ENODIA_DIR/dns-lib.sh"; fi
command -v curl_ca_opt >/dev/null 2>&1 || curl_ca_opt() { return 0; }
command -v curl_ca_candidates >/dev/null 2>&1 || curl_ca_candidates() { return 0; }
if ! command -v uptime_s >/dev/null 2>&1 && [ -f "$ENODIA_DIR/clock-lib.sh" ]; then . "$ENODIA_DIR/clock-lib.sh"; fi
command -v uptime_s >/dev/null 2>&1 || uptime_s() { _cl_u=; { read -r _cl_u _cl_r < /proc/uptime || :; } 2>/dev/null; _cl_u=${_cl_u%%.*}; case "$_cl_u" in ''|*[!0-9]*) _cl_u=999999999 ;; esac; echo "$_cl_u"; }

# sub_ip_public <адрес> — ЛИТЕРАЛ адреса публичный? Вынесено из sub_host_public по двум
# причинам: тот же вердикт нужен КАЖДОМУ шагу редиректа (см. sub_get_once), и у IPv6 гарда
# не было вовсе — `http://[::1]:8088/…` проезжал мимо проверки целиком (имя с двоеточием шло
# в nslookup, тот литерал не резолвит, а «не зарезолвили» здесь трактуется как «пропускаем»).
sub_ip_public() {
	case "$1" in
		*:*)
			awk -v a="$1" '
				function hex16(h,    k, c, d, n) {
					if (h == "" || length(h) > 4 || h ~ /[^0-9a-f]/) return -1
					n = 0
					for (k = 1; k <= length(h); k++) {
						c = substr(h, k, 1)
						d = index("0123456789abcdef", c) - 1
						n = n * 16 + d
					}
					return n
				}
				function v4priv(a1, a2, a3, a4) {
					if (a1==127 || a1==10 || a1==0) return 1
					if (a1==100 && a2>=64 && a2<=127) return 1
					if (a1==169 && a2==254) return 1
					if (a1==192 && a2==168) return 1
					if (a1==172 && a2>=16 && a2<=31) return 1
					if (a1==255 && a2==255 && a3==255 && a4==255) return 1
					return 0
				}
				BEGIN {
					s = tolower(a)
					if (index(s, "%") > 0 || s == "" || s ~ /[^0-9a-f:.]/) exit 1
					p = index(s, "::")
					if (p > 0) {
						rest = substr(s, p + 2)
						if (index(rest, "::") > 0) exit 1
						left = substr(s, 1, p - 1); right = rest
					} else {
						left = s; right = ""
					}
					has4 = 0
					if (index(s, ".") > 0) {
						if (p > 0) {
							if (right == "") exit 1
							nr = split(right, R, ":"); v4 = R[nr]; nr--
						} else {
							nl = split(left, L, ":"); v4 = L[nl]; nl--
						}
						if (split(v4, O, ".") != 4) exit 1
						for (i = 1; i <= 4; i++) {
							if (O[i] !~ /^[0-9]+$/ || length(O[i]) > 3) exit 1
							if (length(O[i]) > 1 && substr(O[i], 1, 1) == "0") exit 1
							o[i] = O[i] + 0
							if (o[i] > 255) exit 1
						}
						has4 = 1; v4hi = o[1] * 256 + o[2]; v4lo = o[3] * 256 + o[4]
					}
					if (p > 0) {
						nl = (left == "" ? 0 : split(left, L, ":"))
						if (!has4) nr = (right == "" ? 0 : split(right, R, ":"))
						need = (has4 ? 6 : 8) - nl - nr
						if (need < 1) exit 1
					} else {
						if (!has4) nl = split(left, L, ":")
						nr = 0; need = 0
						if (nl != (has4 ? 6 : 8)) exit 1
					}
					idx = 0
					for (i = 1; i <= nl; i++) { v = hex16(L[i]); if (v < 0) exit 1; W[++idx] = v }
					for (i = 1; i <= need; i++) W[++idx] = 0
					for (i = 1; i <= nr; i++) { v = hex16(R[i]); if (v < 0) exit 1; W[++idx] = v }
					if (has4) { W[++idx] = v4hi; W[++idx] = v4lo }
					if (idx != 8) exit 1
					z6 = (W[1]==0 && W[2]==0 && W[3]==0 && W[4]==0 && W[5]==0 && W[6]==0)
					if (z6 && W[7]==0 && (W[8]==0 || W[8]==1)) exit 1
					if (W[1] >= 65152 && W[1] <= 65215) exit 1
					if (W[1] >= 64512 && W[1] <= 65023) exit 1
					if (W[1] >= 65280) exit 1
					mapped = (W[1]==0 && W[2]==0 && W[3]==0 && W[4]==0 && W[5]==0 && W[6]==65535)
					siit   = (W[1]==0 && W[2]==0 && W[3]==0 && W[4]==0 && W[5]==65535 && W[6]==0)
					nat64  = (W[1]==100 && W[2]==65435 && W[3]==0 && W[4]==0 && W[5]==0 && W[6]==0)
					if (mapped || siit || nat64 || z6) {
						if (v4priv(int(W[7]/256), W[7]%256, int(W[8]/256), W[8]%256)) exit 1
					}
					exit 0
				}'
			return $? ;;
	esac
	case "$1" in
		127.*|10.*|169.254.*|192.168.*|0.*|255.255.255.255) return 1 ;;
		100.6[4-9].*|100.[7-9][0-9].*|100.1[01][0-9].*|100.12[0-7].*) return 1 ;;
		172.16.*|172.17.*|172.18.*|172.19.*|172.2[0-9].*|172.3[0-1].*) return 1 ;;
	esac
	return 0
}

# Strict callers pin one canonical IPv4 address and never let curl or an
# imported profile resolve the host again. Reject special-use prefixes too.
sub_public_ipv4() {
	awk -v ip="$1" 'BEGIN {
		if (split(ip,a,".")!=4) exit 1
		for (i=1;i<=4;i++) if (a[i]!~/^(0|[1-9][0-9]?[0-9]?)$/ || a[i]+0>255) exit 1
		x=a[1]+0; y=a[2]+0; z=a[3]+0
		if (x==0 || x==10 || x==127 || x>=224 ||
		    (x==100 && y>=64 && y<=127) || (x==169 && y==254) ||
		    (x==172 && y>=16 && y<=31) ||
		    (x==192 && ((y==0 && (z==0 || z==2)) || (y==31 && z==196) ||
		               (y==52 && z==193) || (y==88 && z==99) || y==168 || (y==175 && z==48))) ||
		    (x==198 && (y==18 || y==19 || (y==51 && z==100))) ||
		    (x==203 && y==0 && z==113)) exit 1
	}'
}

sub_pin_ipv4() (
	case "$1" in
		localhost|*.localhost|*.local|*.lan|*.home.arpa) exit 1 ;;
		*[!0-9.]*)
			case "$1" in *[!A-Za-z0-9.-]*|.*|*..*|*.) exit 1 ;; esac
			printf '%s\n' "$1" | grep -Eq '^([A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?\.)+[A-Za-z]([A-Za-z0-9-]*[A-Za-z0-9])?$' || exit 1
			_sub_pin_ips=$(_sub_nslookup "$1" 2>/dev/null) || exit 1
			_sub_pin_ips=$(printf '%s\n' "$_sub_pin_ips" | awk '/^Name:/{f=1;next} f&&/^Address/{for(i=2;i<=NF;i++) if($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) print $i}')
			[ -n "$_sub_pin_ips" ] || exit 1 ;;
		*) _sub_pin_ips=$1 ;;
	esac
	set -- $_sub_pin_ips
	[ "$#" -gt 0 ] || exit 1
	for _sub_pin_addr do sub_public_ipv4 "$_sub_pin_addr" || exit 1; done
	printf '%s\n' "$1"
)

sub_https_authority() (
	case "$1" in https://*) ;; *) exit 1 ;; esac
	case "$1" in *[!\!-~]*|*\\*|*\#*|*\"*) exit 1 ;; esac
	_sub_https_auth=${1#https://}; _sub_https_auth=${_sub_https_auth%%[/?]*}
	_sub_https_host=${_sub_https_auth%%:*}
	case "$_sub_https_host" in ''|*[!A-Za-z0-9.-]*) exit 1 ;; esac
	_sub_https_port=443
	if [ "$_sub_https_auth" != "$_sub_https_host" ]; then
		_sub_https_port=${_sub_https_auth#*:}
		case "$_sub_https_port" in ''|0*|*[!0-9]*) exit 1 ;; esac
		[ "${#_sub_https_port}" -le 5 ] && [ "$_sub_https_port" -le 65535 ] || exit 1
	fi
	printf '%s %s\n' "$_sub_https_host" "$_sub_https_port"
)

sub_ca_fallback() (
	_sub_ca_bundle=$(curl_ca_candidates | head -n 1)
	[ -z "$_sub_ca_bundle" ] || printf -- '--cacert %s\n' "$_sub_ca_bundle"
)

# Verified HTTPS GET to a pinned host, with a byte limit even on curl builds
# that only honor --max-filesize when Content-Length is known. Exit 2 = prefix.
sub_get_prefix() (
	_sub_prefix_url=$1 _sub_prefix_out=$2 _sub_prefix_limit=$3
	_sub_prefix_endpoint=$(sub_https_authority "$_sub_prefix_url") || exit 1
	_sub_prefix_host=${_sub_prefix_endpoint% *}; _sub_prefix_port=${_sub_prefix_endpoint#* }
	_sub_prefix_ip=$(sub_pin_ipv4 "$_sub_prefix_host") || exit 1
	_sub_prefix_ca=$(curl_ca_opt)
	[ -n "$_sub_prefix_ca" ] || _sub_prefix_ca=$(sub_ca_fallback)
	{
		_sub_prefix_rc=0
		printf 'url = "%s"\n' "$_sub_prefix_url" | curl -q --config - -4 -sS --noproxy '*' --proto '=https' --connect-timeout 5 --max-time 12 \
			--resolve "$_sub_prefix_host:$_sub_prefix_port:$_sub_prefix_ip" $_sub_prefix_ca -o /proc/self/fd/3 -w '%{http_code}' \
			3>&1 > "$_sub_prefix_out.status" 2>/dev/null || _sub_prefix_rc=$?
		printf ' %s\n' "$_sub_prefix_rc" >> "$_sub_prefix_out.status"
	} | head -c "$((_sub_prefix_limit+1))" > "$_sub_prefix_out" || exit 1
	read -r _sub_prefix_http _sub_prefix_rc < "$_sub_prefix_out.status" || exit 1
	[ "$_sub_prefix_http" = 200 ] || exit 1
	if [ "$(wc -c < "$_sub_prefix_out")" -gt "$_sub_prefix_limit" ]; then
		case "$_sub_prefix_rc" in 0|23) exit 2 ;; esac
	fi
	[ "$_sub_prefix_rc" = 0 ]
)

_sub_nslookup() {
	local t
	t=$(sub_time_left 5) || return 124
	case "$(type nslookup 2>/dev/null)" in
		*function*) nslookup "$1" ;;
		*)
			if timeout -t 1 true 2>/dev/null; then timeout -t "$t" nslookup "$1"
			elif command -v timeout >/dev/null 2>&1; then timeout "$t" nslookup "$1"
			else nslookup "$1"
			fi ;;
	esac
}

# The DNS spelling retains the root dot for lookups and for curl's host-only cookie scope.
_sub_url_host() {
	local host root_dot=
	host=$(printf '%s' "$1" | sed -e 's|^[a-zA-Z][a-zA-Z0-9+.-]*://||' -e 's|[/?#].*$||' -e 's|^.*@||' -e 's|\]:[0-9]*$|]|' -e 's|:[0-9]*$||' -e 's|^\[||' -e 's|\]$||' | tr 'A-Z' 'a-z')
	# Reject percent-encoded hostnames, IPv6 scope IDs and whitespace/control characters.
	case "$host" in *%*|*[!\!-~]*) return 1 ;; esac
	case "$host" in *.) [ "${2:-}" != dns ] || root_dot=. ;; esac
	while [ "${host%.}" != "$host" ]; do host=${host%.}; done
	[ -n "$host" ] && printf '%s\n' "$host$root_dot"
}

# sub_host_public <url> — хост URL публичный? Панель и cron ходят под root, поэтому ссылка
# подписки НЕ должна вести на внутренние сервисы (127.0.0.1:8088, роутер 192.168.31.1,
# cloud-metadata 169.254.169.254). Имя резолвим и проверяем полученный IP. 0 = публичный
# (можно), 1 = приватный/loopback/link-local (блок). Не зарезолвили — НЕ блокируем (curl всё
# равно не сходит; ложно отвергать легит-подписку при неготовом DNS не хотим).
sub_host_public() {
	_h=$(_sub_url_host "$1" dns) || return 1
	_hl=${_h%.}
	case "$_hl" in localhost|*.localhost) return 1 ;; esac
	case "$_hl" in
		*:*)       _ip="$_hl" ;;                      # IPv6-литерал (скобки уже сняты)
		*[!0-9.]*)
			# Reject numeric/hex inet_aton IPv4 shorthands (e.g. 0x7f000001, 0x7f.0.0.1, 127.0x1).
			if printf '%s\n' "$_hl" | grep -qE '^(0x[0-9a-f]+|[0-9]+)(\.(0x[0-9a-f]+|[0-9]+))*$'; then
				return 1
			fi
			# Query the original hostname (preserving any trailing root dot) and fail closed on timeout.
			_nsrc=0; _nsout=$(_sub_nslookup "$_h" 2>/dev/null) || _nsrc=$?
			case "$_nsrc" in 124|137|143) return 1 ;; esac
			_ips=$(printf '%s\n' "$_nsout" | awk '/^Name:/{f=1;next} f&&/Address/{for(i=2;i<=NF;i++) if($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ || (($i ~ /::/ || $i ~ /:[0-9A-Fa-f]/) && $i ~ /^[0-9A-Fa-f:.]+$/ && $i !~ /^[0-9]+:$/)) print $i}')
			[ -n "$_ips" ] || return 0
			for _ip in $_ips; do sub_ip_public "$_ip" || return 1; done
			return 0 ;;
		*)
			# Allow only canonical 4-octet decimal IPv4 (reject integer/short/octal forms like 2130706433, 127.1, 0177.0.0.1).
			case "$_hl" in
				0[0-9]*|*.0[0-9]*|*.*.*.*.*) return 1 ;;
				*.*.*.*) _ip="$_hl" ;;
				*) return 1 ;;
			esac ;;
	esac
	[ -n "$_ip" ] || return 0
	sub_ip_public "$_ip"
}

# The response and decompression byte ceiling protects /tmp on 128 MiB routers.
SUB_MAXSIZE=${SUB_MAXSIZE:-4194304}
# Keep the entire fetch (hops, CA retries, WAN retry) inside uhttpd's 120 s CGI ceiling.
SUB_FETCH_BUDGET=${SUB_FETCH_BUDGET:-90}
SUB_UA_DEFAULT='enodia-panel/1.0'
SUB_HOP_TIMEOUT=${SUB_HOP_TIMEOUT:-25}


sub_time_left() {
	local cap="${1:-$SUB_HOP_TIMEOUT}" now left
	[ -n "${_sub_deadline:-}" ] || { printf '%s' "$cap"; return 0; }
	command -v uptime_s >/dev/null 2>&1 || { printf '%s' "$cap"; return 0; }
	now=$(uptime_s)
	case "$now" in ''|*[!0-9]*|999999999) printf '%s' "$cap"; return 0 ;; esac
	left=$((_sub_deadline - now))
	[ "$left" -gt 0 ] || return 1
	[ "$left" -lt "$cap" ] && printf '%s' "$left" || printf '%s' "$cap"
}

_sub_hdr_status() {
	[ -s "$1" ] || return 1
	awk '/^HTTP\/[0-9.]*[[:space:]]+[0-9][0-9][0-9]/{c=$2} END{if(c!=""){print c; exit 0}; exit 1}' "$1" 2>/dev/null
}
_sub_hdr_is_redir() {
	case "$(_sub_hdr_status "$1")" in 3[0-9][0-9]) return 0 ;; esac
	return 1
}

# Fetch one already admitted hop. Stock curl can reject a valid site until its
# system CA file is named explicitly; try verified system bundles directly on the
# admitted GET (rc 60/77 fails during TLS handshake before any HTTP bytes are sent)
# so providers that drop/reset HEAD / still work and the shared CA cache stays clean.
sub_get_hop() {
	local url="$1" out="$2" iface="$3" ca="" tried="" tried_def=0 cached="" cand="" ciph="" tried_ciph=0 t loc rc
	shift 3
	SUB_HOP_LOC=""
	[ -z "$iface" ] || set -- "$@" --interface "$iface"
	[ -z "${_sub_cjar:-}" ] || set -- "$@" -b "$_sub_cjar" -c "$_sub_cjar.next"
	# Reuse a CA bundle already verified during an earlier hop of this fetch, but
	# always keep curl's default trust as a fallback for this hop if it fails.
	case "$url" in [Hh][Tt][Tt][Pp][Ss]://*) ca="${_sub_ca:-}" ;; esac
	[ -n "$ca" ] || tried_def=1
	while :; do
		t=$(sub_time_left "$SUB_HOP_TIMEOUT") || return 28
		rc=0
		loc=$(
			umask 077
			[ -z "$ciph" ] || set -- "$@" --ciphers "$ciph"
			[ -z "$ca" ] || set -- "$@" --cacert "$ca"
			curl -q -s -g --max-time "$t" --max-filesize "$SUB_MAXSIZE" -A "$SUB_UA_DEFAULT" \
				"$@" -D "$out.hdr" -o "$out" -w '%{redirect_url}' "$url" 2>/dev/null
		) || rc=$?
		case "$rc" in
			35)
				# Stock OpenSSL 1.1.1l (no-tls1_3) with curl 8.4.0 omits ECDHE-ECDSA-AES256-SHA
				# from its default cipher list; retry once with OpenSSL's DEFAULT list on HTTPS.
				[ -z "${_sub_cjar:-}" ] || rm -f "$_sub_cjar.next" 2>/dev/null
				rm -f "$out" "$out.hdr" 2>/dev/null
				case "$url" in [Hh][Tt][Tt][Pp][Ss]://*) ;; *) return "$rc" ;; esac
				if [ "$tried_ciph" = 0 ]; then
					tried_ciph=1
					ciph=DEFAULT
					continue
				fi
				return "$rc" ;;
			60|77)
				# A handshake failure can still write a jar. Retry with the last completed hop's cookies.
				[ -z "${_sub_cjar:-}" ] || rm -f "$_sub_cjar.next" 2>/dev/null
				rm -f "$out" "$out.hdr" 2>/dev/null
				case "$url" in [Hh][Tt][Tt][Pp][Ss]://*) ;; *) return "$rc" ;; esac
				[ -z "$ca" ] || tried="$tried|$ca|"
				ca=""
				if [ "$tried_def" = 0 ]; then
					tried_def=1
					continue
				fi
				if [ -z "$cached" ]; then
					cached="-"
					# Require the allowlist validator (guards against a mixed deploy with an older dns-lib.sh).
					if command -v curl_ca_is_candidate >/dev/null 2>&1; then
						cand=$(curl_ca_opt)
						case "$cand" in
							'--cacert '?*)
								cand=${cand#--cacert }
								if curl_ca_is_candidate "$cand"; then
									case "$tried" in *"|$cand|"*) ;; *) ca="$cand" ;; esac
								fi ;;
						esac
					fi
				fi
				if [ -z "$ca" ]; then
					for cand in $(curl_ca_candidates); do
						case "$tried" in *"|$cand|"*) continue ;; esac
						ca="$cand"; break
					done
				fi
				[ -n "$ca" ] || return "$rc" ;;
			*)
				# If a non-OpenSSL curl build rejects --ciphers (e.g. rc=2/48/59), keep
				# the original TLS handshake failure (35) instead of turning it into a new error.
				if [ -n "$ciph" ] && [ "$rc" != 0 ] && [ ! -s "$out.hdr" ] && [ ! -s "$out" ]; then
					case "$rc" in
						2|48|59)
							[ -z "${_sub_cjar:-}" ] || rm -f "$_sub_cjar.next" 2>/dev/null
							rm -f "$out" "$out.hdr" 2>/dev/null
							return 35 ;;
					esac
				fi
				if [ -n "${_sub_cjar:-}" ]; then
					if [ "$rc" = 0 ] && [ -s "$out.hdr" ]; then
						# Older curl omits its output jar when the last cookie expires.
						if [ -f "$_sub_cjar.next" ]; then
							mv -f "$_sub_cjar.next" "$_sub_cjar"
						else
							(umask 077; : > "$_sub_cjar")
						fi 2>/dev/null || { rm -f "$out" "$out.hdr" "$_sub_cjar.next" 2>/dev/null; return 23; }
					else
						rm -f "$_sub_cjar.next" 2>/dev/null
					fi
				fi
				if [ -s "$out.hdr" ]; then _sub_ca="$ca"; fi
				SUB_HOP_LOC="$loc"
				return "$rc" ;;
		esac
	done
}

# sub_get_once <url> <файл> <интерфейс или пусто> [доп. опции curl] — одна попытка со следованием редиректам ВРУЧНУЮ.
# Почему не `-L --max-redirs 3`: короткая цепочка от подмены не защищает НИСКОЛЬКО — гард
# sub_host_public проверяет только ИСХОДНУЮ ссылку, а ОДНОГО хопа `Location: http://127.0.0.1:8088/…`
# довольно, чтобы root-curl сходил во внутренний сервис (комментарий тут прежде утверждал
# обратное). Теперь каждый хоп проходит тот же гард ДО перехода.
# `-f` намеренно НЕТ: тело ошибки провайдера («No keys available after processing») читает
# update_one и показывает человеку ЕГО СЛОВА вместо «не распознали серверов».
# Status 2 is an admission refusal. The previous hop's body and headers belong to the redirect.
sub_get_once() {
	local _sub_parent=${2%/*} _sub_template=/tmp/.enodia-subck.XXXXXX _sub_state _sub_attempt_rc=0
	SUB_FETCH_PARTIAL=0
	rm -f "$2" "$2.hdr" 2>/dev/null
	# Prefer the caller's temporary workspace so its EXIT trap can also clean up the jar.
	# curl treats any -b argument containing '=' as cookie text. Keep that case and shared paths on the fallback.
	case "$_sub_parent" in
		*'='*) ;;
		/tmp/*)
			if [ -d "$_sub_parent" ] && [ ! -L "$_sub_parent" ] &&
			   [ "$(CDPATH= cd -P "$_sub_parent" 2>/dev/null && pwd -P)" = "$_sub_parent" ]; then
				case "$(stat -c '%u:%a' "$_sub_parent" 2>/dev/null)" in
					"$(id -u)":7[0145][0145]) _sub_template=$_sub_parent/.enodia-subck.XXXXXX ;;
				esac
			fi ;;
	esac
	# The attempt owns even a fallback jar when the caller exits on a signal. Its traps are private.
	# Return the partial flag and verified CA (reused on WAN retry) separately from the admission status.
	_sub_state=$(
		umask 077
		_sub_ckdir=''
		trap '[ -z "$_sub_ckdir" ] || { rm -f "$_sub_ckdir/cookies" "$_sub_ckdir/cookies.next"; rmdir "$_sub_ckdir"; }' EXIT
		trap 'exit 1' TERM HUP INT
		_sub_ckdir=$(mktemp -d "$_sub_template" 2>/dev/null) || exit 1
		_sub_cjar=$_sub_ckdir/cookies
		: > "$_sub_cjar" || exit 1
		_sub_get_hops "$@" >/dev/null || _sub_attempt_rc=$?
		printf '%s:%s' "$SUB_FETCH_PARTIAL" "${_sub_ca:-}"
		exit "$_sub_attempt_rc"
	) || _sub_attempt_rc=$?
	if [ -n "$_sub_state" ]; then
		SUB_FETCH_PARTIAL=${_sub_state%%:*}
		_sub_ca=${_sub_state#*:}
	else
		# A signalled worker can leave bytes before it has classified the response.
		rm -f "$2" "$2.hdr" 2>/dev/null
	fi
	return "$_sub_attempt_rc"
}

_sub_get_hops() {
	local _from_host _to_host
	_gu="$1"; _go="$2"; local _gwan="$3" _ghttps=0; shift 3
	_hop=0
	while [ "$_hop" -le 3 ]; do
		case "$_gu" in
			[Hh][Tt][Tt][Pp][Ss]://*) _ghttps=1 ;;
			[Hh][Tt][Tt][Pp]://*) [ "$_ghttps" = 0 ] || return 2 ;;
			*) return 2 ;;
		esac
		sub_time_left 1 >/dev/null || return 1
		sub_host_public "$_gu" || return 2
		_grc=0; sub_get_hop "$_gu" "$_go" "$_gwan" "$@" || _grc=$?
		_loc=$SUB_HOP_LOC
		if [ "$_grc" != 0 ]; then
			if [ -n "$_loc" ] || _sub_hdr_is_redir "$_go.hdr"; then
				# An interrupted 3xx redirect body is never terminal feed/list data.
				rm -f "$_go" "$_go.hdr" 2>/dev/null
				break
			fi
			if [ "$_grc" = 63 ] || [ -s "$_go" ]; then SUB_FETCH_PARTIAL=1; fi
			break
		fi
		if [ -z "$_loc" ]; then
			case "$(_sub_hdr_status "$_go.hdr")" in
				3[0-9][0-9]) rm -f "$_go" "$_go.hdr" 2>/dev/null; return 1 ;;
				206) SUB_FETCH_PARTIAL=1; rm -f "$_go" "$_go.hdr" 2>/dev/null; return 1 ;;
			esac
			break
		fi
		if [ "$_hop" = 3 ]; then SUB_FETCH_PARTIAL=1; rm -f "$_go" "$_go.hdr"; return 1; fi
		# Only the terminal response may supply quota or subscription bytes, including on admission refusal.
		rm -f "$_go" "$_go.hdr" 2>/dev/null
		_from_host=$(_sub_url_host "$_gu" dns) || return 2
		_to_host=$(_sub_url_host "$_loc" dns) || return 2
		# Firmware curl can accept cookies for a public suffix. Scope the jar to this host ourselves.
		if [ "$_from_host" != "$_to_host" ]; then
			(umask 077; : > "$_sub_cjar") 2>/dev/null || return 1
		fi
		_gu="$_loc"; _hop=$((_hop+1))
	done
	# --max-filesize молчит, когда сервер не сказал Content-Length (chunked), поэтому размер
	# сверяем и по факту: усечь по месту нечем (тело пишет сам curl), но принять — тем более.
	if [ -s "$_go" ]; then
		_sz=$(wc -c < "$_go" 2>/dev/null); case "$_sz" in ''|*[!0-9]*) _sz=0 ;; esac
		[ "$_sz" -gt "$SUB_MAXSIZE" ] && { SUB_FETCH_PARTIAL=1; rm -f "$_go" "$_go.hdr" 2>/dev/null; return 1; }
	fi
	[ -s "$_go" ]
}

# The extra byte distinguishes an exact fit. Keep gunzip's status too: an incomplete gzip can emit a useful prefix.
sub_unpack_body() {
	[ "$(head -c 2 "$1" | base64 | tr -d '\r\n')" = H4s= ] || return 0
	if ! ( gunzip -c "$1" 2>/dev/null; echo "$?" > "$1.gz.status" ) | head -c "$((SUB_MAXSIZE+1))" > "$1.gz"; then
		SUB_FETCH_PARTIAL=1
		rm -f "$1" "$1.gz" "$1.gz.status"
		return 1
	fi
	if [ "$(wc -c < "$1.gz")" -gt "$SUB_MAXSIZE" ]; then
		SUB_FETCH_PARTIAL=1
		head -c "$SUB_MAXSIZE" "$1.gz" > "$1" || rm -f "$1"
	else
		[ "$(cat "$1.gz.status" 2>/dev/null)" = 0 ] || SUB_FETCH_PARTIAL=1
		mv -f "$1.gz" "$1" || { SUB_FETCH_PARTIAL=1; rm -f "$1"; }
	fi
	rm -f "$1.gz" "$1.gz.status"
	[ -s "$1" ]
}

# sub_fetch <url> <файл> [доп. опции curl] — скачать тело подписки в файл. Возврат 0 = непустое тело.
# Доп. опции нужны НЕ подписке, а второму потребителю — пакетному импорту списка доменов/адресов из
# панели: там `-f` ОБЯЗАТЕЛЕН. Для подписки тело ошибки осмысленно (её показывают человеку словами
# провайдера), а для списка страница 404 — это «список», и её текст молча превращается в правила
# (замер: из типовой строки ошибки парсер достаёт ДВА «домена»). Один загрузчик, разная политика
# у вызывающего — вместо второй копии закачки.
# Тело качаем В ФАЙЛ, а не в переменную: часть панелей (durev) отдаёт gzip БЕЗУСЛОВНО, а
# NUL-байты обрезали бы shell-переменную. Возврат 0 = есть тело, SUB_FETCH_PARTIAL=1 = остаток неизвестен.
#
# ДВЕ ПОПЫТКИ, и это не перестраховка (замер на живом BE7000 29.07.2026): хост подписки часто
# сам лежит в `iplist_set` (opencck) ⇒ router-локальный curl метится в mangle OUTPUT и уходит
# ВНУТРЬ ТУННЕЛЯ, а VPS этот хост не отдаёт — `http=000` при живой подписке. Тот же корень, что
# у пинга серверов подписки. Порядок попыток осознан: сперва как есть (у кого подписка ЗАБЛОКИРОВАНА
# провайдером, её достаёт как раз туннель), затем принудительно через WAN (`--interface` = SO_BINDTODEVICE,
# мимо fwmark-роутинга).
sub_fetch() {
	_u="$1"; _o="$2"
	[ -n "$_u" ] && [ -n "$_o" ] || return 1
	shift 2
	local _sub_ca="" _sub_deadline="" _sub_now
	if command -v uptime_s >/dev/null 2>&1; then
		_sub_now=$(uptime_s)
		case "$_sub_now" in ''|*[!0-9]*|999999999) ;; *) _sub_deadline=$((_sub_now + SUB_FETCH_BUDGET)) ;; esac
	fi
	rm -f "$_o" "$_o.gz" "$_o.hdr" 2>/dev/null
	SUB_FETCH_VIA=""
	SUB_UI_HAVE=0; SUB_UI_UP=0; SUB_UI_DOWN=0; SUB_UI_TOTAL=0; SUB_UI_EXP=0
	sub_get_once "$_u" "$_o" "" "$@" || [ "$?" -ne 2 ] || return 1
	if [ ! -s "$_o" ] && [ "$SUB_FETCH_PARTIAL" = 0 ] && sub_time_left 1 >/dev/null; then
		# Имя WAN — у владельца (ip-lib.sh::wan_iface, следит C81). До 05.09.2026 тут стояло
		# `ip route get 8.8.8.8`: в awg-режиме плагин кладёт `<DNS>/32 dev awg0`, и при `DNS = 8.8.8.8`
		# в конфиге «вторая попытка через WAN» биндилась В туннель — ровно в том случае, ради
		# которого заведена (хост подписки ∈ iplist_set, VPS его не отдаёт).
		_wan=$(wan_iface)
		if [ -n "$_wan" ]; then
			sub_get_once "$_u" "$_o" "$_wan" "$@" || [ "$?" -ne 2 ] || return 1
			[ -s "$_o" ] && SUB_FETCH_VIA="$_wan"
		fi
	fi
	# Заголовки разбираем ТОЛЬКО у принятого тела и тут же снимаем файл: дамп лежит в /tmp (ОЗУ),
	# а заголовки отвергнутого ответа (30x сверх лимита, обрезка по размеру, сбой) не должны
	# обновлять квоту. Пустой/отсутствующий дамп = «заголовка не было» — SUB_UI_* уже обнулены.
	if [ -s "$_o" ]; then
		if command -v sub_userinfo_read >/dev/null 2>&1; then sub_userinfo_read "$_o.hdr"; fi
		rm -f "$_o.hdr" 2>/dev/null
	else
		rm -f "$_o" "$_o.hdr" 2>/dev/null
		return 1
	fi
	sub_unpack_body "$_o"
}
