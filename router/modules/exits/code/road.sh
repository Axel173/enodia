#!/bin/sh
# road.sh — «ДОРОГА К СЕРВЕРУ»: a carrier's own packets to its server travel through ANOTHER exit.
#
# WHY (BE7000, 09.10.2026). The ISP (ТСПУ) can cut a VPS by ADDRESS: directly the server is silent on every port, through a
# live tunnel it answers — the server is alive, the ROAD to it is cut. The cure is to carry the carrier's packets to that
# address through another exit (Cloudflare WARP: handshake in 1 s, speed close to the plain tunnel). Before this file the
# endpoint anti-loop (apply-bypass.sh endpoint_set) always sent them straight to the ISP — there was no way to say «to THIS
# server through THAT exit». Analysis and measurements — dev notes «сервер-через-WARP-дизайн».
#
# MODEL. The road is a property of a CONFIG (`awg/<file>` → exit id 2..13), not of an exit: one server rides it both as the
# main transport and as an exit. Kernel: `ip rule to <server address> lookup <table> pref <road>`, on top of the endpoint ACCEPT that
# keeps those packets unmarked. The road exit is down ⇒ its table 100N is empty (mark-core moves the exit's MARK to table
# 1000 on fallback=main, it never fills 100N) ⇒ the lookup goes on to main ⇒ direct: fail-open, neither loop nor blackhole.
# The rules are DERIVED from the published endpoint stores and `.cfg-via`. The warm AmneziaWG reserve has its own row.
# `wire` reconciles the road priorities from those; whoever changes one of
# them calls it (apply-bypass on every endpoint change, road.sh itself, heal/repair through apply-bypass apply).
# One address under two carriers (two configs of one VPS) shares the road: the rule is per address — the first carrier
# that wants a road wins (main first), the panel shows the road on every config of that address.
#
# INVARIANTS (a refusal in words, never a silent cascade):
#   * a road is ONE step: the config of a road exit has no road of its own, and a config never rides the exit it runs;
#   * a road is an ENABLED AmneziaWG exit; AmneziaWG, Xray and Hysteria2 configs can ride it over IPv4;
#   * an exit somebody rides can't be disabled, deleted or moved to another transport — slots.sh asks `riders`.
# MTU. A config on a road lives inside the road's tunnel: its MTU must fit the road's MTU minus its own overhead (80 =
# IPv6-outer WireGuard, + its S4 transport padding). `mtu-fix` only LOWERS a live rider (never raises): it runs after every
# writer — the carrier's raise (via endpoint-set → wire) and a manual MTU (net-tune.sh). Clearing a road on a live carrier
# re-raises it through the orchestrator: the carrier's MTU has ONE writer, its raise — no second copy of «which MTU is due».
# A CHANGED ROAD AND AN EXIT THAT IS DOWN: its server is asked by the new path at once (`set`, the return probe).
#
# STORE: `$ENODIA_STATE/.cfg-via` — TSV `<kind>/<file>⇥<id>`, kind is awg, xray or hy2; label-lib.sh owns the file mechanics.
#
# Commands:
#   road.sh get <kind> <file>          — the road's exit id or empty
#   road.sh set <kind> <file> <id|"">  — set (empty = direct); invariants first, then `wire`
#   road.sh del <kind> <file>          — the config was deleted: drop its line (+ wire)
#   road.sh mv <kind> <old> <new>      — the config was renamed: its road moves with it
#   road.sh riders <id>                — configs riding this exit (one `kind/file` per line)
#   road.sh serves <kind> <file>       — the exit this config runs that somebody rides (it IS a road), or empty
#   road.sh clash <id> <file>          — a rider of exit <id> going to <file>'s server (moving the exit there would loop), or empty
#   road.sh list | json                — every road (`kind/file⇥id` / {"kind/file":"id"})
#   road.sh wire                       — rebuild owned rules. With VPN off, both the rider and its road must be kept exits.
#   road.sh unwire                     — remove every road rule
#   road.sh dns-ips [kind/file]        — reserved addresses of all roads, or just a proposed rider
#   road.sh probe-paths <kind/file> <bound|temporary> <address>... — address, exit and installed/saved probe source
#   road.sh want                       — the rules that MUST stand: `address⇥id⇥carrier` (main|s<id>) — dump and stands
#   road.sh mtu-cap <kind> <file>      — MTU ceiling of a config on its road (live road MTU − 80 − own S4) or empty
#   road.sh mtu-fix                    — lower live riders to their ceiling
#   road.sh carrier <main|2..13>        — the road exit of this carrier or empty; `carriers` — all of them (watchdog: whom to blame)
#   road.sh import <archive root> | merge <file> — backup
ENODIA_DIR=${ENODIA_DIR:-/data/usr/app/enodia}
ENODIA_STATE=${ENODIA_STATE:-/data/usr/app/enodia-state}
STORE="$ENODIA_STATE/.cfg-via"
LOCK=/tmp/enodia-road.lock          # store writes
WLOCK=/tmp/enodia-road-wire.lock    # kernel rebuild: carriers, the panel and heal call it concurrently; `ip rule add` doesn't dedupe
OVERHEAD=80                         # WireGuard over IPv6 outer: 40 IP + 8 UDP + 32 WG (1500 − 80 = WireGuard's own 1420)
TAB='	'
if [ -f "$ENODIA_DIR/daemon-lib.sh" ]; then . "$ENODIA_DIR/daemon-lib.sh"; fi
command -v pid_runs >/dev/null 2>&1 || pid_runs() { [ -n "$1" ] && [ -r "/proc/$1/cmdline" ] && tr '\000' ' ' 2>/dev/null < "/proc/$1/cmdline" | grep -qE "$2"; }
if [ -f "$ENODIA_DIR/label-lib.sh" ]; then . "$ENODIA_DIR/label-lib.sh"; else
    echo "[road] нет $ENODIA_DIR/label-lib.sh — обновите установку" >&2; exit 1
fi
if [ -f "$ENODIA_DIR/backup-lib.sh" ]; then . "$ENODIA_DIR/backup-lib.sh"; fi
if [ -f "$ENODIA_DIR/ct-lib.sh" ]; then . "$ENODIA_DIR/ct-lib.sh"; fi
if ! command -v slot_map >/dev/null 2>&1 && [ -f "$ENODIA_DIR/ip-lib.sh" ]; then
    _pbr_only=1; . "$ENODIA_DIR/ip-lib.sh"; unset _pbr_only
fi
command -v slot_rules_show >/dev/null 2>&1 || slot_rules_show() { ip rule show 2>/dev/null; }
command -v ct_flush_dst >/dev/null 2>&1 || ct_flush_dst() { [ -n "$1" ] && conntrack -D -d "$1" >/dev/null 2>&1; return 0; }

KEY_RE=$LBL_CFG_KEY_RE
is_ip4() { printf '%s' "$1" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; }
cmd_list() { lbl_list "$STORE" "$KEY_RE" | awk -F"$TAB" '$2 ~ /^([2-9]|1[0-3])$/'; }
via_of() { cmd_list | awk -F"$TAB" -v k="$1" '$1==k { print $2; exit }'; }   # $1 = kind/file
cmd_riders() { cmd_list | awk -F"$TAB" -v i="$1" '$2==i { print $1 }'; }

