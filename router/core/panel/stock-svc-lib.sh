#!/bin/sh
# Stock launcher, process identity and user-visible impact share one catalog.
# id | class | init | exact stock executables | fallback | native start gate | impact key
# Optional last field names every required process group (+ = all, comma = alternatives).
stock_catalog() {
    cat <<'EOF'
cloud|safe|messagingagent.sh|/usr/bin/messagingagent|term|messaging|mi-home
telemetry|safe|xq_info_sync_mqtt|/usr/sbin/xq_info_sync_mqtt|-|-|telemetry
broker|safe|mosquitto|/usr/sbin/mosquitto /usr/bin/mosquitto|-|-|scenes
mesh|safe|cab_meshd|/usr/sbin/cab_meshd|-|-|mesh
roam|safe|miwifi-roam|/usr/sbin/miwifi-roam|-|-|roaming
discovery|safe|miwifi-discovery|/usr/sbin/miwifi-discovery|-|-|discovery
controller|safe|smartcontroller|/usr/sbin/smartcontroller|-|-|controller
miio|safe|miio_client|/usr/bin/miio_client /usr/bin/miio_master /usr/sbin/miio_client|-|-|miio
web|caveat|nginx|/usr/sbin/nginx /usr/bin/spawn-fcgi /usr/bin/fcgi-cgi|term|-|stock-web|/usr/sbin/nginx+/usr/bin/fcgi-cgi
wifi|caveat|qca-wpa-supplicant|/usr/sbin/wpa_supplicant|boot|-|wifi-client
init|never|boot|/sbin/procd /sbin/init|-|-|core
network|never|network|/sbin/netifd /sbin/netifd-wrapper /sbin/udhcpc|-|-|core
dnsmasq|never|dnsmasq|/usr/sbin/dnsmasq|-|-|core
odhcpd|never|odhcpd|/usr/sbin/odhcpd|-|-|core
hostapd|never|hostapd|/usr/sbin/hostapd|-|-|core
firewall|never|firewall|/sbin/fw3|-|-|core
ubus|never|ubus|/sbin/ubusd|-|-|core
rpcd|never|rpcd|/sbin/rpcd|-|-|core
cron|never|cron|/usr/sbin/crond|-|-|core
dropbear|never|dropbear|/usr/sbin/dropbear /etc/crontabs/dropbearmulti/dropbear|-|-|core
EOF
}

# Legacy launchers have no procd PID. Attribute only executable identities the
# launcher names, plus the launcher itself when it runs as a shell script.
stock_legacy() {
    awk '
        function emit() {
            if (!file || procd || !start) return
            print "L|" name "|" file
            for (p in paths) print "L|" name "|" p
        }
        FNR==1 {
            emit(); file=FILENAME; name=file; sub(/^.*\//,"",name)
            stem=name; sub(/\.sh$/,"",stem); procd=start=0
            for (p in paths) delete paths[p]
        }
        /^[ \t]*USE_PROCD=["\047]?1(["\047; \t]|$)/ { procd=1 }
        /^[ \t]*start[ \t]*\(\)/ { start=1 }
        /^[ \t]*#/ { next }
        {
            line=$0
            while (match(line, /\/(usr\/)?s?bin\/[A-Za-z0-9_.+-]+/)) {
                path=substr(line,RSTART,RLENGTH); line=substr(line,RSTART+RLENGTH)
                bin=path; sub(/^.*\//,"",bin)
                if (bin==name || bin==stem || $0~/^[ \t]*(PROG|DAEMON|BIN|DAEMON_BIN)=/ ||
                    $0~/^[ \t]*exec[ \t]+/ || $0~/start-stop-daemon.*[ \t](-x|--exec)[ \t]+/) paths[path]=1
            }
        }
        END { emit() }' /etc/init.d/* 2>/dev/null
}

# Only stock registrations with an init script (or their netifd children) enter
# the read-only inventory. A procd instance can be registered without a PID.
stock_instances() {
    _si_json=$(ubus call service list 2>/dev/null) || return 1
    printf '%s\n' "$_si_json" | jsonfilter -e '@' >/dev/null 2>&1 || return 1
    printf '%s\n' "$_si_json" | awk '
        /^[\t ]*"[A-Za-z0-9._-]+"[\t ]*:[\t ]*\{/ {
            line=$0; sub(/^[\t ]*"/,"",line); sub(/".*/,"",line)
            space=$0; sub(/[^\t ].*/,"",space); depth=length(space)
            if (depth==1) service=line
            if (depth==3 && instances) { print service "|0"; instance=1 }
            if (depth==2) { instances=(line=="instances"); instance=0 }
        }
        /^[\t ]{3}\}[,]?$/ { instance=0 }
        /^[\t ]*"pid"[\t ]*:/ && instance {
            line=$0; sub(/^[^:]*:[\t ]*/,"",line); sub(/,.*/,"",line)
            if (line~/^[1-9][0-9]*$/) print service "|" line
        }'
}

stock_proc_rows() (
    set +f
    set -- /proc/[0-9]*
    set -f
    _sp_us=$(printf '\037')
    for _sp_dir do
        [ -r "$_sp_dir/status" ] || continue
        _sp_rss=$(awk '/^VmRSS:/ && $2+0>0 {print $2+0; exit}' "$_sp_dir/status" 2>/dev/null)
        [ -n "$_sp_rss" ] || continue
        _sp_exe=$(readlink "$_sp_dir/exe" 2>/dev/null) || continue
        case "$_sp_exe" in *[!a-zA-Z0-9_./+-]*) continue ;; esac
        _sp_raw=$(tr '\037\000' ' \037' 2>/dev/null < "$_sp_dir/cmdline")
        case "$_sp_raw:$_sp_exe" in
            *"$ENODIA_DIR/"*|*"${ENODIA_BIN:-/data/usr/app/enodia-bin}/"*|*"${IMG_ROOT:-/tmp/enodia-img}/"*) continue ;;
        esac
        IFS="$_sp_us"
        set -- $_sp_raw
        unset IFS
        _sp_a0=${1:-} _sp_a1=
        case "$_sp_exe" in */busybox|*/sh|*/ash) _sp_a1=${2:-} ;; esac
        case "$_sp_a0$_sp_a1" in *[!a-zA-Z0-9_./+-]*) _sp_a0=; _sp_a1= ;; esac
        # The boot hook can restore only the system-wide supplicant.
        if [ "$_sp_exe" = /usr/sbin/wpa_supplicant ]; then
            case "$_sp_us$_sp_raw$_sp_us" in
                *"$_sp_us-g$_sp_us/var/run/wpa_supplicantglobal$_sp_us"*) ;;
                *) _sp_exe= ;;
            esac
        fi
        _sp_stat=$(awk '{sub(/^.*\) /,""); if ($1!="Z" && NF>=20) print $2 "|" $20}' "$_sp_dir/stat" 2>/dev/null)
        [ -n "$_sp_stat" ] || continue
        printf 'P|%s|%s|%s|%s|%s|%s|%s\n' "${_sp_dir##*/}" "${_sp_stat%|*}" "$_sp_rss" "$_sp_exe" "${_sp_stat#*|}" "$_sp_a0" "$_sp_a1"
    done
)

