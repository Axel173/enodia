#!/bin/sh
# WARP keys are generated here. A shared key roams between devices and knocks
# the first one offline. Each saved profile and each device gets its own key.
# Manual repick and mask probe with a throwaway registration. Only watchdog
# recovery of a silent exit takes it down and uses its own key (holds).
#
# A handshake alone did not carry traffic on AX3600. Verify WARP through the trace.
# Quick tries ports, masking, then pools. Speed ranks paired measurements.
# Both use one temporary interface at a time (transport-awg.sh try-each).
# A changed manual pick is provisional until the exit answers on the saved key.
# See dev notes «сервер-через-WARP-дизайн» §9, §29.1 for masking and field tests.
#
# get [rider] | repick <name> [own] | reget <name> | mask <name> gen|<file>
# start detached run-* workers. get-subnet and repick-subnet constrain the pool.
# status reports progress by job. cancel stops a comparison before publication.
# device creates a separate profile in RAM, handed out once by device-take.
# list identifies WARP by server key. info adds public fields from the record.
# colo <exit> reports the live trace. lift-jc [name [norestart]] applies the
# handshake floor (automatic callers never restart a working exit).
# running [sweep] reports the live job or reaps a dead one. prune [give] drops
# orphan records and optionally returns registrations. import merges by key.
ENODIA_DIR=${ENODIA_DIR:-/data/usr/app/enodia}
ENODIA_STATE=${ENODIA_STATE:-/data/usr/app/enodia-state}
ENODIA_BIN=${ENODIA_BIN:-/data/usr/app/enodia-bin}
API=https://api.cloudflareclient.com/v0a2158
UA="okhttp/3.12.1"; CV="a-6.10-2158"                  # what the Android app sends; the API refuses other clients
WARP_PUB='bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo='   # one server key for everyone — a config with it IS WARP (road/panel badge)
NAME=WARP                                              # the first config and its exit; the next ones — WARP-2 … WARP-13 (next_name)
PORTS="891 500 1701 4500 854 878 894 908 2408"          # the measured one first, WARP's standard one last (cut here)
TRACE=https://1.1.1.1/cdn-cgi/trace
TRY_SECS=8                                             # the trace's ceiling once a candidate shook hands: a live WARP answers in ~1 s
PICK_BUDGET=${ENODIA_WARP_BUDGET:-120}                 # quick search, s. Speed search also counts time spent waiting.
case "$PICK_BUDGET" in ''|*[!0-9]*) PICK_BUDGET=150 ;; esac
PICK_SPARE=${ENODIA_WARP_SPARE:-40}                    # the probe lock's waits given back to the search, s in all (one full wait)
case "$PICK_SPARE" in ''|*[!0-9]*) PICK_SPARE=40 ;; esac
ST=/tmp/enodia-warp.json; PIDF=/tmp/enodia-warp.pid
WORK_PREFIX=/tmp/enodia-warp.work.
STARTF=/tmp/enodia-warp.start                          # the pid of the front verb that is launching a job right now (busy)
STARTL=/tmp/enodia-warp-start.lock                     # «is a job alive?» and «the start is mine» are ONE step under it (take_start)
REGL=/tmp/enodia-warp-reg.lock                         # one writer of the record at a time (reg_lock)
WARP_SWITCH_LOCK=/tmp/enodia-switching.lock            # shared with saved-config deletion and rename
HOLDF=/tmp/enodia-warp.hold                            # the config whose exits an own-key pick keeps DOWN right now (cmd_holds)
DEVF=/tmp/enodia-warp-dev.conf                         # RAM, 600: the other device's config until the panel takes it (once)
DEV_TTL=${ENODIA_WARP_DEV_TTL:-600}                    # …and no longer than this: nobody came for it — it is removed
case "$DEV_TTL" in ''|*[!0-9]*) DEV_TTL=600 ;; esac
# THE RECORD — pub⇥own⇥id⇥token⇥at⇥port⇥cut⇥colo⇥i1⇥pat[⇥rate⇥profile][⇥free|plus|limited], mode 600.
# KEYED BY THE PUBLIC KEY of the config's private key, not by the file's name: a rename needs no hook, and a config REPLACED under
# the same name (an upload) does not inherit a stranger's record — the name is not identity. own 1|0 — registered here; at / pat —
# when registered / when the port was last picked (epoch, 0 — the clock was not real then); cut — the ports that did NOT pass at
# that pick, by commas; i1 — gen|custom. Empty fields are `-`.
REG="$ENODIA_STATE/.warp-reg"
OP=get
if [ -f "$ENODIA_DIR/ip-lib.sh" ]; then . "$ENODIA_DIR/ip-lib.sh"; fi
if [ -f "$ENODIA_DIR/dns-lib.sh" ]; then . "$ENODIA_DIR/dns-lib.sh"; fi
command -v curl_ca_opt >/dev/null 2>&1 || curl_ca_opt() { return 0; }
if [ -f "$ENODIA_DIR/json-lib.sh" ]; then . "$ENODIA_DIR/json-lib.sh"; fi   # jtxt: a byte cut that keeps UTF-8 whole
command -v jtxt >/dev/null 2>&1 || jtxt() { tr -d '"\000-\037\\'; }
if [ -f "$ENODIA_DIR/clock-lib.sh" ]; then . "$ENODIA_DIR/clock-lib.sh"; fi
command -v uptime_s >/dev/null 2>&1 || uptime_s() { _cl_u=; { read -r _cl_u _cl_r < /proc/uptime || :; } 2>/dev/null; _cl_u=${_cl_u%%.*}; case "$_cl_u" in ''|*[!0-9]*) _cl_u=999999999 ;; esac; echo "$_cl_u"; }
command -v clock_sane >/dev/null 2>&1 || clock_sane() { _csn=${1:-$(date +%s 2>/dev/null)}; case "$_csn" in ''|*[!0-9]*) return 1 ;; esac; [ "$_csn" -gt 1700000000 ] 2>/dev/null && [ "$_csn" -lt 4102444800 ] 2>/dev/null; }
if [ -f "$ENODIA_DIR/daemon-lib.sh" ]; then . "$ENODIA_DIR/daemon-lib.sh"; fi   # pid_runs: alive AND ours
if [ -f "$ENODIA_DIR/awg-probe-lib.sh" ]; then . "$ENODIA_DIR/awg-probe-lib.sh"; else exit 1; fi
command -v pid_runs >/dev/null 2>&1 || pid_runs() { [ -n "$1" ] && [ -d "/proc/$1" ]; }
command -v slot_admitted >/dev/null 2>&1 || slot_admitted() { [ ! -f "$ENODIA_STATE/.vpn-off" ] && [ ! -f "$ENODIA_STATE/.vpn-deactivated" ]; }
if [ -f "$ENODIA_DIR/label-lib.sh" ]; then . "$ENODIA_DIR/label-lib.sh"; fi     # lbl_lock_take/_drop: a lock directory, stale by /proc
if [ -f "$ENODIA_DIR/backup-lib.sh" ]; then . "$ENODIA_DIR/backup-lib.sh"; fi
command -v lbl_lock_take >/dev/null 2>&1 || { lbl_lock_take() { mkdir "$1" 2>/dev/null; }; lbl_lock_drop() { rm -rf "$1" 2>/dev/null; }; }
command -v lbl_commit >/dev/null 2>&1 || lbl_commit() { if [ -z "$2" ]; then rm -f "$1"; return $?; fi; if printf '%s\n' "$2" > "$1.$$" 2>/dev/null && [ "$(cat "$1.$$" 2>/dev/null)" = "$2" ]; then mv "$1.$$" "$1" && return 0; fi; rm -f "$1.$$"; return 1; }
TAB='	'
NL='
'