cfg_path() {
    _rcp=$(lbl_cfg_path "$1" "$2") || return 1
    printf '%s/%s\n' "$ENODIA_STATE" "$_rcp"
}
alt_members() (   # kind, config path, hosts|ips, seed file, [shared]
    [ -r "$2" ] && [ -f "$ENODIA_DIR/dns-lib.sh" ] || exit 0
    . "$ENODIA_DIR/dns-lib.sh"
    case "$1" in
        xray) [ -f "$ENODIA_DIR/xray-profile-lib.sh" ] && . "$ENODIA_DIR/xray-profile-lib.sh" && xp_members "$2" "$3" "$4" "${5:-}" ;;
        trusttunnel) [ -f "$ENODIA_DIR/trusttunnel-profile.sh" ] || return 1
            sh "$ENODIA_DIR/trusttunnel-profile.sh" addresses "$2" | while IFS= read -r addr; do
                host=${addr%:*}
                if [ "$3" = hosts ]; then printf '%s\n' "$host"; else seed_ipv4_rows "$host" "$4" "${5:-}"; fi
            done | sort -u ;;
        hy2) _ram_host=$(hy2_conf_host "$2")
             if [ "$3" = hosts ]; then printf '%s\n' "$_ram_host"; else seed_ipv4_rows "$_ram_host" "$4" "${5:-}" | sort -u; fi ;;
    esac
)
live_pin_ips() (   # publication, seed file
    [ -f "$ENODIA_DIR/dns-lib.sh" ] || exit 0
    . "$ENODIA_DIR/dns-lib.sh"
    _rlp_hosts=$(printf '%s\n' "$1" | lbl_endpoint_hosts)
    [ -n "$_rlp_hosts" ] || _rlp_hosts=$(seed_pin_names "$2" "$(printf '%s\n' "$1" | sed '/^key=/,$d')")
    for _rlp_host in $_rlp_hosts; do seed_ipv4_rows "$_rlp_host" "$2" pins; done
)
key_ips() {   # one key, or a newline-separated set of validated keys
    [ -n "$1" ] || return 0
    for _rki_key in $1; do
        _rki_kind=${_rki_key%%/*}; _rki_file=${_rki_key#*/}
        _rki_path=$(cfg_path "$_rki_kind" "$_rki_file") || continue
        if [ "$_rki_kind" = awg ]; then endpoint_ip_of "$_rki_path"
        else alt_members "$_rki_kind" "$_rki_path" ips "" shared; fi
    done
    # Read the active selection, slots and live publications once per set.
    case "$1" in *awg/*)
        _rki_active=$(active_cfg)
        case "$LBL_NL$1$LBL_NL" in *"${LBL_NL}awg/$_rki_active$LBL_NL"*) main_ip "$_rki_active" ;; esac
        slots_enabled | while IFS="$TAB" read -r _rki_id _rki_kind _rki_file _rki_rest; do
            [ "$_rki_kind" = awg ] || continue
            case "$LBL_NL$1$LBL_NL" in *"${LBL_NL}awg/$_rki_file$LBL_NL"*) exit_ip "$_rki_id" "$_rki_file" ;; esac
        done ;;
    esac
    for _rki_store in "$ENODIA_STATE/.endpoint-bypass" "$ENODIA_STATE"/.endpoint-bypass-s[2-9] "$ENODIA_STATE"/.endpoint-bypass-s1[0-3]; do
        [ -s "$_rki_store" ] || continue
        _rki_key=$(lbl_endpoint_key "$_rki_store")
        case "$LBL_NL$1$LBL_NL" in *"$LBL_NL$_rki_key$LBL_NL"*) ;; *) continue ;; esac
        sed '/^key=/,$d' "$_rki_store"
        case "$_rki_key" in xray/*|hy2/*|trusttunnel/*)
            _rki_suffix=${_rki_store##*/.endpoint-bypass}
            live_pin_ips "$(cat "$_rki_store")" "/etc/dnsmasq.d/02-altserver$_rki_suffix.conf" ;;
        esac
    done
}
cmd_dns_ips() {
    # A cold rider can start without another edit. A warm one can still own
    # a different address until its publication and kernel rule are retired.
    if [ -n "$1" ]; then
        lbl_cfg_key "$1" || return 1
        key_ips "$1"
        [ -z "${2:-}" ] || endpoint_ip_of "$2"
    else
        _rdi_live=$(have_rules) || return 1
        printf '%s\n' "$_rdi_live" | cut -f2
        key_ips "$(cmd_list | cut -f1)"
    fi
    return 0
}
road_dns_sites() {
    [ -f "$ENODIA_DIR/dns-fwd.sh" ] && { [ -s "$ENODIA_STATE/.dns-fwd" ] || [ -s /tmp/.enodia-dns-fwd.ports ]; }
}
road_dns_admit() {
    # A derived listener has no personal registry. Its resolver is the
    # household one, and the DNS exit's own peer must stay one hop away.
    if [ -s "$ENODIA_STATE/.doh-exit" ] || { [ -s /tmp/.enodia-dns-fwd.ports ] &&
        grep -q '	desync|' /tmp/.enodia-dns-fwd.ports; }; then
        _rda_ips=$(cmd_dns_ips "$1" "${2:-}") || return 1
        for _rda_anchor in $(road_resolver_anchors); do
            case "$LBL_NL$_rda_ips$LBL_NL" in *"$LBL_NL$_rda_anchor$LBL_NL"*)
                echo '[road] Адрес сервера нужен для общего DNS или его выхода. Выберите другой DNS или выход.'
                return 1 ;;
            esac
        done
    fi
    road_dns_sites || return 0
    sh "$ENODIA_DIR/dns-fwd.sh" road "$1" "${2:-}" >/dev/null
    case "$?" in
        0) return 0 ;;
        3) echo '[road] Адрес сервера используется для DNS отдельных сайтов. Выберите для них другой DNS или отключите правило.' ;;
        *) echo '[road] Не удалось проверить правила DNS. Повторите попытку.' ;;
    esac
    return 1
}
hy2_mtu_ok() { [ "$(cat "/sys/class/net/$1/mtu" 2>/dev/null)" -ge 1228 ] 2>/dev/null; }

hy2_warp_notice() {   # exit id, [timeout]
    local _hwn_cfg
    [ -f "$ENODIA_DIR/warp.sh" ] || return 1
    _hwn_cfg=$(slots_enabled | awk -F"$TAB" -v id="$1" '$1==id && $2=="awg" {print $3; exit}')
    [ -n "$_hwn_cfg" ] || return 1
    sh "$ENODIA_DIR/warp.sh" list | awk -F"$TAB" -v c="$_hwn_cfg" '($1 "")==(c "") {ok=1; exit} END {exit !ok}' || return 1
    [ ! -f "$ENODIA_DIR/nf-i18n.sh" ] || . "$ENODIA_DIR/nf-i18n.sh"
    case "$(command -v nf_lang >/dev/null 2>&1 && nf_lang):$2" in
        en:timeout) echo '[road] Hysteria2 handshake timed out through WARP. Choose another road or connect directly.' ;;
        *:timeout)  echo '[road] Тайм-аут рукопожатия Hysteria2 через WARP. Выберите другую дорогу или прямое подключение.' ;;
        en:*)       echo '[road] WARP can drop large Hysteria2 handshake packets. Verify egress after switching.' ;;
        *)          echo '[road] WARP может терять крупные пакеты рукопожатия Hysteria2. После подключения проверьте выход в интернет через сервер.' ;;
    esac
}

# The exits registry — read ONCE per call (each `slots.sh` is a fork). Enabled exits: id⇥transport⇥config⇥fallback.
slots_enabled() { [ -f "$ENODIA_DIR/slots.sh" ] && sh "$ENODIA_DIR/slots.sh" list-enabled 2>/dev/null; }
slots_routing() { [ -f "$ENODIA_DIR/slots.sh" ] && sh "$ENODIA_DIR/slots.sh" list-admitted 2>/dev/null; }

# The ENABLED AmneziaWG exits that run config $1, one id per line. The name is compared AS TEXT (`x ""`): awk takes a `-v` value
# that looks like a number for one, and config «01» was config «1» — it «served as a road» for the other's riders, and clearing
# its road re-raised the other's exit.
exits_on() { "${2:-slots_enabled}" | awk -F"$TAB" -v c="$1" '$2=="awg" && ($3 "") == (c "") { print $1 }'; }
# Does this config SERVE as a road: it runs an enabled AmneziaWG exit somebody rides → that exit's id (empty — it doesn't). The ONLY
# answer: a config can't ride a road while it is one (`set`), and it can't be deleted from under its riders (cgi-bin/action del_server).
# An address of a serving exit must stay direct, no matter whose road its rider uses.
overlap() {   # road endpoint IPv4, optional new rider key
    [ -n "$1" ] || return 0
    for _rok in ${2:-$(cmd_list | cut -f1)}; do
        key_ips "$_rok" | grep -qxF "$1" && { echo "${_rok#awg/}"; break; }
    done
    return 0
}
cmd_clash() {
    [ -n "$(cmd_riders "$1")" ] || return 0
    overlap "$(endpoint_ip_of "$(cfg_path awg "$2")")"
}
cmd_serves() {   # $1 = file
    for _rvm in $(exits_on "$1"); do
        [ -n "$(cmd_riders "$_rvm")" ] && { echo "$_rvm"; return 0; }
    done
    return 0
}
active_transport() { [ -f "$ENODIA_DIR/transport.sh" ] && sh "$ENODIA_DIR/transport.sh" active 2>/dev/null | head -n1 | tr -d ' \t\r'; }
active_cfg() { lbl_active_cfg; }
store_ip() { _rsi=$(head -n1 "$1" 2>/dev/null | tr -d ' \r\n'); is_ip4 "$_rsi" && printf '%s\n' "$_rsi"; }
endpoint_ip_of() {   # $1 = a WireGuard config: its Endpoint when it is an IPv4 literal
    _rei=$(grep -E '^[[:space:]]*Endpoint[[:space:]]*=' "$1" 2>/dev/null | head -n1 | sed 's/^[^=]*=//; s/:[0-9]*[[:space:]]*$//' | tr -d ' \t\r')
    is_ip4 "$_rei" && printf '%s\n' "$_rei"
}
# The address of the MAIN AmneziaWG config (`.active`) — from the config itself, not from «which transport carries»: awg0 rides
# the road both carrying and as the WARM reserve (the watchdog reads the reserve's handshake to see the home server is back —
# without the road a blocked server would never answer it), and the plugin sets its endpoint BEFORE it writes `.transport`.
# A name in Endpoint: the generated awg0.conf holds the address awg_setup resolved; last — the carrying endpoint store.
main_ip() {   # $1 = file of `.active`
    endpoint_ip_of "$ENODIA_STATE/configs/$1.conf" && return 0
    endpoint_ip_of "$ENODIA_STATE/awg0.conf" && return 0
    [ "$(active_transport)" = awg ] && store_ip "$ENODIA_STATE/.endpoint-bypass"
}

