#!/bin/sh
# One owner for Internet caps. Persistent rows are MAC, down and up (decimal
# kbit/s, 0 = disabled), download and upload scope. Addresses, counters
# and rule ownership never leave RAM.
# RC06 wl0 IPv4: both download paths share one queue. Only VPN uploads
# stay on the software path. Xray replies can lose the route mark.
ENODIA_DIR=${ENODIA_DIR:-/data/usr/app/enodia}
ENODIA_STATE=${ENODIA_STATE:-/data/usr/app/enodia-state}
ENODIA_BOOT=${ENODIA_BOOT:-/data/usr/app/enodia-boot}
store=$ENODIA_STATE/.speed-caps
ram=/tmp/enodia-speed-cap.live
lock=/tmp/enodia-speed-cap.guard
. "$ENODIA_DIR/daemon-lib.sh"
# An interrupted first save still needs a replay.
if [ "$1" = reconcile ] && [ ! -e "$store" ] && [ ! -e "$ram" ] &&
    [ ! -e "$ram.up" ] && [ ! -e "$lock/attempt" ]; then exit 0; fi
umask 077
. "$ENODIA_DIR/lease-lib.sh"
if [ -f "$ENODIA_DIR/backup-lib.sh" ]; then . "$ENODIA_DIR/backup-lib.sh"; fi
. "$ENODIA_DIR/router-lib.sh"

# fd 8 is inherited by every tc, iptables and state writer. Never unlink
# its inode, even on teardown. PID-based reaping loses surviving children.
sc_current() {
    IFS= read -r sc_owner < "$lock/attempt" && [ "$sc_owner" = "$attempt" ]
}
sc_commit() {
    sc_current && lbl_commit "$1" "$2"
}
sc_stage_file() {
    sc_current && lbl_commit_out "$@"
}
sc_finish() {
    # Never leave a retired MAC in the private scratch directory.
    for draft in "$lock/next" "$lock/migrated" "$lock/empty"; do
        [ ! -e "$draft" ] || sc_commit "$draft" "" || { sc_mod_lease_drop; return 1; }
    done
    sc_commit "$lock/attempt" ""
    sc_mod_lease_drop
    if sc_deferred; then exit 75; fi
}
sc_pending() {
    read -r sc_stage sc_tail < "$1" && [ "$sc_stage" = pending ]
}

# A timed-out firewall operation leaves the result unknown. Keep a staged
# import available for retry, even if the error was inside a subshell.
sc_deferred() {
    [ -f "$lock/defer" ] && read -r sc_held < "$lock/defer" && [ "$sc_held" = "$attempt" ]
}
sc_defer() {
    printf '%s\n' "$attempt" > "$lock/defer"
    return 75
}
sc_worker_io() {
    sc_deferred && return 75
    # Bound the actual lock holder. The routing wrapper's cached -w 5
    # and retry without -w are both deliberately inapplicable here.
    ipt_try_once "$sc_time_arg" "$@"
    sc_irc=$?
    case "$sc_irc" in 4|124|137) sc_defer;; *) return "$sc_irc";; esac
}

sc_profile() {
    [ "$(uname -mr)" = "5.4.164 aarch64" ] &&
    grep -q "option HARDWARE 'RC06'" "$_RL_VER" &&
    grep -q "option ROM '1.1.38'" "$_RL_VER" &&
    [ "$(uname -v | openssl dgst -sha256 | awk '{print $NF}')" = b135ab3804908fa494cf6a075c8ab8bd125ac427a4548447f305b26ebd493bcd ] &&
    [ "$(openssl dgst -sha256 /proc/config.gz | awk '{print $NF}')" = e86724686dd68f4360d0e49b3e21ab52703c6a63ce327d7db33177004039a0ac ]
}
. "$ENODIA_DIR/wifi-lib.sh"

sc_normalize() {
    awk 'NR==1 {old=($1=="v1"); print "v2"; next}
         old {if ($2!=0) print $1,$2,0,"all","vpn"; next} {print}' "$1"
}
# The MAC on the actual packet is mandatory even after confirming the current
# lease, neighbor, bridge port and association. DHCP can change between ticks.
sc_link() {
    link=$gate; addr=
    [ "$link" = ready ] || return
    if [ -n "$sc_wl0_failed" ]; then link=failed; return; fi
    link=offline
    # A visible neighbor with no usable lease is not an offline reservation.
    printf '%s\n' "$neighbors" | awk -v m="$1" '$2==m{seen=1} END{exit !seen}' && link=lease
    addr=$(lease_ip_of_mac "$1")
    case "$addr" in ''|*[!0-9.]*) return;; esac
    [ "$(lease_mac_of "$addr")" = "$1" ] && [ "$(neigh_mac_of "$addr")" = "$1" ] || return
    exp=$(lease_exp_of "$addr")
    [ "$exp" -gt "$(date +%s)" ] 2>/dev/null || return
    # Even a wl0 FDB hit cannot prove both paths use its queue. A static
    # upload counter on one radio is not evidence of a device-wide limit.
    sc_assoc=$(printf '%s\n' "$stations" | awk -v m="$1" '
        $1==m && ($2=="wl0" || $4=="wl0") {
            if ($4=="?" || $4=="-") print ($4=="?" ? "link" : "single")
            else print ($3=="5GHz" && $5=="5GHz" ? "mlo5" : "mlo")
        }')
    case "$sc_assoc" in mlo5|mlo|link) link=$sc_assoc; return;; esac
    link=offline
    port=$(printf '%s\n' "$fdb" | awk -v m="$1" 'tolower($2)==m && $3=="no"{print $1}')
    case "$port" in ''|*[!0-9]*) return;; esac
    link=link
    if [ "$port" != "$radio" ]; then
        for member in "/sys/class/net/$bridge/brif"/eth* "/sys/class/net/$bridge/brif"/lan*; do
            [ -r "$member/port_no" ] || continue
            if [ "$(printf '%d' "$(cat "$member/port_no")")" = "$port" ]; then link=wired; break; fi
        done
        return
    fi
    [ "$sc_assoc" = single ] || return
    link=ready
}