# The catalog matches exact executables and argv[0]. procd also ties a live
# child to its launcher even where the daemon forks or runs under a shell.
stock_scan() (
    set +f
    _stock_instances=$(stock_instances) || return 1
    awk '
        $2 ~ /^[0-9]+$/ { mem[$1]=$2 }
        END {
            if ("MemAvailable:" in mem) printf "M|%d|%d|memavailable\n", mem["MemTotal:"], mem["MemAvailable:"]
            else printf "M|%d|%d|estimate\n", mem["MemTotal:"], mem["MemFree:"]+mem["Buffers:"]+mem["Cached:"]
        }' /proc/meminfo || return 1
    {
        stock_catalog | while IFS='|' read -r _sc_id _sc_class _sc_init _sc_exe _sc_stop _sc_gate _sc_impact _sc_required; do
            _sc_present=0
            [ ! -x "/etc/init.d/$_sc_init" ] || _sc_present=1
            printf 'C|%s|%s|%s|%s|%s|%s|%s\n' "$_sc_id" "$_sc_class" "$_sc_init" "$_sc_exe" "$_sc_impact" "$_sc_present" "$_sc_required"
        done
        printf '%s\n' "$_stock_instances" | while IFS='|' read -r _sc_init _sc_pid; do
            [ -x "/etc/init.d/$_sc_init" ] || continue
            printf 'I|%s|%s\n' "$_sc_init" "$_sc_pid"
        done
        if [ -z "${1:-}" ]; then stock_legacy; fi
        stock_proc_rows
    } | awk -F'|' -v selected="${1:-}" '
        $1=="C" {
            id=$2; known[++n]=id; classes[id]=$3; init[id]=$4; mapped[$4]=id
            impact[id]=$6; present[id]=$7
            split($5, paths, " "); for (i in paths) exact[paths[i]]=id
            required[id]=split($8 ? $8 : $5, groups, /[+]/)
            for (g=1; g<=required[id]; g++) {
                split(groups[g], paths, /[, ]/)
                for (i in paths) component[id,paths[i]]=g
            }
        }
        $1=="I" { registered[$2]=1; if ($3) supervised[$3]=$2 }
        $1=="L" && $2~/^[a-zA-Z0-9_.-]+$/ {
            # Aliases shared by multiple launchers do not establish ownership.
            if ($3 in owner && owner[$3]!=$2) owner[$3]=""; else owner[$3]=$2
        }
        $1=="P" {
            rss[$2]=$4; parent[$2]=$3; exe[$2]=$5; started[$2]=$6; direct[$2]=exact[$5]
            alias[$2]=$7; script[$2]=$8
        }
        END {
            for (p in rss) {
                svc=supervised[p]
                id=svc ? mapped[svc] : direct[p]
                for (q=parent[p]; !id && q>1 && q in parent && !svc; q=parent[q]) {
                    if (q==parent[q]) break
                    if (supervised[q]) svc=supervised[q]
                    else if (direct[q]) id=direct[q]
                }
                if (!id && svc) id=mapped[svc]
                if (id) {
                    sum[id]+=rss[p]; count[id]++
                    g=component[id,exe[p]]; if (g) alive[id,g]=1
                    if (!first[id] || started[p]<first[id]) first[id]=started[p]
                    if (selected==id && direct[p]==id) print "P|" p "|" started[p] "|" exe[p]
                } else {
                    for (q=p; !svc && q>1 && q in parent; q=parent[q]) {
                        svc=owner[exe[q]]; if (!svc) svc=owner[alias[q]]; if (!svc) svc=owner[script[q]]
                        if (q==parent[q]) break
                    }
                    if (svc) other[svc]+=rss[p]
                }
            }
            for (i=1; i<=n; i++) {
                id=known[i]
                if (selected!="" && selected!=id) continue
                if (classes[id]=="never") {
                    if (count[id]) print "O|" id "|" sum[id]
                    continue
                }
                ready=1; for (g=1; g<=required[id]; g++) if (!alive[id,g]) ready=0
                printf "S|%s|%s|%s|%s|%d|%d|%d|%d|%s|%d\n",id,classes[id],init[id],impact[id],present[id],registered[init[id]],sum[id],count[id],first[id]+0,ready
            }
            if (selected=="") for (svc in other) print "O|" svc "|" other[svc]
        }'
)