# THE MASKING — the first packet before every handshake (I1). Until 1.3.4 the router sent a QUIC Initial HEADER over RANDOM bytes
# (I1_OLD), and that is what the ISP cut on 2408/1701/4500 (AX3600 30.10.2026, dev notes «сервер-через-WARP» §29.1): a DPI that
# decrypts QUIC Initials — the keys come from the packet itself (RFC 9001 §5.2) — found garbage and dropped the flow, while with a
# DNS query, a STUN request, no I1 at all, or a QUIC Initial that decrypts to a real ClientHello, 1 MB passed on every port. So the
# router builds a REAL one (`quic`): QUIC v1, pn 0, an 8-byte DCID drawn here, a CRYPTO frame whose ClientHello names I1_SNI,
# PADDING to the 1200 bytes a client Initial has; only the hello's random and the GCM tag are `<r N>` (new per handshake — the tag
# is checked by nobody who only reads). The cut keeps the header-protection sample static, so the protected header stays valid.
# sh + the stock openssl (HMAC-SHA256 for the keys, AES-128-CTR from IV‖00000002 = GCM's keystream, AES-128-ECB for the mask) +
# busybox hexdump: RFC 9001 A.1/A.2 vectors pass on OpenSSL 1.0.2q (AX3600) and 1.1.1l (BE7000), and dev/quic-i1-decode.py
# (an independent decoder) reads the result as that ClientHello. openssl is already a hard dependency (the update package's
# signature). It fails — the DNS query (pure sh): never an EMPTY line, `awg setconf` refuses a config with one whole.
# `dns` / `stun` — the pick's other maskings (they too carried 1 MB where the old one was cut).
I1_OLD='<b 0xce0000000108><r 8><b 0x000044d0><r 1232>'
I1_SNI=www.apple.com
QSALT=38762cf7f55934b34d179ae6a4c80cadccbb7f0a          # QUIC v1 initial salt
h2b() { printf "$(printf '%s' "$1" | sed 's/../\\x&/g')"; }
b2h() { hexdump -v -e '/1 "%02x"'; }
hmac() { openssl dgst -sha256 -mac HMAC -macopt "hexkey:$1" 2>/dev/null | sed -n 's/^.*= *//p'; }   # data on stdin → hex
qlabel() {   # HKDF-Expand-Label (TLS 1.3), one HMAC block: $1 secret, $2 label, $3 length → hex
    _ql="tls13 $2"
    h2b "$(printf '%04x%02x' "$3" "${#_ql}")$(printf '%s' "$_ql" | b2h)0001" | hmac "$1" | cut -c1-$(( $3 * 2 ))
}
qvint() { if [ "$1" -lt 64 ]; then printf '%02x' "$1"; else printf '%04x' $(( $1 | 16384 )); fi; }
gen_quic() {
    _qd=$(head -c 8 /dev/urandom | b2h)
    _qc=$(qlabel "$(h2b "$_qd" | hmac "$QSALT")" "client in" 32)
    _qk=$(qlabel "$_qc" "quic key" 16); _qv=$(qlabel "$_qc" "quic iv" 12); _qh=$(qlabel "$_qc" "quic hp" 16)
    [ "${#_qk}" = 32 ] && [ "${#_qv}" = 24 ] && [ "${#_qh}" = 32 ] || return 1
    _qn=$(printf '%s' "$I1_SNI" | b2h)
    _qs="$(printf '%04x00%04x' $(( ${#I1_SNI} + 3 )) "${#I1_SNI}")$_qn"
    _qe="0000$(printf '%04x' $(( ${#_qs} / 2 )))$_qs"
    _qb="0303$(head -c 32 /dev/urandom | b2h)00000000$(printf '%04x' $(( ${#_qe} / 2 )))$_qe"
    _qhe="01$(printf '%06x' $(( ${#_qb} / 2 )))$_qb"
    _qf="0600$(qvint $(( ${#_qhe} / 2 )))"
    _qp="$_qf$_qhe"
    # 1200 = header 17 (first byte, version, DCID length + 8, SCID/token lengths, pn) + the 2-byte length + payload + tag 16
    _qz=$(( 1200 - 19 - ${#_qp} / 2 - 16 )); [ "$_qz" -le 0 ] || _qp="$_qp$(head -c "$_qz" /dev/zero | b2h)"
    _qct=$(h2b "$_qp" | openssl enc -aes-128-ctr -K "$_qk" -iv "${_qv}00000002" 2>/dev/null | b2h)
    [ "${#_qct}" = "${#_qp}" ] || return 1
    _qm=$(h2b "$(printf '%s' "$_qct" | cut -c7-38)" | openssl enc -aes-128-ecb -nopad -K "$_qh" 2>/dev/null | b2h)   # sample = ct[3:19]
    [ "${#_qm}" = 32 ] || return 1
    _qhd="$(printf '%02x' $(( 0xc0 ^ (0x$(printf '%s' "$_qm" | cut -c1-2) & 15) )))0000000108${_qd}0000$(qvint $(( 1 + ${#_qp} / 2 + 16 )))$(printf '%s' "$_qm" | cut -c3-4)"
    # static up to the hello's random (frame header + 6), but never short of the sample's end (byte 19 of the ciphertext)
    _qkp=$(( ${#_qf} / 2 + 6 )); _qr=32
    [ "$_qkp" -ge 19 ] || { _qr=$(( 32 - (19 - _qkp) )); _qkp=19; }
    printf '<b 0x%s%s><r %s><b 0x%s><r 16>' "$_qhd" "$(printf '%s' "$_qct" | cut -c1-$(( _qkp * 2 )))" "$_qr" \
        "$(printf '%s' "$_qct" | cut -c$(( (_qkp + _qr) * 2 + 1 ))-)"
}
gen_dns() {   # an A query for I1_SNI with EDNS0 padding (96 random bytes) — a well-formed query
    _qn=""; _qr=$I1_SNI
    while [ -n "$_qr" ]; do _ql=${_qr%%.*}; _qn="$_qn$(printf '%02x' ${#_ql})$(printf '%s' "$_ql" | b2h)"; [ "$_ql" = "$_qr" ] && _qr="" || _qr=${_qr#*.}; done
    printf '<r 2><b 0x01000001000000000001%s0000010001000029100000000000%04x000c%04x><r 96>' "$_qn" 100 96
}
# The router's masking of kind $1 (quic — the default, dns, stun). Never empty: a quic the box cannot build gives the DNS one.
gen_i1() {
    case "${1:-quic}" in
        dns) gen_dns ;;
        stun) gen_stun ;;
        *) _qo=$(gen_quic 2>/dev/null) && printf '%s' "$_qo" | grep -Eq "$MASK_RE" && printf '%s' "$_qo" || gen_dns ;;
    esac
}
# Is masking $1 one the ROUTER built (any version, any kind) → 0. By FORM: the quic one is random per config, so «equal to a fresh
# gen_i1» (how 1.2–1.3 told its own from the person's) no longer holds.
is_gen_i1() {
    [ "$1" = "$I1_OLD" ] && return 0
    [ "$1" = "$(gen_stun)" ] && return 0
    printf '%s' "$1" | grep -Eq '^<b 0xc[0-9a-f]0000000108[0-9a-f]{16}0000[0-9a-f]+><r [0-9]+><b 0x[0-9a-f]+><r 16>$' && return 0
    printf '%s' "$1" | grep -Eq '^<r 2><b 0x01000001000000000001[0-9a-f]+00000100010000291000000000000064000c0060><r 96>$'
}

# THE JOB'S ID — whoever starts a work may name it (ENODIA_WARP_JOB: the panel makes an id per start and the CGI exports it; the
# background work inherits the environment). It goes into EVERY status line of that work, at the END of the object (cmd_status
# reads a line by its beginning): a tab knows its own job among the ones it merely sees running — «I started something» is not
# that knowledge (a tab took another tab's device config, review s.122). A work started by hand has no id and is nobody's.
JOB=$(printf '%s' "${ENODIA_WARP_JOB:-}" | tr -cd 'a-f0-9' | cut -c1-32)
# A SIGKILLed job (OOM or kill -9) leaves its step_run pipeline reader alive until try-each finishes: without this guard the
# orphaned subshell keeps reading `#N` lines after work_dir wiped its directory and overwrites $ST with "running", turning a
# newer finished job into "error" on the next status poll. Inside the subshell $$ is still the killed parent job's PID.
step_owner_alive() {
    [ -d "$W/c$_wys" ] && [ -d "/proc/$$" ] || return 1
    if [ -n "${_wjst:-}" ] && command -v proc_ref_alive >/dev/null 2>&1; then
        proc_ref_alive "$$" "$_wjst"
    else
        pid_runs "$$" 'warp\.sh'
    fi
}
put() {
    [ "${_wsub:-0}" != 1 ] || step_owner_alive || return 1
    if [ -n "$_wmode" ] && [ -n "$_wys" ] && [ -s "$W/c$_wys/meta" ]; then
        case "$1" in *'"state":"running"'*) _wpfinished=0 ;; *) _wpfinished=1 ;; esac
        _wpfields=$(pick_status "$_wpfinished") || return 1
        set -- "${1%\}}$_wpfields${_wsaving:+,\"phase\":\"saving\"}${_wsaved:+,\"saved\":true}${_wynote:+,\"note\":\"$_wynote\"}${_wyunconfirmed:+,\"unconfirmed\":true}${_wyonly:+,\"single\":true}}"
    fi
    _wpj=$1; [ -z "$JOB" ] || _wpj="${1%\}},\"job\":\"$JOB\"}"
    [ -z "$_wrider" ] || _wpj="${_wpj%\}},\"rider\":\"$_wrider\"}"
    _wpt=$(mktemp "$ST.XXXXXX" 2>/dev/null) || return 1; printf '%s\n' "$_wpj" > "$_wpt" && mv "$_wpt" "$ST"   # mktemp: O_EXCL, no planted name
}
# A candidate config — server $1, port $2, masking $3: the pick's MK (see pick). wconf — from the registration's answer (reg_new's
# variables), the probe and the saved file one text; masking $3, else `_wi1` (reget keeps the person's own), else the router's.
wconf() {
    printf '[Interface]\nPrivateKey = %s\nAddress = %s/32%s\nMTU = 1280\n' "$_wpriv" "$_wv4" "${_wv6:+, $_wv6/128}"
    awg_probe_mask "${3:-${_wi1:-$(gen_i1)}}"
    printf '\n[Peer]\nPublicKey = %s\nAllowedIPs = 0.0.0.0/0, ::/0\nEndpoint = %s:%s\nPersistentKeepalive = 25\n' "$WARP_PUB" "$1" "$2"
}
# …the same for ANOTHER device: a phone has no resolver of its own inside the tunnel — Cloudflare's.
dconf() { wconf "$@" | awk '{ print } /^MTU = 1280$/ { print "DNS = 1.1.1.1, 1.0.0.1" }'; }
# The text of config $1 with: the key and address of ANOTHER registration ($2, $3; empty — its own), the Endpoint $4 — `host:port`
# whole, or a bare port for the host it has — the masking $5 (empty — its own; a config that had none gets the line before [Peer]),
# and optional Jc $6 (empty — its own; when set, replaces Jc or adds Jc/Jmin/Jmax before [Peer]). One awk for probe and saved file.
conf_as() {
    awk -v pk="$2" -v ad="$3" -v pt="$4" -v i1="$5" -v jc="$6" -v jlo="$AWG_PROBE_JMIN" -v jhi="$AWG_PROBE_JMAX" '
        { sub(/\r$/, "") }
        tolower($0) ~ /^[ \t]*privatekey[ \t]*=/ { if (pk != "") { ln[++n] = "PrivateKey = " pk; next } }
        tolower($0) ~ /^[ \t]*address[ \t]*=/    { if (ad != "") { ln[++n] = "Address = " ad; next } }
        tolower($0) ~ /^[ \t]*endpoint[ \t]*=/   { if (pt ~ /:/) { ln[++n] = "Endpoint = " pt; next }
                                     if (pt != "") { v = $0; sub(/:[0-9]+[ \t]*$/, "", v); ln[++n] = v ":" pt; next } }
        tolower($0) ~ /^[ \t]*jc[ \t]*=/         { seen_jc = 1; if (jc != "") { ln[++n] = "Jc = " jc; next } }
        tolower($0) ~ /^[ \t]*jmin[ \t]*=/       { jmin_i = ++n; ln[n] = $0; v = $0; sub(/^[^=]*=[ \t]*/, "", v); sub(/[ \t]*$/, "", v); jmin_v = (v ~ /^[0-9]+$/) ? v + 0 : 0; next }
        tolower($0) ~ /^[ \t]*jmax[ \t]*=/       { jmax_i = ++n; ln[n] = $0; v = $0; sub(/^[^=]*=[ \t]*/, "", v); sub(/[ \t]*$/, "", v); jmax_v = (v ~ /^[0-9]+$/) ? v + 0 : 0; next }
        tolower($0) ~ /^[ \t]*i1[ \t]*=/         { seen = 1; if (i1 != "") { ln[++n] = "I1 = " i1; next } }
        tolower($0) ~ /^[ \t]*\[peer\]/          { if (!peer_i) peer_i = n + 1 }
        { ln[++n] = $0 }
        END {
            if (jc != "") {
                if (jmin_v < 1) jmin_v = (jmax_v >= 1 && jmax_v < jlo) ? jmax_v : jlo
                if (jmax_v < 1) jmax_v = jhi
                if (jmin_v > jmax_v) jmax_v = jmin_v
                if (jmin_i) ln[jmin_i] = "Jmin = " jmin_v
                if (jmax_i) ln[jmax_i] = "Jmax = " jmax_v
            }
            for (i = 1; i <= n; i++) {
                if (i == peer_i) {
                    if (jc != "") {
                        if (!seen_jc) print "Jc = " jc
                        if (!jmin_i)  print "Jmin = " jmin_v
                        if (!jmax_i)  print "Jmax = " jmax_v
                    }
                    if (i1 != "" && !seen) { print "I1 = " i1; seen = 1 }
                }
                print ln[i]
            }
        }' "$1"
}
xconf() { conf_as "$_wsrc" "$_wpriv" "$_wv4/32${_wv6:+, $_wv6/128}" "$1:$2" "${3:-$_wi1}" "$_wjc"; }
oconf() { conf_as "$_wsrc" "" "" "$1:$2" "$3" "$_wjc"; }   # …and the config AS IT IS but for the server: its own key, address and masking
say() { put "{\"state\":\"running\",\"op\":\"$OP\",\"name\":\"$_wnm\",\"msg\":\"$1\"}"; }
# A registration this run made and NO SAVED CONFIG OWNS YET (_wgid, _wgtok — set by reg_new): the throwaway of a probe, a new one
# before its config is written. Every refusal goes through `fail`, so it is given back there — no branch has to remember (the
# all-ports-cut refusal of `get` and the probe's own refusals used to leave theirs at Cloudflare). The work that keeps the
# registration says so by `owned`.
_wgid=""; _wgtok=""
give_back() { reg_del "$_wgid" "$_wgtok"; _wgid=""; _wgtok=""; }
owned() { _wgid=""; _wgtok=""; }
# A REFUSAL THAT IS NOT AN ANSWER (`_wsoon=1` before `fail` → `"soon":true` in the status): something passing cut the work short
# — another config probe held the probe's lock, the probe's own interface did not come up (a loaded router, a rule that did not
# go in: it says nothing of the ISP). Whoever repeats the work by itself (the watchdog's re-pick) reads it: such a work is
# repeated after the SHORT pause, every other refusal is an answer that half an hour would not change.
_wsoon=""
fail() { give_back; put "{\"state\":\"error\",\"op\":\"$OP\",\"name\":\"$_wnm\",\"msg\":\"$1\"${_wactual:+,\"colo\":\"$_wactual\"}${_wsoon:+,\"soon\":true}}"; exit 1; }
now_s() { if clock_sane; then date +%s 2>/dev/null; else echo 0; fi; }

# ---- what a config says about itself -------------------------------------------------------------------------------------------
cfg_port() { cfg_val "$1" Endpoint | sed -n 's/.*:\([0-9][0-9]*\)[[:space:]]*$/\1/p'; }
cfg_ep() { cfg_val "$1" Endpoint | sed 's/:[0-9]*[[:space:]]*$//' | tr -d '[] \t'; }
# Names are compared AS TEXT (`x ""`): awk takes a `-v` value that looks like a number for one, and config «01» was config «1».
is_warp() { cmd_list | awk -F"$TAB" -v n="$1" '($1 "") == (n "") { f = 1 } END { exit !f }'; }
# list-enabled excludes disabled exits and tabs from free-text labels.
exits_of() {
    _wrows=$(sh "$ENODIA_DIR/slots.sh" list-enabled 2>/dev/null) || return 1
    printf '%s\n' "$_wrows" | awk -F"$TAB" -v c="$1" '$2 == "awg" && ($3 "") == (c "") { print $1 }'
}
# Restart under the registry lock without changing the journal's binding snapshot.
reup_exits() {
    _wrf=""
    _wexits=$(exits_of "$1") || return 1
    for _wx in $_wexits; do
        slot_admitted "$_wx" awg || continue
        [ "$2" = check ] || sh "$ENODIA_DIR/slots.sh" restart-awg "$_wx" "$1" >/dev/null 2>&1 || { _wrf="$_wrf${_wrf:+, }№$_wx"; continue; }
        case "$2" in trial|check)
            cmd_colo "$_wx" >/dev/null
            if [ "$_wthrough" = true ]; then _wactual=$_wcl; else _wrf="$_wrf${_wrf:+, }№$_wx"; fi ;;
        esac
    done
    [ -n "$2" ] || return 0
    if [ -z "$_wrf" ]; then
        printf '%s' "$_wactual"
        [ "$2" != trial ] || [ -z "$_wactual" ] || [ -z "$ENODIA_WARP_CITY" ] || [ "$_wactual" = "$ENODIA_WARP_CITY" ]; return
    fi
    # The journal forwards the trial error only after successful rollback.
    if [ "$2" = trial ]; then echo "Выход $_wrf не прошёл проверку. Роутер вернул прежний адрес и перезапустил выход."
    elif [ "$2" = restore ]; then echo "выход $_wrf не поднялся — прежнее подключение не восстановлено"
    else echo "выход $_wrf не поднялся — откройте его в «Дополнительных выходах»"; fi
    return 1
}
reup_note() { [ -z "$_wrf" ] || printf '; выход %s не поднялся — откройте его в «Дополнительных выходах»' "$_wrf"; }

# ---- the record ----------------------------------------------------------------------------------------------------------------
# Field names are case insensitive. Bind the rate to the profile, including
# masking and endpoint, so a crash after acceptance cannot redate an old rate.
rate_profile() { awk '{ p=index($0,"="); if(p) $0=tolower(substr($0,1,p)) substr($0,p+1); print }' "$1" | md5sum | cut -d' ' -f1; }
reg_read() {
    _wold=""; _wlstate=""
    [ -z "$1" ] || [ ! -f "$REG" ] || _wold=$(awk -F"$TAB" -v k="$1" '($1 "") == (k "") && !index($0,FS FS) {
        if (NF>10 && $NF ~ /^(free|plus|limited)$/) { state=$NF; NF-- }
        if (NF>10 && $11 !~ /^(0|[1-9][0-9]*)[.][0-9][0-9][0-9]$/) NF=10
        print $0 (state!="" ? OFS state : ""); exit
    }' OFS="$TAB" "$REG" 2>/dev/null)
    _wlfields=$_wold
    case "${_wlfields##*"$TAB"}" in
        free|plus|limited) _wlstate=${_wlfields##*"$TAB"}; _wlfields=${_wlfields%"$TAB"*} ;;
    esac
    IFS="$TAB" read -r _wkey _wo _woldid _woldtok _wat _woldport _wct _wcl _wi _wpat _wmbps _wprofile <<EOF
$_wlfields
EOF
    if [ -n "$_wmbps" ] && [ -n "$_wprofile" ] && [ "$_wprofile" != "$(rate_profile "$2")" ]; then
        _wmbps=; _wpat=0; _wcl=; _wct=
    fi
}
# Keep prune and import out through publication and the live exit trial.
reg_lock() { _wrl=0; lbl_lock_take "$REGL" 'warp\.sh' && _wrl=1; return 0; }
reg_unlock() { [ "$_wrl" = 1 ] && lbl_lock_drop "$REGL"; _wrl=0; return 0; }
# BusyBox awk can succeed on a short write. Commit the verified whole text privately.
reg_commit() { ( umask 077; lbl_commit "$REG" "$1" ); }
# The record's lines without key $1 → _wrx; code 1 — the file could not be read.
reg_others() {
    _wrx=""
    [ -f "$REG" ] || return 0
    _wrx=$(awk -F"$TAB" -v k="$1" '($1 "") != (k "")' "$REG" 2>/dev/null) || return 1
    return 0
}
reg_put() {   # pub own id token at port cut colo i1 pat
    [ -n "$1" ] || return 1
    reg_lock
    _wrr=1
    if [ "$_wrl" = 1 ] && reg_others "$1"; then
        if [ -n "$_wlp_state" ] && ! ( _wlp_before=$_wold; reg_read "$1" "$_wsrc"; [ "$_wold" = "$_wlp_before" ] ); then
            reg_unlock
            echo 'Запись WARP изменилась, пока шла работа — на роутере ничего не записано.'
            return 1
        fi
        _wrow="${_wrx:+$_wrx$NL}$(printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s' "$1" "${2:-0}" "${3:--}" "${4:--}" "${5:-0}" "${6:--}" "${7:--}" "${8:--}" "${9:--}" "${10:-0}")${_wrate:+$TAB$_wrate$TAB$(rate_profile "${_wrstage:-$ENODIA_STATE/configs/$_wnm.conf}")}"
        if [ "$3" = "$_woldid" ] && [ "$4" = "$_woldtok" ]; then
            _wr_state=${_wlp_state:-$_wlstate}
        elif [ "$3" = "$_wrid" ] && [ "$4" = "$_wtok" ]; then
            _wr_state=$_wnew_state
        else _wr_state=; fi
        _wrow="$_wrow${_wr_state:+$TAB$_wr_state}"
        if [ -n "$_wrstage" ]; then
            _wr_target="configs/$_wnm.conf"
            [ "$_wredit" != select-warp-main ] || _wr_target="$_wnm"
            ( REG="$W/records"; reg_commit "$_wrow" ) &&
                sh "$ENODIA_DIR/transport.sh" "$_wredit" "$_wr_target" "$_wrstage" .warp-reg "$W/records"
        else reg_commit "$_wrow"; fi
        _wrr=$?
    fi
    reg_unlock
    return "$_wrr"
}
reg_drop() {
    [ -n "$1" ] && [ -f "$REG" ] || return 0
    reg_lock
    [ "$_wrl" = 1 ] || return 1
    reg_others "$1" && reg_commit "$_wrx"
    reg_unlock
    return 0
}
# The public keys of every WARP config, a line each → stdout; code 1 — one of them could NOT be read (no `awg` program, the fork
# failed under memory pressure): the list is then not the whole truth, and nobody may drop a record by it.
warp_keys() {
    [ -x "$ENODIA_BIN/awg" ] || return 1
    for _wpn in $(cmd_list | cut -f1); do
        _wk=$(cfg_pub "$ENODIA_STATE/configs/$_wpn.conf"); [ -n "$_wk" ] || return 1
        printf '%s\n' "$_wk"
    done
    _w_live=$(bk_live_awg_keys) || return 1
    printf '%s\n' "$_w_live" | cut -f2
    return 0
}
# The records whose key no WARP config holds any more are dropped — a deleted config takes its token with it. «Could not check» is
# not «gone»: a key that could not be read (warp_keys) — and nothing is dropped.
# THE KEYS ARE READ UNDER THE LOCK: read before it, the list was a picture of the past by the time the record was rewritten — a
# job that saved its config and its record in between lost the record (id and token) to a `prune` started by a config deleted in
# another tab or by a backup's import (review s.123, round 3). A writer waits for the lock while the keys are read.
# The lines are sifted by the shell itself, in memory: no key list in a file (unchecked, it kept NOTHING when it came out empty),
# no awk between the record and its new text.
cmd_prune() {   # $1 = give — the registrations of the OWN records dropped here go back to Cloudflare (give_bg)
    [ -s "$REG" ] || return 0
    reg_lock
    [ "$_wrl" = 1 ] || return 1
    _wpgv=""
    if _wkeep=$(warp_keys); then
        _wprn=""
        while IFS= read -r _wprl || [ -n "$_wprl" ]; do
            case "$NL$_wkeep$NL" in
                *"$NL${_wprl%%"$TAB"*}$NL"*) _wprn="${_wprn:+$_wprn$NL}$_wprl" ;;
                *) _wpgv="${_wpgv:+$_wpgv$NL}$_wprl" ;;
            esac
        done < "$REG"
        reg_commit "$_wprn" || _wpgv=""   # not rewritten — the lines (and their tokens) are still in the record: nothing goes back
    fi
    reg_unlock
    if [ "$1" = give ] && [ -n "$_wpgv" ]; then give_bg "$_wpgv"; fi
    return 0
}
# THE REGISTRATIONS OF THE RECORDS `prune give` DROPPED GO BACK TO CLOUDFLARE. The config was deleted in the panel, and with the
# record its token was lost for good: the registration stayed at Cloudflare, used by nobody, and nothing could remove it any
# more (hardware walk 12.10.2026 — the pair of a deleted config still answered 200). Only OWN records with both halves, and only
# on `give`: an import's prune drops an archive's records of configs that are not here, and those registrations may be in use
# where the archive came from.
# IN THE BACKGROUND: a DELETE lasts up to 15 s, and the caller is the panel's «Удалить конфиг». The pairs travel in a private
# file (600), never in argv (see reg_del); the job removes it. BEST EFFORT, as every give-back: no answer — the registration
# simply stays. `-p` names a pidfile of this very job: without one start-stop-daemon looks for a running /bin/sh and starts
# nothing.
give_bg() {   # $1 = the dropped lines of the record
    _wgl=$(printf '%s\n' "$1" | awk -F"$TAB" '$2 == "1" && $3 != "" && $3 != "-" && $4 != "" && $4 != "-" { print $3 "\t" $4 }')
    [ -n "$_wgl" ] || return 0
    _wgf=$(umask 077; mktemp /tmp/enodia-warp-give.XXXXXX 2>/dev/null) || return 0
    printf '%s\n' "$_wgl" > "$_wgf" || { rm -f "$_wgf"; return 0; }
    if [ -x /sbin/start-stop-daemon ]; then
        daemon_exec_nofile start-stop-daemon -S -b -m -p "$_wgf.pid" -x /bin/sh -- "$ENODIA_DIR/warp.sh" run-give "$_wgf" >/dev/null 2>&1
    else daemon_fork_sh "" "$ENODIA_DIR/warp.sh" run-give "$_wgf"; fi
    return 0
}
cmd_run_give() {   # $1 = the file of `id⇥token` pairs — ours by its name, and nothing else
    case "$1" in /tmp/enodia-warp-give.*) ;; *) return 1 ;; esac
    [ -f "$1" ] || return 0
    _wgvf=$1
    trap 'rm -f "$_wgvf" "$_wgvf.pid"' EXIT
    trap 'exit 1' INT TERM HUP PIPE
    while IFS="$TAB" read -r _wgi _wgt || [ -n "$_wgi" ]; do reg_del "$_wgi" "$_wgt"; done < "$_wgvf"
    return 0
}
# A backup's records (cgi-bin/backup, after the configs are in): a line is taken only in the record's own shape, the archive's
# wins for its key, and then everything whose key no WARP config holds is dropped — a record means something only next to its
# config. The archive is a stranger's text: the key must look like a key (with no `awg` program nothing is pruned, and the line
# would stay), a number has no leading zero (`007` went into `info`'s JSON as is, and the panel lost every card's record), at most
# IMPORT_MAX lines are read, and the record is written ONCE — a write per line was a flash rewrite per line.
cmd_import() {
    command -v bk_warp_import >/dev/null 2>&1 || { echo "Не установлен backup-lib.sh." >&2; return 1; }
    reg_lock
    [ "$_wrl" = 1 ] || return 1
    bk_warp_import "$1"
    _wir=$?
    reg_unlock
    return "$_wir"
}

# ---- Cloudflare ----------------------------------------------------------------------------------------------------------------
reg_attempt() {
    _wca=$(curl_ca_opt "$_wurl" "$@")
    if [ -n "${DNS_SEED_DEADLINE:-}" ]; then
        _wleft=$((DNS_SEED_DEADLINE - $(uptime_s)))
        [ "$_wleft" -gt 0 ] || return 0
        set -- "$@" --max-time "$_wleft"
    fi
    if [ "${_wlp_http:-0}" = 1 ]; then
        # Account responses can echo the licence even on error. Use pipes in both directions.
        if [ "$_wmethod" = PUT ]; then set -- --data-binary @- "$@"; fi
        _wlp_reply=$(printf '%s' "$_wlp_upload" |
            curl -q -s $_wca -K "$_wdh" -w '\n%{http_code} %{size_upload}' --connect-timeout 8 --max-time 15 \
                --max-filesize 32768 -X "$_wmethod" -H "User-Agent: $UA" -H "CF-Client-Version: $CV" \
                -H 'Content-Type: application/json' "$@" "$_wurl" 2>/dev/null)
        _wrc=$?
        _wc=${_wlp_reply##*"$NL"}; _wlp_reply=${_wlp_reply%"$NL"*}
        _wsent=${_wc#* }; _wc=${_wc%% *}
        return
    elif [ "$_wmethod" = DELETE ]; then
        _wc=$(curl -s $_wca -K "$_wdh" -o /dev/null -w '%{http_code} %{size_upload}' --connect-timeout 8 --max-time 15 -X DELETE \
            -H "User-Agent: $UA" -H "CF-Client-Version: $CV" "$@" "$_wurl" 2>/dev/null)
    else
        # size_upload distinguishes a connect timeout from a lost reply to a POST.
        # shellcheck disable=SC2086
        _wc=$(curl -s $_wca -o "$W/reg" -w '%{http_code} %{size_upload}' --connect-timeout 10 --max-time 20 -X POST \
            -H "User-Agent: $UA" -H "CF-Client-Version: $CV" -H 'Content-Type: application/json' --data-binary @"$W/req" "$@" "$_wurl" 2>/dev/null)
    fi
    _wrc=$?; _wsent=${_wc#* }; _wc=${_wc%% *}
}

reg_may_retry() {
    # A reset has no upload body. The absence of one says nothing about whether it ran.
    if [ "${_wlp_http:-0}:$_wmethod" = 1:DELETE ]; then
        case "$_wc:$_wrc" in 000:6|000:7|000:35|000:60) return 0 ;; *) return 1 ;; esac
    fi
    case "$_wc:$_wsent:$_wrc" in
        000:0:6|000:0:7|000:0:28|000:0:35|000:0:52|000:0:56|000:0:60) return 0 ;;
    esac
    return 1
}

# Use the same API routes for creating and returning a registration.
reg_request() {
    _wmethod=$1; _wurl=$2
    reg_attempt
    reg_may_retry || return 0
    [ -f "$ENODIA_DIR/ip-lib.sh" ] || return 0
    . "$ENODIA_DIR/ip-lib.sh"
    _wdns=0; _wend=$(( $(uptime_s) + 25 ))
    for _wid in 0 $(sh "$ENODIA_DIR/slots.sh" list-admitted 2>/dev/null | cut -f1); do
        case "$_wid" in 0|[2-9]|1[0-3]) ;; *) continue ;; esac
        _wif=$(carrier_iface "$_wid")
        case "$_wid:$_wif" in
            0:awg0|0:xtun|0:tt0) ;;
            [2-9]:*|1[0-3]:*) [ "$_wif" = "awg$_wid" ] || [ "$_wif" = "xtun$_wid" ] || [ "$_wif" = "tt$_wid" ] || continue ;;
            *) continue ;;
        esac
        [ -d "/sys/class/net/$_wif" ] || continue
        _wnow=$(uptime_s); [ "$_wnow" -lt "$_wend" ] || break
        _wlimit=$((_wnow + 10)); [ "$_wlimit" -le "$_wend" ] || _wlimit=$_wend
        set -- --interface "if!$_wif"
        [ "$_wrc" != 6 ] || _wdns=1
        if [ "$_wdns" = 1 ] && command -v doh_ips >/dev/null 2>&1; then
            _whost=${API#https://}; _whost=${_whost%%/*}
            _wip=$(DNS_SEED_DEADLINE=$_wlimit; doh_ips "$_whost" "--interface if!$_wif" bound | head -1)
            if is_ipv4 "$_wip"; then set -- "$@" --resolve "$_whost:443:$_wip"; fi
        fi
        [ "$_wmethod" != POST ] || say "повторяю регистрацию через $_wif"
        DNS_SEED_DEADLINE=$_wlimit; reg_attempt "$@"; DNS_SEED_DEADLINE=
        reg_may_retry || break
    done
}