masque_profile_ips() {
    jsonfilter -i "$ENODIA_STATE/.masque-profile" "$@" 2>/dev/null | grep -E '^[0-9.]+$'
}
# The exit's OWN server address: its endpoint store while it is up, else its config's IPv4 literal (empty — unknown, a name).
exit_ip() {   # $1 = id, $2 = its config
    if [ "$3" = masque ]; then
        # Both endpoints must stay direct, including during protocol changes.
        _r_ep="$ENODIA_STATE/.endpoint-bypass-s$1"
        if [ -s "$_r_ep" ]; then grep -E '^[0-9.]+$' "$_r_ep"
        else masque_profile_ips -e '@.endpoint_v4' -e '@.endpoint_h2_v4'; fi
        return
    fi
    store_ip "$ENODIA_STATE/.endpoint-bypass-s$1" && return 0
    endpoint_ip_of "$ENODIA_STATE/configs/$2.conf"
}
# Annotate enabled AWG exits with the one-hop check. Keep all their addresses available to the loop guard.
road_exits() {
    { cmd_list; printf '%s\n' "$1"; } | awk -F "$TAB" '
        NF==2 { via[$1]=1; next }
        $2=="masque" && $3=="WARP-MASQUE" { print $0 "\t1" }
        $2=="awg" { print $0 "\t" (!via["awg/" $3]) }'
}
road_peer_stale() {   # exit, configured file; a cold exit can still be selected
    slot_map "$1" || return 1
    if [ "$3" = masque ]; then
        [ -e "/sys/class/net/$SM_MQ" ] || return 1
        ! sh "$ENODIA_DIR/transport-masque.sh" slot-running "$1"
        return
    fi
    command -v awg_peers_match >/dev/null 2>&1 || return 1
    ip link show "$SM_AWG" >/dev/null 2>&1 || return 1
    _rps_awg=${ENODIA_BIN:-/data/usr/app/enodia-bin}/awg
    [ -x "$_rps_awg" ] || _rps_awg=$(command -v awg)
    ! awg_peers_match "$_rps_awg" "$SM_AWG" "$(cfg_path awg "$2")"
}
# Is exit $1 an eligible road (by the registry in $2): enabled, AmneziaWG, its own config rides nothing — and it does NOT go
# to the rider's own server ($3): `to <address> lookup 100N` would catch the road exit's own packets to that address too and send
# them into itself — a loop instead of fail-open (one VPS, two configs — the common case; review s.118).
road_ok() {   # $1 = id, $2 = slots_enabled output, $3 = the rider's address (empty — not checked)
    _rol=$(road_exits "$2" | awk -F"$TAB" -v i="$1" '$1==i && $5 { print $2 "/" $3; exit }')
    [ -n "$_rol" ] || return 1
    _rol_kind=${_rol%%/*}; _rol=${_rol#*/}
    road_peer_stale "$1" "$_rol" "$_rol_kind" && return 2
    [ -z "$3" ] || ! exit_ip "$1" "$_rol" "$_rol_kind" | grep -Fxq "$3"
}
# A DNS underlay must start without asking DNS. Use exactly the slot admission
# and road depth decisions used by carriers. No fallback table is an exit.
dns_exits() {   # enabled (picker) | reserved | admitted | live, [id] -> id, peer, config
    _dx_mode=admitted
    case "$1" in enabled|reserved) _dx_mode=enabled ;; esac
    slot_rows_v "$_dx_mode" "$2" awg && [ -n "$SLOT_ROWS" ] || return 1
    _dx_taken=
    if [ "$1" = enabled ] && [ -s "$STORE" ]; then _dx_taken=$(cmd_dns_ips) || return 1; fi
    road_exits "$SLOT_ROWS" | while IFS="$TAB" read -r _dx_id _ _dx_cfg _ _dx_flat; do
        [ "$_dx_flat" = 1 ] || continue
        _dx_file=$(cfg_path awg "$_dx_cfg") || continue
        # More than one endpoint would leave the other peer(s) unchecked.
        [ "$(grep -icE '^[[:space:]]*Endpoint[[:space:]]*=' "$_dx_file" 2>/dev/null)" = 1 ] || continue
        _dx_peer=$(endpoint_ip_of "$_dx_file") || continue
        case "$LBL_NL$_dx_taken$LBL_NL" in *"$LBL_NL$_dx_peer$LBL_NL"*) continue ;; esac
        if [ "$1" = live ]; then
            road_table_up "$_dx_id" || continue
            slot_map "$_dx_id" && slot_rules_show | slot_rule_rows "$_dx_id" | grep -qxF "$SM_PREF $SM_TABLE" || continue
            road_peer_stale "$_dx_id" "$_dx_cfg" && continue
        fi
        printf '%s\t%s\t%s\n' "$_dx_id" "$_dx_peer" "$_dx_cfg"
    done
}
cmd_eligible() {
    if [ -n "$3" ] && ! slot_admitted "$3"; then return 0; fi
    _rei_id=$(via_of "$1/$2")
    [ -n "$_rei_id" ] || return 0
    road_ok "$_rei_id" "$(slots_routing)" ""; _rei_status=$?
    [ "$_rei_status" != 1 ] || return 0
    printf '%s\n' "$_rei_id"
    return "$_rei_status"
}

