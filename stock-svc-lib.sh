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