sc_probe() {
    sc_wl0_failed=
    gate=deactivated
    [ ! -f "$ENODIA_STATE/.vpn-deactivated" ] || return 0
    gate=profile
    sc_profile || return 0
    gate=qos
    [ "$(uci -q get miqos.settings.enabled)" = 0 ] || return 0
    gate=ipv6
    v6=$(ip -6 route show table all) || return 0  # not-wan: reject any routed global IPv6 path
    if printf '%s\n' "$v6" | grep -Eq '(^| )default |^[23][0-9a-fA-F]{3}:'; then return 0; fi
    gate=link
    sc_live=$(wifi_live_ifaces)
    printf '%s\n' "$sc_live" | grep -qx wl0 || return 0
    bridge=$(lan_if) || return 0
    radio=$(printf '%d' "$(cat "/sys/class/net/$bridge/brif/wl0/port_no")") || return 0
    neighbors=$(neigh_pairs)
    fdb=$(brctl showmacs "$bridge") || return 0
    if [ "${_WS_VIEWS:-}" != 1 ] || ! stations=$(ws_collect ids "$sc_live") ||
        [ "$stations" = '@failed	wl0' ]; then
        sc_wl0_failed=1
        stations=
    fi
    # Exempt home networks before matching any client, including router-local
    # replies, hairpin and bridged traffic. Tunnel default routes are not LANs.
    routes=$(ip -4 route show table main) || return 0  # not-wan: enumerate LAN exemptions
    localnets=$(printf '%s\n' "$routes" | awk '$1~/^[0-9.]+\/[0-9]+$/ && / dev br-/{print $1}')
    [ -n "$localnets" ] || return 0
    exemptions=$(printf '%s\n' $localnets 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 169.254.0.0/16 224.0.0.0/4 | awk '!seen[$0]++')
    gate=conflict
    root=$(tc qdisc show dev wl0) || return 0
    case "$root" in
        'qdisc noqueue 0: root'*) ;;
        'qdisc htb 7ac0: root'*) sc_owned || return 0;;
        *) return 0;;
    esac
    gate=ready
}
sc_plan() (
    # The upload chain does not depend on ownership of the download queue.
    if [ "$gate:$2" = conflict:up ]; then gate=ready; fi
    [ "$gate" = ready ] || exit 0
    # Saving a row can move it to the end. Keep upload bucket IDs stable
    # across edits that leave the set of capped MACs unchanged.
    if [ "$2" = up ]; then
        rows=$(LC_ALL=C sort "$1") || exit 1
    else
        rows=$(cat "$1") || exit 1
    fi
    id=10
    while read -r m d u ds us; do
        [ "$m" != v2 ] || continue
        bk_caps_scopes "$ds" "$us" || exit 1
        [ "$2" != up ] || d=$u
        [ "$d" != 0 ] || continue
        if [ "$2" = up ]; then
            # The MAC and ingress radio are matched on each packet. A
            # renewal or a sleeping client must not reset anyone's bucket.
            addr=-
        else
            sc_link "$m"
            [ "$link" = ready ] || continue
        fi
        echo "$m $addr $d $id"
        id=$((id+1))
    done <<EOF
$rows
EOF
)