# One input stream for the address winners and watchdog dependencies.
carrier_rows() {   # carrier, fallback key, slot, published record, current selection flag
    _rcr_key=$(printf '%s\n' "$4" | lbl_endpoint_key)
    _rcr_live=1
    if [ -z "$_rcr_key" ]; then
        _rcr_key=$2
        case "$2:$4" in awg/*:[0-9]*) ;; *) _rcr_live=0 ;; esac
    fi
    lbl_cfg_key "$_rcr_key" || return 0
    case "$_rcr_key" in
        awg/*)
            if [ "$_rcr_live" = 1 ]; then _rcr_ips=$(printf '%s\n' "$4" | grep -E '^[0-9]')
            else _rcr_ips=$(endpoint_ip_of "$(cfg_path awg "${_rcr_key#*/}")"); fi ;;
        *) _rcr_ips=$({
            _rcr_seed="/etc/dnsmasq.d/02-altserver${3:+-s$3}.conf"
            if [ "$_rcr_live" = 1 ]; then
                printf '%s\n' "$4" | sed '/^key=/,$d'
                live_pin_ips "$4" "$_rcr_seed"
            else
                alt_members "${_rcr_key%%/*}" "$(cfg_path "${_rcr_key%%/*}" "${_rcr_key#*/}")" ips "$_rcr_seed" shared
            fi
        } | sort -u) ;;
    esac
    for _rcr_ip in ${_rcr_ips:--}; do
        printf '%s\t%s\t%s\t%s\t%s\n' "$1" "$_rcr_key" "$_rcr_live" "$_rcr_ip" "$5"
    done
}
rider_rows() {   # carrier, selected key, slot, published record
    _rrr_live=$(printf '%s\n' "$4" | lbl_endpoint_key)
    if [ -z "$2" ]; then
        carrier_rows "$1" '' "$3" "$4" 2   # a legacy publication can own rules without a selected rider
    elif [ -n "$_rrr_live" ] && [ "$_rrr_live" != "$2" ]; then
        carrier_rows "$1" '' "$3" "$4" 0
        carrier_rows "$1" "$2" "$3" '' 1
    else
        carrier_rows "$1" "$2" "$3" "$4" 1
    fi
}
road_main_rows() {
    _rr_record=$(cat "$ENODIA_STATE/.endpoint-bypass" 2>/dev/null)
    _rr_cfg=$(active_cfg)
    if [ ! -e /sys/class/net/awg0 ]; then
        _rr_cfg=''
        case "$(printf '%s\n' "$_rr_record" | lbl_endpoint_key)" in awg/*) _rr_record='' ;; esac
    fi
    _rr_kind=$(head -n1 "$ENODIA_STATE/.transport" 2>/dev/null)
    [ -n "$_rr_kind" ] || _rr_kind=$(active_transport)
    _rr_selected=''
    case "$_rr_kind" in
        awg|'') _rr_selected=${_rr_cfg:+awg/$_rr_cfg} ;;
        xray|hy2|trusttunnel)
            _rr_name=$(head -n1 "$ENODIA_STATE/.$_rr_kind-active" 2>/dev/null | tr -d '\r')
            _rr_selected=${_rr_name:+$_rr_kind/$_rr_name} ;;
    esac
    _rr_main=$(printf '%s\n' "$_rr_record" | lbl_endpoint_key)
    if [ -z "$_rr_main" ] && [ -n "$_rr_cfg" ] && [ "$_rr_selected" = "awg/$_rr_cfg" ]; then
        printf 'main\t%s\t1\t%s\t1\n' "$_rr_selected" "$(main_ip "$_rr_cfg")"
    else
        rider_rows main "$_rr_selected" '' "$_rr_record"
    fi
    if [ -n "$_rr_cfg" ] && [ "$_rr_main" != "awg/$_rr_cfg" ]; then
        [ "$_rr_selected" = "awg/$_rr_cfg" ] || printf 'warm\tawg/%s\t1\t%s\t0\n' "$_rr_cfg" "$(main_ip "$_rr_cfg")"
    fi
}
road_rows() {
    [ ! -f "$ENODIA_STATE/.vpn-deactivated" ] || return 0
    _rr_via=$(cmd_list)
    printf '%s\n' "$_rr_via" | sed "s/^/via$TAB/"
    if [ ! -f "$ENODIA_STATE/.vpn-off" ]; then road_main_rows; fi
    _rr_slots=$(slots_routing)
    road_exits "$_rr_slots" | while IFS="$TAB" read -r _rr_id _rr_kind _rr_file _rr_fb _rr_ok; do
        _rr_addr=$(exit_ip "$_rr_id" "$_rr_file" "$_rr_kind")
        slot_map "$_rr_id" || continue
        case "$_rr_kind" in masque) _rr_dev=$SM_MQ ;; *) _rr_dev=$SM_AWG ;; esac
        _rr_mtu=0; hy2_mtu_ok "$_rr_dev" && _rr_mtu=1
        _rr_stale=0
        if printf '%s\n' "$_rr_via" | grep -q "${TAB}$_rr_id\$" && road_peer_stale "$_rr_id" "$_rr_file" "$_rr_kind"; then _rr_stale=1; fi
        for _rr_ip in ${_rr_addr:--}; do
            printf 'exit\t%s\t%s\t%s\t%s\t%s\t%s\n' "$_rr_id" "$_rr_ok" "$_rr_ip" "$_rr_mtu" "$_rr_stale" "$_rr_kind"
        done
    done
    printf '%s\n' "$_rr_slots" | while IFS="$TAB" read -r _rr_id _rr_kind _rr_file _rr_fb; do
        rider_rows "s$_rr_id" "$_rr_kind/$_rr_file" "$_rr_id" "$(cat "$ENODIA_STATE/.endpoint-bypass-s$_rr_id" 2>/dev/null)"
    done
}
road_resolver_anchors() (
    if [ -f "$ENODIA_DIR/dns-lib.sh" ]; then . "$ENODIA_DIR/dns-lib.sh"; fi
    if [ -f "$ENODIA_DIR/doh-lib.sh" ]; then . "$ENODIA_DIR/doh-lib.sh"; fi
    if command -v dns_now >/dev/null 2>&1; then dns_now anchors; fi
    if [ -s "$ENODIA_STATE/.doh-exit" ] && command -v dns_exit_get >/dev/null 2>&1 && dns_exit_get; then
        dns_exits reserved "$DNS_EXIT_ID" | cut -f2
    fi
)

road_view() {
    [ -s "$STORE" ] || return 0
    # A destination lookup also runs before mangle OUTPUT, so a DNS anchor wins a shared address.
    road_rows | awk -F "$TAB" -v mode="$1" -v dns="$(road_resolver_anchors)" '
        BEGIN { nips=split(dns, ips, /[[:space:]]+/); for (j=1; j<=nips; j++) guard[ips[j]]=1 }
        $1=="via" { via[$2]=$3; serving[$3]=1; next }
        $1=="exit" { exits[$2]=$3; mtu[$2]=$5; stale[$2]=$6; if ((serving[$2] || $7=="masque") && $4!="" && $4!="-") guard[$4]=1; next }
        { tag[++n]=$1; key[n]=$2; live[n]=$3; ip[n]=$4; selected[n]=$5
          if ($3) { published[$1]=1; if ($2~/^hy2\//) quic[$4]=1 } }
        END {
            for (i=1; i<=n; i++) {
                a=ip[i]; r=via[key[i]]
                if (r && exits[r] && tag[i]!="s" r && !(a in guard))
                    candidate[i]=r
                if (live[i] && a!="" && a!="-" && candidate[i] && !stale[r] && !winner[a] && (!quic[a] || mtu[r])) {
                    winner[a]=r
                    if (mode=="want") print a "\t" r "\t" (tag[i]=="warm" ? "main" : tag[i])
                }
            }
            if (mode=="want") exit
            for (i=1; i<=n; i++) {
                t=tag[i]; if (t=="warm") continue
                if (mode=="watchdog" ? selected[i]!=1 : published[t] && !live[i]) continue
                r=winner[ip[i]]
                if (!r) r=candidate[i]
                if (!(t in dep)) { dep[t]=r; rider[t]=key[i] }
                else if (dep[t]!=r) dep[t]=""
            }
            for (i=1; i<=n; i++) {
                t=tag[i]; if (!dep[t]) continue
                printf "%s\t%s",t,dep[t]
                if (mode=="watchdog") printf "\t%s\t%d",rider[t],stale[dep[t]]
                printf "\n"; delete dep[t]
            }
        }'
}
# Our rules in the kernel now: `pref⇥address⇥table`, one line per rule (duplicates included — they are removed as stale).
have_rules() {
    _hrules=$(slot_rules_show) || return 1
    printf '%s\n' "$_hrules" | slot_rule_rows '' '' only
}

road_table_up() {
    slot_map "$1" || return 1
    ip route show table "$SM_TABLE" 2>/dev/null | grep -E "^default dev ($SM_AWG|$SM_MQ)([[:space:]]|$)" | grep -vq ' linkdown'   # not-wan: road table
}

# For each address, the first installed road whose table can forward it.
usable_paths() {
    _rpr=$1
    [ -n "$_rpr" ] || return 0
    _rpu=" "
    for _rpi in $(printf '%s\n' "$_rpr" | awk -v layout="$PBR_LAYOUT" "$PBR_AWK"'$3==tab[byRoad[$1]] && !seen[$1]++ { print byRoad[$1] }' ); do
        if road_table_up "$_rpi"; then
            _rpu="$_rpu$_rpi "
        fi
    done
    printf '%s\n' "$_rpr" | awk -F "$TAB" -v usable="$_rpu" -v layout="$PBR_LAYOUT" "$PBR_AWK"'
        { id=byRoad[$1] }
        $3==tab[id] && index(usable," " id " ") && !seen[$2]++ { print $2 "\t" id }'
}

cmd_paths() { usable_paths "$(have_rules)"; }
road_live_ips() { road_rows | awk -F "$TAB" '$1=="exit" || ($1!="via" && $3) {print $4}' | sort -u; }

road_probe_binding() {   # live exit id, kind, config
    case "$2" in
        awg) _rpb_file=$(cfg_path awg "$3") || return 1 ;;
        masque) _rpb_file="$ENODIA_STATE/.masque-profile" ;;
        *) return 1 ;;
    esac
    _rpb_digest=$(lbl_cfg_digest "$_rpb_file") && [ -n "$_rpb_digest" ] || return 1
    printf '%s\n' "$1/$2/$3/$_rpb_digest" | lbl_sha256
}

# Only live one-hop exits. A temporary route must leave other carriers' dials
# and resolver anchors alone. An existing road can be measured in place.
cmd_probe_exits() (   # rider profile, optional exit id for a fresh observation
    _rpe_slots=$(slots_routing) || return 1
    _rpe_ip=; _rpe_used=
    if [ "$1" != - ]; then
        _rpe_ip=$(endpoint_ip_of "$1") || return 1
        _rpe_routes=$(have_rules) || return 1
        _rpe_used=$(printf '%s\n' "$_rpe_routes" | awk -v ip="$_rpe_ip" '$2==ip {print $3; exit}')
        if [ -z "$_rpe_used" ] && road_live_ips | grep -Fxq "$_rpe_ip"; then return 0; fi
        road_resolver_anchors | grep -Fxq "$_rpe_ip" && return 0
    fi
    while IFS="$TAB" read -r _rpe_id _rpe_kind _rpe_cfg _rpe_fb; do
        [ -z "${2:-}" ] || [ "$_rpe_id" = "$2" ] || continue
        road_table_up "$_rpe_id" && road_ok "$_rpe_id" "$_rpe_slots" "$_rpe_ip" || continue
        if [ "$1" = - ]; then printf '%s\n' "$_rpe_id"; continue; fi
        [ -z "$_rpe_used" ] || [ "$_rpe_used" = "$SM_TABLE" ] || continue
        _rpe_binding=$(road_probe_binding "$_rpe_id" "$_rpe_kind" "$_rpe_cfg") || continue
        _rpe_cap=$(road_mtu_cap "$_rpe_id" "$_rpe_kind" "$1") || continue
        _rpe_name=$(sh "$ENODIA_DIR/slots.sh" show "$_rpe_id" | cut -f2 | base64 -d 2>/dev/null | tr '\t\r\n' '   ')
        printf '%s\t%s\t%s\t%s\n' "$_rpe_id" "$_rpe_binding" "$_rpe_cap" "${_rpe_name:-$_rpe_cfg}"
    done <<EOF
$_rpe_slots
EOF
)

# Address, exit, source. A probe can use a saved road only where no permanent rule
# stands. A temporary kernel rule must also leave existing carriers' dials alone.
cmd_probe_paths() {   # <kind/file> <bound|temporary> <address>...
    _rpp_key=$1; _rpp_mode=$2; shift 2
    _rpp_rules=$(have_rules) || return 1
    _rpp_live=$(usable_paths "$_rpp_rules")
    _rpp_id=$(via_of "$_rpp_key")
    _rpp_ready=
    for _rpp_ip do
        is_ip4 "$_rpp_ip" || return 1
        _rpp_hit=$(printf '%s\n' "$_rpp_live" | awk -F "$TAB" -v a="$_rpp_ip" '$1==a {print $2; exit}')
        if [ -n "$_rpp_hit" ]; then
            printf '%s\t%s\tinstalled\n' "$_rpp_ip" "$_rpp_hit"
            continue
        fi
        printf '%s\n' "$_rpp_rules" | awk -F "$TAB" -v a="$_rpp_ip" '$2==a{found=1; exit} END{exit !found}' && return 1
        if [ -z "$_rpp_ready" ]; then
            [ -n "$_rpp_id" ] && [ ! -f "$ENODIA_STATE/.vpn-off" ] && road_table_up "$_rpp_id" &&
                road_ok "$_rpp_id" "$(slots_enabled)" "" || return 1
            _rpp_edge=$(exit_ip "$_rpp_id" "$_rol" "$_rol_kind")
            if [ "$_rpp_mode" = temporary ]; then
                _rpp_protected=$(road_live_ips)
            fi
            _rpp_ready=1
        fi
        printf '%s\n' "$_rpp_edge" | grep -Fxq "$_rpp_ip" && return 1
        if [ "$_rpp_mode" = temporary ] && printf '%s\n' "$_rpp_protected" | grep -qxF "$_rpp_ip"; then return 2; fi
        printf '%s\t%s\tsaved\n' "$_rpp_ip" "$_rpp_id"
    done
}

# Serialize temporary installation with live publication's wire pass.
cmd_probe_wire() (
    lbl_lock_take "$WLOCK" 'road\.sh' || exit 3
    trap 'lbl_lock_drop "$WLOCK"' EXIT
    trap 'exit 3' HUP INT TERM PIPE
    _rpw_key=$1; _rpw_expected=$2; shift 2
    _rpw_paths=$(cmd_probe_paths "$_rpw_key" temporary "$@") || exit "$?"
    # DNS ran outside WLOCK. Check every selected table (including a
    # permanent rule that won) before installing any temporary rules.
    while IFS="$TAB" read -r _rpw_ip _rpw_id _rpw_src; do
        [ "$_rpw_id" = "$_rpw_expected" ] || exit 6
    done <<EOF
$_rpw_paths
EOF
    _rpw_dns=$(road_resolver_anchors)
    _rpw_n=0
    while IFS="$TAB" read -r _rpw_ip _rpw_id _rpw_src; do
        [ "$_rpw_src" = saved ] || continue
        printf '%s\n' "$_rpw_dns" | tr ' ' '\n' | grep -qxF "$_rpw_ip" && exit 6
        ip rule add to "$_rpw_ip/32" iif lo lookup "$(slot_table "$_rpw_id")" pref 88 2>/dev/null || exit 5
        _rpw_n=$((_rpw_n + 1))
    done <<EOF
$_rpw_paths
EOF
    printf '%s\n' "$_rpw_n"
)

road_probe_reap() {
    _rpr_rules=$(ip rule show 2>/dev/null) || return 0
    if printf '%s\n' "$_rpr_rules" | grep -q '^88:'; then
        if [ -d "$XT_ROAD_LOCK" ] && lbl_lock_live "$XT_ROAD_LOCK" xray-test; then
            for _rpr_ip in $(road_live_ips); do lbl_rule_sweep 88 iif lo to "$_rpr_ip/32"; done
        else
            lbl_rule_sweep 88 iif lo
        fi
    fi
    if printf '%s\n' "$_rpr_rules" | grep -q '^51:' &&
       { [ ! -d "$TRY_LOCK" ] || ! lbl_lock_live "$TRY_LOCK" "$TRY_LOCK_HOLDERS"; } &&
       lbl_lock_take "$TRY_LOCK" "$TRY_LOCK_HOLDERS"; then
        lbl_rule_sweep 51
        lbl_lock_drop "$TRY_LOCK"
    fi
}

cmd_probe_reap() (
    lbl_lock_take "$WLOCK" 'road\.sh' || exit 0
    trap 'lbl_lock_drop "$WLOCK"' EXIT
    trap 'exit 0' HUP INT TERM PIPE
    road_probe_reap
)

cmd_main_path() {   # kind, active config (legacy AWG fallback)
    _rmp_paths=$(cmd_paths)
    [ -n "$_rmp_paths" ] || return 0
    _rmp_record=$(cat "$ENODIA_STATE/.endpoint-bypass" 2>/dev/null)
    if [ -n "$(printf '%s\n' "$_rmp_record" | lbl_endpoint_key)" ]; then
        _rmp_ips=$(carrier_rows main "" "" "$_rmp_record" 1 | cut -f4)
    elif [ "$1" = awg ]; then _rmp_ips=$(main_ip "$2")
    else _rmp_ips=$(printf '%s\n' "$_rmp_record" | grep -E '^[0-9]'); fi
    # Only report one path if it carries every published address for this carrier.
    printf '%s\nmain\n%s\n' "$_rmp_paths" "$_rmp_ips" | awk -F "$TAB" '
        $0=="main" { main=1; next }
        !main { path[$1]=$2; next }
        NF { if (!path[$1] || (id && id!=path[$1])) { mixed=1; exit }; id=path[$1] }
        END { if (id && !mixed) print id }'
}

road_route_add() {
    _rra_dst="$1/32"
    slot_map "$2" || return 1
    if slot_new_table "$SM_TABLE"; then
        road_table_up "$2" || ip_routes_absent "$SM_TABLE" || return 1
    fi
    set -- ip rule add to "$_rra_dst" lookup "$SM_TABLE" pref "$SM_ROAD"
    if command -v xrd_route_run >/dev/null 2>&1; then xrd_route_run road "$_rra_dst" "$@"; else "$@"; fi
}
cmd_wire() {
    _rwchg=""; _rwfail=0
    _rwerr="[road] не удалось применить правила дороги — повторите выбор"
    # A failed clear can leave a rule after the last saved row is gone.
    if [ ! -s "$STORE" ] && [ ! -d "$WLOCK" ]; then
        _rwh=$(ip rule show 2>/dev/null) || { echo "$_rwerr"; return 1; }
        printf '%s\n' "$_rwh" | grep -qE '^(51|([78][2-7]|88)):' || return 0
    fi
    if [ "${1:-}" != held ]; then
        lbl_lock_take "$WLOCK" 'road\.sh' || { echo "[road] правила дорог сейчас пересобирает другая операция — повторите"; return 1; }
    fi
    road_probe_reap
    _rwh=$(have_rules) || { lbl_lock_drop "$WLOCK"; echo "$_rwerr"; return 1; }
    _rww=$(road_view want | cut -f1,2)
    # A newly published address can bypass every site MARK. Park its
    # suffixes before changing the first route, even on a carrier restart.
    if [ -n "$_rww" ] && road_dns_sites; then
        while IFS="$TAB" read -r _rwt _rwid; do
            case "$_rwh" in *"$TAB$_rwt$TAB"*) continue ;; esac
            sh "$ENODIA_DIR/dns-fwd.sh" replay held road >/dev/null ||
                { lbl_lock_drop "$WLOCK"; echo "$_rwerr"; return 1; }
            break
        done <<EOF
$_rww
EOF
    fi
    # Stale or duplicate: everything that isn't wanted exactly once.
    _rwseen=""; _rwstale=""
    while IFS="$TAB" read -r _rwp _rwt _rwl; do
        [ -n "$_rwp" ] || continue
        slot_from_road "$_rwp" || continue; _rwid=$SM_ID
        _rwk="$_rwt$TAB$_rwid"
        if [ "$_rwl" = "$SM_TABLE" ] && printf '%s\n' "$_rww" | grep -qxF "$_rwk" && ! printf '%s\n' "$_rwseen" | grep -qxF "$_rwk"; then
            _rwseen="$_rwseen$LBL_NL$_rwk"; continue
        fi
        _rwstale="$_rwstale$LBL_NL$_rwp$TAB$_rwt$TAB$_rwl"
    done <<EOF
$_rwh
EOF
    # Put the replacement lookup in place before retiring the old one. If it
    # cannot be added, keep the old path for that destination only.
    _rwblocked=""
    while IFS="$TAB" read -r _rwt _rwid; do
        [ -n "$_rwt" ] || continue
        printf '%s\n' "$_rwseen" | grep -qxF "$_rwt$TAB$_rwid" && continue
        if road_route_add "$_rwt" "$_rwid" 2>/dev/null; then _rwchg="$_rwchg $_rwt"
        else _rwfail=1; _rwblocked="$_rwblocked $_rwt"; fi
    done <<EOF
$_rww
EOF
    while IFS="$TAB" read -r _rwp _rwt _rwl; do
        [ -n "$_rwp" ] || continue
        case "$_rwblocked " in *" $_rwt "*) continue ;; esac
        if ip rule del pref "$_rwp" to "$_rwt" lookup "$_rwl" 2>/dev/null; then _rwchg="$_rwchg $_rwt"
        else _rwfail=1; fi
    done <<EOF
$_rwstale
EOF
    lbl_lock_drop "$WLOCK"
    # A flow already set up toward the server kept its old path (and its NAT binding): flush the changed addresses only.
    _rwmoved=$(printf '%s\n' $_rwchg | sort -u)
    for _rwt in $_rwmoved; do ct_flush_dst "$_rwt"; done
    if [ "$_rwfail" != 0 ]; then
        [ -z "$_rwchg" ] || mtu_fix_moved "$_rwmoved"
        echo "$_rwerr"
        return 1
    fi
    cmd_mtu_fix
    return 0
}
cmd_unwire() {
    have_rules | while IFS="$TAB" read -r _rup _rut _rul; do
        ip rule del pref "$_rup" to "$_rut" lookup "$_rul" 2>/dev/null && ct_flush_dst "$_rut"
    done
    return 0
}

cmd_off_clean() {
    _roc_have=$(have_rules) || return 1
    _roc_want=$(road_view want | awk -F "$TAB" -v OFS="$TAB" -v layout="$PBR_LAYOUT" "$PBR_AWK"'{print road[$2],$1,tab[$2]}')
    [ "$(printf '%s\n' "$_roc_have" | sort)" = "$(printf '%s\n' "$_roc_want" | sort)" ]
}

# MTU ceiling of a config on its road: the road's LIVE interface MTU (the fact; nothing to cap by while it is down — the
# rider's packets go direct then) − OVERHEAD − the config's S4 (AmneziaWG 2.0 pads every transport packet by S4 bytes).
cmd_mtu_cap() {   # $1 = kind, $2 = file
    [ "$1" = awg ] && lbl_cfg_key "$1/$2" || return 0
    _rmv=$(via_of "$1/$2"); [ -n "$_rmv" ] || return 0
    # Only a road that WORKS caps: one `road_ok` refuses (the same server, a road that rides a road) has no rule — the packets go
    # directly, and lowering the MTU there would only slow the carrier (review s.118, round 2).
    _rma=$(endpoint_ip_of "$ENODIA_STATE/configs/$2.conf"); [ -z "$_rma" ] && [ "$2" = "$(active_cfg)" ] && _rma=$(main_ip "$2")
    _rm_slots=$(slots_routing)
    if [ -f "$ENODIA_STATE/.vpn-off" ]; then
        printf '%s\n' "$_rm_slots" | awk -F "$TAB" -v cfg="$2" '$2=="awg" && $3==cfg {found=1} END {exit !found}' || return 0
    fi
    road_ok "$_rmv" "$_rm_slots" "$_rma" || return 0
    road_mtu_cap "$_rmv" "$_rol_kind" "$ENODIA_STATE/configs/$2.conf" || return 0
}
road_mtu_cap() {   # live exit id, kind, rider profile
    slot_map "$1" || return 1
    case "$2" in masque) _rm_dev=$SM_MQ ;; *) _rm_dev=$SM_AWG ;; esac
    _rmu=$(cat "/sys/class/net/$_rm_dev/mtu" 2>/dev/null | tr -cd '0-9'); [ -n "$_rmu" ] || return 1
    _rms=$(lbl_conf_s4 "$3") || return 1
    _rmc=$((_rmu - OVERHEAD - ${_rms:-0}))
    [ "$_rmc" -ge 576 ] 2>/dev/null || _rmc=576
    printf '%s\n' "$_rmc"
}
lower_mtu() {   # $1 = iface, $2 = kind/file — lower to the ceiling, never raise
    case "${_rf_only:- all }" in *" all "*|*" $1:$2 "*) ;; *) return 0 ;; esac
    [ -r "/sys/class/net/$1/mtu" ] || return 0
    _rlc=$(cmd_mtu_cap "${2%%/*}" "${2#*/}"); [ -n "$_rlc" ] || return 0
    _rlm=$(cat "/sys/class/net/$1/mtu" 2>/dev/null | tr -cd '0-9')
    [ -n "$_rlm" ] && [ "$_rlm" -gt "$_rlc" ] 2>/dev/null && ip link set dev "$1" mtu "$_rlc" 2>/dev/null
    return 0
}
cmd_mtu_fix() {
    [ -s "$STORE" ] || return 0
    _rf_only=${1:-}
    if [ ! -f "$ENODIA_STATE/.vpn-off" ]; then
        _rfc=$(active_cfg)
        [ -n "$_rfc" ] && lower_mtu awg0 "awg/$_rfc"   # carrying or the warm reserve — both ride the road
    fi
    slots_routing | while IFS="$TAB" read -r _rfid _rft _rfcfg _rffb; do
        [ "$_rft" = awg ] && lower_mtu "awg$_rfid" "awg/$_rfcfg"
    done
    return 0
}