# A new registration → _wpriv _wpub _wv4 _wv6 _wep _wrid _wtok. Needs the work directory $W.
reg_new() {
    say "создаю ключ на роутере"
    _wpriv=$("$ENODIA_BIN/awg" genkey 2>/dev/null); _wpub=$(printf '%s' "$_wpriv" | "$ENODIA_BIN/awg" pubkey 2>/dev/null)
    [ -n "$_wpriv" ] && [ -n "$_wpub" ] || fail "не удалось создать ключ (awg genkey)"
    say "регистрируюсь у Cloudflare"
    _wtos=$(date -u '+%Y-%m-%dT%H:%M:%S.000Z')
    printf '{"key":"%s","install_id":"","fcm_token":"","tos":"%s","model":"PC","serial_number":"","locale":"en_US"}' "$_wpub" "$_wtos" > "$W/req"
    reg_request POST "$API/reg"
    # A 5xx is Cloudflare's own hiccup: BE7000 got a 500 and the next request passed (29.12.2026).
    case "$_wc" in 5??) sleep 2; reg_request POST "$API/reg" ;; esac
    if [ "$_wrc" != 0 ] || [ "$_wc" = 000 ] || [ -z "$_wc" ]; then
        case "$_wrc" in
            6) _why="не удалось определить IP-адрес Cloudflare" ;;
            7) _why="не удалось установить соединение" ;;
            28) _why="истекло время ожидания" ;;
            35|60|77) _why="ошибка защищённого соединения TLS" ;;
            *) _why="ошибка передачи" ;;
        esac
        fail "Cloudflare не ответил — $_why (curl $_wrc)"
    fi
    case "$_wc" in
        200) ;;
        429|5??) fail "Cloudflare временно не регистрирует новые ключи (HTTP $_wc) — повторите через несколько минут" ;;
        *) fail "Cloudflare отклонил регистрацию (HTTP $_wc): он сменил порядок — нужна новая версия панели" ;;
    esac
    _wsk=$(jsonfilter -i "$W/reg" -e '@.config.peers[0].public_key' 2>/dev/null)
    _wv4=$(jsonfilter -i "$W/reg" -e '@.config.interface.addresses.v4' 2>/dev/null)
    _wv6=$(jsonfilter -i "$W/reg" -e '@.config.interface.addresses.v6' 2>/dev/null)
    _wep=$(jsonfilter -i "$W/reg" -e '@.config.peers[0].endpoint.v4' 2>/dev/null | sed 's/:[0-9]*$//')
    # The registration's id and token — kept with the config (REG): they are what «manage this registration» needs later. Not the
    # form we know — not kept, and nothing else depends on them.
    _wrid=$(jsonfilter -i "$W/reg" -e '@.id' 2>/dev/null); _wtok=$(jsonfilter -i "$W/reg" -e '@.token' 2>/dev/null)
    printf '%s' "$_wrid" | grep -Eq '^[A-Za-z0-9_-]{1,64}$' || _wrid=""
    printf '%s' "$_wtok" | grep -Eq '^[A-Za-z0-9_-]{1,64}$' || _wtok=""
    _wgid=$_wrid; _wgtok=$_wtok          # nobody's yet: `fail` gives it back (the three refusals right below included)
    # A private receipt is permission to return this registration after a
    # dead worker. Withdraw it BEFORE any writer can publish the key.
    if [ -n "$_wmode" ] && [ -n "$_wgid" ] && [ -n "$_wgtok" ]; then
        ( umask 077; lbl_commit "$W/unclaimed" "-${TAB}1${TAB}$_wgid${TAB}$_wgtok" ) || fail "нет места для работы"
    fi
    [ "$_wsk" = "$WARP_PUB" ] || fail "Cloudflare прислал незнакомый ключ сервера — нужна новая версия панели"
    printf '%s' "$_wv4" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || fail "Cloudflare не прислал адрес — нужна новая версия панели"
    printf '%s' "$_wep" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || fail "Cloudflare не прислал адрес сервера — нужна новая версия панели"
    _wnew_state=
    if [ "$(jsonfilter -i "$W/reg" -e '@.account.account_type' 2>/dev/null)" = free ]; then _wnew_state=free; fi
}
# Give a registration back ($1 id, $2 token): the throwaway one of a probe, the old one after `reget`. The call is the Android
# client's «delete», measured on hardware 11.10.2026: 204, after it the registration answers 404 to its own token (a repeat — 404,
# a wrong token — 401). BEST EFFORT all the same — a refusal or silence changes nothing: an unused registration just stays there.
# THE TOKEN goes to curl in a private file (`-K`: a header line of its config), not in its arguments — any process on the router
# reads another's argv (/proc/<pid>/cmdline), for up to the 15 s the call may last.
reg_del() {
    [ -n "$1" ] && [ -n "$2" ] && [ "$1" != - ] && [ "$2" != - ] || return 0
    _wdh=$(umask 077; mktemp /tmp/enodia-warp-del.XXXXXX 2>/dev/null) || return 0
    printf 'header = "Authorization: Bearer %s"\n' "$2" > "$_wdh"
    reg_request DELETE "$API/reg/$1"
    rm -f "$_wdh"
    return 0
}
# THE PICK — BY THE RESULT, IN THREE STEPS (dev notes «сервер-через-WARP» §29.1, AX3600 30.10.2026) → _wport, _wepn (the server that
# passed), _wmkn (its masking's kind: own|quic|dns|stun) and _wi1n (its text; empty — the config's own), _wcolo, _wcut (the ports
# that did not pass on the first server, by commas — the record's «при подборе не прошли»); nothing passed — _wwhy (closed|cut)
# and _wyna (how many servers were asked). The chosen candidate's text is $W/conf.
# Every candidate is asked by `transport-awg.sh try-each` — ONE throwaway daemon, a setconf per candidate (a handshake in ~0.2 s),
# the trace only where a handshake came — and gets one of three verdicts: pass (WARP verified), hs (a handshake, then
# nothing: the ISP cuts the FLOW — another masking cures it; measured: only the old masking was cut on 2408/1701/4500), none (not
# even a handshake: the ADDRESS may be closed — measured: 188.114.96–97 silent on every port here — or the ISP drops the masked first
# packet itself: the old masking on 2408 got no handshake in one order and «a handshake, then cut» in another, the DPI is stateful).
#   1. the first server _wep0 × the port $1 and then PORTS, with the masking _wmk0;
#   2. no pass (and _wrot=1) — the router's other maskings on the ports that shook hands, or on the first two when none did: «no
#      handshake» does not prove the address, so the masking is asked before the address is blamed;
#   3. no pass outside Moscow yet (and _wswp=1) — one address of each other WARP pool, on the port/masking that passed, else on the
#      ports that shook hands, else on 891 500 2408.
# A pass on DME (Cloudflare's Moscow point — it filters by destination since spring 2026; most pools land there from Russia) is
# kept as the last resort while the steps look for another. `$2` = the first candidate only (a masking is checked on the port the
# config has). All within PICK_BUDGET seconds. `$MK <server> <port> <masking>` prints a candidate (an empty masking — its own).
WARP_SUBNET_OFFSETS="0 67 131 193"
trace_colo() { sed -n 's/^colo=\([A-Z][A-Z][A-Z]\)$/\1/p' "$1" | head -n 1; }