# A matching handle alone is not ownership. Ignore only changing counters
# and the short-lived per-flow children printed by fq_codel.
sc_snapshot() (
    q=$(tc qdisc show dev wl0) && c=$(tc class show dev wl0) &&
        f=$(tc filter show dev wl0 parent 7ac0:) || exit 1
    case "$q" in 'qdisc htb 7ac0: root'*) ;; *) exit 1;; esac
    printf '%s\n' "$q" | sed 's/direct_packets_stat [0-9]*/direct_packets_stat/g; s/refcnt [0-9]*/refcnt/g'
    printf '%s\n' "$c" | sed '/^class fq_codel /d'
    printf '%s\n' "$f"
)
sc_owned() {
    sc_private "$ram" &&
        snap=$(sc_snapshot) && [ "$snap" = "$(sed '1,/^--$/d' "$ram")" ]
}
sc_private() {
    [ -s "$1" ] && [ ! -L "$1" ] && [ "$(stat -c %u "$1")" = "$(id -u)" ]
}
# 0 = definitely absent, 1 = our handle still present, 2 = ambiguous.
# A radio removed by the stock UI no longer accepts a per-device tc query.
sc_gone() (
    if [ ! -e /sys/class/net/wl0 ]; then
        links=$(ip link show) || exit 2
        printf '%s\n' "$links" | awk '/^[0-9]+: /{seen=1} $2~/^wl0[:@]/{found=1} END{rc=(!seen || found)?2:0; exit rc}'
        exit $?
    fi
    q=$(tc qdisc show dev wl0) || exit 2
    printf '%s\n' "$q" | awk '$1=="qdisc" && $3~/^[0-9a-f]+:$/ && $4=="root"{n++; own=($3=="7ac0:")} END{rc=n==1?own:2; exit rc}'
)
# During installation r2q is a per-attempt cookie (classes have explicit
# quantum). Refuse unrelated roots, classes, qdiscs and filter families
# even if the installer died between a tc operation and publication.
sc_partial() (
    sc_private "$ram" || exit 1
    read -r tag cookie origin < "$ram"
    [ "$tag" = pending ] && [ -n "$cookie" ] || exit 1
    if [ -n "$1" ]; then snap=$1; else snap=$(sc_snapshot) || exit 1; fi
    printf '%s\n' "$snap" | awk -v cookie="$cookie" '
        function hexip(ip, oct) {
            split(ip,oct,"[.]")
            return sprintf("%02x%02x%02x%02x",oct[1],oct[2],oct[3],oct[4])
        }
        function mask(bits, k,b,s) {
            for(k=0;k<4;k++){
                b=bits>8?8:(bits<0?0:bits)
                s=s sprintf("%02x",256-2^(8-b)); bits-=8
            }
            return s
        }
        # A u32 selector is the whole ordered list of (value, mask, offset)
        # under one priority and flowid. Account for multiplicity, too.
        function finish() {
            if(key!="" && --allowed[key]<0) bad=1
            key=""
        }
        !NF {next}
        NR==FNR {
            if($1=="exempt"){
                split($2,src,"/")
                allowed["1 7ac0: " hexip(src[1]) "/" mask(src[2]) " at 12"]++
            } else if(NF==4){
                ids[$4]=1
                mac=$1; gsub(/:/,"",mac)
                allowed["50 7ac0:" $4 " " hexip($2) "/ffffffff at 16 0000" substr(mac,1,4) "/0000ffff at -16 " substr(mac,5) "/ffffffff at -12"]++
            }
            next
        }
        $1=="qdisc" && $2=="htb" && $3=="7ac0:" && $4=="root" {
            if(!index($0 " "," r2q " cookie " default 0 ")) bad=1
            root++; next
        }
        $1=="qdisc" && $2=="fq_codel" && $4=="parent" && $6=="limit" && $7=="32p" {
            sub(/:$/,"",$3); if(ids[$3] && $5=="7ac0:" $3) next
        }
        $1=="class" && $2=="htb" && $4=="root" {sub(/^7ac0:/,"",$3); if(ids[$3]) next}
        /^filter protocol ip pref [0-9]+ u32 chain 0( |$)/ && ($5=="1" || $5=="50") {
            finish()
            if(NF==8 || / fh [0-9a-f]+: ht divisor 1 *$/) next
            if(!/ fh [0-9a-f]+::[0-9a-f]+ (order [0-9]+ key ht [0-9a-f]+ bkt 0 )?flowid 7ac0:[0-9a-f]* not_in_hw *$/) bad=1
            dest=$(NF-1); if(dest=="7ac0:0") dest="7ac0:"
            key=$5 " " dest
            next
        }
        $1=="match" && NF==4 && $3=="at" && key!="" {
            key=key " " $2 " at " $4; next
        }
        {bad=1}
        END{finish(); if(root!=1 || bad) exit 1}
    ' "$ram" -
)
sc_clear() {
    [ -e "$ram" ] || return 0
    sc_current && sc_private "$ram" || return 1
    if sc_gone; then :
    else
        [ "$?" = 1 ] && { sc_owned || sc_partial; } &&
            tc qdisc del dev wl0 root handle 7ac0: && sc_gone || return 1
    fi
    sc_commit "$ram" ""
}
sc_install() {
    # A fresh tree, never replace. Direct default for all unselected devices.
    tc qdisc show dev wl0 | grep -q '^qdisc noqueue 0: root' || return 1
    cookie=$((10000 + ($$ * 997 + $(date +%s)) % 100000000))
    pending_nets=$(for net in $exemptions; do echo "exempt $net"; done)
    sc_commit "$ram" "pending $cookie $attempt
$plan
$pending_nets" || return 1
    tc qdisc add dev wl0 root handle 7ac0: htb default 0 r2q "$cookie" || return 1
    for net in $exemptions; do
        tc filter add dev wl0 parent 7ac0: protocol ip pref 1 u32 match ip src "$net" flowid 7ac0:0 || return 1
    done
    while read -r m a d i; do
        quantum=$((d*125/10)); [ "$quantum" -le 200000 ] || quantum=200000
        tc class add dev wl0 parent 7ac0: classid "7ac0:$i" htb rate "${d}kbit" ceil "${d}kbit" burst 66k cburst 66k quantum "$quantum" &&
        tc qdisc add dev wl0 parent "7ac0:$i" handle "$i:" fq_codel limit 32 memory_limit 96kb &&
        tc filter add dev wl0 parent 7ac0: protocol ip pref 50 u32 match ip dst "$a/32" match ether dst "$m" flowid "7ac0:$i" || return 1
    done <<EOF
$plan
EOF
    snap=$(sc_snapshot) || return 1
    sc_partial "$snap" || return 1
    while read -r m a d i; do
        for key in "class htb 7ac0:$i " "fq_codel $i: parent 7ac0:$i " "flowid 7ac0:$i"; do
            printf '%s\n' "$snap" | grep -Fq "$key" || return 1
        done
    done <<EOF
$plan
EOF
    sc_commit "$ram" "$generation
--
$snap"
}
sc_down_apply() {
    # A partial scan can prove presence but cannot prove a cap should be removed.
    if [ -n "$sc_wl0_failed" ]; then
        echo 'Не удалось проверить ограничение загрузки.' >&2
        return 1
    fi
    plan=$(sc_plan "$1" down) || return 1
    generation=$(printf '%s\n' "$plan" "$localnets")
    if [ -n "$plan" ] && sc_owned && [ "$(sed '/^--$/,$d' "$ram")" = "$generation" ]; then return 0; fi
    sc_clear || return 1
    [ -z "$plan" ] || sc_install || { sc_clear; return 1; }
}
# Use mangle so the Xray guard remains first in filter/INPUT.
# One shared chain, hence one bucket per MAC across REDIRECT and every
# tunnel. No ACCEPT: the existing access rules still decide delivery.
up_ram=$ram.up
# mark-core uses the layout in ip-lib. Zero means direct, every other
# routing ID means main or an exit. Ignore unrelated QoS bits. REDIRECT
# hits INPUT, routed packets hit FORWARD, both debit the same bucket.
sc_hooks() {
    [ -n "$PBR_MASK" ] || return 1
    sc_match="-i $bridge -m physdev --physdev-in wl0 -m mark ! --mark 0/$PBR_MASK -m conntrack --ctdir ORIGINAL -j ENODIA_SCUP"
    echo "-I INPUT $sc_match"
    # A slot falling back to direct can retain its mark with main up.
    # Without a known WAN, leave forwarding alone until the next reconcile.
    if [ -n "$1" ]; then echo "-I FORWARD ! -o $1 $sc_match"; fi
}
sc_fw() (
    rules=$(iptables -t mangle -S) || exit 1
    printf '%s\n' "$rules" | awk '$2=="ENODIA_SCUP" || $NF=="ENODIA_SCUP"'
)
sc_up_owned() {
    sc_private "$up_ram" || return 1
    fw=$(sc_fw) || return 2
    installed=$(sed '1,/^--$/d' "$up_ram") || return 2
    [ -n "$fw" ] && [ "$fw" = "$installed" ]
}
# iptables -S normalizes arguments (addresses, masks, byte rates).
# For a pending install use -C on the original specifications and account
# for every surviving entry. A foreign rule or reference must block removal.
sc_partial_fw() (
    count=1
    printf '%s\n' "$fw" | grep -qx -- '-N ENODIA_SCUP' || exit 1
    while read -r op rule; do
        [ "$op" != -- ] || break
        [ "$op" != pending ] || continue
        if iptables -t mangle -C $rule 2>/dev/null; then count=$((count+1))
        else [ "$?" = 1 ] && [ "$1" != complete ] || exit 1; fi
    done
    [ "$count" = "$(printf '%s\n' "$fw" | wc -l)" ]
)
sc_up_clear() {
    [ -e "$up_ram" ] || return 0
    sc_current && sc_private "$up_ram" || return 1
    fw=$(sc_fw) || return 1
    if [ -n "$fw" ]; then
        if sc_pending "$up_ram"; then sc_partial_fw < "$up_ram" || return 1
        else
            # A second identical jump is still an unjournaled reference.
            printf '%s\n' "$fw" | awk '
                NR==FNR {if(installed) rules[$0]++; if($0=="--") installed=1; next}
                {if(--rules[$0]<0) exit 1}
            ' "$up_ram" - || return 1
        fi
        # Remove the actual, possibly incomplete set of owned jumps.
        while read -r op chain args; do
            case "$chain" in INPUT|FORWARD) iptables -t mangle -D "$chain" $args || return 1;; esac
        done <<EOF