# After a partial write, use the installed lookup. A retained old road must
# not acquire the new road's ceiling.
mtu_fix_moved() {
    _rf_moved=$({ road_rows; echo paths; cmd_paths; } | awk -F "$TAB" -v changed="$1" '
        BEGIN { n=split(changed,a,"\n"); for (i=1;i<=n;i++) moved[a[i]]=1 }
        $0=="paths" { paths=1; next }
        paths { installed[$1]=$2; next }
        $1=="via" { via[$2]=$3; next }
        $3==1 && $2~/^awg\// && moved[$4] {
            dev=($1=="main" || $1=="warm") ? "awg0" : "awg" substr($1,2)
            rider[dev ":" $2 SUBSEP $4]=$2
        }
        END { for (r in rider) {
            split(r,p,SUBSEP)
            if (installed[p[2]] && installed[p[2]]==via[rider[r]]) printf " %s ",p[1]
        }}')
    [ -z "$_rf_moved" ] || cmd_mtu_fix "$_rf_moved"
}

# The road exit of a running carrier (watchdog: «main dead and its road dead ⇒ heal the road, not the server»).
cmd_carrier() {   # $1 = main | 2..13
    case "$1" in
        main) road_view carriers | awk -F"$TAB" '$1=="main" { print $2; exit }' ;;
        [2-9]|1[0-3]) road_view carriers | awk -F"$TAB" -v c="s$1" '$1==c { print $2; exit }' ;;
    esac
    return 0
}