# Cancellation and the handoff to saving race for a single decision. Only the
# matching job in its private directory is cancellable, never the watchdog.
cmd_cancel() {
    probe_job_cancel "$PIDF" 'warp\.sh' "$WORK_PREFIX" "$JOB" || return 1
    echo '[warp] Проверка остановлена'
}
# 162.159.193 is not a consumer pool: no handshake on 7 ports straight and on 5 over an exit abroad (BE7000, 29.12.2026).
WARP_POOLS="8.6.112 8.34.70 8.34.146 8.35.211 8.39.125 8.39.204 8.39.214 8.47.69 162.159.192 162.159.195 188.114.96 188.114.97 188.114.98 188.114.99"
# try-each stops at an answer that is WARP's AND not from DME — both lines (one ERE per line, every one must match: a `colo=` alone
# is any Cloudflare answer, warp=off too)
STOP_ERE="$WARP_TRACE_ERE
^colo=([^D]|D[^M]|DM[^E])"
# A quick search discovers its next step from the previous verdicts. Publish that step
# before the lock wait. A speed search can append retries on a proven port. Only bounded public fields
# cross into status, never the candidate file names or raw trace text.
pick_status() {
    awk -F"$TAB" -v speed="$_wspeed" -v city="$_wcity" -v create="$_wcreate" -v pool="$_wpool" \
        -v actual="$_wactual" -v step="$_wys" -v winner="$_wyf" -v cur="$_wycur" -v ep="$_wep0" \
        -v round="$_wyround" -v terminal="$1" '
        function key(a,p) { return speed=="true" ? a : a SUBSEP p }
        function address(a,p) {
            return "\"ep\":\"" a "\",\"port\":\"" p "\"" ((a "")==(ep "") && p==cur ? ",\"current\":true" : "")
        }
        FILENAME==ARGV[1] {
            if ($7==step) done++
            # Mask retries consume probe positions but share one visible result.
            id=key($1,$2)
            if ($4!="skip" && !asked[id]++) checked++
            if (!(id in pos)) pos[id]=++n
            idx=pos[id]
            if ($6==winner && actual!="") { $5=actual; if (city!="" && city!=actual) $4="city" }
            quality=($6==winner ? 7 : $10+0>0 ? 6 : $9+0>0 ? 5 : $4=="pass" ? 4 : $4=="city" ? 3 : $4=="skip" ? 1 : 2)
            if ($8+0>0 && $4=="pass") quality+=0.5
            if (quality<=best[idx]) next
            best[idx]=quality
            addr[idx]=address($1,$2)
            v=$4=="pass" ? ",\"passed\":true,\"reason\":\"Отвечает\"" : ",\"reason\":\"" ($4=="city" ? "Другой город" : $4=="skip" ? "Не проверен" : "Нет ответа") "\""
            if (speed=="true") {
                if ($4=="pass") v=",\"passed\":true" ($8+0<=0 && $9+0<=0 ? ",\"reason\":\"Не успели измерить\"" : "")
                if ($8+0>0) v=v ",\"first\":" ($8+0)
                if ($9+0>0) v=v ",\"second\":" ($9+0)
                if ($10+0>0) v=v ",\"rate\":" ($10+0)
                if ($11!="" && $11!="-") v=v ",\"speed_source\":\"" $11 "\""
            }
            bare[idx]=($4=="pass" && $8+0<=0 && $9+0<=0); host[idx]=$1
            row[idx]="{" addr[idx] ",\"colo\":\"" ($5=="-" ? "" : $5) "\"" v "}"
            if ($6==winner && $4=="pass") win=idx
            next
        }
        !plan && speed=="true" {
            if ($1==done+1) upcoming=$2
            if (round=="repeat") repeats++
        }
        (plan ? speed=="true" : speed!="true" && $1>done) && k<48 && !(key($2,$3) in pos) {
            pos[key($2,$3)]=-1
            pending[++k]=address($2,$3)
            if (speed!="true" && k==1) upcoming=$2
        }
        END {
            # The newest answer is still being measured: its number has not been missed yet.
            if (speed=="true" && !terminal && round=="measure" && bare[n]) {
                sub(/,"reason":"Не успели измерить"/, ",\"reason\":\"Проверяем…\"", row[n]); upcoming=host[n]
            }
            start=n>48 ? n-47 : 1
            if (win && win<start) { row[start]=row[win]; addr[start]=addr[win] }
            printf ",\"speed\":%s,\"create\":%s,\"city\":\"%s\",\"pool\":\"%s\",\"total\":%d,\"checked\":%d,\"next\":\"%s\"",speed,create,city,pool,n+k,checked,upcoming
            if (round!="") printf ",\"round\":\"%s\"",round
            if (round=="repeat") printf ",\"finished\":%d,\"repeats\":%d",done,repeats
            printf ",\"winner\":%d,\"rows\":[",win ? (win<start ? 0 : win-start) : -1
            for (i=start;i<=n;i++) printf "%s%s",i==start?"":",",row[i]
            if (speed=="true" && terminal)
                for (i=1;i<=k;i++) printf "%s{%s,\"reason\":\"Не успели\"}",(n||i>1)?",":"",pending[i]
            printf "],\"plan\":["
            for (i=start;i<=n;i++) printf "%s{%s}",i==start?"":",",addr[i]
            for (i=1;i<=k;i++) printf "%s{%s}",(n||i>1)?",":"",pending[i]
            printf "]"
        }' "$W/v" "$W/c$_wys/meta" plan=1 "$W/c1/meta"
}
mk_set() {   # $1 = kind → _wym, its text; built ONCE per kind per pick (a new text per candidate would restart the probe's daemon)
    case "$1" in
        quic) [ -n "$_wyq" ] || _wyq=$(gen_i1 quic); _wym=$_wyq ;;
        dns)  [ -n "$_wyd" ] || _wyd=$(gen_i1 dns); _wym=$_wyd ;;
        stun) _wym=$(gen_stun) ;;
        *)    _wym="" ;;
    esac
}
cand() {   # $1 = server, $2 = port, $3 = masking kind → the next candidate of step $_wys
    _wyk=$((_wyk+1)); mk_set "$3"
    $MK "$1" "$2" "$_wym" > "$W/c$_wys/$_wyk" || fail "не удалось записать конфиг"
    printf '%s\n' "$W/c$_wys/$_wyk" >> "$W/c$_wys/list"
    printf '%s\t%s\t%s\t%s\n' "$_wyk" "$1" "$2" "$3" >> "$W/c$_wys/meta"
}
step_new() { _wys=$((_wys+1)); _wyst=$1; _wyk=0; rm -rf "$W/c$_wys"; mkdir "$W/c$_wys" || fail "нет места для работы"; }   # $1 = port|mask|pool
mk_word() { case "$1" in quic) echo QUIC ;; dns) echo DNS ;; stun) echo STUN ;; *) if [ "$_wmku" = 1 ]; then echo прежняя; else echo своя; fi ;; esac; }
step_verdict() {
    # A skipped address (unresolved or rejected by setconf) says nothing about reachability.
    _wyv=none; _wycl=""; [ "$_wyh" = - ] && _wyv=skip
    if [ "$_wyh" = 1 ]; then
        _wyv=hs
        if [ "$_wyr" = 0 ] && grep -Eq "$WARP_TRACE_ERE" "$W/c$_wys/$_wyi.out" 2>/dev/null; then
            _wyv=pass; _wycl=$(trace_colo "$W/c$_wys/$_wyi.out")
            [ -z "$_wcity" ] || [ "$_wcity" = "$_wycl" ] || _wyv=city
        fi
    fi
    _wyrates=; [ "$_wspeed" != true ] || _wyrates="$TAB-$TAB-$TAB-$TAB-"
    printf '%s\t%s\t%s\t%s\t%s%s\n' "$_wyip$TAB$_wyp$TAB$_wykind" "$_wyv" "${_wycl:--}" "$W/c$_wys/$_wyi" "$_wys" "$_wyrates" >> "$W/v"
}
# A repeated trace may answer from the requested city after all. It never takes an earlier pass away.
step_again() {
    _wyag=$W/c$_wys/$_wyi
    [ "$_wyh:$_wyr" = 1:0 ] && [ -n "$_wcity" ] && [ "$(trace_colo "$_wyag.out")" = "$_wcity" ] &&
        grep -Eq "$WARP_TRACE_ERE" "$_wyag.out" || return 0
    lbl_commit_out "$W/v" env LC_ALL=C awk -F"$TAB" -v OFS="$TAB" -v f="$_wyag" -v city="$_wcity" '
        $6==f && $4=="city" { $4="pass"; $5=city }
        { print }' "$W/v"
}
step_rate() {
    _wyrfile=$W/c$_wys/$_wyi
    read -r _wyrrate _wyrservice < "$_wyrfile.rate" || return 1
    _wyrfirst=- _wyrfirstservice=-
    if [ "$_wyround" = repeat ]; then read -r _wyrfirst _wyrfirstservice < "$W/c$_wys/first.$_wyi" || return 1; fi
    _wyrcolo=$(trace_colo "$_wyrfile.out")
    # A resumed transfer may add a reading to the acknowledged trace.
    lbl_commit_out "$W/v" env LC_ALL=C awk -F"$TAB" -v OFS="$TAB" -v f="$_wyrfile" -v city="$_wyrcolo" \
        -v rate="$_wyrrate" -v first="$_wyrfirst" -v round="$_wyround" \
        -v source="${_wyrservice:--}" -v firstSource="${_wyrfirstservice:--}" '
        $6==f && $5==city {
            if (round=="measure") {$8=rate; $11=source}
            else if ($4=="pass") {
                $8=first; $9=rate
                if (first!="-") $10=sprintf("%.3f", first+0<rate+0 ? first : rate)
                $11=(first!="-" && first+0<rate+0 ? firstSource : source)
            }
        }
        { print }' "$W/v"
}
step_cursor() { awk -F"$TAB" -v s="$_wys" '$7==s {n++} END {print n+0}' "$W/v"; }
step_passed() { awk -F"$TAB" '$4=="pass" { ok=1; exit } END { exit !ok }' "$W/v"; }
probe_reap() { sh "$ENODIA_DIR/transport-awg.sh" try-reap >/dev/null 2>&1; }
TICK_BUSY="сторож сейчас проверяет туннель — повторите через минуту"
wait_tick() {   # relative timeout (0 = none), lead until cron, absolute deadline, optional probe
    [ -n "$_wmode" ] || return 0   # never wait on the watchdog's own repick
    _wtsec=0; _wtlimit=$((${1:-30} + ${2:-0}))
    while :; do
        [ -n "$_wsaving" ] || [ ! -f "$W/decision" ] || { _wtwhy="Проверка остановлена"; return 1; }
        [ -z "$3" ] || probe_time_left "$3" || { _wtwhy=$TICK_BUSY; return 2; }
        [ "$_wtsec" -lt "${2:-0}" ] || wd_tick_alive || return 0
        # An ordinary tick takes seconds and the probing goes on after it. Only a long one ends an optional probe.
        [ "$1" = 0 ] || [ "$_wtsec" -lt "$_wtlimit" ] || { _wtwhy=$TICK_BUSY; [ -z "$4" ] || return 3; return 1; }
        sleep 1; _wtsec=$((_wtsec+1))
    done
}
wait_save_tick() {
    if [ -z "$_wydeadline" ] || [ -n "$_wsaved" ]; then wait_tick 120; return $?; fi
    wait_tick 0 0 "$_wydeadline"
    case $? in
        0) return 0 ;;
        # A known winner needs no more probing. Let the carrier owner finish
        # before committing the result under the switch lock.
        2) [ -n "$_wyw" ] && wait_tick 120 ;;
        *) return 1 ;;
    esac
}
step_lock_credit() {
    _wylw=$(sed -n 's/^!waited \([0-9][0-9]*\)$/\1/p' "$W/c$_wys/res" 2>/dev/null)
    if [ -n "$_wylw" ]; then
        [ "$_wylw" -le "$_wyleft" ] || _wylw=$_wyleft
        _wyleft=$((_wyleft-_wylw)); _wyt0=$((_wyt0+_wylw))
    fi
}
step_probe() {
    printf '' > "$W/c$_wys/res" || fail "нет места для работы"
    _wyack=$W/c$_wys/ack
    [ -p "$_wyack" ] || mkfifo "$_wyack" || fail "нет места для работы"
    # Do not let the probe spend bytes on another candidate until this verdict is on disk.
    # Open both FIFO ends before forking so either child can die without blocking its peer's open.
    (
        { exec 5<&7 7<&-
          TRY_ACK=1 TRY_SKIP=$_wyskip TRY_JOB_PID=$$ TRY_BUDGET=$_wyb TRY_HS_FIRST=$_wyhf TRY_WARP_PHASE=$TRY_WARP_PHASE TRY_WARP_REPORT=1 \
              TRY_WARP_DEADLINE=$_wywork_end TRY_PROBE_CUTOFF=$_wycutoff \
              TRY_LOCK_WAIT=${_wylock:-${TRY_LOCK_WAIT:-40}} TRY_LOCK_RETRIES=${_wylock_retries:-${TRY_LOCK_RETRIES:-5}} \
              sh "$ENODIA_DIR/transport-awg.sh" try-each "$TRACE" "$TRY_SECS" "$STOP_ERE" "$W/c$_wys/list" 2>/dev/null </dev/null
          _wyrc=$?; [ "$_wyrc" = 0 ] || probe_reap
          echo "!rc $_wyrc"; } | { exec 7<&-; _wsub=1
          exec 4< "$W/c$_wys/meta" || exit 1
          while [ "$_wyskip" -gt 0 ]; do IFS= read -r _wyline <&4 || exit 1; _wyskip=$((_wyskip-1)); done
          while IFS="$TAB" read -r _wyl _wyh _wyr; do
            step_owner_alive || exit 0
            case "$_wyl" in
                '='*) [ "${_wyl#=}" = "$_wyi" ] || exit 1
                      if [ "$_wyi" = "$_wyresume" ]; then step_again; else step_verdict; fi || exit 9
                      printf '\n' >&5 || exit 1
                      [ -z "$_wmode" ] || say "${_wymsg:-Проверяем адреса}" ;;
                '+'*) [ "${_wyl#+}" = "$_wyi" ] || exit 1
                      step_rate || exit 9
                      printf '\n' >&5 || exit 1
                      [ -z "$_wmode" ] || say "$_wymsg" ;;
                '#'*) # The probe announces each candidate in list order. Consume its metadata once.
                      IFS="$TAB" read -r _wyi _wyip _wyp _wykind <&4 && [ "${_wyl#\#}" = "$_wyi" ] || exit 1
                      [ -z "$_wmode" ] || continue
                      if [ -n "$_wymsg" ]; then say "$_wymsg"
                      elif [ "$_wyo" = 1 ]; then say "спрашиваю WARP с этой маскировкой (порт $_wyp)"
                      else case "$_wyst" in
                          port) say "ищу порт, который провайдер не режет: $_wyp ($_wyi из $_wyk)" ;;
                          mask) say "пробую другую маскировку ($(mk_word "$_wykind")): порт $_wyp ($_wyi из $_wyk)" ;;
                          *)    say "ищу другой адрес WARP: $_wyip:$_wyp ($_wyi из $_wyk)" ;;
                      esac; fi || { step_owner_alive || exit 0; } ;;
                *) printf '%s\n' "$_wyl" >> "$W/c$_wys/res" ;;
            esac
        done; } &
        # Only the pipeline peers keep their respective ends while we wait.
        exec 5>&- 7<&-
        wait "$!"
    ) 6<>"$_wyack" 7<"$_wyack" 5>"$_wyack" 6>&-
    [ "$?" != 9 ] || fail "нет места для работы"
    # Only the first speed step can downgrade. Tally its waits on the quick
    # clock, which leaves the speed deadline fixed even across a replay.
    if [ "$_wspeed" != true ] || [ "$_wys" = 1 ]; then step_lock_credit; fi
    _wyrc=$(sed -n 's/^!rc //p' "$W/c$_wys/res" 2>/dev/null)
    [ "$_wyrc" != 12 ] || _wyrc=0
    if [ -n "$TRY_WARP_PHASE" ] && grep -qx '!lanes' "$W/c$_wys/res"; then
        _wyanylanes=1
    fi
}
step_budget() {
    _wyb=
    if [ -n "$_wycutoff" ]; then
        probe_time_left "$_wycutoff" || return 1
        _wyb=$_ptleft
    fi
    if [ "$_wspeed" != true ]; then
        probe_time_left "$((_wyt0+PICK_BUDGET))" || return 1
        if [ -z "$_wyb" ] || [ "$_ptleft" -lt "$_wyb" ]; then _wyb=$_ptleft; fi
    fi
}
# The step's candidates → try-each; the verdicts in order → $W/v (server⇥port⇥kind⇥verdict⇥colo⇥file⇥step), progress in words.
step_run() {
    _wyrc=
    [ -s "$W/c$_wys/list" ] || return 0
    _wywork_end=; _wycutoff=
    if [ -n "$_wydeadline" ]; then
        _wywork_end=$((_wydeadline-${_wyreserve:-0}))
        # Leave time for the candidate already admitted and its verdict ACK.
        _wycutoff=$((_wywork_end-WARP_PROBE_TAIL-1))
    fi
    step_budget || return 0
    [ -z "$_wmode" ] || say "${_wymsg:-Проверяем адреса}"
    # Inspect the files going to setconf, independently of the source rewrite.
    # AWG ignores whitespace and case in names. Never let a second key win.
    if [ "$MK" = xconf ]; then
        [ -n "$_wopub" ] && [ "$_wpub" != "$_wopub" ] &&
        printf '%s\n' "$_wpriv" | awk -v count="$_wyk" '
            NR==1 { fresh=$0; next }
            FNR==1 { files++ }
            { sub(/#.*/, ""); gsub(/[[:space:]]/, "") }
            tolower($0) ~ /^privatekey=/ {
                if (++keys[FILENAME]!=1 || substr($0,12)!=fresh) bad=1
                seen++
            }
            END { if (bad || files!=count || seen!=count || fresh=="") exit 1 }
        ' - "$W/c$_wys"/[0-9]* || fail "не удалось создать ключ (awg genkey)"
    fi
    # The current port gets a second handshake before we risk moving it.
    _wyhf=1; [ "$_wyst" = port ] && [ -n "$_wycur" ] && _wyhf=2
    [ "$1" != current ] || _wyhf=2
    _wyskip=0; _wyresume=; _wtlead=0
    while :; do
        _wyoptional=; _wywait=30
        if [ -n "$_wydeadline" ] && step_passed; then
            if [ "$1" = recheck ]; then _wywait=0; else _wyoptional=1; fi
        fi
        wait_tick "$_wywait" "$_wtlead" "$_wywork_end" "$_wyoptional"
        case $? in
            0) ;;
            2) _wyrc=0; return 0 ;;
            3) _wyrc=8; return 0 ;;
            *) fail "$_wtwhy" ;;
        esac
        step_budget || return 0
        if [ -n "$_wycutoff" ]; then
            # Wait at most a share of the remaining budget for the probe lock.
            _wylock=$(((_wyb+WARP_PROBE_TAIL)/5)); [ "$_wylock" -le 40 ] || _wylock=40
            [ "$_wylock" -le "$_wyb" ] || _wylock=$_wyb
            _wylock_retries=1
        fi
        step_probe
        [ ! -f "$W/decision" ] || fail "Проверка остановлена"
        [ "$_wyrc" = 8 ] || break
        # Only an unfinished transfer needs the previous candidate again.
        # Its trace stays in the verdict list even if the retry never starts.
        _wyskip=$(step_cursor)
        _wyresume=$(sed -n 's/^!retry //p' "$W/c$_wys/res")
        [ "$_wyresume" != "$_wyskip" ] || _wyskip=$((_wyskip-1))
        [ "$_wspeed" != true ] || awg_probe_tick_lead
    done
    [ "$_wyrc" != 0 ] || return 0
    if [ "$_wyrc:$_wyround:$_wys" = 7:measure:1 ] && [ ! -s "$W/v" ]; then return 0; fi
    case "$_wyrc" in
        4|9)
            if [ -n "$TRY_WARP_PHASE" ] && step_passed; then _wyhalt=1; return 0; fi ;;
        5|7|8|10)
            # Addresses that already passed are a result: finalists, a resumed round one, a borrowed port.
            [ -n "$TRY_WARP_PHASE" ] && step_passed && return 0 ;;
    esac
    # A quick fallback can survive other interruptions, but never restart a spent server-check wait.
    if [ "$_wyrc" = 10 ]; then _wsoon=1; fail "идёт проверка сервера — повторите через минуту"; fi
    [ "$_wspeed" != true ] && step_passed && return 0
    _wsoon=1
    case "$_wyrc" in
        8) fail "$TICK_BUSY" ;;
        7) _wymem=$(sed -n 's/^!memory //p' "$W/c$_wys/res" | head -n 1)
           fail "${_wymem:-не удалось зарезервировать память для проверки}" ;;
        4) fail "не поднялся пробный интерфейс AmneziaWG — проверьте его в «Компонентах»" ;;
        5) fail "сейчас идёт другая проба конфига — повторите через минуту" ;;
        *) fail "проба прервалась — повторите через минуту" ;;
    esac
}
# The verdicts so far: the first pass outside DME → 0 (chosen), else the first DME pass is the fallback; the line → _wyw.
best() {
    if [ -n "$_wyunconfirmed" ] && [ "$OP" = repick ]; then
        _wyw=$(awk -F"$TAB" -v ep="$_wep0" -v cur="$_wycur" '$4=="pass" && $1==ep && $2==cur { print; exit }' "$W/v")
        [ -z "$_wyw" ] || return 0
    fi
    _wyw=$(awk -F"$TAB" '$4 == "pass" && $5 != "DME" { print; exit }' "$W/v" 2>/dev/null)
    [ -n "$_wyw" ] && return 0
    _wyw=$(awk -F"$TAB" '$4 == "pass" { print; exit }' "$W/v" 2>/dev/null)
    [ -n "$_wcity" ] && [ -n "$_wyw" ]
}
rnd() { _wyr=$(head -c 2 /dev/urandom | b2h); echo $(( 0x${_wyr:-0} )); }
subnet_ips() {
    # A manual search never borrows the registered endpoint or another pool.
    # Rotate addresses before ports so a silent first address cannot consume the budget.
    _wycurrent=0
    _wybase=$(( $(rnd) % 254 ))
    _wyips=""
    case "$_wep0" in "$_wpool".*)
        _wyhost=${_wep0#"$_wpool".}
        case "$_wyhost" in ''|0*|*[!0-9]*|????*) ;; *) if [ "$_wyhost" -lt 255 ]; then _wyips=$_wep0; [ -z "$1" ] || _wycurrent=1; fi ;; esac ;;
    esac
    for _wyoffset in $WARP_SUBNET_OFFSETS; do
        _wyip="$_wpool.$(( (_wybase + _wyoffset) % 254 + 1 ))"
        case " $_wyips " in *" $_wyip "*) ;; *) _wyips="${_wyips:+$_wyips }$_wyip" ;; esac
    done
}
pick_subnet() {
    subnet_ips "$1"
    _wyfirst=${1:-${PORTS%% *}}
    _wykinds=$_wmk0
    if [ "$_wrot" = 1 ]; then
        for _wykind in quic dns stun; do [ "$_wykind" = "$_wmk0" ] || _wykinds="$_wykinds $_wykind"; done
        [ "$_wmku" != 1 ] || _wykinds="$_wykinds own"
    fi
    # Try a few addresses with each allowed masking before spending the remaining budget on ports.
    for _wyports in "$_wyfirst" "$PORTS"; do
        for _wykind in $_wykinds; do
            probe_time_left "$((_wyt0+PICK_BUDGET))" || return 0
            [ -z "$_wydeadline" ] || probe_time_left "$_wycutoff" || return 0
            step_new pool
            for _wp in $_wyports; do
                [ "$_wyports" != "$PORTS" ] || [ "$_wp" != "$_wyfirst" ] || continue
                for _wyip in $_wyips; do cand "$_wyip" "$_wp" "$_wykind"; done
            done
            if [ "$_wyports:$_wykind:$_wycurrent" = "$_wyfirst:$_wmk0:1" ]; then step_run current; else step_run; fi
            best && return 0
        done
    done
    return 0
}
# Draw the order and host together, once for all pools. Skip the original /24.
pool_ips() {
    set -- $WARP_POOLS
    head -c "$((4*$#))" /dev/urandom | hexdump -v -e '1/2 "%04x " 1/2 "%04x\n"' |
    for _wyl do
        read -r _wyorder _wyhost || break
        case "$_wep0" in "$_wyl".*) continue ;; esac
        echo "$_wyorder $_wyl.$((0x$_wyhost % 254 + 1))"
    done | sort | cut -d' ' -f2
}
# Compare distinct addresses, current first when eligible. Each gets the same masking.
pick_speed() {
    _wyanylanes=0; _wyhalt=
    _wyquick_budget=$PICK_BUDGET; _wyquick_stop=$STOP_ERE
    PICK_BUDGET=${ENODIA_WARP_BUDGET:-180}
    case "$PICK_BUDGET" in ''|*[!0-9]*) PICK_BUDGET=180 ;; esac
    [ "$PICK_BUDGET" -le 180 ] || PICK_BUDGET=180
    _wydeadline=$((_wyt0+PICK_BUDGET))
    step_new pool
    if [ -n "$_wpool" ]; then subnet_ips "$1"; else _wyips="$_wep0 $(pool_ips)"; fi
    # A cut current port must not disqualify an entire pool.
    _wyports="${1:+$1 }$PORTS"
    for _wyip in $_wyips; do
        [ -n "$_wyports" ] || _wyports=$PORTS
        _wyp=${_wyports%% *}; _wyports=${_wyports#"$_wyp"}; _wyports=${_wyports# }
        cand "$_wyip" "$_wyp" "$_wmk0"
    done
    STOP_ERE="$WARP_TRACE_ERE
^colo=[A-Z][A-Z][A-Z]$"
    TRY_WARP_PHASE=full; _wyround=measure; _wymsg="Измеряем скорость адресов"
    if [ -n "$1" ] && [ "${_wyips%% *}" = "$_wep0" ]; then step_run current; else step_run; fi
    if [ "$_wyrc" = 7 ] && [ ! -s "$W/v" ]; then
        _wspeed=false; TRY_WARP_PHASE=; _wyround=; _wymsg=; _wys=0
        _wylock=; _wylock_retries=
        PICK_BUDGET=$_wyquick_budget; STOP_ERE=$_wyquick_stop
        _wyunconfirmed=1; _wynote='Скорость не измерена'
        return 0
    fi
    # Retry an inconclusive trace or skipped preparation on the original port.
    if [ -z "$_wyhalt" ] && [ "$OP" = repick ] && awk -F"$TAB" -v ep="$_wep0" -v cur="$_wycur" '
        $1==ep && $2==cur && ($4=="hs" || $4=="skip") { found=1 } END { exit !found }' "$W/v"; then
        step_new pool; cand "$_wep0" "$_wycur" "$_wmk0"
        step_run recheck
        # No second verdict (another test, no memory, no time) proves nothing against the address in use.
        if [ -z "$_wyhalt" ] && probe_time_left "$_wycutoff" && ! awk -F"$TAB" -v s="$_wys" '$7==s { ok=1 } END { exit !ok }' "$W/v"; then
            _wsoon=1; fail "Не удалось перепроверить текущий адрес, он не изменён. Повторите через минуту."
        fi
    fi
    # A working WARP trace can lend its port even if it is in another city.
    _wyretry=$(awk -F"$TAB" '
        $4=="pass" || $4=="city" { answered[$1]=1; if (!port) port=$2; next }
        ($4=="none" || $4=="hs") && !seen[$1]++ { ip[++n]=$1; tried[n]=$2 }
        END { if (port) for (i=1;i<=n;i++) if (!answered[ip[i]] && tried[i]!=port) {
            if (!sent++) print port
            print ip[i]
        } }' "$W/v")
    _wyreserve=30   # Optional port retries leave time for the three confirmations.
    if [ -z "$_wyhalt" ] && [ "$_wyrc" != 8 ] && [ -n "$_wyretry" ] && probe_time_left "$((_wydeadline-_wyreserve))"; then
        set -- $_wyretry
        _wyp=$1; shift
        step_new pool
        for _wyagain do cand "$_wyagain" "$_wyp" "$_wmk0"; done
        step_run
    fi
    _wyreserve=0
    _wyfinal=$(awk -F"$TAB" -v ep="$_wep0" -v cur="$_wycur" '
        $4=="pass" {
            row[++n]=$1 FS $2 FS $3 FS $6 FS $8 FS $11
            score[n]=$8+0; remote[n]=$5!="DME"
            if ($1==ep && $2==cur) current=n
        }
        END {
            for (i=1;i<=n;i++) {
                if (i==current || !score[i]) continue
                if (!a || score[i]>score[a] || score[i]==score[a] && remote[i]>remote[a]) { b=a; a=i }
                else if (!b || score[i]>score[b] || score[i]==score[b] && remote[i]>remote[b]) b=i
            }
            if (a) print row[a]
            if (current) print row[current]
            if (b) print row[b]
        }' "$W/v")
    _wypassed=$(awk -F"$TAB" '$4=="pass" && !seen[$1]++ { n++ } END { print n+0 }' "$W/v")
    [ "$_wypassed" -ne 1 ] || _wyonly=1
    [ "$_wypassed" -gt 0 ] || fail "Нет подходящих адресов"
    if [ -z "$_wyhalt" ] && [ "$_wyrc" != 8 ] && [ -n "$_wyfinal" ]; then
        _wyround=repeat
        step_new pool
        while IFS="$TAB" read -r _wyip _wyp _wykind _wyfrom _wyfirst _wyfirstservice; do
            cand "$_wyip" "$_wyp" "$_wykind"
            _wysource=${_wyfrom%/*}/source.${_wyfrom##*/}
            [ ! -s "$_wysource" ] || cp "$_wysource" "$W/c$_wys/source.$_wyk"
            printf '%s %s\n' "$_wyfirst" "$_wyfirstservice" > "$W/c$_wys/first.$_wyk" || fail "нет места для работы"
        done <<EOF
$_wyfinal
EOF
        _wymsg="Повторно измеряем скорость"
        step_run
        _wypairs=$(awk -F"$TAB" '$10+0>0 { n++ } END { print n+0 }' "$W/v")
        [ "$_wypairs" -eq "$_wyk" ] || _wynote="Не все повторные замеры завершены"
    fi
    # Compare like with like at the inclusive 25% boundary (integer kbit/s).
    # If the current address answered without a pair, no gain was proven.
    _wyw=$(awk -F"$TAB" -v ep="$_wep0" -v cur="$_wycur" '
        $4=="pass" {
            if ($1==ep && $2==cur) current=$1
            if (!($1 in line) || $10+0>0) line[$1]=$0
            if ($10+0>0) {
                rate[$1]=$10+0; remote[$1]=$5!="DME"
                order[++n]=$1
            }
        }
        END {
            for (i=1;i<=n;i++) {
                ip=order[i]
                if (ip!=current && (best=="" || rate[ip]>rate[best] ||
                    rate[ip]==rate[best] && remote[ip]>remote[best])) best=ip
            }
            if (current!="" && (best=="" || !rate[current] ||
                4*int(rate[best]*1000+0.5)<5*int(rate[current]*1000+0.5))) {
                chosen=current
                if (rate[current] && rate[best]) other=rate[best]
            } else chosen=best
            if (chosen!="") print line[chosen] FS other
        }' "$W/v")
    [ "$_wyanylanes" != 1 ] || _wynote="Не хватило памяти для замера"
    if [ -z "$_wyw" ]; then
        _wyw=$(awk -F"$TAB" '$4=="pass" && ($8+0>score || (score && $8+0==score && dme && $5!="DME")) {
            line=$0; score=$8+0; dme=$5=="DME"
        } END { if (score) print line }' "$W/v")
        _wyunconfirmed=1
        if [ -n "$_wyw" ]; then _wynote='Скорость не подтверждена'
        else best || :; _wynote='Скорость не измерена'; fi
    fi
}
pick_auto() {
    # 1. the first server, its ports
    step_new port
    _wpl=$1; [ -n "$2" ] || for _wp in $PORTS; do [ "$_wp" = "$1" ] || _wpl="$_wpl $_wp"; done
    for _wp in $_wpl; do cand "$_wep0" "$_wp" "$_wmk0"; done
    step_run
    # the first server could not be asked at all (IPv6, a name that did not resolve): nothing is known — no other address or masking
    # is tried in its place, and nothing is changed (a name may resolve later — `soon`)
    if ! awk -F"$TAB" '$7 == 1 && $4 != "skip" { f = 1 } END { exit !f }' "$W/v"; then
        # an IPv4 server not asked: the config has no Address (main said «не поднялся пробный интерфейс» here) — not a name
        if printf '%s' "$_wep0" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; then _wsoon=1; fail "не поднялся пробный интерфейс AmneziaWG — проверьте его в «Компонентах»"; fi
        _wwhy=skip; case "$_wep0" in *:*) ;; *) _wsoon=1 ;; esac; return 0
    fi
    _wcut=$(awk -F"$TAB" '$7 == 1 && $4 != "pass" && $4 != "city" && $4 != "skip" { printf "%s%s", s, $2; s = "," }' "$W/v")
    if ! best && [ "$_wyo" = 0 ]; then
        # 2. no pass: the other maskings — on the ports that shook hands (the flow was cut), else on the first two (nothing shook
        #    hands, and that may be the masking dropped, not the address closed)
        if [ -z "$_wyw" ] && [ "$_wrot" = 1 ]; then
            _wy2p=$(awk -F"$TAB" '$7 == 1 && $4 == "hs" { print $2 }' "$W/v" | head -n 3 | tr '\n' ' ')
            [ -n "$_wy2p" ] || _wy2p=$(printf '%s\n' $_wpl | head -n 2 | tr '\n' ' ')
            step_new mask
            # …and the router's OLD masking last, for a config being moved off it: where everything new is cut and the old still
            # passes, «режет на всех портах» would be said of a config that carries (review s.173 r2)
            _wy2k="quic dns stun"; [ "$_wmku" = 1 ] && _wy2k="$_wy2k own"
            for _wyk2 in $_wy2k; do
                [ "$_wyk2" = "$_wmk0" ] && continue
                for _wp in $_wy2p; do cand "$_wep0" "$_wp" "$_wyk2"; done
            done
            step_run
        fi
        # 3. no pass outside Moscow: the other pools — on what passed; else with the masking that first shook hands, on its ports;
        #    else on the ports most ISPs leave open
        if ! best && [ "$_wswp" = 1 ]; then
            if [ -n "$_wyw" ]; then _wy3p=$(printf '%s' "$_wyw" | cut -f2); _wy3k=$(printf '%s' "$_wyw" | cut -f3)
            else
                _wy3k=$(awk -F"$TAB" '$4 == "hs" { print $3; exit }' "$W/v")
                if [ -n "$_wy3k" ]; then _wy3p=$(awk -F"$TAB" -v k="$_wy3k" '$4 == "hs" && $3 == k && !s[$2]++ { print $2 }' "$W/v" | head -n 2 | tr '\n' ' ')
                else _wy3p="891 500 2408"; _wy3k=$_wmk0; fi
            fi
            step_new pool
            for _wya3 in $(pool_ips); do
                for _wp in $_wy3p; do cand "$_wya3" "$_wp" "$_wy3k"; done
            done
            step_run
            best
        fi
    fi
}
pick() {
    _wport=""; _wcolo=""; _wcut=""; _wepn=""; _wmkn=""; _wi1n=""; _wwhy=""; _wyna=0; _wyw=""
    _wys=0; _wyq=""; _wyd=""; _wyo=0; [ -n "$2" ] && _wyo=1; _wycur=$1
    _wyt0=$(uptime_s); _wyleft=$PICK_SPARE; printf '' > "$W/v" || fail "нет места для работы"
    if [ "$_wspeed" = true ]; then pick_speed "$1"; fi
    if [ "$_wspeed" != true ]; then
        if [ -n "$_wpool" ]; then pick_subnet "$1"
        else pick_auto "$@"; [ "$_wwhy" != skip ] || return 0; fi
    fi
    if [ -n "$_wmode" ]; then
        wait_save_tick || fail "$_wtwhy"
        ( set -C; echo save > "$W/decision" ) 2>/dev/null || fail "Проверка остановлена"
        _wsaving=1
        say "Сохраняем результат"
    fi
    if [ -z "$_wyw" ]; then
        [ -z "$_wcity" ] || fail "Нет подходящих адресов"
        _wyna=$(awk -F"$TAB" '$4 != "skip" { print $1 }' "$W/v" | sort -u | grep -c '')
        if awk -F"$TAB" '$4 == "hs" { f = 1 } END { exit !f }' "$W/v"; then
            _wwhy=cut
            # the first server never shook hands — the cut happened elsewhere: the ports named are those that DID shake hands and were
            # cut (any server), not the first server's silent ones (review s.173 r3)
            awk -F"$TAB" '$7 == 1 && $4 == "hs" { f = 1 } END { exit !f }' "$W/v" ||
                _wcut=$(awk -F"$TAB" '$4 == "hs" && !s[$2]++ { printf "%s%s", c, $2; c = "," }' "$W/v")
        else _wwhy=closed; fi
        return 0
    fi
    IFS="$TAB" read -r _wepn _wport _wmkn _wyverdict _wcolo _wyf _wystep _wyone _wytwo _wrate _wyspeedservice _wother <<EOF
$_wyw
EOF
    [ "$_wrate" != - ] || _wrate=""
    [ "$_wcolo" != - ] || _wcolo=""
    mk_set "$_wmkn"; _wi1n=$_wym
    # What the record and the card call «cut»: the ports that did not pass BEFORE the chosen one on ITS server with ITS masking — the
    # first step's list put the port in use among «не прошли» once another masking or server was taken (review s.173 r1)
    _wcut=$(awk -F"$TAB" -v f="$_wyf" -v a="$_wepn" -v k="$_wmkn" -v port="$_wport" '
        ($6 "") == (f "") { exit }
        ($1 "") == (a "") && ($3 "") == (k "") && $2 != port && $4 != "pass" && $4 != "city" && $4 != "skip" && !seen[$2]++ {
            printf "%s%s", s, $2; s = ","
        }' "$W/v")
    cp "$_wyf" "$W/conf" || fail "не удалось записать конфиг"
}
# The pick's start for an EXISTING config (`target` read it): its own server — an address the person or an earlier pick found (a
# name the probe resolves), else the registration's — and its own masking first; the router's other maskings only when the one it
# has is not the person's (`custom` is a choice, not overridden), other addresses always.
pick_from_conf() {
    _wep0=$(cfg_ep "$_wsrc" | tr -cd 'A-Za-z0-9.:-'); [ -n "$_wep0" ] || _wep0=$_wep   # into JSON words: nothing to escape
    _wmk0=own; _wswp=1; _wrot=1; _wmku=0
    _wyc1=$(cfg_val "$_wsrc" I1 | mask_norm)
    case "$_wi" in
        custom) _wrot=0 ;;
        gen) ;;
        # no record: an I1 of none of the router's forms is the person's own (warpscout's file — §29's own workaround), not rotated
        *) [ -z "$_wyc1" ] || is_gen_i1 "$_wyc1" || _wrot=0 ;;
    esac
    # THE ROUTER'S OLD MASKING (≤ 1.3.4) is what the ISP cut (§29.1), and a port that still passes with it today flips within minutes
    # (§29.2) — the pick starts with the current one, so every config made before gets it on its next pick (review s.173 r1)
    [ "$_wrot" = 1 ] && [ "$_wyc1" = "$I1_OLD" ] && { _wmk0=quic; _wmku=1; }
    # Legacy WARP configs with Jc < WARP_JC_MIN (or absent) are lifted during probe and commit so they survive the 1..7 pkt filter.
    _wjc=""; jc_low "$_wsrc" && _wjc=$WARP_JC_MIN
    return 0
}
same_conf() { [ "$_wport" = "$_wcur" ] && [ "$_wepn" = "$_wep0" ] && [ "$_wmkn" = own ] && [ -z "$_wjc" ]; }   # the pick kept the config as it is
moved_msg() {   # what the pick changed in config $_wnm, in words
    if [ -n "$_wpool" ] && [ "$_wepn" != "$_wep0" ]; then
        printf '«%s»: выбран адрес %s:%s' "$_wnm" "$_wepn" "$_wport"
    elif [ "$_wepn" != "$_wep0" ]; then
        if awk -F"$TAB" -v a="$_wep0" '($1 "") == (a "") && $4 == "pass" { f = 1 } END { exit !f }' "$W/v" 2>/dev/null; then
            printf '«%s»: прежний адрес шёл через московский узел Cloudflare — теперь %s:%s' "$_wnm" "$_wepn" "$_wport"
        else printf '«%s»: адрес %s не подошёл — теперь %s:%s' "$_wnm" "$_wep0" "$_wepn" "$_wport"; fi   # silent or cut — both happen
    elif [ "$_wmku" = 1 ] && [ "$_wmkn" = quic ]; then printf '«%s»: прежняя маскировка роутера заменена новой (QUIC), порт %s' "$_wnm" "$_wport"
    elif [ "$_wmkn" != own ]; then printf '«%s»: маскировку провайдер режет — роутер собрал новую (%s), порт %s' "$_wnm" "$(mk_word "$_wmkn")" "$_wport"
    elif [ "$_wport" = "$_wcur" ] && [ -n "$_wjc" ]; then printf '«%s»: обновлён параметр маскировки (Jc = %s), порт %s' "$_wnm" "$_wjc" "$_wport"
    elif awk -F"$TAB" -v a="$_wep0" -v p="$_wcur" '($1 "") == (a "") && ($2 "") == (p "") && $4 == "pass" { f = 1 } END { exit !f }' "$W/v" 2>/dev/null; then
        printf '«%s»: порт %s шёл через московский узел Cloudflare — теперь %s' "$_wnm" "$_wcur" "$_wport"
    else printf '«%s»: порт %s провайдер режет — теперь %s' "$_wnm" "$_wcur" "$_wport"; fi
}
# A server that could not be asked: an IPv6 literal (the probe and its rules are IPv4) — or a name that did not resolve, which a
# later try may cure; «нужен адрес IPv4» told the person to change a config that only waited for DNS (review s.173 r2).
skip_why() {
    case "$_wep0" in
        *:*) printf 'роутер не смог спросить сервер конфига (%s): нужен адрес IPv4' "$_wep0" ;;
        *)   printf 'роутер не смог спросить сервер конфига (%s): его имя не разрешилось, повторите позже' "$_wep0" ;;
    esac
}
# The refusal's reason in words: get/device/reget say «Cloudflare выдал WARP, но …» (`why_get`), the others name WARP (`why_own`).
why_get() {
    case "$_wwhy" in
        skip)   skip_why ;;
        closed) printf 'провайдер не пропускает к нему ни одного пакета (проверено адресов: %s)' "$_wyna" ;;
        *)      printf 'провайдер режет его на всех портах (%s)' "$(printf '%s' "$_wcut" | sed 's/,/, /g')" ;;
    esac
}
why_own() {
    case "$_wwhy" in
        skip)   skip_why ;;
        closed) printf 'провайдер не пропускает к WARP ни одного пакета (проверено адресов: %s)' "$_wyna" ;;
        *)      printf 'провайдер режет WARP на всех портах (%s)' "$(printf '%s' "$_wcut" | sed 's/,/, /g')" ;;
    esac
}
# The first free name: WARP, WARP-2 … WARP-13 (an exit takes the same one). On a filesystem without letter case `warp.conf` is
# the same file — `ls | grep -i`, not `-e`.
# A NAME IS TAKEN BY A FILE — OR BY WHOEVER STILL NAMES IT WITHOUT ONE (`name_held`): an exit whose config was deleted from under
# it (the registry keeps the name, `del_server` lets a config without riders go), the main channel's server and its «home». A
# fresh WARP.conf under such a name is «held» the moment it is written — the exit's line then reads the NEW key, and `slots.sh
# add` refused «ключ занят» AFTER the config, its record and its registration existed; every next click left one more (review
# s.123, round 3 — the same «refusal after the config is written» get_room was made against).
# THE READER TAKES THE WHOLE INPUT (`>/dev/null`, not `-q`): under uhttpd's CGI SIGPIPE is IGNORED, so a reader that leaves at the
# first match does not kill the writers — they fail with EPIPE and SAY so. «tr: short write», «sh: write error: Broken pipe» stood
# in the toast of a refusal, in front of its words (hardware walk 12.10.2026; in a stand's world the writer just dies in silence).
name_held() {   # $1 = a config name → 0 when somebody names it
    { [ -f "$ENODIA_DIR/slots.sh" ] && sh "$ENODIA_DIR/slots.sh" configs awg 2>/dev/null
      head -n 1 "$ENODIA_STATE/.active" 2>/dev/null; echo
      head -n 1 "$ENODIA_STATE/.failover-home" 2>/dev/null; echo
    } | tr -d '\r' | grep -Fxi "$1" >/dev/null
}
next_name() {
    for _wnn in "" 2 3 4 5 6 7 8 9 10 11 12 13; do
        _wcand="$NAME${_wnn:+-$_wnn}"
        ls -1 "$ENODIA_STATE/configs" 2>/dev/null | grep -Fxi "$_wcand.conf" >/dev/null && continue
        name_held "$_wcand" && continue
        printf '%s' "$_wcand"; return 0
    done
    return 1
}
# The config to work on ($1) → _wsrc, _wnm, _wcur (its port), _wold (its record), _wopub. A refusal — code 1 and its words in _wtm:
# the front verb prints them, the background work puts them into the status.
target() {
    _wnm=""
    line_fits "$1" '^[A-Za-z0-9_.-]+$' || { _wtm="недопустимое имя конфига"; return 1; }
    _wnm=$1
    [ -f "$ENODIA_STATE/configs/$1.conf" ] || { _wtm="нет конфига «$1»"; return 1; }
    is_warp "$1" || { _wtm="конфиг «$1» — не WARP"; return 1; }
    # The config of the MAIN channel: its carrier is not an exit, and rewriting the text under it would leave the tunnel on the old
    # one until the next switch — a refusal in words instead (WARP does not change the country: as the main server it is rare).
    # Held by the main channel whatever carries NOW: with another transport in front the config is still the AmneziaWG server —
    # its working copies and a warm awg0 keep the old text, and after a re-get the next return to AmneziaWG would sit on a
    # registration that was given back (review s.121). The same answer road.sh and the key registry give.
    if [ "$(cat "$ENODIA_STATE/.active" 2>/dev/null | tr -d ' \r\n')" = "$1" ]; then
        if [ "$OP" != plus ]; then
            _wtm="«$1» выбран сервером AmneziaWG для основного канала — сперва выберите там другой"; return 1
        fi
    fi
    _wsrc="$ENODIA_STATE/configs/$1.conf"
    _wrev=$(md5sum < "$_wsrc" 2>/dev/null) || { _wtm="не удалось прочитать конфиг «$1»"; return 1; }
    if [ "$2" = snapshot ]; then
        # Probe and rebuild from the same revision even if the server is replaced
        # during registration. conf_apply rechecks the live file under lock.
        _wlive=$_wsrc; _wsrc="$W/original"
        cp "$_wlive" "$W/original" && [ "$(md5sum < "$_wsrc")" = "$_wrev" ] ||
            { _wtm="конфиг «$_wnm» изменён или выбран, пока шла работа — ничего не записано"; return 1; }
    fi
    _wcur=$(cfg_port "$_wsrc"); _wopub=$(cfg_pub "$_wsrc"); reg_read "$_wopub" "$_wsrc"
    [ -n "$_wcur" ] || { _wtm="в конфиге «$1» нет порта сервера"; return 1; }
    return 0
}
# The delete owner holds the switch lock through unlink and registration pruning.
# Stage before taking it and keep it through the revision check, publish and record.
warp_switch_hold() {
    _wcwait=5
    if [ -n "$_wydeadline" ] && [ -z "$_wsaved" ]; then
        if probe_time_left "$_wydeadline"; then
            _wcwait=$((_ptleft-1))
            [ "$_wcwait" -le 5 ] || _wcwait=5
        else
            [ -n "$_wyw" ] || return 1
            _wcwait=0
        fi
    fi
    switch_hold "$WARP_SWITCH_LOCK" "$_wcwait" 0
}
warp_cfg_hold() {
    wait_save_tick || { echo "$_wtwhy"; return 1; }
    command -v switch_hold >/dev/null 2>&1 || { echo 'идёт смена транспорта или сервера — повторите'; return 1; }
    if ! warp_switch_hold; then
        # A tick can also win the race between the decision and the switch lock.
        if [ -n "$_wmode" ] && wd_tick_alive; then
            wait_save_tick || { echo "$_wtwhy"; return 1; }
            warp_switch_hold || { echo 'идёт смена транспорта или сервера — повторите'; return 1; }
        else echo 'идёт смена транспорта или сервера — повторите'; return 1; fi
    fi
}
warp_cfg_mutate() (
    warp_cfg_hold || return 1
    trap 'rm -f "$WARP_SWITCH_LOCK"' EXIT
    trap 'exit 1' HUP INT TERM PIPE
    sh "$ENODIA_DIR/transport.sh" select-recover || return 1
    "$@"
)
conf_apply() {
    _wc_stage=$1; shift
    [ -f "$_wsrc" ] || { echo "конфиг «$_wnm» удалён, пока шла работа — ничего не записано"; exit 1; }
    _wc_active=$(cat "$ENODIA_STATE/.active" 2>/dev/null | tr -d ' \r\n')
    [ "$(md5sum < "$_wsrc" 2>/dev/null)" = "$_wrev" ] &&
        { [ "$OP" = plus ] || [ "$_wc_active" != "$_wnm" ]; } ||
        { echo "конфиг «$_wnm» изменён или выбран, пока шла работа — ничего не записано"; exit 1; }
    if [ -n "$_wc_stage" ]; then
        _wc_edit=select-edit; [ "$_wtrial" != 1 ] || _wc_edit=select-warp
        [ "$OP:$_wc_active" != "plus:$_wnm" ] || _wc_edit=select-warp-main
        _wc_msg=$(_wrstage=$_wc_stage _wredit=$_wc_edit; reg_put "$@"); _wc_status=$?
        [ "$OP" != plus ] || return "$_wc_status"
        [ "$_wc_status" = 0 ] || { echo "${_wc_msg:-не удалось записать конфиг (место на разделе?)}"; exit 1; }
        # A live exit can report a different city from the disposable probe.
        [ -n "$_wc_msg" ] || return 0
        [ "$_wc_msg" != "$8" ] || { printf '%s' "$_wc_msg"; return 0; }
    elif [ "$_wtrial" = 1 ] && [ -n "$_wmode" ]; then
        _wc_msg=$(reup_exits "$_wnm" check) || { echo "$_wc_msg"; exit 1; }
        [ "$OP" != get ] || [ "$_wc_msg" != "$_wcolo" ] || return 0
    fi
    if [ -n "$_wc_msg" ]; then
        set -- "$1" "$2" "$3" "$4" "$5" "$6" "$7" "$_wc_msg" "$9" "${10}"
    fi
    if ! reg_put "$@"; then
        # A staged profile is already accepted. Only the live city is missing.
        [ -z "$_wc_stage" ] || { printf '%s' "$_wc_msg"; exit 3; }
        echo 'Не удалось обновить данные WARP. Освободите место и повторите проверку.'; exit 1
    fi
    printf '%s' "$_wc_msg"
}
# The journal copies and compares its private B member. Use the verified
# work file directly so no second key copy is left on flash by a killed worker.
conf_write() { conf_result "$W/new" "$@"; }
conf_record() { conf_result '' "$@"; }
save_failed() {
    # Acceptance can outlive the caller's reply. Never revoke a published key.
    [ -z "$_wgid" ] || ! cmp -s "$W/records" "$REG" || owned
    fail "$1"
}
conf_result() {
    _wc_err=$(warp_cfg_mutate conf_apply "$@"); _wc_rc=$?
    if [ "$_wc_rc" = 3 ]; then
        _wsaved=1; _wactual=$_wc_err
        fail "Адрес обновлён, но сохранить город не удалось. Освободите место и повторите проверку."
    fi
    case "$_wc_err" in [A-Z][A-Z][A-Z])
        _wactual=$_wc_err; _wcolo=$_wactual
        [ -z "$_wcity" ] || [ "$_wactual" = "$_wcity" ] ||
            fail "Выход отвечает из $_wactual вместо $_wcity. Если дорога идёт через другую страну, нужный город может быть недоступен." ;;
    esac
    [ "$_wc_rc" = 0 ] || save_failed "$_wc_err"
}
# Verify the complete candidate before staging it (same short-write risk as reg_commit).
conf_new() {
    _wcnt=$(conf_as "$@") && [ -n "$_wcnt" ] && ( umask 077; lbl_commit "$W/new" "$_wcnt" ) || fail "не удалось записать конфиг"
}
# A failed config write must leave the saved masking and registration intact.
conf_save() {
    conf_write "$@"
    say "перезапускаю выход"
    reup_exits "$_wnm"
}
# The work directory holds the private key and Cloudflare's answer with the token. One job at a time ⇒ any OTHER work directory
# (and a masking copy whose job never started) is a killed job's leftover: nobody else would ever remove it.
reap_work() {
    [ -n "$WORK_PREFIX" ] || return 1
    _wreturns=""
    for _wdead in "$WORK_PREFIX"*; do
        [ -d "$_wdead" ] && [ ! -L "$_wdead" ] || continue
        probe_reap
        [ -f "$_wdead/unclaimed" ] && [ ! -L "$_wdead/unclaimed" ] &&
            [ "$(stat -c '%u:%a' "$_wdead" 2>/dev/null)" = "$(id -u):700" ] || continue
        _wreturns="${_wreturns:+$_wreturns$NL}$(cat "$_wdead/unclaimed" 2>/dev/null)"
    done
    rm -rf "$WORK_PREFIX"* /tmp/enodia-warp-mask.* /tmp/enodia-warp-del.* "$HOLDF" 2>/dev/null
    [ -z "$_wreturns" ] || give_bg "$_wreturns"
}
cmd_reap() {
    lbl_lock_take "$STARTL" 'warp\.sh' || return 1
    if ! busy; then
        reap_work
        rm -f "$PIDF" "$STARTF"
    fi
    lbl_lock_drop "$STARTL"
}
work_dir() {
    W=$WORK_PREFIX$$
    _wjst=""; if command -v proc_start_id >/dev/null 2>&1; then _wjst=$(proc_start_id "$$"); fi
    reap_work
    ( umask 077; mkdir "$W" ) || fail "нет места для работы"
    trap 'rm -rf "$W" "$PIDF"' EXIT
    trap 'exit 1' INT TERM HUP PIPE
    if [ "$OP" = plus ] || [ -n "$_wmode" ]; then
        TRY_CANCEL="$W/decision"; export TRY_CANCEL
        printf '%s\n' "$JOB" > "$W/job" || fail "нет места для работы"
    fi
}