$fw
EOF
        iptables -t mangle -F ENODIA_SCUP && iptables -t mangle -X ENODIA_SCUP || return 1
        fw=$(sc_fw) && [ -z "$fw" ] || return 1
    fi
    sc_commit "$up_ram.base" "" && sc_commit "$up_ram" ""
}
sc_up_rules() (
    # Match the original destination even after Xray REDIRECT.
    for net in $exemptions; do
        echo "-A ENODIA_SCUP -m conntrack --ctorigdst $net -j RETURN"
    done
    while read -r m a u i; do
        rate=$((u*125))
        echo "-A ENODIA_SCUP -m mac --mac-source $m -m hashlimit --hashlimit-above ${rate}b/s --hashlimit-burst $((rate+rate/100))b --hashlimit-name esc_${i}_$u -j DROP"
        echo "-A ENODIA_SCUP -m mac --mac-source $m -m comment --comment esc_$i -j RETURN"
    done <<EOF
$up_plan
EOF
)
sc_counters() (
    counters=$(iptables -t mangle -vS ENODIA_SCUP) || exit 1
    printf '%s\n' "$counters" | awk '$NF=="RETURN"{for(j=1;j<=NF;j++) if($j~/^esc_[0-9]+$/ && $(j+1)=="-c")print $j,$(j+3)}'
)
sc_up_finish() {
    fw=$(sc_fw) && [ -n "$fw" ] || return 1
    sc_partial_fw complete <<EOF || return 1
$specs
EOF
    samples=$(sc_counters) && sc_commit "$up_ram.base" "$samples" && sc_commit "$up_ram" "$up_gen
--
$fw"
}
sc_up_install() {
    fw=$(sc_fw) && [ -z "$fw" ] || return 1
    # Until creation is acknowledged only the empty chain is recoverable.
    sc_commit "$up_ram" "pending $attempt" || return 1
    if ! create_error=$(iptables -t mangle -N ENODIA_SCUP 2>&1); then
        case "$create_error" in
            *"Chain already exists."*) sc_commit "$up_ram" "";;
            *) if fw=$(sc_fw) && [ -z "$fw" ]; then sc_commit "$up_ram" ""; fi;;
        esac
        return 1
    fi
    sc_commit "$up_ram" "pending $attempt