road_expect() {   # kind/file, expected digest
    _rex_file=$(cfg_path "${1%%/*}" "${1#*/}") && lbl_cfg_matches "$_rex_file" "$2" ||
        { echo '[road] Конфиг изменился. Обновите список серверов.'; return 1; }
}
put() (   # kind/file, road id (empty = drop), expected exit config, rider digest, exit digest
    lbl_lock_take "$LOCK" "$ROAD_HOLDERS" || { echo "[road] дороги сейчас правит другая операция — повторите"; return 1; }
    _rpr_lease=0; _rpr_registry=0
    road_put_unlock() {
        [ "$_rpr_lease" != 1 ] || cfg_row_unlock "$$" >/dev/null 2>&1
        [ "$_rpr_registry" != 1 ] || sh "$ENODIA_DIR/slots.sh" road-unlock "$$" >/dev/null 2>&1
        lbl_lock_drop "$LOCK"
    }
    trap 'road_put_unlock' EXIT
    trap 'exit 1' HUP INT TERM PIPE
    # Keep the selected row in place until the rider is visible to slot_road_guard.
    if [ -n "$2" ]; then
        _rpr_registry=1
        sh "$ENODIA_DIR/slots.sh" road-lock "$$" ||
            { echo '[road] реестр выходов занят другой операцией — повторите'; return 1; }
    fi
    if [ -n "${4:-}" ]; then
        cfg_row_edit_lock "$$" >/dev/null 2>&1 ||
            { echo 'Идёт обновление подписок — повторите действие.'; return 1; }
        _rpr_lease=1
        road_expect "$1" "$4" || return 1
        if [ -n "${5:-}" ]; then road_expect "awg/$3" "$5" || return 1; fi
    fi
    if [ -n "$2" ] && [ "$(sh "$ENODIA_DIR/slots.sh" show "$2" 2>/dev/null | cut -f3,4,6)" != "${6:-awg}$TAB$3${TAB}on" ]; then
        echo "[road] выход №$2 изменился — выберите дорогу заново"; return 1
    fi
    [ -z "${4:-}" ] || [ "$(via_of "$1")" != "$2" ] || return 0
    [ -z "$2" ] || road_dns_admit "$1" "${ROAD_PROBE_FILE:-}" || return 1
    if [ -n "${ROAD_PROBE_FILE:-}" ]; then
        _rpr_observed=$(cmd_probe_exits "$ROAD_PROBE_FILE" "$2" | cut -f2)
        [ -n "$_rpr_observed" ] && [ "$_rpr_observed" = "$ROAD_PROBE_BINDING" ] || return 1
        _rpr_dst="configs/${1#*/}.conf"
        if [ -e "$ENODIA_STATE/$_rpr_dst" ] || [ -L "$ENODIA_STATE/$_rpr_dst" ]; then
            cmp -s "$ENODIA_STATE/$_rpr_dst" "$ROAD_PROBE_FILE" || return 1
            [ "$(via_of "$1")" != "$2" ] || return 0
        fi
        _rpr_stage=${ROAD_PROBE_FILE%/*}/road-store
        if [ -f "$STORE" ]; then cp "$STORE" "$_rpr_stage" || return 1; fi
        lbl_write "$_rpr_stage" "$1" "$2" "$KEY_RE" || return 1
        sh "$ENODIA_DIR/transport.sh" select-edit "$_rpr_dst" "$ROAD_PROBE_FILE" .cfg-via "$_rpr_stage"
        return
    fi
    lbl_write "$STORE" "$1" "$2" "$KEY_RE" || { echo "[road] не удалось записать дорогу (место на разделе?)"; return 1; }
)

# Who runs this config right now: `main` (carrying), `warm` (awg0 as the reserve) and/or exit ids, one per line — the re-raise
# targets when its road is cleared.
runners() {   # $1 = file
    if [ ! -f "$ENODIA_STATE/.vpn-off" ] && [ -e /sys/class/net/awg0 ] && [ "$(active_cfg)" = "$1" ]; then
        if [ "$(active_transport)" = awg ]; then echo main
        else echo warm; fi
    fi
    exits_on "$1" slots_routing
}

cmd_set() {   # kind, file, id | "", optional rider digest, observed exit config and digest
    lbl_cfg_key "$1/$2" || { echo "[road] дорога доступна для конфигов AmneziaWG, Xray, Hysteria2 и TrustTunnel"; return 1; }
    # The panel and WARP normally lend us their switch lease. A standalone
    # setter must exclude a DNS save through both the check and the write.
    if [ -n "${ROAD_PROBE_FILE:-}" ] || [ -f "$ENODIA_DIR/dns-fwd.sh" ] || [ -s "$ENODIA_STATE/.doh-exit" ]; then
        switch_inherit_or_hold || { echo '[road] дороги сейчас правит другая операция — повторите'; return 1; }
        if [ "$DL_HOLD_MINE" = 1 ]; then
            trap '[ "$(cat "$DL_SWITCH_LOCK" 2>/dev/null)" != "$$" ] || rm -f "$DL_SWITCH_LOCK"' EXIT
            trap 'exit 1' HUP INT TERM PIPE
        fi
    fi
    [ -z "${4:-}" ] || road_expect "$1/$2" "$4" || return 1
    _rso=$(via_of "$1/$2")
    _rsc=${5:-}
    if [ -n "${5:-}${6:-}" ]; then
        [ -n "$3" ] && [ -n "$4" ] && lbl_cfg_key "awg/$5" && [ -n "$6" ] || return 1
    fi
    if [ -n "$3" ] && [ "$_rso" != "$3" ]; then
        # The file is needed to SET a road; a road of a removed file is still cleared below (else its exit stays «ridden»).
        _rsfile=${ROAD_PROBE_FILE:-$(cfg_path "$1" "$2")}
        [ -f "$_rsfile" ] || { echo "[road] нет конфига «$2»"; return 1; }
        case "$3" in [2-9]|1[0-3]) ;; *) echo "[road] номер выхода — от 2 до 13"; return 1 ;; esac
        _rsl=$([ -f "$ENODIA_DIR/slots.sh" ] && sh "$ENODIA_DIR/slots.sh" show "$3" 2>/dev/null)
        [ -n "$_rsl" ] || { echo "[road] выхода №$3 нет"; return 1; }
        [ "$(printf '%s' "$_rsl" | cut -f6)" = on ] || { echo "[road] выход №$3 выключен — включите его, тогда он станет дорогой"; return 1; }
        _rs_kind=$(printf '%s' "$_rsl" | cut -f3)
        case "$_rs_kind" in awg|masque) ;; *) echo "[road] выберите выход AmneziaWG или WARP · MASQUE"; return 1 ;; esac
        _rsc=$(printf '%s' "$_rsl" | cut -f4)
        [ -z "${5:-}" ] || [ "$_rsc" = "$5" ] || { echo "[road] выход №$3 изменился — выберите дорогу заново"; return 1; }
        [ "$_rs_kind/$_rsc" != "$1/$2" ] || { echo "[road] выход №$3 работает на этом же конфиге — по самому себе ехать нельзя"; return 1; }
        road_ok "$3" "$(printf '%s\n' "$_rsl" | cut -f1,3-5)" ""
        case "$?" in
            1) echo "[road] выход №$3 сам едет по дороге — выберите выход, который идёт напрямую"; return 1 ;;
            2) echo "[road] выход №$3 ещё работает с прежним сервером — переподнимите выход"; return 1 ;;
        esac
        # This config serves as somebody's road (it runs exit M, and M has riders): it can't ride one itself.
        _rsm=$([ "$1" != awg ] || cmd_serves "$2")
        [ -z "$_rsm" ] || { echo "[road] этот конфиг сам служит дорогой (выход №$_rsm) — дорога бывает только в один шаг"; return 1; }
        _rsh=$(if [ "$1" = awg ]; then grep -E '^[[:space:]]*Endpoint[[:space:]]*=' "$_rsfile" | sed 's/[[:space:]]*#.*//; s/:[0-9]*[[:space:]]*$//'; else alt_members "$1" "$_rsfile" hosts ""; fi)
        case "$_rsh" in *:*) echo "[road] дорога к серверу доступна только по IPv4 — в конфиге адрес IPv6"; return 1 ;; esac
        if [ "$1" = hy2 ]; then
            slot_map "$3" || return 1
            case "$_rs_kind" in masque) _rs_dev=$SM_MQ ;; *) _rs_dev=$SM_AWG ;; esac
            hy2_mtu_ok "$_rs_dev" || { echo "[road] Hysteria2 нужен больший MTU пути"; return 1; }
        fi
        _rse=$(exit_ip "$3" "$_rsc" "$_rs_kind")
        _rs_conflict=$(for _ep in $_rse; do overlap "$_ep"; done)
        if [ -n "$_rs_conflict" ] && [ -z "$(cmd_riders "$3")" ]; then
            echo "[road] выход №$3 уже нужен серверу $_rs_conflict по другой дороге — выберите выход к другому серверу"; return 1
        fi
        while IFS="$TAB" read -r _rsi _rst _rsk _rsf; do
            { [ "$_rst" = awg ] || [ "$_rst" = masque ]; } && { [ "$_rsi" = "$3" ] || [ -n "$(cmd_riders "$_rsi")" ]; } || continue
            _rsx=$(exit_ip "$_rsi" "$_rsk" "$_rst"); [ -n "$_rsx" ] || continue
            [ -n "$(for _ep in $_rsx; do overlap "$_ep" "$1/$2"; done)" ] || continue
            echo "[road] выход №$_rsi идёт к тому же серверу ($_rsx) — его пакеты к серверу пошли бы сами в себя; выберите выход к другому серверу"; return 1
        done <<EOF
