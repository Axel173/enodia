#!/bin/sh
# Overview only. No probes or walks of the server catalog. The caller caches
# one answer per Overview interval. Never send config contents to the panel.
ENODIA_DIR=${ENODIA_DIR:-/data/usr/app/enodia}
ENODIA_STATE=${ENODIA_STATE:-/data/usr/app/enodia-state}
export ENODIA_DIR ENODIA_STATE
if [ -f "$ENODIA_DIR/label-lib.sh" ]; then . "$ENODIA_DIR/label-lib.sh"; else exit 1; fi
if [ -f "$ENODIA_DIR/ip-lib.sh" ]; then . "$ENODIA_DIR/ip-lib.sh"; else exit 1; fi

att_item() {
    printf '%s{"id":"%s"%s}' "$at_sep" "$1" "$2"
    at_sep=,
}
att_warn() { att_item "$1" ",\"key\":\"$1.$at_digest\"$2"; }
att_server() { att_warn "$1" ",\"kind\":\"$at_kind\",\"cfg\":\"$at_cfg\"$2"; }
att_active() {
    at_kind= at_cfg= at_digest= at_file=
    [ ! -f "$ENODIA_STATE/.vpn-off" ] && [ ! -f "$ENODIA_STATE/.vpn-deactivated" ] || return 1
    [ -f "$ENODIA_DIR/transport.sh" ] || return 1
    at_kind=$(sh "$ENODIA_DIR/transport.sh" active 2>/dev/null)
    case "$at_kind" in
        awg|'') at_kind=awg; at_cfg=$(lbl_active_cfg) ;;
        xray|hy2|trusttunnel) at_cfg=$(cat "$ENODIA_STATE/.$at_kind-active" 2>/dev/null) ;;
        *) return 1 ;;
    esac
    at_rel=$(lbl_cfg_path "$at_kind" "$at_cfg") || return 1
    at_file="$ENODIA_STATE/$at_rel"
    at_digest=$(lbl_cfg_digest "$at_file") || return 1
    [ -n "$at_digest" ]
}
att_tune() {
    [ -f "$ENODIA_DIR/net-tune.sh" ] && sh "$ENODIA_DIR/net-tune.sh" "$@" 2>/dev/null
}
att_mtu() {
    [ "$at_kind" = awg ] || return 1
    # mtu-of knows the manual override, project default and any live road cap.
    read -r at_mtu at_src at_road at_cap at_exit <<EOF
$(att_tune mtu-of "$at_cfg")
EOF
    [ "$at_src" = config ] && [ "$at_cap" = - ] || return 1
    at_dev=$(wan_iface); [ -n "$at_dev" ] || return 1
    at_wan=$(cat "/sys/class/net/$at_dev/mtu" 2>/dev/null) || return 1
    at_s4=$(lbl_conf_s4 "$at_file") || return 1
    case "$at_wan" in ''|0*|*[!0-9]*) return 1 ;; esac
    # 32 transport + S4 + 28 outer IPv4/UDP. Round down to a complete 16-byte
    # padding block: even the largest padded payload must fit.
    at_safe=$(( (at_wan - 60 - ${at_s4:-0}) / 16 * 16 ))
    [ "$at_mtu" -gt "$at_safe" ] &&
        att_optional udp-check.sh same-revision "$at_kind" "$at_cfg" "$at_digest" >/dev/null &&
        lbl_cfg_matches "$at_file" "$at_digest"
}
# Optional owners may arrive in different packages. Only literal script names
# from this file, never a CGI parameter.
att_optional() {
    at_script="$ENODIA_DIR/$1"; shift
    [ -f "$at_script" ] && sh "$at_script" "$@" 2>/dev/null
}
att_udp() {
    read -r at_state at_proto at_name at_hash at_age <<EOF
$(att_optional udp-check.sh status)
EOF
    [ "$at_state" = state=filtered ] && [ "$at_proto" = "kind=$at_kind" ] &&
        [ "$at_name" = "cfg=$at_cfg" ] && [ "$at_hash" = "digest=$at_digest" ] &&
        att_server udp
}
att_vision() (
    [ "$at_kind" = xray ] || exit 1
    case "$(att_optional gh-update.sh bin-arch)" in armv7|armv7sf) ;; *) exit 1 ;; esac
    att_optional udp-check.sh same-revision "$at_kind" "$at_cfg" "$at_digest" >/dev/null || exit 1
    if [ -f "$ENODIA_DIR/xray-profile-lib.sh" ]; then . "$ENODIA_DIR/xray-profile-lib.sh"; else exit 1; fi
    # A pool or chain has no single server to advise on.
    xp_meta_file "$at_file" | awk -F'\t' '
        $1=="P" || $1=="R" || $1=="U" { skip=1 }
        $1=="K" && $2=="flow" && tolower($3) ~ /vision/ { skip=1 }
        $1=="K" && $2=="security" && tolower($3) ~ /^(tls|reality)$/ { tls=1 }
        END { exit !(tls && !skip) }'
)
att_tso() (
    # Usually no mutable port. Only then pay for one bridge snapshot and a
    # bounded sample of marked client flows. A lease alone cannot prove VPN use.
    at_ports=$(att_tune wired-tso status | sed -n 's/^ports=//p')
    case "$at_ports" in *:on*) ;; *) exit 1 ;; esac
    if [ -f "$ENODIA_DIR/router-lib.sh" ]; then . "$ENODIA_DIR/router-lib.sh"; fi
    if [ -f "$ENODIA_DIR/lan-links.sh" ]; then . "$ENODIA_DIR/lan-links.sh"; else exit 1; fi
    if [ -f "$ENODIA_DIR/lease-lib.sh" ]; then . "$ENODIA_DIR/lease-lib.sh"; else exit 1; fi
    if [ -f "$ENODIA_DIR/ct-lib.sh" ]; then . "$ENODIA_DIR/ct-lib.sh"; else exit 1; fi
    at_links=$(lan_links_json pairs) || exit 1
    [ -n "$at_links" ] || exit 1
    {
        printf '%s\n' "$at_links"
        neigh_pairs
        ct_list_all | head -n 4096
    } | awk -v ports=",$at_ports," -v span="$((PBR_MASK + 1))" '
        NF==2 && $2 ~ /^eth[0-9]+([.][0-9]+)?$/ {
            sub(/[.].*/, "", $2)
            if (index(ports, "," $2 ":on,")) wired[$1]=$2
            next
        }
        NF==2 { if ($2 in wired) port[$1]=wired[$2]; next }
        /tcp / && /ESTABLISHED/ {
            src=""; mark=0
            for (i=1;i<=NF;i++) {
                if (!src && $i ~ /^src=/) src=substr($i,5)
                if ($i ~ /^mark=/) mark=substr($i,6)+0
            }
            mark=mark % span
            if (src in port && mark >= 1 && mark <= 7 && !seen[src,mark]++)
                print src, "0x" mark, port[src]
        }' | att_optional devwatch.sh tunnel-flow
)
att_quiet() {
    if [ -s "$ENODIA_STATE/.stock-svc" ] && [ -f "$ENODIA_DIR/stock-svc.sh" ]; then
        at_n=$(sh "$ENODIA_DIR/stock-svc.sh" list 2>/dev/null | jsonfilter -e '@.stopped' 2>/dev/null)
        case "$at_n" in ''|0*|*[!0-9]*) ;; *) att_item services ",\"count\":$at_n" ;; esac
    fi
    if [ -s "$ENODIA_STATE/.go-memlimit" ]; then
        at_mb=$(att_tune memlimit-info | awk -F= '$1=="mode"{manual=$2=="manual"} $1=="value" && manual && $2 ~ /^[1-9][0-9]*$/ {print $2}')
        [ -z "$at_mb" ] || att_item memory ",\"mb\":$at_mb"
    fi
    if [ -f "$ENODIA_STATE/.ipv6-block" ]; then att_item ipv6; fi
    # Explicit opt-out only. The auto owner can also be idle for lack of a binary.
    if [ "$(cat "$ENODIA_STATE/.doh-auto" 2>/dev/null)" = off ] && [ -f "$ENODIA_DIR/doh-lib.sh" ]; then
        if ( . "$ENODIA_DIR/doh-lib.sh"; command -v doh_on_intent >/dev/null && ! doh_on_intent ); then att_item dns; fi
    fi
}
case "$1" in
    mtu-ok) # A stale tab must not overwrite a newer manual choice or another server.
        att_active && [ "$at_digest" = "$2" ] && att_mtu && [ "$at_safe" = "$3" ] ;;
    list)
        printf '{"items":['
        at_sep=
        if att_active; then
            att_udp
            if att_mtu; then
                at_fix=''; if [ "$at_safe" -ge 1000 ] && [ "$at_safe" -le 1500 ]; then at_fix=",\"safe\":$at_safe"; fi
                att_server mtu ",\"mtu\":$at_mtu,\"wan\":$at_wan$at_fix"
            fi
            if att_vision; then att_server vision; fi
        fi
        at_port=$(att_tso)
        if [ -n "$at_port" ]; then
            at_digest=${at_digest:-device}
            att_warn tso ",\"port\":\"$at_port\""
        fi
        if [ -f "$ENODIA_DIR/store-lib.sh" ] && ( . "$ENODIA_DIR/store-lib.sh"; store_ro ); then
            at_digest=${at_digest:-device}
            att_warn drive
        fi
        att_quiet
        printf ']}\n' ;;
    *) exit 1 ;;
esac