$specs" || return 1
    while read -r op rule; do
        iptables -t mangle "$op" $rule || return 1
        [ "$op" != -I ] || iptables -t mangle -C $rule || return 1
    done <<EOF
$specs
EOF
    sc_up_finish
}
sc_up_apply() {
    up_plan=$(sc_plan "$1" up) || return 1
    if [ -z "$up_plan" ]; then sc_up_clear; return $?; fi
    wan=$(wan_iface) || return 1
    hooks=$(sc_hooks "$wan") || return 1
    body=$(sc_up_rules) || return 1
    specs="$body
$hooks"
    up_gen="$bridge
$up_plan
$localnets
$hooks"
    if sc_up_owned; then
        [ "$(sed '/^--$/,$d' "$up_ram")" != "$up_gen" ] || return 0
    elif [ "$?" = 2 ]; then
        return 2
    fi
    sc_up_clear && sc_up_install
}
sc_unwire() {
    rc=0
    sc_up_clear || rc=1
    sc_clear || rc=1
    return "$rc"
}
sc_apply() {
    if [ -f "$ENODIA_STATE/.vpn-deactivated" ]; then sc_unwire; return $?; fi
    sc_apply_rc=0
    [ "$2" = up ] || sc_down_apply "$1" || sc_apply_rc=1
    sc_up_apply "$1" || sc_apply_rc=1
    [ ! -f "$ENODIA_STATE/.vpn-deactivated" ] || sc_unwire || return 1
    return "$sc_apply_rc"
}
sc_sample() {
    evidence=pending
    case "$gate" in ready|conflict) ;; *) return 0;; esac
    if [ -f "$ENODIA_STATE/.vpn-off" ] && ! slot_admitted; then
        evidence=waiting
        return 0
    fi
    # In direct fallback ECM may bypass the marked packet path entirely.
    if grep -qx FAILOPEN /tmp/enodia-watchdog.state 2>/dev/null; then
        evidence=failopen
        return 0
    fi
    sc_up_owned || return 0
    wan=$(wan_iface) && [ -n "$wan" ] || return 0
    hooks=$(sc_hooks "$wan") || return 0
    [ "$hooks" = "$(sed '/^--$/,$d; /^-I /!d' "$up_ram")" ] || return 0
    samples=$(sc_counters) || return 0
    evidence=sampled
}
sc_caps() {
    case "$1" in
        conflict) printf '%s' '{"down":{"all":"conflict","vpn":"conflict","direct":"conflict"},"up":{"all":"helper","vpn":"","direct":"helper"}}';;
        ready|offline) printf '%s' '{"down":{"all":"","vpn":"split","direct":"split"},"up":{"all":"helper","vpn":"","direct":"helper"}}';;
        *) printf '{"down":{"all":"%s","vpn":"%s","direct":"%s"},"up":{"all":"%s","vpn":"%s","direct":"%s"}}' "$1" "$1" "$1" "$1" "$1" "$1";;
    esac
}
sc_verdict() {
    case "$1" in ''|*[!0-9]*) echo failed;; 0) echo waiting;; *) echo active;; esac
}
sc_status() (
    m=$1
    set -- $(awk -v m="$m" '$1==m{print $2,$3,$4,$5}' "$current")
    d=${1:-0}; u=${2:-0}; ds=${3:-all}; us=${4:-vpn}
    sc_link "$m"
    state=$link; capability=$link
    if [ "$gate" = conflict ]; then
        gate=ready; sc_link "$m"
        case "$link" in ready|offline) ;; mlo|mlo5) capability=$link; state=$link;; *) capability=$link;; esac
    fi
    up_state=$link
    if [ "$link" = ready ]; then
        up_state=off
        if [ "$u" != 0 ]; then
            up_state=$evidence
            if [ "$evidence" = sampled ]; then
                up_state=pending
                if [ "$(sed '1d;/^--$/,$d;/ /d' "$up_ram")" = "$localnets" ] &&
                    [ "$(head -n 1 "$up_ram")" = "$bridge" ]; then
                    i=$(awk -v m="$m" -v u="$u" '$1==m && $2=="-" && $3==u{print $4}' "$up_ram")
                    if [ -n "$i" ]; then
                        up_state=$(printf '%s\n' "$samples" | awk -v tag="esc_$i" '
                            $1==tag && $2~/^[0-9]+$/ {if(NR==FNR) base=$2; else now=$2}
                            END{if(base=="" || now=="") print "failed"; else print (now+0>base+0?"active":"waiting")}' "$up_ram.base" -)
                    fi
                fi
            fi
        fi
    fi
    [ -z "$sc_wl0_failed" ] || [ "$d" = 0 ] || state=failed
    case "$state" in
        ready)
            state=off
            if [ "$d" != 0 ]; then
                state=pending
                if sc_owned && [ "$(sed '/^--$/,$d' "$ram" | sed '/ /d')" = "$localnets" ]; then
                    i=$(awk -v m="$m" -v a="$addr" -v d="$d" '$1==m && $2==a && $3==d{print $4}' "$ram")
                    if [ -n "$i" ]; then
                        bytes=$(tc -s qdisc show dev wl0 | awk -v h="$i:" '/^qdisc /{ok=($3==h)} ok && $1=="Sent"{print $2; exit}')
                        state=$(sc_verdict "$bytes")
                    fi
                fi
            fi;;
    esac
    if [ "$format" = list ] || [ "$format" = inventory ]; then
        [ "$state" = active ] || d=0
        [ "$up_state" = active ] || u=0
        if [ "$d:$u" = 0:0 ]; then
            [ "$format" != inventory ] || echo "$m"
        else printf '%s "cap_down":%s,"cap_up":%s,"cap_down_scope":"%s","cap_up_scope":"%s"\n' "$m" "$d" "$u" "$ds" "$us"; fi
        exit 0
    fi
    printf '{"mac":"%s","down":%s,"up":%s,"down_scope":"%s","up_scope":"%s","state":"%s","up_state":"%s","model":"%s","caps":%s}\n' \
        "$m" "$d" "$u" "$ds" "$us" "$state" "$up_state" "$(router_label | tr -cd 'A-Za-z0-9._-')" "$(sc_caps "$capability")"
)
sc_publish() {
    sc_deferred && return 1
    sc_text=$(cat "$1") && [ -n "$sc_text" ] || return 1
    # mv may die after the rename. Never roll back the runtime of the
    # first save to an empty draft if its exact bytes are already durable.
    sc_commit "$store" "$sc_text" || { sc_current && cmp -s "$1" "$store"; }
}
sc_change() {
    change_scope=both
    if [ "$1" = import ]; then
        [ -f "$2" ] && bk_caps_valid "$2" && sc_stage_file "$lock/next" sc_normalize "$2" || return 1
    else
        # Legacy panels submit download alone and upload=0.
        if [ -z "$5$6" ] && [ "$4" = 0 ]; then set -- "$1" "$2" "$3" 0 all vpn; fi
        bk_caps_mac "$2" && bk_caps_rate "$3" && bk_caps_rate "$4" && bk_caps_scopes "$5" "$6" || return 1
        row=
        # A locked download value may be preserved, never edited. Keep
        # download out of both application and rollback of that upload edit.
        if [ "$gate" = conflict ]; then
            saved_down=$(awk -v m="$2" '$1==m{print $2}' "$current") || return 1
            if [ "$3" = "${saved_down:-0}" ]; then change_scope=up; fi
        fi
        if [ "$3:$4" != 0:0 ]; then
            if [ "$change_scope" = up ]; then gate=ready; sc_link "$2"; gate=conflict; else sc_link "$2"; fi
            case "$link" in ready|offline) ;; *) return 1;; esac
            row="$2 $3 $4 $5 $6"
        fi
        sc_stage_file "$lock/next" lbl_without "$current" "^$2 " "$row" || return 1
    fi
    bk_caps_valid "$lock/next" || return 1
    if sc_apply "$lock/next" "$change_scope" && sc_publish "$lock/next"; then return 0; fi
    sc_current || return 1
    sc_probe
    sc_apply "$current" "$change_scope" || echo 'speed-cap: rollback failed' >&2
    return 1
}
case "$1" in
    import|validate) command -v bk_caps_valid >/dev/null 2>&1 || { echo "Не установлен backup-lib.sh." >&2; exit 1; } ;;