# ---- the verbs -----------------------------------------------------------------------------------------------------------------
# IS A WARP JOB RUNNING — two witnesses: the job's own pidfile (start-stop-daemon's child writes it) and the START mark, the pid
# of the front verb that is launching one right now (without it a status asked between «начинаю» and the pidfile saw «running»
# with no live job). A pid counts only with OUR script in its argv: a pidfile left by a kill names a stranger once the number is
# reused, and every verb then answered «уже идёт» for as long as that stranger lived.
job_alive() { probe_job_alive "$1" 'warp\.sh'; }
busy() { job_alive "$PIDF" || job_alive "$STARTF"; }
# Serialize the liveness check and creation so simultaneous launches cannot erase each other's marks.
take_start() {
    probe_job_take "$STARTL" "$STARTF" "$PIDF" 'warp\.sh' "$ENODIA_DIR/warp.sh" busy
}
BUSY_MSG="[warp] другая работа с WARP уже идёт — дождитесь её"
# Start the foreground verb $1 with its arguments in the background; $OP and $_wnm name the work in the first status line. The
# start mark is held until the job's own pidfile names it: `-b` forks twice and the child writes the pidfile later.
start() {
    say "начинаю"
    probe_job_start "$PIDF" 'warp\.sh' "$ENODIA_DIR/warp.sh" "$@"
}
need_awg() { [ -x "$ENODIA_BIN/awg" ] || { echo "[warp] нет AmneziaWG — поставьте его в «Компонентах»"; return 1; }; }

