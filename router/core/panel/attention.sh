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
    # `transport.sh active` only reads this marker. Older settings can contain blanks or CR.
    if [ -r "$ENODIA_STATE/.transport" ]; then
        { IFS= read -r at_kind || :; } 2>/dev/null < "$ENODIA_STATE/.transport"
        case "$at_kind" in *[[:space:]]*) at_kind=$(tr -d ' \t\r\n' 2>/dev/null < "$ENODIA_STATE/.transport") ;; esac
    fi
    # As in transport.sh configured, only a live config proves a legacy AWG setup.
    if [ -z "$at_kind" ]; then [ -s "$ENODIA_STATE/awg.conf" ] || return 1; at_kind=awg; fi
    case "$at_kind" in
        awg) at_cfg=$(lbl_active_cfg) ;;
        xray|hy2|trusttunnel) at_cfg=$(head -n1 "$ENODIA_STATE/.$at_kind-active" 2>/dev/null | tr -d '\r\n') ;;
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
# A list copy that did not reach the flash (lists-lib.sh::snap_write leaves the mark in RAM). The key carries the start of the
# episode: «Hide» covers this one, not the next.
att_lists() {
    at_k=
    for at_m in "${LISTS_RAM:-/tmp/enodia-lists}"/*/.snap.lost; do
        [ -f "$at_m" ] || continue
        at_c=${at_m%/.snap.lost}; at_t=
        read -r at_t < "$at_m" || :
        at_k="$at_k.${at_c##*/}-$at_t"
    done
    if [ -n "$at_k" ]; then att_item lists ",\"key\":\"lists$at_k\""; fi
}
att_quiet() {
    if [ -s "$ENODIA_STATE/.stock-svc" ] && [ -f "$ENODIA_DIR/stock-svc.sh" ]; then
        at_n=$(sh "$ENODIA_DIR/stock-svc.sh" list 2>/dev/null | jsonfilter -e '@.stopped' 2>/dev/null)
        case "$at_n" in ''|0*|*[!0-9]*) ;; *) att_item services ",\"count\":$at_n" ;; esac
    fi
    if [ -s "$ENODIA_STATE/.go-memlimit" ]; then
        at_mb=$(att_tune memlimit-info | awk -F= '$1=="mode"{m=$2; if (m=="off") print m} $1=="value" && m=="manual" && $2 ~ /^[1-9][0-9]*$/ {print $2}')
        case "$at_mb" in
            '') ;;
            off) att_item memory ',"key":"memory.off","off":true' ;;
            *) att_item memory ",\"mb\":$at_mb" ;;
        esac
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
        at_episode=/tmp/enodia-missing-server
        if att_active; then
            [ ! -f "$at_episode" ] || rm -f "$at_episode"
            att_udp
            if att_mtu; then
                at_fix=''; if [ "$at_safe" -ge 1000 ] && [ "$at_safe" -le 1500 ]; then at_fix=",\"safe\":$at_safe"; fi
                att_server mtu ",\"mtu\":$at_mtu,\"wan\":$at_wan$at_fix"
            fi
        fi
        at_store=$(if [ -f "$ENODIA_DIR/store-lib.sh" ]; then . "$ENODIA_DIR/store-lib.sh"; store_state; fi)
        # A failed digest is not evidence of deletion. Recheck after the writers' leases.
        if [ -n "$at_file" ] && [ -z "$at_digest" ] && [ -n "$at_store" ] && [ "$at_store" != lost ] &&
            [ ! -e /tmp/enodia-switching.lock ] && [ ! -e "$ENODIA_STATE/.selection/phase" ] &&
            [ ! -d "$CFG_SUBS_LOCK" ] && [ ! -e "$at_file" ] && [ ! -L "$at_file" ]; then
            read -r at_prev at_start 2>/dev/null < "$at_episode" || at_prev=
            if [ "$at_prev" != "$at_rel" ]; then
                at_start="$(date +%s).$$"
                ( umask 077; lbl_commit "$at_episode" "$at_rel $at_start" ) || at_start=0
            fi
            at_digest=$at_start; att_server missing; at_digest=
        fi
        if [ "$at_store" = ro ]; then
            at_digest=${at_digest:-device}
            att_warn drive
        fi
        # A skipped list pass stays visible until the next admitted pass.
        at_low=false at_skipped=false at_episode=
        at_run=${TMPDIR:-/tmp}
        if [ -d "$at_run/enodia-list-mem-skip" ]; then
            at_skipped=true at_episode="$at_run/enodia-list-mem-skip"
        fi
        if [ -d "$at_run/enodia-mem-low" ]; then
            at_low=true at_episode="${at_episode:-$at_run/enodia-mem-low}"
        fi
        if [ -n "$at_episode" ]; then
            at_digest=$(stat -c '%Y.%i' "$at_episode" 2>/dev/null)
            at_services=false
            if [ -f "$ENODIA_DIR/stock-svc.sh" ] && [ -f "$ENODIA_DIR/stock-svc-lib.sh" ]; then at_services=true; fi
            case "$at_digest" in ''|*[!0-9.]*) ;; *) att_warn pressure ",\"low\":$at_low,\"lists_skipped\":$at_skipped,\"stock_services\":$at_services" ;; esac
        fi
        att_lists
        att_quiet
        printf ']}\n' ;;
    *) exit 1 ;;
esac