esac
[ "$1" != validate ] || { [ -f "$2" ] && bk_caps_valid "$2"; exit $?; }
# Only the detached worker waits for the owner and the event journal.
# fd 9 also covers simultaneous start-stop-daemon launches.
sc_background() {
    sc_timeout=$1; shift
    if timeout -s KILL -t 12 true 2>/dev/null; then
        set -- -s KILL -t "$sc_timeout" sh "$ENODIA_DIR/speed-cap.sh" "$@"
    else
        set -- -s KILL "$sc_timeout" sh "$ENODIA_DIR/speed-cap.sh" "$@"
    fi
    SC_DETACHED=1 timeout "$@" 9>&-
}
SC_MOD_LOCK=
sc_mod_lease_drop() {
    exec 5>&- 2>/dev/null || :
    [ -z "${SC_MOD_LOCK:-}" ] || lbl_lock_drop_owned "$SC_MOD_LOCK"
    SC_MOD_LOCK=
}
# Acquire the module-selection lease BEFORE the cap lock so removal cannot race
# a deferred restore import. Returns 0 = admitted, 75 = retryable, 1 = refused.
sc_mod_admit_import() {
    _sc_mlock="$ENODIA_STATE/.mod-selection.lock"
    if [ ! -f "$ENODIA_DIR/modules-lib.sh" ]; then
        if [ -e "$ENODIA_STATE/.pkg-release" ] || [ -e "$ENODIA_STATE/.code-modules" ] ||
           [ -e "$ENODIA_STATE/.pkg-sums.full" ] || [ -e "$ENODIA_BOOT/.mods-gen" ] ||
           [ -f "$ENODIA_BOOT/.mod-recovery" ]; then
            return 1
        fi
        return 0
    fi
    command -v lbl_lock_take >/dev/null 2>&1 || . "$ENODIA_DIR/label-lib.sh" || return 1
    command -v flock >/dev/null 2>&1 || return 75
    lbl_lock_take "$_sc_mlock" "$MOD_SELECTION_HOLDERS" || return 75
    SC_MOD_LOCK=$_sc_mlock
    if ! { exec 5>"$_sc_mlock/lease" && flock -nx 5; }; then
        sc_mod_lease_drop; return 75
    fi
    if [ -f "$ENODIA_BOOT/.mod-recovery" ]; then
        sc_mod_lease_drop; return 75
    fi
    if [ ! -f "$ENODIA_DIR/speed-cap.sh" ] || [ ! -f "$ENODIA_DIR/modules-lib.sh" ]; then
        sc_mod_lease_drop; return 1
    fi
    . "$ENODIA_DIR/modules-lib.sh"
    if mod_release_present; then
        if ! mod_verify_baseline || ! mod_code_installed mod-parental; then
            sc_mod_lease_drop; return 1
        fi
        _sc_sgen=
        if sc_private "$1.gen" && IFS= read -r _sc_sgen < "$1.gen" &&
           [ -n "$_sc_sgen" ] && [ "$_sc_sgen" = "$(mod_generation)" ]; then :
        else
            sc_mod_lease_drop; return 1
        fi
    fi
    return 0
}
sc_stage_cleanup() {
    rm -f "$1"
    [ ! -e "$1.gen" ] || rm -f "$1.gen"
}
sc_restore_ready() {
    [ -f /tmp/enodia-restore.state ] &&
        read -r phase stamp changed skipped failed stage < /tmp/enodia-restore.state &&
        [ "$phase" = DONE ] || return 1
    [ -z "$1" ] || [ "$1" = "$stage $stamp" ] || return 1
    case "$stage" in /tmp/enodia-restore-caps.??????) ;; *) return 1;; esac
    sc_private "$stage" || return 1
    if [ -f "$DL_SC_BASE.receipt" ] && IFS= read -r receipt < "$DL_SC_BASE.receipt" && [ "$receipt" = "$stage 0" ]; then
        sc_stage_cleanup "$stage"
        return 1
    fi
    # A worker that missed the handoff must not apply a stale archive
    # on a later tick after the panel has already reported a partial import.
    remaining=0
    if [ -f "$ENODIA_DIR/clock-lib.sh" ]; then
        . "$ENODIA_DIR/clock-lib.sh"
        remaining=$((30 - $(age_since "$stamp")))
        if [ "$remaining" -le 0 ]; then sc_stage_cleanup "$stage"; return 1; fi
    fi
}
sc_worker_import_once() {
    sc_mod_admit_import "$stage"
    result=$?
    if [ "$result" = 0 ]; then
        # Exported, not prefixed: the router's ash keeps `VAR=x func` from the programs the function
        # starts, so the import asked for the lease this worker holds and answered «busy» for ever.
        export SC_MOD_LEASE_HELD=1
        sc_background "$1" import "$stage"; result=$?
        unset SC_MOD_LEASE_HELD
        if [ "$result" != 75 ]; then
            lbl_commit "$DL_SC_BASE.receipt" "$stage $result" || { sc_mod_lease_drop; exit 1; }
            sc_stage_cleanup "$stage" || { sc_mod_lease_drop; exit 1; }
        fi
        sc_mod_lease_drop
    elif [ "$result" != 75 ]; then
        lbl_commit "$DL_SC_BASE.receipt" "$stage $result" || exit 1
        sc_stage_cleanup "$stage" || exit 1
    fi
}
sc_worker() {
    exec 9>>"$lock/worker" || exit 1
    flock -n -x 9 || exit 0
    trap 'sc_mod_lease_drop' EXIT
    trap 'exit 1' HUP INT TERM
    # A restore can arrive during an ordinary watchdog reconciliation.
    for pass in 1 2; do
        kind=reconcile
        if sc_restore_ready; then
            kind=import
            retry_key="$stage $stamp"
            sc_worker_import_once 12
            if [ "$result" = 75 ]; then
                sleep 1
                sc_restore_ready "$retry_key" && [ "$remaining" -gt 1 ] || break
                # Leave time to publish the receipt before the panel deadline.
                retry_budget=$((remaining - 1))
                [ "$retry_budget" -le 12 ] || retry_budget=12
                sc_worker_import_once "$retry_budget"
            fi
            [ "$result" != 75 ] || break
        else
            sc_background 12 reconcile; result=$?
            [ "$result" != 75 ] || break
        fi
        if [ "$result" != 0 ]; then
            _crlog "speed-cap: $kind rc=$result" >&2
            if [ -f "$ENODIA_DIR/events.sh" ]; then
                sh "$ENODIA_DIR/events.sh" add speed-cap 3600 "Ограничение скорости не применено" \
                    "Проверьте ограничения скорости устройства ($kind rc=$result)." 9>&- || :
            fi
        fi
        sc_restore_ready || break
    done
    exit 0
}
_daemon_priv_dir "$lock" || exit 1
[ "$1" != worker ] || sc_worker
if [ "$1" = import ] && [ "${SC_MOD_LEASE_HELD:-0}" != 1 ]; then
    sc_mod_admit_import "$2"
    _sc_admit_rc=$?
    [ "$_sc_admit_rc" = 0 ] || exit "$_sc_admit_rc"
    trap 'sc_mod_lease_drop' EXIT
    trap 'exit 1' HUP INT TERM