# Check capacity before registering. Preserve the request even if capacity
# changes between the front verb and its detached worker.
get_room() {
    [ "$_wuse" != main ] || return 0
    case "$1" in *[!A-Za-z0-9_.-]*) _wtm="недопустимое имя конфига"; return 1 ;; esac
    _wrider=$1
    if [ -n "$1" ] && [ ! -f "$ENODIA_STATE/configs/$1.conf" ]; then _wtm="нет конфига «$1»"; return 1; fi
    _wgr=$(sh "$ENODIA_DIR/slots.sh" free 2>/dev/null | tail -n 1)
    case "$_wgr" in '[slots] '*) _wtm=${_wgr#\[slots\] }; return 1 ;; esac
    if [ -n "$1" ] && [ -f "$ENODIA_DIR/road.sh" ]; then
        _wgr=$(sh "$ENODIA_DIR/road.sh" serves awg "$1" 2>/dev/null | grep -xE '([2-9]|1[0-3])' | head -n 1)
        [ -z "$_wgr" ] || { _wtm="«$1» сам служит дорогой (выход №$_wgr) — дорога бывает только в один шаг"; return 1; }
    fi
    return 0
}
warp_rider_dns() {
    # Refuse before registration, then recheck under the switch lease
    # before saving a profile after a potentially long endpoint search.
    [ -n "$1" ] && [ -f "$ENODIA_DIR/road.sh" ] || return 0
    [ -s "$ENODIA_STATE/.dns-fwd" ] || [ -s "$ENODIA_STATE/.doh-exit" ] || [ -s /tmp/.enodia-dns-fwd.ports ] || return 0
    sh "$ENODIA_DIR/road.sh" dns-check "awg/$1"
}
warp_rider_expect() {   # rider, optional observed digest
    [ -z "${2:-}" ] || lbl_cfg_matches "$ENODIA_STATE/configs/$1.conf" "$2" ||
        { echo 'Конфиг изменился. Обновите список серверов.'; return 1; }
}
cmd_get() {
    get_room "$1" || { echo "[warp] $_wtm"; return 1; }
    warp_rider_dns "$1" || return 1
    _werr=$(warp_rider_expect "$1" "${2:-}") || { echo "[warp] $_werr"; return 1; }
    _wnm=$(next_name) || { echo "[warp] имена WARP … WARP-13 заняты — удалите ненужный конфиг"; return 1; }
    need_awg || return 1
    take_start || { echo "$BUSY_MSG"; return 1; }
    if [ -n "$_wpool" ]; then start run-subnet "$1" "${2:-}" "$_wpool"; else start run "$1" "${2:-}"; fi
    echo "[warp] получаю WARP — обычно до 30 секунд"
}
conf_create() (   # rider, observed digest; called under switch admission
    _wlease=0; _wtmp=''
    trap '[ -z "$_wtmp" ] || rm -f "$_wtmp"; [ "$_wlease" != 1 ] || cfg_row_unlock "$$" >/dev/null 2>&1' EXIT
    trap 'exit 1' HUP INT TERM PIPE
    if [ -n "${2:-}" ]; then
        # A subscription can replace the rider without taking the switch lock.
        cfg_row_edit_lock "$$" >/dev/null 2>&1 ||
            { echo 'идёт обновление подписок — повторите через минуту'; return 1; }
        _wlease=1
        warp_rider_expect "$1" "$2" || return 1
    fi
    [ -z "$1" ] || warp_rider_dns "$1" || return 1
    if [ -e "$ENODIA_STATE/configs/$_wnm.conf" ]; then
        _wnm=$(next_name) || { echo 'имена WARP … WARP-13 заняты — удалите ненужный конфиг'; return 1; }
    fi
    [ -d "$ENODIA_STATE/configs" ] || mkdir -p "$ENODIA_STATE/configs" || { echo 'нет каталога конфигов'; return 1; }
    _wrstage=$W/conf _wredit=select-edit; reg_put "$_wpub" 1 "$_wrid" "$_wtok" "$_wat" "$_wport" "$_wcut" "$_wcolo" gen "$_wat" ||
        { echo 'не удалось записать конфиг (место на разделе?)'; return 1; }
    printf '%s\n' "$_wnm"
)
warp_road_set() {   # rider, exit, observed digest
    if [ -n "${3:-}" ]; then warp_cfg_mutate sh "$ENODIA_DIR/road.sh" set awg "$1" "$2" "$3"
    else sh "$ENODIA_DIR/road.sh" set awg "$1" "$2"; fi
}
cmd_run() {   # $1 = rider (optional), $2 = observed digest
    get_room "$1" || fail "$_wtm"
    _werr=$(warp_rider_dns "$1") || fail "$_werr"
    _wnm=$(next_name) || fail "имена WARP … WARP-13 заняты — удалите ненужный конфиг"
    work_dir
    reg_new
    _wep0=$_wep; _wmk0=quic; _wrot=1; _wswp=1
    MK=wconf; pick ""
    [ -n "$_wport" ] || { [ -z "$_wpool" ] || fail "ни один из проверенных адресов подсети не прошёл — конфиг не сохранён"; fail "Cloudflare выдал WARP, но $(why_get) — конфиг не сохранён"; }
    say "сохраняю конфиг (порт $_wport)"
    rm -f "$W/unclaimed" || fail "нет места для работы"
    _wat=$(now_s)
    _wcreated=$(warp_cfg_mutate conf_create "$1" "${2:-}") || save_failed "$_wcreated"
    _wnm=$_wcreated; _wsaved=1
    owned
    if [ "$_wuse" = main ]; then
        put "{\"state\":\"done\",\"op\":\"get\",\"ep\":\"$_wepn\",\"name\":\"$_wnm\",\"port\":\"$_wport\",\"colo\":\"$_wcolo\",\"msg\":\"Сервер сохранён без выхода\"}"
        exit 0
    fi
    say "создаю выход"
    _wso=$(sh "$ENODIA_DIR/slots.sh" add "$_wnm" awg "$_wnm" main 2>&1)
    _wid=$(printf '%s\n' "$_wso" | sed -En 's/.*выход №(([2-9]|1[0-3])) .*создан.*/\1/p' | tail -n 1)
    # The tail is ANOTHER owner's refusal, WHOLE (slots.sh's «тот же ключ» is 363 bytes, road.sh's «тот же сервер» 213): cut
    # at 160 it arrived broken mid-word and matched no translation rule of the panel (review s.123, round 4).
    [ -n "$_wid" ] || fail "конфиг «$_wnm» сохранён, а выход не создался: $(printf '%s' "$_wso" | tail -n 1 | sed 's/^\[slots\] //' | tr -d '"\\' | jtxt 600)"
    if [ -n "$_wmode" ] && slot_admitted "$_wid" awg; then
        _wsrc="$ENODIA_STATE/configs/$_wnm.conf"; _wrev=$(md5sum < "$W/conf"); _wtrial=1
        conf_record "$_wpub" 1 "$_wrid" "$_wtok" "$_wat" "$_wport" "$_wcut" "$_wcolo" gen "$_wat"
    fi
    if [ -n "$1" ]; then
        say "прокладываю дорогу для $1"
        _wro=$(warp_road_set "$1" "$_wid" "${2:-}" 2>&1) \
            || fail "WARP получен (выход №$_wid), а дорога не встала: $(printf '%s' "$_wro" | tail -n 1 | sed 's/^\[road\] //' | tr -d '"\\' | jtxt 600)"
    fi
    _wresult="WARP получен: выход №$_wid${1:+, $1 едет через него}"
    [ -z "$_wmode" ] || _wresult="Сервер и выход созданы"
    put "{\"state\":\"done\",\"op\":\"get\",\"ep\":\"$_wepn\",\"name\":\"$_wnm\",\"exit\":\"$_wid\",\"port\":\"$_wport\",\"colo\":\"$_wcolo\",\"msg\":\"$_wresult\"}"
    exit 0
}

# A live server is probed under a throwaway registration.
cmd_repick() { target "$1" || { echo "[warp] $_wtm"; return 1; }; need_awg || return 1
    take_start || { echo "$BUSY_MSG"; return 1; }
    OP=repick
    if [ "$2" = own ]; then start run-repick-own "$1"; elif [ -n "$_wpool" ]; then start run-repick-subnet "$1" "$_wpool"; else start run-repick "$1"; fi
    echo "[warp] подбираю порт — до трёх минут"; }
# A silent WARP road may be the only way to register a throwaway key. The
# watchdog can instead hold its exits down and try the saved key. All raises
# check the live hold. The EXIT trap brings back even a failed pick once.
own_back() {
    [ "$_wodn" = 1 ] || return 0
    _wodn=0; rm -f "$HOLDF"; _wrf=""
    for _wx in $(exits_of "$_wnm"); do
        slot_admitted "$_wx" awg || continue
        sh "$ENODIA_DIR/transport.sh" slot-up "$_wx" >/dev/null 2>&1 || _wrf="$_wrf${_wrf:+, }№$_wx"
    done
}
cmd_run_repick_own() {
    OP=repick; target "$1" || fail "$_wtm"
    work_dir
    trap 'own_back; rm -rf "$W" "$PIDF"' EXIT
    say "снимаю выход на время подбора — он всё равно не везёт"
    ( umask 077; set -C; printf '%s\n' "$_wnm" > "$HOLDF" ) 2>/dev/null || { _wsoon=1; fail "$BUSY_MSG"; }
    _wodn=1
    _wo_exits=$(exits_of "$_wnm") || { _wsoon=1; fail 'Не удалось прочитать список выходов WARP. Повторите подбор.'; }
    for _wx in $_wo_exits; do
        sh "$ENODIA_DIR/transport.sh" slot-down "$_wx" judged awg "$_wnm" >/dev/null 2>&1 ||
            { _wsoon=1; fail 'Выход WARP изменился или ещё работает. Повторите подбор.'; }
    done
    pick_from_conf
    MK=oconf; pick "$_wcur"
    # nothing passes: the exits first (who did not come up is named in the refusal), then the refusal
    [ -n "$_wport" ] || { own_back; fail "$(why_own) — конфиг не изменён$(reup_note)"; }
    repick_save
}
# Both keys publish under the same revision check. Only a fresh measurement
# replaces the time and rate when the selected profile stayed the same.
repick_save() {
    [ "$_wmkn" = own ] || _wi=gen
    set -- "$_wopub" "${_wo:-0}" "$_woldid" "$_woldtok" "$_wat" \
        "$_wport" "$_wcut" "$_wcolo" "${_wi:--}" "$(now_s)"
    if same_conf; then
        _wsrc=${_wlive:-$_wsrc}
        if [ -z "$_wrate" ] && [ -n "$_wmbps" ]; then
            _wrate=$_wmbps; set -- "$1" "$2" "$3" "$4" "$5" "$6" "$7" "$8" "$9" "$_wpat"
        fi
        conf_record "$@"
        own_back
        if [ -n "$_wother" ]; then _wresult="Ваш адрес такой же быстрый ($_wrate против $_wother Мбит/с). Ничего не изменили"
        elif [ -n "$_wmode" ]; then _wresult="Оставили прежний адрес"; else _wresult="порт $_wport по-прежнему проходит — конфиг «$_wnm» не менялся"; fi
    else
        conf_new "$_wsrc" "" "" "$_wepn:$_wport" "$_wi1n" "$_wjc"
        _wsrc=${_wlive:-$_wsrc}
        conf_write "$@"
        [ "$_wodn" != 1 ] || own_restart
        if [ -n "$_wmode" ]; then _wresult="Адрес обновлён"; else _wresult=$(moved_msg); fi
    fi
    _wsaved=1
    [ -z "$_wrf" ] || _wresult="$_wresult$(reup_note)"
    put "{\"state\":\"done\",\"op\":\"repick\",\"ep\":\"$_wepn\",\"name\":\"$_wnm\",\"port\":\"$_wport\",\"colo\":\"$_wcolo\",\"msg\":\"$_wresult\"}"
    exit 0
}
own_restart() {
    say "перезапускаю выход"
    # A carrier raised just before the hold would keep the old port on a warm up.
    for _wx in $(exits_of "$_wnm"); do
        _wxi=$(sh "$ENODIA_DIR/transport.sh" slot-iface "$_wx" 2>/dev/null | head -n 1 | tr -d ' \t\r')
        [ -n "$_wxi" ] && [ -e "/sys/class/net/$_wxi" ] || continue
        sh "$ENODIA_DIR/transport.sh" slot-down "$_wx" judged awg "$_wnm" >/dev/null 2>&1 ||
            [ "$?" = 9 ] || fail 'Адрес сохранён, но не удалось перезапустить выход WARP.'
    done
    own_back
}
# Does an own-key pick keep the exits of config $1 down right now → 0. The answer of a LIVE job only: the name it wrote and its
# own pid alive — a job killed in the middle left the name behind and holds nothing (the watchdog's return probe takes over).
cmd_holds() {
    [ -n "$1" ] && [ -f "$HOLDF" ] || return 1
    [ "$(head -n 1 "$HOLDF" 2>/dev/null | tr -d '\r\n')" = "$1" ] || return 1
    job_alive "$PIDF"
}
# The config a job is working on right now (its name, code 0) — or nothing, code 1. The watchdog asks it once per sweep, before
# it judges that config's exits.
cmd_running() {
    busy || return 1
    _wrn=$(sed -n 's/.*"name":"\([^"]*\)".*/\1/p' "$ST" 2>/dev/null | head -n 1)
    [ -n "$_wrn" ] || return 1
    printf '%s\n' "$_wrn"
}
cmd_run_repick() {
    OP=repick; work_dir
    target "$1" snapshot || fail "$_wtm"
    reg_new; _wi1=""
    pick_from_conf
    MK=xconf; pick "$_wcur"
    give_back
    [ -n "$_wport" ] || { [ -z "$_wpool" ] || fail "ни один из проверенных адресов подсети не прошёл — конфиг не изменён"; fail "$(why_own) — конфиг не изменён"; }
    _wtrial=1
    repick_save
}

# «Получить заново»: a new registration into the SAME config — the key was shared by mistake, the config came from a bot, Cloudflare
# dropped the registration. The exit on it and the roads through it stay. The text is the router's own (key, address, server and
# port of the new registration, its measured Jc/S/H) with ONE thing kept from the old one: a masking the router did not build —
# the record says `custom`, or there is no record and the config came with an I1 (an uploaded config: «no record» is not «the
# router's masking»). The old registration is given back — unless another config still holds its key.
cmd_reget() { target "$1" || { echo "[warp] $_wtm"; return 1; }; need_awg || return 1
    take_start || { echo "$BUSY_MSG"; return 1; }
    OP=reget; start run-reget "$1"; echo "[warp] получаю WARP заново — обычно до 30 секунд"; }

