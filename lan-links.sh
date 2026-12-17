#!/bin/sh
# Read the LAN bridge once. Its FDB identifies the upstream Ethernet port, even for
# clients behind a switch. The bridge port number and the chassis label are independent.
# Sourced by wifi-stats.sh for the device connection snapshot.

lan_links_json() (
    _ll_net=${LAN_LINKS_SYS_NET:-/sys/class/net}
    _ll_bridge=$(lan_if) || return 1
    [ -d "$_ll_net/$_ll_bridge/brif" ] || return 1
    _ll_fdb=$(brctl showmacs "$_ll_bridge" 2>/dev/null) || return 1

    {
        uci -q get network.lan.ifname | sed 's/^/lan /'
        uci -q show port_map | sed 's/^/map /'
        for _ll_p in "$_ll_net/$_ll_bridge/brif"/eth* "$_ll_net/$_ll_bridge/brif"/lan*; do
            _ll_ifc=${_ll_p##*/}
            [ -r "$_ll_p/port_no" ] || continue
            IFS= read -r _ll_id < "$_ll_p/port_no" || continue
            _ll_id=$(printf '%d' "$_ll_id" 2>/dev/null) || continue
            _ll_carrier=?; _ll_speed=0
            { IFS= read -r _ll_carrier < "$_ll_net/$_ll_ifc/carrier"; } 2>/dev/null # not-wan: negotiated LAN port link
            { IFS= read -r _ll_speed < "$_ll_net/$_ll_ifc/speed"; } 2>/dev/null
            printf 'port %s %s %s %s\n' "$_ll_id" "$_ll_ifc" "${_ll_carrier:-?}" "${_ll_speed:-0}"
        done
        printf '%s\n' "$_ll_fdb" | sed 's/^/fdb /'
    } | awk -v pairs="${1:-}" '
    function member(ifc, vid) {
        if (ifc ~ /^(eth|lan)[0-9]+$/) return 1
        if (ifc !~ /^eth[0-9]+[.][1-9][0-9]*$/) return 0
        vid = substr(ifc, index(ifc, ".") + 1)
        return vid + 0 <= 4094
    }
    { source = $1; sub(/^[^ ]+ /, "") }
    source == "lan" {
        for (i = 1; i <= NF; i++) if (member($i) && !($i in order)) order[$i] = ++nlan
        next
    }
    source == "map" && /^port_map[.]/ {
        hasmap = 1
        key = val = $0
        sub(/=.*/, "", key); sub(/^[^=]*=/, "", val)
        sub(/^\047/, "", val); sub(/\047$/, "", val)
        if (sub(/[.]ifname$/, "", key) && member(val)) ifname[key] = val
        else if (sub(/[.]label$/, "", key) && val ~ /^[0-9]+( *[(][0-9.]+[GM][)])?$/) label[key] = val
        next
    }
    source == "port" && NF == 4 && $1 ~ /^[0-9]+$/ && $1 + 0 > 0 && $1 + 0 <= 65535 &&
        member($2) && $3 ~ /^(0|1|[?])$/ && $4 ~ /^(-1|[0-9]+)$/ {
        nports++
        if ($3 != 0) { port[$1 + 0] = $2; speed[$1 + 0] = $4 + 0 }
        next
    }
    source == "fdb" && $1 ~ /^[0-9]+$/ && $3 == "no" &&
        length($2) == 17 && $2 ~ /^([[:xdigit:]][[:xdigit:]]:)+[[:xdigit:]][[:xdigit:]]$/ {
        mac = tolower($2)
        # A MAC learned on different ports (e.g. across VLANs) has no single answer.
        if ((mac in learned) && learned[mac] != $1 + 0) conflict[mac] = 1
        learned[mac] = $1 + 0
    }
    END {
        for (key in ifname) if (key in label) chassis[ifname[key]] = label[key]
        if (pairs != "pairs") printf "["
        sep = ""
        for (mac in learned) {
            id = learned[mac]; ifc = port[id]
            if (ifc == "" || conflict[mac]) continue
            # The physical-device check needs the bridge member even for an integrated switch.
            if (pairs == "pairs") { print mac, ifc; continue }
            # A single CPU interface to an integrated switch has no chassis port or client link rate.
            cpu = (nports == 1 && ifc == "eth0")
            name = cpu ? "" : chassis[ifc]
            lan = (!cpu && !hasmap) ? order[ifc] + 0 : 0
            # VLAN members can report the upstream CPU link rate regardless of the chassis port rate.
            rate = (cpu || index(ifc, ".") || speed[id] < 0) ? 0 : speed[id]
            printf "%s{\"mac\":\"%s\",\"port\":\"%s\",\"lan\":%d,\"ifc\":\"%s\",\"speed\":%d}", \
                sep, mac, name, lan, (cpu ? "" : ifc), rate
            sep = ","
        }
        if (pairs != "pairs") printf "]"
    }'
)