fi
exec 8>>"$lock/hold" || exit 1
sc_wait=5
while ! flock -x -n 8; do
    [ "$sc_wait" -gt 0 ] || exit 1
    sc_wait=$((sc_wait-1)); sleep 1
done
sc_start=$(proc_start_id "$$") && [ -n "$sc_start" ] || exit 1
attempt=$$.$sc_start
lbl_commit "$lock/attempt" "$attempt" || exit 1
trap 'sc_finish' EXIT
trap 'exit 1' HUP INT TERM
if [ -f "$ENODIA_DIR/ipt-lib.sh" ]; then . "$ENODIA_DIR/ipt-lib.sh"; fi
if [ -f "$ENODIA_DIR/ip-lib.sh" ]; then . "$ENODIA_DIR/ip-lib.sh"; fi
if [ "${SC_DETACHED:-}" = 1 ]; then
    sc_time_arg=
    if timeout -s KILL -t 1 true 2>/dev/null; then sc_time_arg=-t; fi
    iptables() { sc_worker_io "$@"; }
fi
case "$1" in
    unwire|teardown)
        sc_unwire && sc_gone && fw=$(sc_fw) && [ -z "$fw" ]
        exit $?;;
    reconcile|set|import)
        down_blocked=0
        if sc_private "$ram" && sc_pending "$ram" && ! sc_clear; then
            down_blocked=1
        fi
        ;;