$(slots_enabled)
EOF
    fi
    if [ -n "${ROAD_PROBE_FILE:-}" ]; then
        # Always revalidate a measured exit at explicit publication. The staged
        # profile and the road row share the existing selection journal.
        _rsrow=$(slots_routing | awk -F "$TAB" -v id="$3" '$1==id {print $2 "\t" $3; exit}')
        [ -n "$_rsrow" ] || return 1
        put "$1/$2" "$3" "${_rsrow#*"$TAB"}" '' '' "${_rsrow%%"$TAB"*}"
        return
    elif ! { [ "$_rso" = "$3" ] && [ -z "${4:-}" ]; }; then
        put "$1/$2" "$3" "${_rsc:-}" "${4:-}" "${6:-}" "${_rs_kind:-awg}" || return 1
    fi
    cmd_wire || return 1
    if [ "$1" = hy2 ] && [ -n "$3" ]; then hy2_warp_notice "$3" "" || :; fi
    if [ "$_rso" = "$3" ] && [ -z "$_rwchg" ]; then
        if [ -n "$3" ]; then echo "[road] дорога уже через выход №$3"
        else echo "[road] дороги и так нет — сервер идёт напрямую"; fi
        return 0
    fi
    if [ "$1" = awg ]; then
        # THE PATH TO THE SERVER HAS JUST CHANGED — whoever runs this config is brought in line with it NOW (BE7000, the walk of
        # 12.10.2026, both halves):
        #  * the road is CLEARED under a live carrier — its MTU was lowered for the road, and its raise is the only writer of the
        #    due value: a REAL re-raise. For an exit that is slot-down + slot-up: a bare `slot-up` of a live exit is the plugin's
        #    warm path, which writes no MTU — awg3 stayed at 1188 under a config (and a panel) that said 1376;
        #  * an exit of this config whose carrier is DOWN (the watchdog took it down: its server did not answer by the OLD path)
        #    is asked by the new one at once — `slot-probe`, the watchdog's own return probe: the carrier comes back only when the
        #    server answers, a silent one changes nothing and costs no flush. Without it the exit waited out the backoff its
        #    failures on the old path had earned (4 min on the walk, up to 30) — under a road set exactly to bring it back.
        # A live carrier that GETS a road needs nothing here: `wire` above has moved its flow and lowered its MTU.
        for _rsr in $(runners "$2"); do
            case "$_rsr" in
                main)
                    if [ -z "$3" ]; then sh "$ENODIA_DIR/transport.sh" restart >/dev/null 2>&1
                    elif command -v udp_post_up >/dev/null 2>&1; then udp_post_up; fi ;;
                warm) [ -n "$3" ] || sh "$ENODIA_DIR/transport.sh" rewarm awg >/dev/null 2>&1 ;;
                *)  if [ ! -e "/sys/class/net/awg$_rsr" ]; then
                        sh "$ENODIA_DIR/transport.sh" slot-probe "$_rsr" >/dev/null 2>&1
                    elif [ -z "$3" ]; then
                        sh "$ENODIA_DIR/transport.sh" slot-down "$_rsr" >/dev/null 2>&1
                        sh "$ENODIA_DIR/transport.sh" slot-up "$_rsr" >/dev/null 2>&1
                    fi ;;
            esac
        done
    elif [ ! -f "$ENODIA_STATE/.vpn-off" ]; then
        _rs_live=$(lbl_endpoint_key "$ENODIA_STATE/.endpoint-bypass")
        if [ "$_rs_live" = "$1/$2" ] || { [ -z "$_rs_live" ] && [ "$(active_transport)" = "$1" ] && [ "$(head -n1 "$ENODIA_STATE/.$1-active" 2>/dev/null)" = "$2" ]; }; then
            sh "$ENODIA_DIR/transport.sh" restart >/dev/null 2>&1
        fi
        for _rsr in $(slots_enabled | awk -F"$TAB" -v k="$1/$2" '$2 "/" $3 == k {print $1}'); do
            sh "$ENODIA_DIR/transport.sh" slot-down "$_rsr" >/dev/null 2>&1
            sh "$ENODIA_DIR/transport.sh" slot-up "$_rsr" >/dev/null 2>&1
        done
    fi
    if [ -n "$3" ]; then echo "[road] дорога к серверу — через выход №$3"; else echo "[road] дорога снята — сервер идёт напрямую"; fi
    return 0
}

cmd_mv() {   # $1 = kind, $2 = old, $3 = new
    lbl_cfg_key "$1/$2" && lbl_cfg_key "$1/$3" || return 0
    lbl_lock_take "$LOCK" "$ROAD_HOLDERS" || { echo "[road] дороги сейчас правит другая операция — повторите"; return 1; }
    _rmvv=$(via_of "$1/$2")
    _rmvr=0
    if [ -n "$_rmvv" ]; then
        lbl_commit_out "$STORE" awk -F "$TAB" -v old="$1/$2" -v new="$1/$3" -v id="$_rmvv" '$1!=old && $1!=new; END {print new "\t" id}' "$STORE"
        _rmvr=$?
    fi
    lbl_lock_drop "$LOCK"
    [ "$_rmvr" = 0 ] || { echo "[road] не удалось перенести дорогу"; return 1; }
    [ -z "$_rmvv" ] || cmd_wire >/dev/null
    return 0
}