plus_result() {
    if [ "$_wlp_started" = 1 ]; then
        _wlp_jobstate=error; [ "$1" != true ] || _wlp_jobstate=done
        put "{\"state\":\"$_wlp_jobstate\",\"op\":\"plus\",\"name\":\"$_wnm\",\"msg\":\"$2\"}"
    fi
    if [ "${ENODIA_WARP_JSON:-0}" = 1 ]; then
        printf '{"ok":%s,"msg":"%s","plus":"%s"%s%s}\n' "$1" "$2" "${_wlp_state:-unknown}" \
            "${3:+,\"bytes_left\":\"$3\"}" "${4:+,\"outcome\":\"$4\"}"
    else
        printf '[warp] %s' "$2"
        [ -z "$3" ] || printf ' Остаток: %s байт.' "$3"
        printf '\n'
    fi
    [ "$1" = true ]
}
plus_error() { plus_result false "$1" '' "$2"; exit 1; }
plus_recovery_required() {
    plus_error 'Восстановление конфигурации WARP не завершено. Проверьте состояние VPN.' recovery_required
}
# Never use jsonfilter -s here: Cloudflare can return the licence in any of these replies.
plus_field() { printf '%s' "$_wlp_reply" | jsonfilter -e "$1" 2>/dev/null; }
plus_readable() {
    [ "$_wrc:$_wc" = 0:200 ] || return 1
    printf '%s' "$_wlp_reply" | jsonfilter -t '@' 2>/dev/null | grep -qx object
}
plus_plan() {
    case "$(plus_field '@.account_type'):$(plus_field '@.warp_plus')" in
        free:false|free:) _wlp_state=free ;;
        unlimited:true|unlimited:|plus_unlimited:true|plus_unlimited:) _wlp_state=plus ;;
        plus:*|limited:*|*:true|unlimited:false|plus_unlimited:false) _wlp_state=limited ;;
        *) return 1 ;;
    esac
}
plus_ipv4() { line_fits "$1" '^(([0-9]|[1-9][0-9]|1[0-9][0-9]|2[0-4][0-9]|25[0-5])\.){3}([0-9]|[1-9][0-9]|1[0-9][0-9]|2[0-4][0-9]|25[0-5])$'; }
plus_ipv6() {
    line_fits "$1" '^[0-9a-fA-F:]{2,39}$' &&
        printf '%s\n' "$1" | awk '
        /:::/ { exit 1 }
        { n=split($0,a,"::"); if (n>2) exit 1
          for(i=1;i<=n;i++) {
              if (a[i]=="") continue
              m=split(a[i],v,":"); groups+=m
              for(j=1;j<=m;j++) if (length(v[j])<1 || length(v[j])>4) exit 1
          }
          exit !(n==2 ? groups<8 : groups==8) }'
}
plus_profile() {
    _wlp_endpoint=
    if [ "$(plus_field '@.config.peers[0].public_key')" ]; then
        # An account reply may explicitly migrate the peer. The device lookup below
        # only supplies the assignment: its default server must not replace a tested one.
        _wlp_endpoint=$(plus_field '@.config.peers[0].endpoint.v4')
    else
        reg_request GET "$API/reg/$_woldid"
        plus_readable || return 1
        _wlp_device_id=$(plus_field '@.id')
        [ -z "$_wlp_device_id" ] || [ "$_wlp_device_id" = "$_woldid" ] || return 1
    fi
    _wlp_device_key=$(plus_field '@.key')
    [ -z "$_wlp_device_key" ] || [ "$_wlp_device_key" = "$_wopub" ] || return 1
    _wlp_peer=$(plus_field '@.config.peers[0].public_key')
    _wlp_v4=$(plus_field '@.config.interface.addresses.v4')
    _wlp_v6=$(plus_field '@.config.interface.addresses.v6')
    plus_ipv4 "$_wlp_v4" && line_fits "$_wlp_peer" '^[A-Za-z0-9+/]{43}=$' || return 1
    # 1.7.0 only recognises the fixed peer and would prune a migrated saved registration.
    [ "$_wlp_peer" = "$(cfg_val "$_wsrc" PublicKey | tr -d ' \t')" ] || return 2
    [ -z "$_wlp_v6" ] || plus_ipv6 "$_wlp_v6" || return 1
    _wlp_address="$_wlp_v4/32${_wlp_v6:+, $_wlp_v6/128}"
    if [ -n "$_wlp_endpoint" ]; then
        _wlp_host=${_wlp_endpoint%%:*}; _wlp_port=${_wlp_endpoint#"$_wlp_host"}
        _wlp_port=${_wlp_port#:}
        case "$_wlp_port" in ''|0) _wlp_port=$_wcur ;; esac
        plus_ipv4 "$_wlp_host" && line_fits "$_wlp_port" '^[1-9][0-9]{0,4}$' && [ "$_wlp_port" -le 65535 ] || return 1
        _wlp_endpoint="$_wlp_host:$_wlp_port"
        [ "$_wlp_endpoint" != "$(cfg_ep "$_wsrc"):$_wcur" ] || _wlp_endpoint=
        _wcur=$_wlp_port
    fi
    if [ "$(printf '%s' "$_wlp_address" | tr -d ' \t')" = "$(cfg_val "$_wsrc" Address | tr -d ' \t')" ]; then
        _wlp_address=
    fi
    _wlp_stage=
    if [ -n "$_wlp_address$_wlp_endpoint" ]; then
        _wlp_config=$(conf_as "$_wsrc" "" "$_wlp_address" "$_wlp_endpoint" "" "") &&
            [ -n "$_wlp_config" ] && ( umask 077; lbl_commit "$W/new" "$_wlp_config" ) || return 1
        _wlp_stage=$W/new
    fi
}
plus_publish() {
    ( set -C; echo save > "$W/decision" ) 2>/dev/null || return 1
    conf_apply "$_wlp_stage" "$_wopub" 1 "$_woldid" "$_woldtok" "$_wat" "$_wcur" "$_wct" "$_wcl" "$_wi" "$_wpat"
}
cmd_plus() {
    set +x
    LC_ALL=C; export LC_ALL
    unset _wlp_key _wlp_upload _wlp_reply _wlp_returned _wlp_reason
    OP=plus; _wlp_verb=$1; shift
    case $# in 1|2) ;; *) plus_error 'Укажите один конфиг WARP.' ;; esac
    if [ "$_wlp_verb" = plus ]; then
        # Keep the optional last newline distinguishable from any extra input, including a NUL.
        _wlp_key=$(head -c 28 | tr '\000' '?'; printf .); _wlp_key=${_wlp_key%.}; _wlp_key=${_wlp_key%"$NL"}
        line_fits "$_wlp_key" '^[A-Za-z0-9]{8}-[A-Za-z0-9]{8}-[A-Za-z0-9]{8}$' ||
            plus_error 'Неверный формат ключа WARP+: три группы по восемь букв или цифр.'
        _wlp_upload=$(printf '{"license":"%s"}' "$_wlp_key")
        _wlp_method=PUT
    else _wlp_upload=; _wlp_method=DELETE; fi
    need_awg >/dev/null || plus_error 'Для лицензии WARP+ установите AmneziaWG в «Компонентах».'
    take_start || plus_error "$BUSY_MSG"
    work_dir
    trap 'rm -rf "$W" "$STARTF" "$PIDF"' EXIT
    # Keep config writers out from the snapshot through the remote change and its local publication.
    warp_cfg_hold || exit 1
    trap 'rm -f "$WARP_SWITCH_LOCK"; rm -rf "$W" "$STARTF" "$PIDF"' EXIT
    sh "$ENODIA_DIR/transport.sh" select-recover || plus_recovery_required
    target "$1" snapshot || plus_error "$_wtm"
    if [ "$#" = 2 ] && [ "$2" != "${_wrev%% *}" ]; then
        plus_error 'Конфиг WARP изменился — обновите карточку и повторите.'
    fi
    if [ "$_wo" != 1 ] || [ "$_woldid" = - ] || [ "$_woldtok" = - ] ||
        ! line_fits "$_woldid" '^[A-Za-z0-9_-]{1,64}$' || ! line_fits "$_woldtok" '^[A-Za-z0-9_-]{1,64}$'; then
        plus_error 'У этого конфига нет регистрации роутера. Получите WARP заново.'
    fi
    _wlp_other_keys=$(bk_warp_keys "$_wlive") || plus_error 'Не удалось проверить, используется ли регистрация в других конфигах.'
    if printf '%s\n' "$_wlp_other_keys" | grep -Fxq "$_wopub"; then
        plus_error 'Несколько конфигов пользуются одной регистрацией WARP. Для этого конфига сначала получите WARP заново.'
    fi
    _wdh=$W/auth
    ( umask 077; printf 'header = "Authorization: Bearer %s"\n' "$_woldtok" > "$_wdh" ) ||
        plus_error 'Не удалось подготовить запрос Cloudflare.'
    ( umask 077; set -C; echo "$$" > "$PIDF" ) || plus_error "$BUSY_MSG"
    _wlp_started=1
    say 'Проверяю лицензию WARP+'
    _wlp_http=1; _wlp_url="$API/reg/$_woldid/account"
    _wlp_before_free=0
    if [ "$_wlp_method" = PUT ]; then
        reg_request GET "$_wlp_url"
        if plus_readable && plus_plan && [ "$_wlp_state" = free ]; then _wlp_before_free=1; fi
        unset _wlp_state
        [ ! -f "$W/decision" ] || plus_error 'Проверка остановлена. На роутере ничего не изменилось.'
    fi
    reg_request "$_wlp_method" "$_wlp_url"
    _wlp_upload=
    _wlp_write=$_wrc:$_wc
    _wlp_refusal=
    case "$_wlp_write" in 0:4??)
        _wlp_code=$(plus_field '@.errors[0].code')
        _wlp_reason=$(plus_field '@.errors[0].message' | tr 'A-Z' 'a-z')
        case "$_wlp_code:$_wlp_reason" in
            1046:*|*:*invalid*licen[cs]e*) _wlp_refusal='Неверный ключ WARP+.' ;;
            *:*too\ many*device*|*:*maximum*device*|*:*device*limit*) _wlp_refusal='На ключе WARP+ уже максимум устройств.' ;;
        esac ;;
    esac
    reg_request GET "$_wlp_url"
    _wlp_unconfirmed='Cloudflare не подтвердил результат — на роутере ничего не изменилось.'
    _wlp_no_reset='Cloudflare не подтвердил возврат на бесплатный WARP. Выберите «Получить заново» для новой регистрации.'
    [ ! -f "$W/decision" ] || plus_error 'Проверка остановлена. На роутере ничего не изменилось.'
    if ! plus_readable; then
        case "$_wlp_method:$_wlp_write" in DELETE:0:404|DELETE:0:405|DELETE:0:501) plus_error "$_wlp_no_reset" ;; esac
        [ "$_wc" != 000 ] || plus_error 'Cloudflare не ответил — на роутере ничего не изменилось.'
        plus_error "$_wlp_unconfirmed"
    fi
    _wlp_bytes=
    plus_plan || plus_error "$_wlp_unconfirmed"
    if [ "$_wlp_state" = limited ]; then
        # Quota and usage are separate counters; premium_data alone is the entitlement.
        _wlp_quota=$(plus_field '@.quota'); _wlp_usage=$(plus_field '@.usage')
        [ -n "$_wlp_quota" ] || _wlp_quota=$(plus_field '@.premium_data')
        _wlp_bytes=$(printf '%s\n' "$_wlp_quota:$_wlp_usage" | awk -F: '
            $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && length($1)<=15 && length($2)<=15 {
                printf "%.0f", ($1+0>$2+0) ? $1-$2 : 0
            }')
    fi
    if [ "$_wlp_method" = PUT ]; then
        _wlp_returned=$(plus_field '@.license')
        if [ "$_wlp_state" = free ] || [ "$_wlp_returned" != "$_wlp_key" ]; then
            [ -z "$_wlp_refusal" ] || plus_error "$_wlp_refusal"
            case "$_wlp_before_free:$_wlp_write:$_wlp_returned:$_wlp_state" in
                1:0:2??::plus|1:0:2??::limited) ;;
                *) plus_error 'Cloudflare не подтвердил ключ WARP+. Настройки роутера не изменились.' ;;
            esac
        fi
    elif [ "$_wlp_state" != free ]; then plus_error "$_wlp_no_reset"; fi
    unset _wlp_key _wlp_returned _wlp_reason
    plus_profile
    case $? in
        0) ;;
        2) plus_error 'Cloudflare назначил новый сервер WARP. Роутер сохранил прежний конфиг для совместимости с версией 1.7.0.' ;;
        *) plus_error 'Cloudflare не подтвердил параметры подключения — на роутере ничего не изменилось.' ;;
    esac
    unset _wlp_reply
    _wsrc=$_wlive; _wtrial=1
    _wrate=$_wmbps
    if [ -n "$_wlp_stage" ]; then _wrate=; _wpat=0; _wct=; _wcl=; fi
    # Cancellation wins up to publication; an egress change at Cloudflare cannot be undone locally.
    plus_publish >/dev/null
    case $? in
        0) ;;
        5) plus_error 'Прежнее подключение не восстановилось. Интернет работает напрямую.' restored_direct ;;
        3) plus_recovery_required ;;
        *)
            if [ "$(cat "$W/decision" 2>/dev/null)" = cancel ]; then
                plus_error 'Проверка остановлена. На роутере ничего не изменилось.'
            fi
            plus_error 'Cloudflare подтвердил аккаунт, но на роутере не удалось сохранить изменения.' ;;
    esac
    case "$_wlp_state" in
        free) plus_result true 'Бесплатный WARP подтверждён.' ;;
        plus) plus_result true 'Лицензия принята: WARP+ без лимита.' ;;
        limited) plus_result true 'Лицензия принята: WARP+ с лимитом.' "$_wlp_bytes" ;;
    esac
}
cmd_run_reget() {
    OP=reget; target "$1" || fail "$_wtm"
    work_dir
    _wkind=gen; _wkeep=""
    if [ "$_wi" != gen ]; then
        _wkeep=$(cfg_val "$_wsrc" I1 | mask_norm)
        # …but the router's OWN packet is the router's whatever the record says: a config got before the record existed has none,
        # and its I1 came out of gen_i1 — kept as «the person's», the card then called it «ваша» (review s.122).
        if ! is_gen_i1 "$_wkeep" && printf '%s' "$_wkeep" | grep -Eq "$MASK_RE"; then _wkind=custom; else _wkeep=""; fi
    fi
    reg_new; _wi1=$_wkeep
    # its own server first (an address that worked for it), the person's masking kept and not rotated — else the router's quic
    pick_from_conf; if [ -n "$_wkeep" ]; then _wmk0=own; _wrot=0; else _wmk0=quic; _wrot=1; fi
    # …and a server the probe cannot ask (IPv6, a name) gives way to the NEW registration's address: «получить заново» is the cure
    # for a bot's config, and it must not refuse where it used to work (main took the registration's address — review s.173 r2)
    printf '%s' "$_wep0" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || _wep0=$_wep
    _wmku=0
    MK=wconf; pick "$_wcur"
    [ -n "$_wport" ] || fail "Cloudflare выдал WARP, но $(why_get) — конфиг «$_wnm» не изменён"
    say "сохраняю конфиг (порт $_wport)"
    cp "$W/conf" "$W/new" || fail "не удалось записать конфиг"
    # The order is the promise «never a config on a registration that was given back»: the new text is WRITTEN (a failed write —
    # `fail` returns the new registration, the old one is untouched), only then the registration is the config's, and only after
    # that the old one goes.
    conf_write "$_wpub" 1 "$_wrid" "$_wtok" "$(now_s)" "$_wport" "$_wcut" "$_wcolo" "$_wkind" "$(now_s)"
    owned
    say "перезапускаю выход"
    reup_exits "$_wnm"
    # The old key is gone from THIS config — its record and its registration go too, unless another config still runs on that key
    # (the same file uploaded twice, a copy from a backup): its exit would die with the registration. Keys that could not be read
    # — nothing is given back.
    if [ "$_wopub" != "$_wpub" ]; then
        if _wks=$(warp_keys) && ! printf '%s\n' "$_wks" | grep -Fxq "$_wopub"; then
            reg_drop "$_wopub"
            reg_del "$_woldid" "$_woldtok"
        fi
    fi
    put "{\"state\":\"done\",\"op\":\"reget\",\"name\":\"$_wnm\",\"port\":\"$_wport\",\"colo\":\"$_wcolo\",\"msg\":\"«$_wnm» получен заново: ключ новый, порт $_wport$(reup_note)\"}"
    exit 0
}

# The masking: the router's own (`gen` — also «add one» to a config that came without) or the person's text. The text is tags only
# (`<b 0x…>` bytes, `<r N>` / `<rc N>` / `<rd N>` random, `<c>` counter, `<t>` time — AmneziaWG's own set): anything else in that
# line would make `awg setconf` refuse the WHOLE config, and the exit would come up empty. And tags that are fine by form may still
# not pass the ISP — so the candidate is ASKED first (the config's port, a throwaway registration) and written only on an answer.
MASK_RE='^(<(b 0x[0-9a-fA-F]+|r [0-9]+|rc [0-9]+|rd [0-9]+|c|t)>)+$'
# The person's text as it is pasted → the line AmneziaWG reads: line breaks out, and the blanks BETWEEN tags and around the text
# (a masking copied from a guide comes wrapped, or with a space after each tag). The blank INSIDE a tag (`<r 16>`) is the tag's
# own. ONE owner: the panel sends what was typed — it used to turn a line break into a space, and the router refused its text.
mask_norm() { tr -d '\r\n' | sed 's/>[[:space:]]*</></g; s/^[[:space:]]*//; s/[[:space:]]*$//'; }
cmd_mask() { target "$1" || { echo "[warp] $_wtm"; return 1; }; need_awg || return 1
    _wmt=""
    if [ "$2" != gen ]; then
        [ -f "$2" ] || { echo "[warp] нет текста маскировки"; return 1; }
        _wmt=$(mask_norm < "$2")
        [ "${#_wmt}" -le 8000 ] && printf '%s' "$_wmt" | grep -Eq "$MASK_RE" \
            || { echo "[warp] маскировка — только теги <b 0x…>, <r N>, <rc N>, <rd N>, <c>, <t> подряд, до 8000 знаков"; return 1; }
    fi
    take_start || { echo "$BUSY_MSG"; return 1; }
    if [ "$2" != gen ]; then
        # The text outlives the request's own directory: a private copy for the background work, which removes it. Made only
        # AFTER the start is taken — a job's work_dir sweeps every copy it finds as a dead job's.
        _wmf=$(mktemp /tmp/enodia-warp-mask.XXXXXX 2>/dev/null) || { echo "[warp] нет места для работы"; return 1; }
        printf '%s' "$_wmt" > "$_wmf"; set -- "$1" "$_wmf"
    fi
    OP=mask; start run-mask "$1" "$2"; echo "[warp] проверяю маскировку — до минуты"; }
cmd_run_mask() {
    OP=mask
    _wkind=gen; _wi1=$(gen_i1)
    if [ "$2" != gen ]; then
        _wkind=custom; _wi1=$(mask_norm < "$2" 2>/dev/null)
        case "$2" in /tmp/enodia-warp-mask.*) rm -f "$2" ;; esac   # cmd_mask's private copy — and nothing else
    fi
    target "$1" || fail "$_wtm"
    printf '%s' "$_wi1" | grep -Eq "$MASK_RE" || fail "маскировка — только теги <b 0x…>, <r N>, <rc N>, <rd N>, <c>, <t> подряд"
    work_dir
    reg_new
    pick_from_conf; _wrot=0; _wswp=0; _wmk0=own; _wmku=0      # this masking on this server and port — nothing else is the question
    MK=xconf; pick "$_wcur" only
    give_back
    [ "$_wwhy" != skip ] || fail "$(why_own) — конфиг «$_wnm» не изменён"
    [ -n "$_wport" ] || fail "с этой маскировкой WARP не ответил (порт $_wcur) — конфиг «$_wnm» не изменён"
    conf_new "$_wsrc" "" "" "" "$_wi1" "$_wjc"
    conf_save "$_wopub" "${_wo:-0}" "$_woldid" "$_woldtok" "$_wat" "$_wport" "$_wct" "$_wcolo" "$_wkind" "$_wpat"
    put "{\"state\":\"done\",\"op\":\"mask\",\"name\":\"$_wnm\",\"port\":\"$_wport\",\"colo\":\"$_wcolo\",\"msg\":\"«$_wnm»: маскировка $([ "$_wkind" = gen ] && echo 'собрана роутером' || echo 'ваша') — WARP с ней отвечает$(reup_note)\"}"
    exit 0
}

# A WARP for ANOTHER device: its own registration and key, the port picked from THIS network (the phone at home sits behind the
# same ISP). The text waits in RAM for the panel to take it once; the router keeps no record and no key of it — and does not keep
# the text for ever either: nobody took it in DEV_TTL seconds (the tab was closed before the work ended) — it is removed. The
# waiter is a detached child with nothing of the job's (stdio closed, the pidfile is the job's and goes with it), and it removes
# only the file it saw born: a newer config under the same name has another sum.
cmd_device() { need_awg || return 1
    take_start || { echo "$BUSY_MSG"; return 1; }
    _wnm=""; OP=device; rm -f "$DEVF"; start run-device; echo "[warp] получаю WARP для устройства — обычно до 30 секунд"; }