esac
current=$store
if [ ! -e "$store" ]; then current=$lock/empty; sc_commit "$current" v2 || exit 1; fi
bk_caps_valid "$current" || exit 1
if [ "$(head -n 1 "$current")" = v1 ]; then
    sc_stage_file "$lock/migrated" sc_normalize "$current" && bk_caps_valid "$lock/migrated" || exit 1
    current=$lock/migrated
    if [ "$1" = reconcile ]; then sc_publish "$current" || exit 1; fi
fi
sc_probe
if [ "${down_blocked:-0}" = 1 ]; then
    # A disputed root stays journaled. Never apply the draft of a failed
    # set/import, but still recover the committed upload rows.
    sc_apply "$current" up
    echo 'Не удалось восстановить ограничение загрузки.' >&2
    exit 1
fi
case "$1" in
    probe) echo "$gate";;
    caps) sc_caps "$gate";;
    status) bk_caps_mac "$2" && sc_sample && sc_status "$2";;
    list|inventory) format=$1; sc_sample; while read -r m d u ds us; do [ "$m" = v2 ] || sc_status "$m"; done < "$current";;
    reconcile) sc_apply "$current";;
    wired) if [ -f "$ram" ]; then sc_owned && { [ ! -f "$up_ram" ] || sc_up_owned; }; else sc_up_owned; fi;;
    set|import) sc_change "$@" || { echo 'Не удалось применить ограничение скорости.'; exit 1; };;
    *) exit 2;;
esac