# Stage the road map before publishing the registry. A rejected registry leaves roads and peer files alone.
cmd_import() (
    command -v bk_roads_archive >/dev/null 2>&1 || { echo "Не установлен backup-lib.sh." >&2; exit 1; }
    _rik=$(lbl_cfg_keys "$1")
    _ri_mine=0
    if [ -n "${2:-}" ] && [ "$(cat "$LOCK/pid" 2>/dev/null)" = "$2" ] && pid_runs "$2" 'cgi-bin/backup'; then
        :
    else
        lbl_lock_take "$LOCK" "$ROAD_HOLDERS" || exit 1
        _ri_mine=1
    fi
    _ri_stage="$STORE.$$.new"
    _bk_restore_dir=''
    trap 'bk_restore_end rollback; rm -f "$_ri_stage"; [ "$_ri_mine" != 1 ] || lbl_lock_drop "$LOCK"' EXIT
    trap 'exit 1' HUP INT TERM PIPE
    _ri_before=""
    [ ! -e "$ENODIA_STATE/.slots" ] || _ri_before=$(cat "$ENODIA_STATE/.slots") || exit 1
    if [ "$_ri_mine" = 0 ] && [ "$#" -ge 3 ]; then _ri_ids=$3
    else _ri_ids=$(bk_road_changed_slots "$1") || exit 1; fi
    _ri_new=$(printf '%s\n' "$_ri_before" | awk -F "$TAB" '{had[$1]=1} END {for (i=2; i<=13; i++) if (!(i in had)) printf "%s ", i}') || exit 1
    _ri_local=$(cmd_list)
    _ri_archive=$(bk_roads_archive "$1/.cfg-via") || exit 1
    _ri_rows=$(bk_road_rows "$_ri_archive" "$_ri_local" "$_ri_ids" "$_rik" live "$_ri_new") || exit 1
    _ri_registry="$1/.slots"; [ -f "$_ri_registry" ] || _ri_registry="$ENODIA_STATE/.slots"
    [ -f "$_ri_registry" ] || _ri_registry=/dev/null
    _ri_next=$(bk_road_graph "$_ri_registry" - <<EOF
$(printf '%s\n' "$_ri_rows" | awk -F "$TAB" '$1=="keep"' | cut -f2-)
EOF
    ) || exit 1
    [ "$_ri_next" = "$_ri_local" ] || lbl_commit "$_ri_stage" "$_ri_next" || exit 1
    [ "$_ri_mine" != 1 ] || bk_restore_begin "$1" || exit 1
    if [ -f "$1/.slots" ] || [ -n "$_ri_before" ]; then
        sh "$ENODIA_DIR/slots.sh" restore-registry "$1/.slots" "$_ri_before" "$1/.vpn-off" "$1" "${2:-}" "$_ri_ids" || exit 1
    elif [ -n "${2:-}" ]; then
        cfg_restore_lock "$2" || exit 1
    elif [ -f "$1/.vpn-off" ]; then
        bk_restore_copy "$1/.vpn-off" "$ENODIA_STATE/.vpn-off" || exit 1
    fi
    if [ "$_ri_next" != "$_ri_local" ]; then
        if [ -n "$_ri_next" ]; then mv -f "$_ri_stage" "$STORE" || exit 1; else rm -f "$STORE" || exit 1; fi
    fi
    bk_restore_end commit || exit 1
    trap - EXIT HUP INT TERM PIPE
    [ "$_ri_mine" != 1 ] || lbl_lock_drop "$LOCK"
    # The restore CGI wires roads once its entire batch has committed.
    [ "$_ri_mine" != 1 ] || cmd_wire >/dev/null || true
    printf '%s\n' "$_ri_rows" | awk -F "$TAB" '$1=="drop"' | cut -f2-
)
restore_road_lock() {
    pid_runs "$1" 'cgi-bin/backup' && lbl_lock_take "$LOCK" "$ROAD_HOLDERS" "$1"
}
restore_road_unlock() {
    [ -n "$1" ] && [ "$(cat "$LOCK/pid" 2>/dev/null)" = "$1" ] && lbl_lock_drop "$LOCK"
}
cmd_merge() {
    [ -f "$1" ] || { echo "[road] нет файла $1"; return 1; }
    lbl_lock_take "$LOCK" "$ROAD_HOLDERS" || { echo "[road] дороги сейчас правит другая операция — повторите"; return 1; }
    lbl_merge "$STORE" "$1" "$KEY_RE"; _rgr=$?
    lbl_lock_drop "$LOCK"
    [ "$_rgr" = 0 ] || { echo "[road] не удалось записать дороги (место на разделе?)"; return 1; }
    cmd_wire >/dev/null || true
    return 0
}

# A confirmation belongs to the exact exit and its warned riders. No keys
# or provider identifiers are needed to identify the public binding.
mq_binding() {
    _mb_row=$(sh "$ENODIA_DIR/slots.sh" show "$1") || return 1
    [ "$(printf '%s\n' "$_mb_row" | cut -f3,4)" = "masque${TAB}WARP-MASQUE" ] || return 1
    { printf '%s\n' "$_mb_row"; cmd_riders "$1"; } | md5sum | cut -d' ' -f1
}
mq_clear() (
    [ "$(cat /tmp/.enodia-slots.lock/pid 2>/dev/null)" = "$PPID" ] || exit 1
    lbl_lock_take "$LOCK" "$ROAD_HOLDERS" || exit 1
    trap 'lbl_lock_drop_owned "$LOCK"' EXIT
    _mc_current=$(cmd_riders "$1" | LC_ALL=C sort)
    if [ -n "$2" ]; then
        [ "$(mq_binding "$1")" = "$2" ] || exit 1
    else
        case "$3" in *[!A-Za-z0-9._,/\-]*) exit 1 ;; esac
        [ "$_mc_current" = "$(printf '%s' "$3" | tr ',' '\n' | LC_ALL=C sort)" ] || exit 1
    fi
    [ -n "$_mc_current" ] || exit 0
    lbl_commit_out "$STORE" awk -F "$TAB" -v id="$1" '$2!=id' "$STORE" && cmd_wire
)
# The road map stays locked from the read-only plan through publication.
# Registry and subscription admission happen inside this scope.
cmd_remove_saved() (   # delete-config|prune-sub, kind, file, [expected digest]
    lbl_cfg_key "$2/$3" || exit 1
    lbl_lock_take "$LOCK" "$ROAD_HOLDERS" || { echo '[road] дороги сейчас правит другая операция — повторите'; exit 1; }
    _rda_stage="$STORE.$$.delete.new"
    road_remove_cleanup() {
        rm -f "$_rda_stage"
        [ "$(cat "$WLOCK/pid" 2>/dev/null)" != "$$" ] || lbl_lock_drop "$WLOCK"
        lbl_lock_drop "$LOCK"
    }
    trap 'road_remove_cleanup' EXIT
    trap 'exit 1' HUP INT TERM PIPE
    # The road may have changed while the confirmation was open.
    if [ "$1" = delete-config ] && [ "$2" = xray ] && [ -n "$ENODIA_DELETE_ROAD" ]; then
        _rda_via=$(via_of "$2/$3")
        [ "${_rda_via:-direct}" = "$ENODIA_DELETE_ROAD" ] || { echo 'Конфиг изменился. Обновите список серверов.'; exit 1; }
    fi
    lbl_stage_drop "$STORE" "$2/$3" "$_rda_stage" || { echo 'Не удалось подготовить удаление дороги к серверу.'; exit 1; }
    _rda_wire=''
    [ ! -f "$_rda_stage" ] || _rda_wire=$$
    ENODIA_DELETE_WIRE_LOCK=$WLOCK sh "$ENODIA_DIR/slots.sh" "$@" "$_rda_wire" || exit $?
    # Unlink committed. A kernel reconciliation failure leaves a retry for
    # the normal road wiring path and cannot turn deletion into a refusal.
    if [ -f "$_rda_stage" ]; then
        lbl_publish_drop "$STORE" "$_rda_stage" && cmd_wire held >/dev/null ||
            echo 'Конфиг удалён. Не удалось обновить дорогу к серверу.'
    fi
    exit 0
)

case "$1" in
    get)     lbl_cfg_key "$2/$3" && via_of "$2/$3"; exit 0 ;;
    dns-exits) dns_exits "$2" "$3" ;;
    eligible) lbl_cfg_key "$2/$3" && cmd_eligible "$2" "$3" "$4"; exit $? ;;
    off-clean) cmd_off_clean ;;
    set)     cmd_set "$2" "$3" "$4" "${5:-}" "${6:-}" "${7:-}" ;;
    del)     lbl_cfg_key "$2/$3" || exit 0; [ -z "$(via_of "$2/$3")" ] || put "$2/$3" "" || exit 1; cmd_wire >/dev/null ;;
    delete-config|prune-sub) cmd_remove_saved "$@" ;;
    mv)      cmd_mv "$2" "$3" "$4" ;;
    masque-peer) masque_profile_ips -e '@.endpoint_h2_v4' ;;
    masque-binding) mq_binding "$2" ;;
    masque-clear) mq_clear "$2" "$3" "$4" ;;
    riders)  case "$2" in [2-9]|1[0-3]) cmd_riders "$2" ;; esac; exit 0 ;;
    serves)  [ "$2" = awg ] && lbl_cfg_key "$2/$3" && cmd_serves "$3"; exit 0 ;;
    clash)   case "$2" in [2-9]|1[0-3]) lbl_cfg_key "awg/$3" && cmd_clash "$2" "$3" ;; esac; exit 0 ;;
    list)    cmd_list; exit 0 ;;
    json)    cmd_list | awk -F"$TAB" '{ printf "%s\"%s\":\"%s\"", (c++ ? "," : ""), $1, $2 }'; exit 0 ;;
    wire)    cmd_wire ;;
    unwire)  cmd_unwire ;;
    want)    road_view want; exit 0 ;;
    dns-ips) cmd_dns_ips "$2" "$3" ;;
    dns-check) lbl_cfg_key "$2" && road_dns_admit "$2" ;;
    installed) have_rules; exit 0 ;;
    paths)   cmd_paths ;;
    probe-paths) lbl_cfg_key "$2" && [ "$#" -ge 4 ] && { shift; cmd_probe_paths "$@"; } ;;
    probe-exits) cmd_probe_exits "$2" "$3" ;;
    save-probe)
        lbl_cfg_key "awg/$2" && [ -f "$3" ] && [ ! -L "$3" ] || exit 1
        case "$4" in [2-9]|1[0-3]) ;; *) exit 1 ;; esac
        ROAD_PROBE_FILE=$3 ROAD_PROBE_BINDING=$5
        cmd_set awg "$2" "$4" ;;
    probe-wire) lbl_cfg_key "$2" && [ "$#" -ge 4 ] && { shift; cmd_probe_wire "$@"; } ;;
    probe-reap) cmd_probe_reap; exit 0 ;;
    main-path) cmd_main_path "$2" "$3" ;;
    mtu-cap) cmd_mtu_cap "$2" "$3"; exit 0 ;;
    hy2-warp-timeout) case "$2" in [2-9]|1[0-3]) hy2_warp_notice "$2" timeout ;; *) exit 1 ;; esac ;;
    mtu-fix) cmd_mtu_fix ;;
    carrier) cmd_carrier "$2"; exit 0 ;;
    carriers) case "$2" in watchdog) road_view watchdog ;; *) road_view carriers ;; esac; exit 0 ;;
    import)  shift; cmd_import "$@" ;;
    restore-lock) restore_road_lock "$2" ;;
    restore-unlock) restore_road_unlock "$2" ;;
    merge)   cmd_merge "$2" ;;
    *) echo "usage: $0 get <вид> <файл> | set <вид> <файл> <id|\"\"> | del <вид> <файл> | mv <вид> <старый> <новый> | riders <id> | list | json | wire | unwire | want | mtu-cap <вид> <файл> | mtu-fix | carrier <main|id> | import <корень архива> | merge <файл>"; exit 2 ;;
esac