cmd_run_device() {
    OP=device; _wnm=""
    work_dir
    reg_new; _wi1=""
    _wep0=$_wep; _wmk0=quic; _wrot=1; _wswp=1
    MK=dconf; pick ""
    [ -n "$_wport" ] || fail "Cloudflare выдал WARP, но $(why_get) — конфиг не собран"
    rm -f "$DEVF"
    _wdn=$(umask 077; mktemp "$DEVF.XXXXXX" 2>/dev/null) && cp "$W/conf" "$_wdn" && mv "$_wdn" "$DEVF" || { rm -f "$_wdn"; fail "не удалось собрать конфиг"; }
    owned
    _wds=$(md5sum < "$DEVF" 2>/dev/null)
    ( sleep "$DEV_TTL"; [ -f "$DEVF" ] && [ "$(md5sum < "$DEVF" 2>/dev/null)" = "$_wds" ] && rm -f "$DEVF" ) </dev/null >/dev/null 2>&1 &
    put "{\"state\":\"done\",\"op\":\"device\",\"name\":\"\",\"port\":\"$_wport\",\"colo\":\"$_wcolo\",\"msg\":\"WARP для устройства получен: порт $_wport\"}"
    exit 0
}
# `ep` — the address of Cloudflare's server in the config handed out, the router's own reading of it (`cfg_ep`): at home such a
# device's tunnel is marked into the router's tunnel like any packet to that address (every WARP address tried sits in the shared
# «в VPN» pool — dev notes §27.16), and the panel offers an ordinary «мимо VPN» rule for THIS address. An address only (a rule
# takes nothing else); a config whose server is not an IPv4 literal gives none, and the panel then offers nothing.
cmd_device_take() {
    [ -f "$DEVF" ] || { echo '{"ok":false,"msg":"конфиг уже забран или не получен — получите новый"}'; return 0; }
    _wdt=$(base64 < "$DEVF" 2>/dev/null | tr -d '\n'); _wde=$(cfg_ep "$DEVF"); rm -f "$DEVF"
    [ -n "$_wdt" ] || { echo '{"ok":false,"msg":"не удалось прочитать конфиг"}'; return 0; }
    printf '%s' "$_wde" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || _wde=""
    printf '{"ok":true,"conf_b64":"%s","ep":"%s"}\n' "$_wdt" "$_wde"
}
# The status AS THE PANEL READS IT — the stored line plus two facts only the owner knows:
#   * «running» with no live job is NOT running. A work that died without its last word (killed, out of memory, a signal — the
#     trap removes the pidfile and writes nothing; a launch that never happened) left «running» for ever, and the screen locks
#     every button on that word until a reboot. It is an error, said here. The line is read AGAIN after «no job»: a work that
#     ended between the two looks has already written its real last word;
#   * `dev` — a config for another device waits to be taken (the screen that was closed while it was being made offers it).
cmd_status() {
    _wss=$(probe_job_status "$ST" busy 's/^{"state":"running",/{"state":"error",/; s/"phase":"saving"/"phase":"unknown"/; s/"msg":"[^"]*"/"msg":"работа прервалась — запустите её снова","soon":true/')
    if [ -f "$DEVF" ]; then _wdv=true; else _wdv=false; fi
    printf '%s\n' "$_wss" | sed "s/^{/{\"dev\":$_wdv,/"
}

# One awk pass over every config: a [Peer] key equal to Cloudflare's makes it WARP; a non-empty I1 is the masking. Names as the
# panel knows them (the file name without .conf).
cmd_list() {
    set -- "$ENODIA_STATE"/configs/*.conf
    [ -f "$1" ] || return 0
    awk -v k="$WARP_PUB" '
        FNR == 1 { if (nm != "" && w) print nm "\t" i; nm = FILENAME; sub(/^.*\//, "", nm); sub(/\.conf$/, "", nm); w = 0; i = 0 }
        { sub(/\r$/, "") }
        $0 == "# Enodia WARP registration" { w = 1 }
        tolower($0) ~ /^[ \t]*publickey[ \t]*=/ { v = $0; sub(/^[^=]*=[ \t]*/, "", v); sub(/[ \t]+$/, "", v); if (v == k) w = 1 }
        tolower($0) ~ /^[ \t]*i1[ \t]*=/ { v = $0; sub(/^[^=]*=[ \t]*/, "", v); if (v ~ /[^ \t]/) i = 1 }
        END { if (nm != "" && w) print nm "\t" i }' "$@" 2>/dev/null | grep -E "^[A-Za-z0-9._-]+$(printf '\t')[01]\$"
}
# What is known about every WARP config: the address and port — from the CONFIG (the truth the daemon reads), the rest — from the
# record of its key; no record — a config that was uploaded (`own` 0, nothing else to say). `now` — the router's clock, for «when»
# (0 — the clock is not real: the panel then says no age). The token never leaves the router.
cmd_info() {
    printf '{"now":%s,"pools":[' "$(now_s)"
    _wsep=''
    for _wprefix in $WARP_POOLS; do printf '%s"%s"' "$_wsep" "$_wprefix"; _wsep=,; done
    set -- $WARP_POOLS
    _wpattempts=$(($#+4))   # one per pool, a possible current address outside the pools, and three repeats
    set -- $WARP_SUBNET_OFFSETS
    printf '],"streams":%s,"speed":{"seconds":%d.%02d,"maxMB":%s,"attempts":%s,"subnetAttempts":%s},"cities":[' \
        "$WARP_STREAMS" "$((WARP_CURL_CS/100))" "$((WARP_CURL_CS%100))" "$WARP_ATTEMPT_MB" "$_wpattempts" "$(($#+4))"
    _wsep=''
    for _wcode in $WARP_CITIES; do printf '%s"%s"' "$_wsep" "$_wcode"; _wsep=,; done
    printf '],"items":['
    _wfirst=1
    cmd_list | while IFS="$TAB" read -r _wn _wm; do
        [ -n "$_wn" ] || continue
        _wf="$ENODIA_STATE/configs/$_wn.conf"; reg_read "$(cfg_pub "$_wf")" "$_wf"
        _wown=false; [ "$_wo" != 1 ] || _wown=true
        _wat=$(printf '%s' "$_wat" | tr -cd '0-9' | sed 's/^0*//'); _wpat=$(printf '%s' "$_wpat" | tr -cd '0-9' | sed 's/^0*//')
        _wct=$(printf '%s' "$_wct" | tr -cd '0-9,'); _wcl=$(printf '%s' "$_wcl" | tr -cd 'A-Z'); _wik=$_wi
        # The masking as it IS: none in the config — «none», whatever the record remembers; the router's OLD one (≤ 1.3.4, cut on
        # some ports — §29.1) — «old», the next pick replaces it.
        [ "$_wm" = 1 ] || _wik=none
        [ "$_wik" = none ] || [ "$_wik" = custom ] || [ "$(cfg_val "$_wf" I1 | mask_norm)" != "$I1_OLD" ] || _wik=old
        case "$_wik" in gen|custom|none|old) ;; *) _wik=other ;; esac
        [ "$_wfirst" = 1 ] || printf ','
        _wfirst=0
        printf '{"name":"%s","own":%s,"at":%s,"pat":%s,"ep":"%s","port":"%s","cut":"%s","colo":"%s","i1":"%s","rate":%s,"plus":"%s"}' \
            "$_wn" "$_wown" "${_wat:-0}" "${_wpat:-0}" \
            "$(cfg_ep "$_wf" | tr -cd 'A-Za-z0-9.:-')" "$(cfg_port "$_wf" | tr -cd '0-9')" "$_wct" "$_wcl" "$_wik" "${_wmbps:-0}" "${_wlstate:-unknown}"
    done
    printf ']}\n'
}
# Cloudflare's point for an exit: the trace through ITS interface (the name — from the orchestrator, the only owner of «id → iface»).
# The answer is Cloudflare's text; anything else — «нет данных» with a reason, never a guessed point.
cmd_colo() {
    _wthrough=false
    case "$1" in [2-9]|1[0-3]) ;; *) echo '{"colo":"","why":"битый номер выхода"}'; return 0 ;; esac
    _wif=$(sh "$ENODIA_DIR/transport.sh" slot-iface "$1" 2>/dev/null | tr -cd 'a-z0-9')
    [ -n "$_wif" ] && [ -d "/sys/class/net/$_wif" ] || { echo '{"colo":"","why":"выход не поднят"}'; return 0; }
    _wca=$(curl_ca_opt "$TRACE" --interface "$_wif")
    # shellcheck disable=SC2086
    _wtr=$(curl -s $_wca --interface "$_wif" --connect-timeout 5 --max-time "$TRY_SECS" "$TRACE" 2>/dev/null)
    _wcl=$(printf '%s\n' "$_wtr" | sed -n 's/^colo=\([A-Z][A-Z][A-Z]\)$/\1/p' | head -n 1)
    [ -n "$_wcl" ] || { echo '{"colo":"","why":"Cloudflare не ответил через выход"}'; return 0; }
    printf '%s\n' "$_wtr" | grep -Eq "$WARP_TRACE_ERE" && _wthrough=true
    printf '{"colo":"%s","warp":%s}\n' "$_wcl" "$_wthrough"
}

# Automatic floor for existing WARP configs (1.6.1): an ISP DPI that drops UDP flows whose Handshake Initiation lands in packets
# 1..7 killed every Jc = 4 config after reboot. Lift only configs carrying Cloudflare's WARP server key (never a user's own AWG
# server), idempotently (Jc >= WARP_JC_MIN untouched). Automatic callers lift the FILE only (`norestart`): a live exit keeps its
# daemon until its next natural raise — a forced down+up lost a working exit to the Go memory admission (AX3600, 1.6.1 trial).
jc_low() {   # $1 = config file → 0 when Jc is absent, non-numeric, or < WARP_JC_MIN
    _wjc_v=$(cfg_val "$1" Jc | sed 's/#.*//' | tr -d ' \t')
    case "$_wjc_v" in ''|*[!0-9]*) return 0 ;; esac
    [ "$_wjc_v" -lt "$WARP_JC_MIN" ]
}
warp_jc_lift() (   # $1 = config name → 0 lifted, 1 untouched/not-WARP, 2 write error, 3 active main, 4 lock/selection busy
    _wjl_f="$ENODIA_STATE/configs/$1.conf"
    [ -f "$_wjl_f" ] || return 1
    [ "$(cfg_val "$_wjl_f" PublicKey | tr -d ' \t')" = "$WARP_PUB" ] || return 1
    jc_low "$_wjl_f" || return 1
    # Active main AWG server owns awg.conf/amnezia_for_awg.conf/awg0; select-edit is cold/stage-only and cannot switch awg0 safely.
    [ "$(cat "$ENODIA_STATE/.active" 2>/dev/null | tr -d ' \r\n')" != "$1" ] || return 3
    _wjl_mine=0; _wjl_stage=""
    trap '[ -z "$_wjl_stage" ] || rm -f "$_wjl_stage"; [ "$_wjl_mine" != 1 ] || rm -f "$WARP_SWITCH_LOCK"' EXIT
    trap 'exit 1' INT TERM HUP PIPE
    # Hold the switch lock across recover, re-check and select-edit (re-entrant under ENODIA_SWITCH_HOLDER) without carrier_busy
    # blocking heal/watchdog callers; a live foreign holder refuses instead of racing delete/selection.
    _wjl_seen=$(cat "$WARP_SWITCH_LOCK" 2>/dev/null | tr -d ' \r\n')
    case "$_wjl_seen" in
        ''|*[!0-9]*|0) ;;
        *) if [ "$_wjl_seen" != "${ENODIA_SWITCH_HOLDER:-}" ]; then
               if [ ! -d "/proc/$_wjl_seen" ] && command -v switch_lock_reap >/dev/null 2>&1 &&
                  ! switch_work_alive "$_wjl_seen"; then
                   ( SWITCH_LOCK=$WARP_SWITCH_LOCK; switch_lock_reap "$_wjl_seen" ) || return 4
               else
                   return 4
               fi
           fi ;;
    esac
    if [ -z "${ENODIA_SWITCH_HOLDER:-}" ] || [ "$_wjl_seen" != "$ENODIA_SWITCH_HOLDER" ]; then
        ( set -C; printf '%s\n' "$$" > "$WARP_SWITCH_LOCK" ) 2>/dev/null || return 4
        ENODIA_SWITCH_HOLDER=$$; export ENODIA_SWITCH_HOLDER
        _wjl_mine=1
    fi
    if [ "${ENODIA_SELECTION_CONTEXT:-0}" != 1 ]; then
        sh "$ENODIA_DIR/transport.sh" select-recover >/dev/null 2>&1 || return 4
    fi
    [ -f "$_wjl_f" ] || return 1
    [ "$(cat "$ENODIA_STATE/.active" 2>/dev/null | tr -d ' \r\n')" != "$1" ] || return 3
    [ "$(cfg_val "$_wjl_f" PublicKey | tr -d ' \t')" = "$WARP_PUB" ] || return 1
    jc_low "$_wjl_f" || return 1
    _wjl_t=$(conf_as "$_wjl_f" "" "" "" "" "$WARP_JC_MIN") && [ -n "$_wjl_t" ] || return 2
    _wjl_stage=$(umask 077; mktemp /tmp/enodia-warp-jc.XXXXXX 2>/dev/null) || return 2
    printf '%s\n' "$_wjl_t" > "$_wjl_stage" && [ "$(cat "$_wjl_stage" 2>/dev/null)" = "$_wjl_t" ] || return 2
    if [ "${ENODIA_SELECTION_CONTEXT:-0}" = 1 ]; then
        sh "$ENODIA_DIR/transport.sh" select-edit-road "configs/$1.conf" "$_wjl_stage" >/dev/null 2>&1
    else
        sh "$ENODIA_DIR/transport.sh" select-edit "configs/$1.conf" "$_wjl_stage" >/dev/null 2>&1
    fi
    _wjl_er=$?
    [ "$_wjl_er" = 0 ] && return 0
    [ "$_wjl_er" = 4 ] && return 4
    return 2
)
warp_jc_reup() {   # $1 = config name: manual re-raise (down + up) of its live enabled exits
    for _wjr_x in $(exits_of "$1"); do
        _wjr_if=$(sh "$ENODIA_DIR/transport.sh" slot-iface "$_wjr_x" 2>/dev/null | head -n 1 | tr -d ' \t\r')
        [ -n "$_wjr_if" ] && [ -e "/sys/class/net/$_wjr_if" ] || continue
        sh "$ENODIA_DIR/transport.sh" slot-down "$_wjr_x" judged awg "$1" >/dev/null 2>&1 || continue
        slot_admitted "$_wjr_x" awg || continue
        sh "$ENODIA_DIR/transport.sh" slot-up "$_wjr_x" >/dev/null 2>&1 || :
    done
}
cmd_lift_jc() {   # [$1 = config name or ""/-] [$2 = norestart]; $1 omitted/- → every WARP config in configs/
    # Only the manual re-raise (no mode) and `norestart`, checked on the RAW argument: a stale `down` (or a spelled-out internal
    # `reup`) from an old caller must not fall into the down + up branch.
    case "${2:-}" in ''|norestart) ;; *) echo "[warp] lift-jc: неизвестный режим «$2» (norestart или без режима)"; return 2 ;; esac
    _wjl_mode=${2:-reup}
    if [ -n "$1" ] && [ "$1" != - ]; then
        line_fits "$1" '^[A-Za-z0-9_.-]+$' || return 0
        _wjl_list=$1
    else
        _wjl_list=$(cmd_list | cut -f1)
    fi
    _wjl_rc=0
    for _wjl_n in $_wjl_list; do
        [ -n "$_wjl_n" ] || continue
        cmd_holds "$_wjl_n" && continue
        if busy && [ "$(cmd_running 2>/dev/null)" = "$_wjl_n" ]; then continue; fi
        warp_jc_lift "$_wjl_n"
        case "$?" in
            0) echo "[warp] «$_wjl_n»: поднят Jc до $WARP_JC_MIN"
               case "$_wjl_mode" in
                   norestart) ;;
                   *)    ( export ENODIA_WARP_LIFT=1; warp_jc_reup "$_wjl_n" ) ;;
               esac ;;
            1) ;;
            3) echo "[warp] «$_wjl_n»: выбран основным сервером AmneziaWG — Jc не меняю" ;;
            4) echo "[warp] «$_wjl_n»: идёт смена транспорта или сервера — Jc не меняю"; _wjl_rc=1 ;;
            *) echo "[warp] «$_wjl_n»: не удалось обновить Jc"; _wjl_rc=1 ;;
        esac
    done
    return "$_wjl_rc"
}

# Missing options preserve the old panel/CLI contract. Only interactive jobs may opt in.
WARP_CITIES="HEL WAW ARN FRA AMS RIX TLL DME"
_wmode=; _wcity=; _wuse=exit; _wspeed=false; _wcreate=false
case "$1" in
    get|get-subnet|run|run-subnet|repick|repick-subnet|run-repick|run-repick-subnet)
        if [ "$1:$3" != repick:own ]; then
            _wmode=${ENODIA_WARP_MODE:-}; _wcity=${ENODIA_WARP_CITY:-}
            case "$_wmode" in ''|quick) ;; speed) _wspeed=true ;; *) echo '[warp] неверный режим поиска'; exit 1 ;; esac
            case "$_wcity" in
                '') ;;
                [A-Z][A-Z][A-Z]) case " $WARP_CITIES " in *" $_wcity "*) STOP_ERE="$WARP_TRACE_ERE
^colo=$_wcity$" ;; *) echo '[warp] неизвестный город'; exit 1 ;; esac ;;
                *) echo '[warp] неизвестный город'; exit 1 ;;
            esac
            case "$1" in get*|run|run-subnet)
                _wuse=${ENODIA_WARP_USE:-exit}
                case "$_wuse" in exit) _wcreate=true ;; main) [ -z "$2$3" ] || { echo '[warp] для дороги нужен выход'; exit 1; } ;;
                    *) echo '[warp] неверное назначение'; exit 1 ;; esac ;;
            esac
        fi ;;
esac
# Only the two interactive jobs accept a subnet. The watchdog's own-key pick stays automatic.
_wpool=''
case "$1" in
    get-subnet|run-subnet|repick-subnet|run-repick-subnet)
        _wanted=${4:-}; [ "$1" != run-repick-subnet ] || _wanted=${3:-}
        for _wprefix in $WARP_POOLS; do [ "$_wanted" != "$_wprefix" ] || _wpool=$_wprefix; done
        [ -n "$_wpool" ] || { echo '[warp] неизвестная подсеть WARP'; exit 1; } ;;
esac
case "$1" in
    get|get-subnet) cmd_get "$2" "${3:-}" ;;
    repick)      cmd_repick "$2" "$3" ;;
    repick-subnet) cmd_repick "$2" ;;
    cancel)      cmd_cancel ;;
    measure) awg_probe_measure "$2" "$3" "$4" ;;
    running)     if [ "$2" = sweep ] && ! busy; then cmd_reap; exit 1; fi
                 cmd_running ;;
    holds)       cmd_holds "$2" ;;
    reget)       cmd_reget "$2" ;;
    plus|plus-off) cmd_plus "$@" ;;
    mask)        cmd_mask "$2" "$3" ;;
    device)      cmd_device ;;
    device-take) cmd_device_take ;;
    status)      cmd_status ;;
    info)        cmd_info ;;
    prune)       cmd_prune "$2" ;;
    run-give)    cmd_run_give "$2" ;;
    import)      cmd_import "$2" ;;
    run|run-subnet) cmd_run "$2" "${3:-}" ;;
    run-repick|run-repick-subnet) cmd_run_repick "$2" ;;
    run-repick-own) cmd_run_repick_own "$2" ;;
    run-reget)   cmd_run_reget "$2" ;;
    run-mask)    cmd_run_mask "$2" "$3" ;;
    run-device)  cmd_run_device ;;
    i1)          [ -z "$3" ] || I1_SNI=$3   # Proton names another site: what passes depends on the server's network
                 gen_i1 "$2" || exit 1; echo ;;
    i1-generated) IFS= read -r _wi_check && is_gen_i1 "$_wi_check" ;;
    list)        cmd_list ;;
    trial-exits) reup_exits "$2" "$3" ;;
    colo)        cmd_colo "$2" ;;
    lift-jc)     cmd_lift_jc "$2" "${3:-}" ;;
    *)           echo "usage: $0 get [<конфиг>] | repick|reget <конфиг> | plus|plus-off <конфиг> (plus: ключ из stdin) | mask <конфиг> gen|<файл> | device | device-take | status | info | prune | import <файл> | i1 | list | colo <id> | lift-jc [<конфиг> [norestart]]"; exit 2 ;;
esac
