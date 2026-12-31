#!/bin/sh
# ip-lib.sh — общий примитив «внешний IPv4» (что видит удалённая сторона на заданном пути).
# ЕДИНЫЙ источник истины вместо россыпи разнобойных `curl … https://api.ipify.org` по проекту
# (cgi-bin/ip, status.sh, watchdog, диагностики). Только читает сеть, ничего не меняет.
#
# ГЛАВНАЯ ГРАБЛЯ (ядро 4.4 — AX3600/BE3600, поймано на железе 2026-07-16): hostname-проба
# `curl https://api.ipify.org` на ядре 4.4 молча возвращала ПУСТО — egress в шапке панели не
# отображался, status.sh писал «api.ipify.org не ответил», — при том что само имя РЕЗОЛВИЛОСЬ
# (nslookup ок) и туннель работал. IP-ЛИТЕРАЛ Cloudflare trace (`https://1.1.1.1/cdn-cgi/trace`,
# строка `ip=…`) НЕ зависит от DNS и отдаёт ответ на ОБОИХ ядрах (5.4 и 4.4) за ~0 с. Это тот же
# принцип «IP-литерал вместо хрупкого busybox-DNS», что и DoH в fetch_url движка списков.
# `-k`: на старом OpenSSL (1.0.2q, ядро 4.4) сертификат к 1.1.1.1 по IP не всегда валиден; из
# ответа берём ТОЛЬКО строку IP (не секрет), поэтому проверку сертификата тут можно опустить.

# Cloudflare reports these exact trace values for working free and paid WARP.
WARP_TRACE_ERE='^warp=(on|plus)$'

# Packet and connection layout. 0 = direct, 1 = main, 2..13 = exit.
# miqos owns 0xffff8000 (RC06) or 0xffff0020 (R3600). Even the low byte is shared.
# Keep the raw ID for comparisons and conntrack. Append PBR_SUFFIX at the kernel boundary.
PBR_MASK=0xf
PBR_SUFFIX=/$PBR_MASK

PBR_READ="(/($PBR_MASK|0x7|0xffffffff))?"  # accept pre-upgrade exact selectors too
PBR_MAIN_RE="^[0-9]+:[[:space:]]+from all fwmark 0x1$PBR_READ (lookup|table) 1000[[:space:]]*$"

# Layout shared by ash and awk. Columns: id, mark, table, lookup pref,
# road pref, SOCKS and redirect ports. Distinct selectors at 98 coexist
# before main. Roads stay clear of probes 51/88 and guest 90. Neither
# firmware's mwan3 (0x3f00) nor miqos owns these four bits.
# RP04 reserves 1003 for wan_2_dns. Never route through or flush that table.
if [ -z "${PBR_LAYOUT:-}" ]; then
    _pbr_three=1003
    if [ -r /etc/iproute2/rt_tables ]; then
        while read -r _pbr_num _pbr_name; do
            [ "$_pbr_num" != 1003 ] || { _pbr_three=1103; break; }
        done < /etc/iproute2/rt_tables
    fi
    PBR_LAYOUT=" 0:0x1:1000:99:0:10808:10901 1:0x1:1000:99:0:10808:10901
 2:0x2:1002:92:82:10832:10902 3:0x3:$_pbr_three:93:83:10833:10903
 4:0x4:1004:94:84:10834:10904 5:0x5:1005:95:85:10835:10905
 6:0x6:1006:96:86:10836:10906 7:0x7:1007:97:87:10837:10907
 8:0x8:1008:98:72:10838:10908 9:0x9:1009:98:73:10839:10909
 10:0xa:1010:98:74:10840:10910 11:0xb:1011:98:75:10841:10911
 12:0xc:1012:98:76:10842:10912 13:0xd:1013:98:77:10843:10913 "
fi
# No command substitution on a tick. The caller copies results it needs
# across another lookup. Never accept a prefix, a sign or a leading zero.
slot_map() {
    case "$1" in [0-9]|1[0-3]) ;; *) return 1 ;; esac
    _pbr_row=${PBR_LAYOUT#*" $1:"}
    _pbr_row=${_pbr_row%%[[:space:]]*}
    SM_MARK=${_pbr_row%%:*}; _pbr_row=${_pbr_row#*:}
    SM_TABLE=${_pbr_row%%:*}; _pbr_row=${_pbr_row#*:}
    SM_PREF=${_pbr_row%%:*}; _pbr_row=${_pbr_row#*:}
    SM_ROAD=${_pbr_row%%:*}; _pbr_row=${_pbr_row#*:}
    SM_SOCKS=${_pbr_row%%:*}; SM_REDIRECT=${_pbr_row#*:}
    SM_AWG=awg$1; SM_TT=tt$1; SM_MQ=mq$1; SM_TUN=xtun$1
    [ "$1" != 0 ] || SM_TUN=xtun
}
slot_from_road() {
    case "$1" in [78][2-7]) ;; *) return 1 ;; esac
    _pbr_pre=${PBR_LAYOUT%%:"$1":*}; _pbr_pre=${_pbr_pre##* }
    SM_ID=${_pbr_pre%%:*}
    slot_map "$SM_ID" && [ "$SM_ROAD" = "$1" ]
}
slot_from_table() {
    case "$1" in 100[2-9]|101[0-3]|1103) ;; *) return 1 ;; esac
    _pbr_pre=${PBR_LAYOUT%%:"$1":*}; _pbr_pre=${_pbr_pre##* }
    SM_ID=${_pbr_pre%%:*}
    slot_map "$SM_ID" && [ "$SM_TABLE" = "$1" ]
}
slot_table() { slot_map "$1" && echo "$SM_TABLE"; }
slot_socks_port() { slot_map "$1" && echo "$SM_SOCKS"; }
slot_mark() { slot_map "$1" && echo "$SM_MARK"; }
PBR_AWK='BEGIN {
    gsub(/[[:space:]]+/, " ", layout); sub(/^ /,"",layout); sub(/ $/,"",layout)
    nmap=split(layout,pbrRows," ")
    for(pbrI=1;pbrI<=nmap;pbrI++) {
        split(pbrRows[pbrI],pbr,":"); pbrK=pbr[1]
        mark[pbrK]=pbr[2]; tab[pbrK]=pbr[3]; prefOf[pbrK]=pbr[4]; road[pbrK]=pbr[5]
        byMark[pbr[2]]=pbrK; byTab[pbr[3]]=pbrK; byRoad[pbr[5]]=pbrK
    }
}'

# After a failed removal, prove that the table (or the default owned by $2) is clear.
ip_routes_absent() (
    _routes=$(LC_ALL=C ip route show table "$1" 2>&1)
    case "$?:$_routes" in
        *:*'Dump was interrupted'*) return 1 ;;
        0:|[1-9]*:*'FIB table does not exist'*) return 0 ;;
        0:*)
            [ -n "${2:-}" ] || return 1
            printf '%s\n' "$_routes" | awk -v d="$2" '$1=="default" && $2=="dev" && $3==d {exit 1}' ;;
        [1-9]*:*'Dump terminated'*)
            # BE7000 can report only this diagnostic for an absent FIB. Use numeric
            # IDs even with rt_tables aliases, with a fallback for older iproute2.
            _num=1
            _all=$(LC_ALL=C ip -N -4 route show table all 2>&1) || {
                _num=0
                _all=$(LC_ALL=C ip -4 route show table all 2>&1) || return 1
            }
            case "$_all" in *'Dump was interrupted'*) return 1 ;; esac
            _alias=''
            if [ "$_num" = 0 ] && [ -r /etc/iproute2/rt_tables ]; then
                _alias=$(awk -v t="$1" '$1==t && $2!="" {print $2; exit}' /etc/iproute2/rt_tables 2>/dev/null)
            fi
            printf '%s\n' "$_all" | awk -v t="$1" -v a="$_alias" -v d="${2:-}" '
                {
                    hit=0
                    for(i=1;i<NF;i++) if($i=="table" && ($(i+1)==t || (a!="" && $(i+1)==a))) { hit=1; break }
                    if(!hit) next
                    if(d=="") exit 1
                    if($1=="default" && $2=="dev" && $3==d) exit 1
                }' ;;
        *) return 1 ;;
    esac
)

# These tables are new on upgrade. Never claim somebody else's routes.
slot_new_table() { case "$1" in 100[89]|101[0-3]|1103) return 0 ;; *) return 1 ;; esac; }
# Nobody else's rule may look into a new table: our default there would pull their traffic into the VPN.
slot_table_free() {   # table
    _stf_rules=$(ip -N rule show 2>/dev/null) && [ -n "$_stf_rules" ] || _stf_rules=$(ip rule show 2>/dev/null) || return 1
    printf '%s\n' "$_stf_rules" | awk -v t="$1" -v layout="$PBR_LAYOUT" -v suffix="$PBR_SUFFIX" "$PBR_AWK"'
        { hit=0; for(i=2;i<NF;i++) if(($i=="lookup" || $i=="table") && $(i+1)==t) hit=1 }
        !hit { next }
        NF==7 && $2=="from" && $3=="all" && $4=="to" {
            id=byRoad[$1+0]
            if (id+0>=2 && $1==road[id] ":" && t==tab[id] && $5~/^[0-9.]+(\/32)?$/) next
        }
        NF==7 && $2=="from" && $3=="all" && $4=="fwmark" {
            m=$5; sub(/\/.*/,"",m); id=byMark[m]
            if (id+0>=2 && $5==(m suffix) && ($1==prefOf[id] ":" ? t==tab[id] :
                $1~/^(10[4-9]|11[0-5]):$/ && t!=tab[id] && (t in byTab))) next
        }
        { bad=1; exit }
        END { exit bad+0 }'
}
slot_default_refused() {
    printf 'Не удалось занять таблицу маршрутизации %s для выхода WARP · MASQUE. Возможно, таблицу использует другая служба.\n' "$1"
    return 1
}
slot_install_default() {   # device, table, [strict|check]
    if [ -z "${3:-}" ] && ! slot_new_table "$2"; then ip route replace default dev "$1" table "$2"; return; fi
    _sid_rows=$(LC_ALL=C ip route show table "$2" 2>&1) || { ip_routes_absent "$2" || return 1; _sid_rows=; }
    case "$_sid_rows " in
        ' ') slot_table_free "$2" || return 1
             [ "${3:-}" != check ] || return 0
             ip route add default dev "$1" table "$2" || return 1
             [ "$2" != 1103 ] || _sid_rows=$(ip route show table 1103 2>/dev/null) || return 1 ;;   # not-wan: migrated exit
        *"
"*|*'Dump was interrupted'*) return 1 ;;
        "default dev $1 "*) [ -z "${3:-}" ] || slot_table_free "$2" || return 1 ;;
        *) return 1 ;;
    esac
    [ "$2" = 1103 ] && [ "${3:-}" != check ] || return 0
    # Warm 1.7 carriers can still have a default in wan_2_dns. Prove both ends.
    case "$_sid_rows " in "default dev $1 "*) ;; *) return 1 ;; esac
    _sid_old=$(ip route show table 1003 2>/dev/null) || { ip_routes_absent 1003 "$1"; return; }   # not-wan: old exit default
    case "
$_sid_old " in *"
default dev $1 "*) ip route del default dev "$1" table 1003 ;; esac
}

# ct-lib and the standalone installer only need the layout. Avoid loading
# unrelated functions (including ks-lib from a possibly damaged live tree).
[ "${_pbr_only:-}" != 1 ] || return 0

# ip addr add also installs a connected route in main. Only keep a small
# non-overlapping subnet (at most 256 addresses). No kernel query for hosts.
ip_tunnel_addr() {
    _ita_ip=${1%%/*}
    case "$_ita_ip" in
        *:*) _ita_bits=128 ;;
        *) _ita_bits=32 ;;
    esac
    case "$_ita_bits:${1#*/}" in
        32:2[4-9]|32:3[01]|128:12[0-7]) ;;
        *) printf '%s/%s\n' "$_ita_ip" "$_ita_bits"; return ;;
    esac
    _ita_rows=$(ip -o addr show 2>/dev/null) || _ita_rows=
    LC_ALL=C awk -v bits="$_ita_bits" -v addr="$1" '
    # Fixed-width hex avoids rounding 128-bit addresses to floating point.
    function hexip(ip,    a,n,i,h,s,g) {
        if(bits==32) {
            if(split(ip,a,".")!=4) return ""
            for(i=1;i<=4;i++) {
                if(a[i]!~/^(0|[1-9][0-9]?[0-9]?)$/ || a[i]+0>255) return ""
                s=s sprintf("%02x",a[i])
            }
        } else {
            n=split(tolower(ip),a,":")
            for(i=1;i<=n;i++) {
                h=a[i]
                if(h=="") {
                    if(i==1 || i==n) continue
                    if(g++) return ""
                    s=s substr("00000000000000000000000000000000",1,4*(9-n+(a[1]=="")+(a[n]=="")))
                } else {
                    if(length(h)>4 || h~/[^0-9a-f]/) return ""
                    s=s substr("0000",1,4-length(h)) h
                }
            }
        }
        return length(s)*4==bits ? s : ""
    }
    function overlaps(a,b,p,    i,d,hex) {
        i=int(p/4)
        if("x" substr(a,1,i)!="x" substr(b,1,i)) return 0
        if(p%4==0) return 1
        d=2^(4-p%4); hex="0123456789abcdef"
        return int((index(hex,substr(a,i+1,1))-1)/d)==int((index(hex,substr(b,i+1,1))-1)/d)
    }
    function clash(row,    b,net,p) {
        split(row,b,"/"); net=hexip(b[1]); p=b[2]
        return (!length(net) || p!~/^[0-9]+$/ || p+0>bits || overlaps(host,net,p+0<t[2]+0 ? p+0 : t[2]+0))
    }
    BEGIN { split(addr,t,"/"); host=hexip(t[1]) }
    $3==(bits==32 ? "inet" : "inet6") {
        if($2 ~ /^br/) seen=1
        if($2=="lo") next
        if($5=="peer") {
            if(clash($4 "/" bits) || clash($6)) { conflict=1; exit }
        } else if(clash($4)) {
            conflict=1; exit
        }
    }
    END { print (seen && length(host) && !conflict ? addr : t[1] "/" bits) }
    ' <<EOF
$_ita_rows
EOF
}

# Install the lookup before any OUTPUT rule starts preserving stock bits.
# A successful write is insufficient if the kernel dump lacks the replacement.
pbr_main_rows() {
    printf '%s\n' "$1" | awk -v suffix="$PBR_SUFFIX" '
        $1=="99:" && $2=="from" && $3=="all" && $4=="fwmark" &&
        ($6=="lookup" || $6=="table") && $7=="1000" && NF==7 {
            if ($5=="0x1" suffix) have=1
            else if ($5=="0x1/0x7") three++
            else if ($5=="0x1" || $5=="0x1/0xffffffff") old++
        }
        END {print have+0,old+0 (three ? ":" three : "")}'
}
pbr_main_ensure() {
    [ -n "$PBR_SUFFIX" ] || return 1
    if [ "$#" = 0 ]; then _pm_rules=$(ip rule show 2>/dev/null) || return 1; else _pm_rules=$1; fi
    _pm_rows=$(pbr_main_rows "$_pm_rules") || return 1
    # Slot replay may upgrade a live lookup, never create one in FAILOPEN.
    [ "${2:-}" != existing ] || [ "$_pm_rows" != '0 0' ] || return 0
    if [ "${_pm_rows% *}" != 1 ]; then
        ip rule add fwmark "0x1$PBR_SUFFIX" table 1000 pref 99 || return 1
        _pm_rules=$(ip rule show 2>/dev/null) || return 1
        _pm_rows=$(pbr_main_rows "$_pm_rules") || return 1
        [ "${_pm_rows% *}" = 1 ] || return 1
    fi
    _pm_old=${_pm_rows#* }
    case "$_pm_old" in *:*)
        _pm_three=${_pm_old#*:}; _pm_old=${_pm_old%:*}
        while [ "$_pm_three" -gt 0 ]; do
            ip rule del fwmark 0x1/0x7 table 1000 pref 99 || return 1
            _pm_three=$((_pm_three - 1))
        done ;;
    esac
    while [ "$_pm_old" -gt 0 ]; do
        ip rule del fwmark 0x1/0xffffffff table 1000 pref 99 || return 1
        _pm_old=$((_pm_old - 1))
    done
}

IP_PROBE_MAIN_TIMEOUT=12 # Shared by the main SOCKS and HEV health probes.
IP_PROBE_TRACE="https://1.1.1.1/cdn-cgi/trace"      # DNS-free дефолт; Cloudflare ∈ iplist_set
# ВТОРОЙ узел того же trace — ДОПОЛНИТЕЛЬНАЯ попытка, её просят четвёртым аргументом (tries=2).
# Нужна потому, что промах ОДНОЙ попытки бывает и на живом канале: замерено на AX3600 17.08.2026 —
# 3 пустых ответа из 10 с лимитом 7 с, ровно в минуты, когда dnsmasq грузил 300 тыс. строк гео
# (load 2.2); через полчаса на том же роутере 12/12 успехов за ~0 с. Бюджет съедает не сеть, а
# ЗАНЯТЫЙ роутер, и «пусто» тогда значит «не успели», а не «пути нет».
# ПОЧЕМУ НЕ ВСЕМ И НЕ ВСЕГДА — две границы, обе стоят дорого:
#   * `cmd_health` у xray/hy2 судит по ЭТОЙ пробе и зовётся в НЕОГРАНИЧЕННОМ цикле перебора
#     конфигов (у тестера их 102). Лишняя попытка на каждом мёртвом кандидате удлинила бы аварийный
#     failover на минуты — там дешевле промахнуться и дать сторожу перепроверить через 2 минуты;
#   * 1.1.1.1 ∈ iplist_set, а 1.0.0.1 — НЕТ (замерено) ⇒ у пробы БЕЗ bind'а смена адреса меняет и
#     ПУТЬ (первый уходит в туннель, второй напрямую) ⇒ ответ был бы про другой путь. Поэтому вторая
#     попытка возможна только при прибитом пути: --interface/--socks5.
# Итог: tries=1 по умолчанию (для всех прежних вызовов поведение БАЙТ-В-БАЙТ), tries=2 просит тот,
# чьё число читает человек и кто закрыт кэшем — панельный cgi-bin/ip.
IP_PROBE_TRACE2="https://1.0.0.1/cdn-cgi/trace"
IP_PROBE_URL="${IP_PROBE_URL:-$IP_PROBE_TRACE}"      # можно переопределить окружением/аргументом

IP_PROBE_ALT_URLS=${IP_PROBE_ALT_URLS:-"https://8.8.8.8/ https://9.9.9.9/"}
IP_PROBE_ALT_TIMEOUT=${IP_PROBE_ALT_TIMEOUT:-2}

_ip_probe_now() {
    if ! command -v uptime_s >/dev/null 2>&1 && [ -n "${ENODIA_DIR:-}" ] && [ -f "$ENODIA_DIR/clock-lib.sh" ]; then
        . "$ENODIA_DIR/clock-lib.sh"
    fi
    command -v uptime_s >/dev/null 2>&1 || uptime_s() { _cl_u=; { read -r _cl_u _cl_r < /proc/uptime || :; } 2>/dev/null; _cl_u=${_cl_u%%.*}; case "$_cl_u" in ''|*[!0-9]*) _cl_u=999999999 ;; esac; echo "$_cl_u"; }
    uptime_s
}

# Curl treats zero as unlimited. Return a positive decimal number of seconds,
# clipped to the caller's absolute deadline when it supplied one.
_ip_probe_timeout() {
    _ip_wait=${1#"${1%%[!0]*}"}
    case "$_ip_wait" in ''|*[!0-9]*) _ip_wait=${2:-7} ;; esac
    if [ -n "${IP_PROBE_END:-}" ]; then
        _ip_left=$((IP_PROBE_END - ${3:-$(_ip_probe_now)}))
        [ "$_ip_left" -gt 0 ] || return 1
        [ "$_ip_wait" -le "$_ip_left" ] 2>/dev/null || _ip_wait=$_ip_left
    fi
    printf '%s' "$_ip_wait"
}

# _ip_from_body <body> — выцепить IPv4 из ответа пробы. Сперва trace-строка `ip=1.2.3.4`; иначе
# тело целиком = «голый» IP (совместимость с api.ipify.org и подобными). Печатает IP или ничего.
# ВАЖНО: тело передаём АРГУМЕНТОМ, а не пайпом — иначе первая же стадия (`sed`) съест весь stdin,
# и ветка «голый IP» получит пусто (грабля busybox-пайпа, встречалась в проекте).
_ip_from_body() {
    # By the shell: every health probe of every carrier comes through here, and this was eight processes an answer.
    _e=
    case "
$1" in *"
ip="*) _e="
$1"; _e=${_e#*"
ip="}; _e=${_e%%[!0-9.]*} ;; esac
    if [ -z "$_e" ]; then
        _e=$1; case "$_e" in *[[:space:]]*) _e=$(printf '%s' "$1" | tr -d ' \t\r\n') ;; esac
    fi
    case "$_e" in *[!0-9.]*|.*|*.|*..*|*.*.*.*.*|*[0-9][0-9][0-9][0-9]*) return 1 ;; *.*.*.*) printf '%s' "$_e" ;; *) return 1 ;; esac
}

# A timed-out or truncated transfer can still print a complete ip= line.
_ip_probe_url() {
    _ipu_wait=$(_ip_probe_timeout "$2") || return 1
    _ipu_bind=$1 _ipu_url=$3 _ipu_rc=0 _ipu_http=000
    set --
    [ -z "${_pe_capture:-}" ] || set -- -w '\n%{http_code}'
    # The bind argument contains the option and its value.
    _ipu_body=$(curl -s -k $_ipu_bind --max-time "$_ipu_wait" "$@" "$_ipu_url" 2>/dev/null) || _ipu_rc=$?
    if [ -n "${_pe_capture:-}" ]; then
        case "$_ipu_body" in *'
'[0-9][0-9][0-9])
            _ipu_http=${_ipu_body##*'
'}
            _ipu_body=${_ipu_body%'
'*}
            ;;
        esac
    fi
    [ "$_ipu_rc" = 0 ] || return 1
    _ip_from_body "$_ipu_body"
}

# probe_ext_ip <curl-bind-args> [timeout] [url] — IPv4, увиденный снаружи через заданный путь.
#   bind-args: ""                              — прямой выход роутера (как есть по маршрутам);
#              "--interface awg0"              — egress через awg-туннель;
#              "--socks5-hostname 127.0.0.1:10808" — egress через альт (xray/hy2/byedpi);
#              "--interface eth0"              — реальный WAN В ОБХОД собственного туннеля (bind к WAN-iface).
#   url: по умолчанию IP_PROBE_URL. Если задан кастомный (напр. сохранённый api.ipify.org) и он
#        промолчал — добиваем DNS-free trace'ом (фолбэк ниже). На успехе primary фолбэк не выполняется.
# Пусто на выходе = путь не ответил. Один сетевой вызов на успехе (цена фолбэка — только при пустом primary).
#   tries: 1 (умолчание) — как было; 2 — при пустом ответе добить ВТОРЫМ узлом trace (только с
#          bind'ом/socks, см. разбор у IP_PROBE_TRACE2). Цена — ещё один timeout, и только на промахе.
# Порядок попыток: кастомный URL (если задан) → trace 1.1.1.1 → [tries=2] trace 1.0.0.1.
# IP_PROBE_END (Xray readiness) caps the custom URL's trace fallback at the caller's uptime deadline.
probe_ext_ip() { _ip_probe_ext "$@" || :; }
_ip_probe_ext() {
    _pa="$1"; _pt="${2:-7}"; _url="${3:-$IP_PROBE_URL}"; _pn="${4:-1}"
    [ -n "$_url" ] || _url="$IP_PROBE_TRACE"
    _ip_first=$_pt
    if [ "$_url" != "$IP_PROBE_TRACE" ] && [ -n "${IP_PROBE_END:-}" ]; then
        _ip_first=$(_ip_probe_timeout "$_pt") || return 1
        [ "$_ip_first" -le 1 ] || _ip_first=$((_ip_first / 2))
    fi
    _ip_probe_url "$_pa" "$_ip_first" "$_url" && return 0
    if [ "$_url" != "$IP_PROBE_TRACE" ]; then                         # primary был кастомным — добиваем trace'ом
        _ip_probe_url "$_pa" "$_pt" "$IP_PROBE_TRACE" && return 0
    fi
    # Второй узел — по запросу И только с bind'ом/socks: у пробы «как решат маршруты» он измерил бы
    # ДРУГОЙ путь (1.0.0.1 вне iplist_set), а у health-цикла отнял бы минуты на переборе конфигов.
    if [ "$_pn" -gt 1 ] 2>/dev/null; then
        case "$_pa" in
            *--interface*|*--socks5*)
                _ip_probe_url "$_pa" "$_pt" "$IP_PROBE_TRACE2" && return 0 ;;
        esac
    fi
    # The public wrapper always succeeds: an unanswered probe is an empty address.
    return 1
}

# An alternate proves reachability with a complete HTTP response, including 4xx/5xx.
_ip_probe_alt_ok() {
    _ipa_wait=$(_ip_probe_timeout "$2") || return 1
    _ipa_code=$(curl -s -k -o /dev/null -w '%{http_code}' $1 --max-time "$_ipa_wait" "$3" 2>/dev/null) || return 1
    case "$_ipa_code" in [1-5][0-9][0-9]) printf '%s\n' "$3" ;; *) return 1 ;; esac
}
_ip_probe_alternates() (
    for _ipas_url in $IP_PROBE_ALT_URLS; do
        [ "$_ipas_url" != "${4:-}" ] || continue
        if [ "$3" = wide ]; then _ip_probe_alt_ok "$1" "$2" "$_ipas_url" &
        else _ip_probe_alt_ok "$1" "$2" "$_ipas_url" && return 0; fi
    done
    wait
)
_ip_probe_failure() {   # stage, trace curl status, trace HTTP status
    case "$1" in socks|marked|route|mark|tun) ;; *) return 0 ;; esac
    case "${IP_PROBE_LOG:-}" in
        xray-main|hy2-main|xray-precheck|hy2-precheck|xray-reserve|hy2-reserve|\
        xray-exit-[2-9]|hy2-exit-[2-9]|xray-exit-1[0-3]|hy2-exit-1[0-3]) ;;
        *) return 0 ;;
    esac
    [ -n "${IP_PROBE_LOG_DIR:-}" ] || return 0
    _ipf_stamp=$IP_PROBE_LOG_DIR/enodia-probe-fail.$IP_PROBE_LOG
    _ipf_now=$(_ip_probe_now) _ipf_then=
    { read -r _ipf_then < "$_ipf_stamp"; } 2>/dev/null || :
    case "$_ipf_then" in
        ''|*[!0-9]*) ;;
        *) if [ "$_ipf_then" -le "$_ipf_now" ] && [ "$((_ipf_now - _ipf_then))" -lt 30 ]; then return 0; fi ;;
    esac
    (umask 077; printf '%s\n' "$_ipf_now" > "$_ipf_stamp") 2>/dev/null || return 0
    _ipf_left=$((${IP_PROBE_END:-_ipf_now} - _ipf_now))
    [ "$_ipf_left" -ge 0 ] || _ipf_left=0
    # The watchdog can keep this diagnostic even when it defers exit recovery.
    _ipf_fd=2; [ "${IP_PROBE_LOG_FD:-}" != 3 ] || _ipf_fd=3
    printf 'probe scope=%s stage=%s curl=%s http=%s left=%ss\n' \
        "$IP_PROBE_LOG" "$1" "${2:--}" "${3:-000}" "$_ipf_left" >&"$_ipf_fd"
}

# probe_egress_ok <bind> [seconds] [alternates] [preferred alternate URL] [diagnostic stage]
# The SOCKS winner makes the marked check try both alternatives first.
# Each runs within its own slice of the same deadline, even when another
# operator answers over SOCKS but blackholes the marked flow.
probe_egress_ok() {
    PROBE_EGRESS_LAST=$(_ip_probe_egress "$@") || return 1
    PROBE_EGRESS_LAST=${PROBE_EGRESS_LAST%%'
'*}
}
_ip_probe_egress() (
    _pe_stage=${5:-} _pe_capture=
    if [ -n "$_pe_stage" ] && [ -n "${IP_PROBE_LOG:-}" ]; then _pe_capture=1; fi
    _pe_now=$(_ip_probe_now)
    _pe_total=$(_ip_probe_timeout "${2:-7}" 7 "$_pe_now") || { _ip_probe_failure "$_pe_stage"; return 1; }
    IP_PROBE_END=$((_pe_now + _pe_total))
    _pe_primary=$_pe_total _pe_count=0 _pe_hint=
    if [ "${3:-1}" = 1 ]; then
        for _pe_url in $IP_PROBE_ALT_URLS; do
            _pe_count=$((_pe_count + 1))
            [ "$_pe_url" != "${4:-}" ] || _pe_hint=$_pe_url
        done
    fi
    _pe_wide=
    if [ "$_pe_count" -gt 0 ]; then
        if [ "${IP_PROBE_WIDE:-0}" = 1 ]; then
            _pe_wide=wide
            _pe_alt=8
            _pe_primary=$((_pe_total > 8 ? _pe_total - 8 : 1))
            if [ "${IP_PROBE_PRECHECK:-0}" = 1 ]; then
                _pe_primary=$((_pe_total > 1 ? _pe_total - 1 : 1))
                if [ -n "$_pe_hint" ]; then
                    # A SOCKS winner gets the marked budget, with one second kept for trace.
                    _pe_alt=$_pe_primary
                    _pe_primary=1
                else
                    [ "$_pe_primary" -le 4 ] || _pe_primary=4
                    _pe_alt=$_pe_total
                fi
            fi
        else
            _pe_alt=$(_ip_probe_timeout "$IP_PROBE_ALT_TIMEOUT" 2 "$_pe_now") || return 1
            _pe_limit=$(((_pe_total - 1) / _pe_count))
            [ "$_pe_limit" -ge 1 ] || _pe_limit=1
            [ "$_pe_alt" -le "$_pe_limit" ] || _pe_alt=$_pe_limit
            _pe_primary=$((_pe_total - _pe_count * _pe_alt))
            [ "$_pe_primary" -ge 1 ] || _pe_primary=1
            # Give both the configured URL and the DNS-free trace a turn.
            if [ "$IP_PROBE_URL" != "$IP_PROBE_TRACE" ] && [ "$_pe_total" -ge 4 ] && [ "$_pe_primary" -lt 2 ]; then
                _pe_primary=2
            fi
        fi
    fi
    if [ -n "$_pe_hint" ]; then
        if [ -n "$_pe_wide" ]; then
            _pe_result=$(_ip_probe_alternates "$1" "$_pe_alt" "$_pe_wide")
            if [ -n "$_pe_result" ]; then printf '%s\n' "$_pe_result"; return 0; fi
            _pe_count=0
        else
            # Ordinary health keeps its short preferred-operator try.
            _pe_limit=$((_pe_alt > 2 ? 2 : _pe_alt))
            _ip_probe_alt_ok "$1" "$_pe_limit" "$_pe_hint" && return 0
        fi
        _pe_now=$(_ip_probe_now)
        _pe_primary=$(_ip_probe_timeout "$_pe_primary" 1 "$_pe_now") || { _ip_probe_failure "$_pe_stage"; return 1; }
    fi
    if _pe_trace=$(
        IP_PROBE_END=$((_pe_now + _pe_primary))
        _ip_probe_ext "$1" "$_pe_primary" && exit 0
        [ -z "$_pe_capture" ] || printf '%s %s\n' "${_ipu_rc:--}" "${_ipu_http:-000}"
        exit 1
    ); then return 0; fi
    if [ "$_pe_count" -gt 0 ]; then
        _pe_result=$(_ip_probe_alternates "$1" "$_pe_alt" "$_pe_wide" "$_pe_hint")
        if [ -n "$_pe_result" ]; then printf '%s\n' "$_pe_result"; return 0; fi
    fi
    if [ -n "$_pe_capture" ]; then
        read -r _pe_curl _pe_http <<EOF
$_pe_trace
EOF
        _ip_probe_failure "$_pe_stage" "$_pe_curl" "$_pe_http"
    fi
    return 1
)

# One attempt clock, shared by the readiness and client-path probes of ONE server.
# Route and interface must agree.
probe_attempt_end() {
    _pa_end=$(( $(_ip_probe_now) + 16 ))
    [ -z "${IP_PROBE_END:-}" ] || [ "$IP_PROBE_END" -gt "$_pa_end" ] || _pa_end=$IP_PROBE_END
    printf '%s\n' "$_pa_end"
}
# A WALK OVER THE RESERVES has one ceiling, and every reserve an attempt clock of its own that starts when its program is up.
# The repair, the retry and all the reserves used to share one 16-s clock: on AX3600 the first live reserve got 2 s of it, counted as
# tried, and the router went direct with dozens of servers untouched (walk 23). The ceiling is asked only BEFORE a reserve, so a
# reserve that began has its whole attempt; what did not fit goes first next time (the cursor, probe_reserve_order).
# ENODIA_RESERVE_WALK tells the other owners that a failed reserve is not followed by the server that has just died: its raise cost
# a minute of a route into nowhere per reserve (selection-journal.sh::sel_rollback),
# and that a carrier let go inside the walk is the watchdog's same episode, not a new one (`down` of the plugins).
RESERVE_WALK_MAX=${RESERVE_WALK_MAX:-120}
# A POOL LARGER THAN ONE WALK goes in rounds: the cursor's first line is the reserve tried last, the second — the one this round began with.
# Met again, every server has been asked, and the ceiling no longer keeps the pause short: 20 dead servers held it at 10 min for the whole
# outage, and each AmneziaWG walk cuts the connections of the house (review 24).
reserve_walk_begin() {   # cursor file, the candidates in the order of the walk
    IP_PROBE_END=
    RESERVE_CURSOR=$1 RESERVE_ROUND_OVER=0 RESERVE_ROUND=$(sed -n 2p "$1" 2>/dev/null)
    printf '%s\n' "$2" | grep -qxF -- "$RESERVE_ROUND" || RESERVE_ROUND=   # deleted meanwhile: a new round
    RESERVE_WALK_END=$(( $(_ip_probe_now) + RESERVE_WALK_MAX ))
    ENODIA_RESERVE_WALK=1; export ENODIA_RESERVE_WALK
}
reserve_walking() { [ "${ENODIA_RESERVE_WALK:-}" = 1 ]; }
# Is the way free for the next reserve? An empty table and no REDIRECT, nothing more: a DNS setter that failed must not end the walk —
# a reserve given by address needs no DNS (review 23), and the watchdog's ensure_direct_mode judges the DNS after the walk.
reserve_path_clear() (
    ip_routes_absent 1000 && _xrd_lib || return 1
    ! command -v xrd_main_absent >/dev/null 2>&1 || xrd_main_absent
)
reserve_walk_see() { [ "$1" != "$RESERVE_ROUND" ] || { RESERVE_ROUND_OVER=1; RESERVE_ROUND=; }; }   # every candidate, the skipped ones too
reserve_walk_try() {   # the candidate about to be tried goes into the cursor
    [ -n "$RESERVE_ROUND" ] || RESERVE_ROUND=$1
    ( umask 077; printf '%s\n%s\n' "$1" "$RESERVE_ROUND" > "$RESERVE_CURSOR" )
}
reserve_walk_room() { [ "$(_ip_probe_now)" -lt "$RESERVE_WALK_END" ]; }
reserve_attempt_begin() { IP_PROBE_END=; IP_PROBE_END=$(probe_attempt_end); }
probe_reserve_order() { # cursor file, newline-delimited candidate paths
    _pr_after=$(sed -n 1p "$1" 2>/dev/null)
    [ -n "$_pr_after" ] || { printf '%s\n' "$2"; return; }
    printf '%s\n' "$2" | awk -v after="$_pr_after" '
        $0==after {last=$0 "\n"; found=1; next} found {print; next} {before=before $0 "\n"}
        END {printf "%s%s",before,last}'
}
_probe_client_rule() {
    _pc_op=$1; shift
    iptables -t mangle "$_pc_op" OUTPUT -s "$_pc_src" -p tcp --sport "$_pc_port" \
        -m comment --comment "enodia-client-probe:$_pc_pid" -j "$@"
}
_probe_client_drop() {
    _probe_client_rule -D MARK --set-mark "$_pc_mark$PBR_SUFFIX" 2>/dev/null
    _probe_client_rule -D RETURN 2>/dev/null
}

# IPv4 device for a router-originated lookup with no source or ports supplied.
ip_route_dev() (
    export LC_ALL=C
    _ird_mark=${2:-0}
    case "$_ird_mark" in
        0[xX]*) ;;
        *[!0-9]*) exit 1 ;;
        *) _ird_mark=${_ird_mark#"${_ird_mark%%[!0]*}"} ;; # Decimal, even with leading zeroes.
    esac
    _ird_mark=$(printf '0x%x' "${_ird_mark:-0}" 2>/dev/null) && [ "${#_ird_mark}" -le 10 ] || exit 1
    if [ "$_ird_mark" = 0x0 ]; then
        _ird_route=$(ip route get "$1" 2>/dev/null) || exit 1
    elif ! _ird_route=$(ip route get "$1" mark "$_ird_mark" 2>&1); then
        # A syntax error must also occur with an unknown keyword.
        case "$_ird_route" in *mark*|*Usage:*|*need*destination*) ;; *) exit 1 ;; esac
        _ird_unknown=$(ip route get "$1" enodia-unknown-rtarg "$_ird_mark" 2>&1) && exit 1
        [ "$(printf '%s\n' "$_ird_unknown" | sed 's/enodia-unknown-rtarg/mark/g')" = "$_ird_route" ] || exit 1
        _ip_route_dev_rules "$1" "$_ird_mark"
        exit $?
    fi
    printf '%s\n' "$_ird_route" | awk -v dst="$1" '
        NR==1 && $1==dst { for (i=2; i<NF; i++) if ($i=="dev") { print $(i+1); exit 0 } }
        NR==1 { exit 1 }'
)

# BusyBox omits selectors such as not, oif and dport, so even a bare lookup may hide policy.
_ip_route_dev_rules() (
    _ird_plain=$(ip route get "$1" 2>/dev/null) || exit 1
    case "$_ird_plain" in "$1 "*) ;; *) exit 1 ;; esac # Local and broadcast replies have a type prefix.
    _ird_rules=$(ip rule show 2>/dev/null) || exit 1
    printf '%s\n' "$_ird_rules" | awk -v dst="$1" -v mark="$2" -v suffix="$PBR_SUFFIX" '
        BEGIN { split(dst, octet, "."); if (dst=="0.0.0.0" || octet[1]+0>=224) exit 1 }
        NR==1 { if (NF!=5 || $1!="0:" || $2!="from" || $3!="all" || $4!="lookup" || $5!="local") exit 1; next }
        NF {
            if ($1!~/^[0-9]+:$/ || $1+0<prev || $2!="from" || $(NF-1)!="lookup") exit 1
            prev=$1+0
            if ($3~/^[0-9.]+(\/[0-9]+)?$/) next # A source-specific rule needs a bound source.
            if ($3!="all") exit 1
            match_rule=1; selected=0
            for (i=4; i<NF-1; i+=2) {
                v=$(i+1)
                if ($i=="iif" && v~/^[a-zA-Z0-9_.-]+$/) { if (v!="lo") match_rule=0 }
                else if ($i=="to") {
                    sub(/\/32$/,"",v); if (v!~/^[0-9.]+$/) exit 1
                    selected=1; if (v!=dst) match_rule=0
                } else if ($i=="fwmark" && v~/^0x[0-9a-f]+(\/0x[0-9a-f]+)?$/) {
                    sub(/\/0xffffffff$/,"",v)
                    if (index(v,"/")) {
                        if (v !~ ("^0x[1-9a-d]" suffix "$")) exit 1
                        sub(/\/.*/,"",v)
                    }
                    selected=1; if (v!=mark) match_rule=0
                } else exit 1
            }
            if (!match_rule) next
            if (!selected || $NF!~/^[a-zA-Z0-9_.-]+$/ || $NF~/^(all|unspec|local|main|default|0|253|254|255)$/) exit 1
            cmd="ip -4 route show table " $NF " 2>/dev/null"
            rc=(cmd | getline route)
            if (rc>0 && (cmd | getline extra)!=0) exit 1
            if (close(cmd)!=0 || rc<0) exit 1
            if (rc==0) next # Empty and not yet created tables both dump empty on BusyBox.
            n=split(route, f, " ")
            if (f[1]!="default" || f[2]!="dev" || f[3]!~/^[a-zA-Z0-9_.-]+$/ ||
                !(n==3 || (n==5 && f[4]=="scope" && f[5]=="link"))) exit 1
            print f[3]; found=1; exit
        }
        END { if (!found) exit 1 }'
)

probe_client_path() ( # interface, table, mark, optional SOCKS host:port
    if ! command -v ipt_delete_all >/dev/null 2>&1 && [ -f "$ENODIA_DIR/ipt-lib.sh" ]; then . "$ENODIA_DIR/ipt-lib.sh"; fi
    IP_PROBE_END=$(probe_attempt_end) PROBE_EGRESS_LAST='' IP_PROBE_WIDE=1
    if ! ip route show table "$2" | awk -v d="$1" '$1=="default" && $2=="dev" && $3==d {found=1} END {exit !found}' ||
       [ "$(ip_route_dev 1.1.1.1 "$3")" != "$1" ]; then
        _ip_probe_failure route
        return 1
    fi
    if [ -n "${4:-}" ]; then
        # Leave half of the attempt for the marked confirmation. A fast
        # SOCKS winner hands back its unused time and the winning URL.
        _pc_left=$(_ip_probe_timeout 16) && [ "$_pc_left" -ge 2 ] || { _ip_probe_failure socks; return 1; }
        probe_egress_ok "--socks5-hostname $4" "$((_pc_left / 2))" "${HEALTH_ALT:-1}" '' socks || return 1
    fi
    _pc_wait=$(_ip_probe_timeout 16) || { _ip_probe_failure marked; return 1; }
    read -r _pc_pid _ < /proc/self/stat || return 1
    _pc_low=$((20000 + (_pc_pid % 1500) * 8)); _pc_high=$((_pc_low + 7)); _pc_port="$_pc_low:$_pc_high"
    _pc_src=$(ip -4 addr show dev "$1" | awk '$1=="inet" {sub(/\/.*/,"",$2); print $2; exit}')
    [ -n "$_pc_src" ] || { _ip_probe_failure route; return 1; }
    _pc_mark=$3
    # Stock curl 7.60 skipped the requested port with an interface name on AX.
    # Bind the interface's address and mark this port range before other rules.
    _pc_bind="-4 --interface $_pc_src --local-port $_pc_low-$_pc_high"
    trap '_probe_client_drop' EXIT
    trap 'exit 1' INT TERM HUP PIPE
    _probe_client_rule -I RETURN && _probe_client_rule -I MARK --set-mark "$_pc_mark$PBR_SUFFIX" ||
        { _ip_probe_failure mark; return 1; }
    export no_proxy='*' NO_PROXY='*'   # for curl; a prefix on a function does not reach programs
    probe_egress_ok "$_pc_bind" "$_pc_wait" "${HEALTH_ALT:-1}" "${PROBE_EGRESS_LAST:-${PROBE_EGRESS_HINT:-}}" marked || return 1
    iptables -t mangle -nvxL OUTPUT | awk -v tag="enodia-client-probe:$_pc_pid" '$1>0 && $3=="MARK" && index($0,"/* " tag " */") {ok=1} END {exit !ok}' ||
        { _ip_probe_failure mark; return 1; }
)

# is_private_ip <ipv4> — 0, если адрес приватный/CGNAT/link-local/loopback (т.е. НЕ настоящий
# публичный WAN). Нужно, чтобы понять, стоит ли ради «реального WAN» делать сетевую пробу: если
# адрес WAN-интерфейса уже публичный (обычный роутер на границе), проба избыточна — берём его как есть.
# Диапазоны: 10/8, 172.16/12, 192.168/16, 100.64/10 (CGNAT), 169.254/16 (link-local), 127/8.
is_private_ip() {
    case "$1" in
        10.*|127.*|169.254.*|192.168.*) return 0 ;;
        172.1[6-9].*|172.2[0-9].*|172.3[0-1].*) return 0 ;;
        100.6[4-9].*|100.[7-9][0-9].*|100.1[0-1][0-9].*|100.12[0-7].*) return 0 ;;
    esac
    return 1
}

# ip_is_self <ipv4> — code 0 when the address is one of the ROUTER's OWN (any interface: LAN bridges, WAN, carriers, lo).
# Why: client rules are keyed by IPv4, and a settings backup imported onto a router that sits BEHIND the one it came from
# brings the upstream LAN's addresses — one of them can be THIS router's WAN address (AX3600 30.10.2026: its own
# 192.168.31.128 in `.bypass-ips` from a BE7000 backup). Such a source rule is not idle: VPN_EXCLUDE hangs on mangle OUTPUT
# and the per-device desync rule on POSTROUTING, so it takes ALL the router's own traffic. The kernel's local table is the
# answer (measured on BE7000 and AX3600: `ip route get` prints `local <ip> dev lo …` for every own address, a client's line
# starts with the address): it knows every address of every interface, so no own list to drift. `/32` is the same host.
ip_is_self() {
    [ -n "$1" ] || return 1
    case "$(ip route get "${1%/32}" 2>/dev/null | sed -n 1p)" in
        "local "*) return 0 ;;
    esac
    return 1
}

# wan_iface — имя интерфейса дефолт-маршрута (eth0 на BE7000, eth1 на AX3600), пусто = дефолта нет.
# ЖИВЁТ ЗДЕСЬ, а не в watchdog.sh, потому что нужен КАЖДОМУ, кто ходит в сеть МИМО туннеля
# (`curl --interface`): WAN-гейт сторожа, проба внешнего адреса, сверка часов (clock-lib.sh).
# ЕДИНСТВЕННЫЙ ВЛАДЕЛЕЦ трёх ответов по маршрутам (следит C81): «какой интерфейс WAN» (эта
# функция), «какой у WAN шлюз» (wan_gateway) и «какое устройство несёт туннель» (carrier_iface).
# До 05.09.2026 awk-строка «dev у дефолта main» жила ЧЕТЫРНАДЦАТЬЮ копиями (status, support,
# traffic-acct, install, dump, lists-lib, четыре CGI, web-ui…), и половина копий разошлась по
# смыслу: одни исключали свои несущие, другие нет, web-ui спрашивал uci и `ip route get`. Копия,
# которая не исключает awg0, при дефолте main в туннеле биндит «пробу мимо туннеля» в сам туннель.
# У потребителей остаются ШИМЫ на случай старой/частичной установки — ровно одной строкой и того же
# смысла; они не реализация, а страховка (C81 требует рядом с шимом и сорс этой библиотеки).
# Дефолт MAIN-таблицы, а НЕ `ip route get`: ответ последнего искажён тем, что мы чиним (awg-режим
# кладёт `/32 dev awg0`, 8.8.8.8 ∈ iplist_set). СВОИ НЕСУЩИЕ WAN-ом НЕ СЧИТАЕМ (гард из dns-lib.sh):
# дефолт в awg0/xtun ПРОПУСКАЕМ и берём СЛЕДУЮЩИЙ дефолт main (легаси-состояние «default dev awg0»
# рядом с настоящим), а нет другого — отвечаем ПУСТО, и вызывающий честно узнаёт «биндить некуда»,
# а не биндит пробу «мимо туннеля» в сам туннель. Шим у потребителей — ЭТА ЖЕ awk-строка, C81
# сверяет её текст с каноном (шим с иным телом = вторая реализация).
wan_iface() {
    ip route show default 2>/dev/null | awk '/^default/{d=""; for(i=1;i<=NF;i++) if($i=="dev") d=$(i+1); if(d!="" && d !~ /^(awg|xtun|tt[0-9])/){print d; exit}}'
}

# Sample all counters together. Keep the kernel's decimal strings intact.
netdev_snapshot() {
    _nd_nl='
'
    _nd_rows=$(awk 'sub(/:/," ") && NF>=10 {print $1" "$2" "$10}' "$1" 2>/dev/null) || _nd_rows=""
    # An unread table is no sample: zeros would become the next baseline and count every byte again.
    [ -n "$_nd_rows" ] || return 1
    _nd_rows="$_nd_nl$_nd_rows$_nd_nl"
}
netdev_bytes() {
    _nd_rx=0; _nd_tx=0
    case "$_nd_rows" in *"$_nd_nl$1 "*)
        _nd_pair=${_nd_rows#*"$_nd_nl$1 "}; _nd_pair=${_nd_pair%%"$_nd_nl"*}
        _nd_rx=${_nd_pair% *}; _nd_tx=${_nd_pair#* } ;;
    esac
}

# Only literal IPv6 destinations can get a verdict from a local route rejection.
ipv6_endpoint_unreachable() (
    case "$1" in \[*\]) set -- "${1#\[}"; set -- "${1%\]}" ;; esac
    case "$1" in *[!0-9a-fA-F:.]*) exit 1 ;; *:*) ;; *) exit 1 ;; esac
    awk -v s="$1" 'BEGIN {
        if (s ~ /:::/) exit 1
        if (s ~ /\./) {
            n=split(s,a,":"); v=a[n]; k=split(v,b,".")
            if(k!=4) exit 1
            for(i=1;i<=4;i++) if(b[i] !~ /^[0-9]+$/ || b[i]+0>255) exit 1
            s=substr(s,1,length(s)-length(v)) "0:0"
        }
        t=s; c=gsub(/::/,"X",t); if(c>1 || t ~ /::/) exit 1
        if(c==0 && (s ~ /^:/ || s ~ /:$/)) exit 1
        n=split(s,a,":"); groups=0
        for(i=1;i<=n;i++) if(a[i]!="") {
            if(length(a[i])>4 || a[i] !~ /^[0-9a-fA-F]+$/) exit 1
            groups++
        }
        if (c ? groups>=8 : groups!=8) exit 1
        # An IPv4-mapped destination has five zero words, then ffff.
        pad=8-groups; pos=0
        for(i=1;i<=n;i++) {
            if(a[i]=="") { pos+=pad; pad=0; continue }
            if(++pos==6) exit tolower(a[i])=="ffff"
            if(a[i] !~ /^0+$/) exit 0
        }
    }' || exit 1
    _v6r=$(LC_ALL=C ip -6 route get "$1" 2>&1)
    case "${_v6r#ip: }" in
        prohibit|prohibit\ *|unreachable|unreachable\ *|blackhole|blackhole\ *|\
        'RTNETLINK answers: Network is unreachable'|'RTNETLINK answers: No route to host'|\
        'RTNETLINK answers: Permission denied'|'RTNETLINK answers: Communication administratively prohibited') exit 0 ;;
    esac
    exit 1
)

# wan_gateway — адрес шлюза дефолт-маршрута main (`via`), пусто = дефолта нет или он без via
# (PPPoE/point-to-point). Нужен allowlist'у ipblock (шлюз нельзя дропать), гарду отката
# ipblock (пинг до шлюза) и дампу. Тот же источник, что у wan_iface, — иначе «шлюз» и
# «интерфейс» могли бы прийти из разных маршрутов.
wan_gateway() {
    ip route show default 2>/dev/null | awk '/^default/{for(i=1;i<=NF;i++) if($i=="via"){print $(i+1); exit}}'
}

_xrd_lib() {   # ipt-lib.sh owns the Xray REDIRECT chains; without the file there are none to ask about
    command -v xrd_main_absent >/dev/null 2>&1 && return 0
    if [ -n "${ENODIA_DIR:-}" ] && [ -f "$ENODIA_DIR/ipt-lib.sh" ]; then . "$ENODIA_DIR/ipt-lib.sh"; fi
}
# Verify direct mode: table clear, no Xray REDIRECT, main (slot 0) also checks resolver marks + DNS (0 ok, 1 route/mark/redirect, 2 DNS).
direct_verified() (
    _dv_slot=${1:-0}
    slot_map "$_dv_slot" && ip_routes_absent "$SM_TABLE" || return 1
    _xrd_lib || return 1
    if [ "$_dv_slot" != 0 ]; then { ! command -v xrd_absent >/dev/null 2>&1 || xrd_absent "$_dv_slot"; } || return 1; return 0; fi
    if command -v xrd_main_absent >/dev/null 2>&1; then xrd_main_absent || return 1; fi
    # The active resolvers belong to doh-lib.sh (absent without its module), the probe to the Core dns-lib.sh.
    if ! command -v doh_resolver_ips >/dev/null 2>&1 && [ -n "${ENODIA_DIR:-}" ] && [ -f "$ENODIA_DIR/doh-lib.sh" ]; then . "$ENODIA_DIR/doh-lib.sh" || return 1; fi
    if ! command -v doh_probe >/dev/null 2>&1 && [ -n "${ENODIA_DIR:-}" ] && [ -f "$ENODIA_DIR/dns-lib.sh" ]; then . "$ENODIA_DIR/dns-lib.sh" || return 1; fi
    _dv_rules=$(iptables -t mangle -S OUTPUT) || return 1
    _dv_ips="1.1.1.1 8.8.8.8"
    if command -v doh_eff >/dev/null 2>&1 && command -v doh_resolver_ips >/dev/null 2>&1; then _dv_ips="$_dv_ips $(doh_resolver_ips "$(doh_eff)")"; fi
    printf '%s\n' "$_dv_rules" | awk -v ips="$_dv_ips" 'BEGIN { n=split(ips,a); for(k=1;k<=n;k++) bad[a[k]]=1 }
        $1=="-A" && $2=="OUTPUT" && / -j MARK --set-(x)?mark 0x1(\/| |$)/ {
            for(i=3;i<NF;i++) if($i=="-d") { d=$(i+1); sub(/\/32$/,"",d); if(d in bad) exit 1 }
        }' || return 1
    command -v doh_probe >/dev/null 2>&1 && doh_probe "${2:-1}" || return 2
)

# carrier_iface — устройство несущей = dev у `default` в боевой table 1000 (awg0 / xtun / tt0). Ставит
# его ТОЛЬКО плагин несущей, поэтому это единственный честный признак «несущая держит маршрут»:
# пусто = lookup проваливается в main = трафик идёт ПРЯМО (ровно это и обещает fail-open, см.
# switch-vpn.sh safety_off). Доп-выходы живут в СВОИХ table 100N и сюда не попадают. Спрашивают
# сторож (carrier_route_dev) и карточка адаптеров панели (sysinfo).
carrier_default_rows() {   # optional exit id; a failed kernel read differs from zero defaults
    slot_map "${1:-0}" || return 1
    _cdr_routes=$(ip route show table "$SM_TABLE" 2>/dev/null) || { ip_routes_absent "$SM_TABLE" && return 0 || return 1; }
    printf '%s\n' "$_cdr_routes" | awk '$1=="default" || $1=="0.0.0.0/0" || $2=="default" || $2=="0.0.0.0/0"'
}
carrier_route_matches() {   # expected device; 2 if the kernel read failed
    _crm_routes=$(carrier_default_rows) || return 2
    [ -n "$_crm_routes" ] && printf '%s\n' "$_crm_routes" | awk -v dev="$1" '
        $1!="default" || $2!="dev" || $3!=dev || /(^|[[:space:]])(nexthop|linkdown)([[:space:]]|$)/ {exit 1}'
}
if [ -n "${ENODIA_DIR:-}" ] && [ -f "$ENODIA_DIR/ks-lib.sh" ]; then . "$ENODIA_DIR/ks-lib.sh"; fi
carrier_rule_present() {
    if [ "$#" -gt 0 ]; then
        _crp_rules=$1
    elif command -v slot_rules_v >/dev/null 2>&1; then
        slot_rules_v || return 1
        _crp_rules=$SLOT_RULES
    elif command -v slot_rules_show >/dev/null 2>&1; then
        _crp_rules=$(slot_rules_show) || return 1
    else
        _crp_rules=$(ip rule show 2>/dev/null) || return 1
    fi
    # The row as today's kernel tools print it is seen by the shell; any other form — by the full pattern.
    case "$_crp_rules
" in *":	from all fwmark 0x1$PBR_SUFFIX lookup 1000
"*|*":	from all fwmark 0x1$PBR_SUFFIX lookup 1000 
"*) return 0 ;; esac
    printf '%s\n' "$_crp_rules" | grep -qE "$PBR_MAIN_RE"
}
carrier_iface() {   # optional exit id; the main carrier uses table 1000
    if command -v slot_map >/dev/null 2>&1; then slot_map "${1:-0}" || return 1; else SM_TABLE=$((1000 + ${1:-0})); fi; ip route show table "$SM_TABLE" 2>/dev/null | awk '/^default/{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}'
}

carrier_dns_refresh() {
    # Already inside the carrier operation. A busy owner leaves the accepted
    # plan for its regular tick, never a reason to roll back the carrier.
    [ -s /tmp/.enodia-dns-fwd.active ] && [ -f "$ENODIA_DIR/dns-fwd.sh" ] || return 0
    sh "$ENODIA_DIR/dns-fwd.sh" replay held carrier >/dev/null 2>&1 || :
}

# carrier_mtu — MTU НЕСУЩЕЙ, то есть ФАКТ из ядра, а не намерение `.tun-mtu`: у awg0 норма
# проекта 1376 (у нативного .conf строки MTU= нет никогда, а 1420 дают 36 КБ/с — замер
# [[awg-native-conf-mtu-default]]), у альтов несущая xtun с 8500, и это норма tun2socks.
# Спрашивает лента технического состояния «Обзора»: чип MTU висит ТОЛЬКО при отклонении, а
# отклонение видно лишь по живому интерфейсу — файл `.tun-mtu` при активном xray говорит про
# awg0, которого нет. Пусто (rc=1) = несущей нет вовсе, спрашивать нечего.
# Читаем sysfs, а не `ip link | sed`: это один файл без форка, и вопрос «какой у интерфейса MTU»
# ни во что больше не превращается.
# ПУСТО, А НЕ КОД ВОЗВРАТА: это функция-ЗНАЧЕНИЕ, как соседние wan_iface/carrier_iface, и
# «несущей нет» здесь ровно то же, что «нечего показывать». Ненулевой rc уронил бы вызывающего
# под `set -e` (`mtu=$(carrier_mtu)` — статус присваивания = статус подстановки), а соседи по
# файлу так не делают: две разные семантики у функций одного вида — это ловушка на будущее.
carrier_mtu() {
    _cmi=$(carrier_iface)
    if [ -n "$_cmi" ]; then cat "/sys/class/net/$_cmi/mtu" 2>/dev/null || true; fi
    return 0
}

# wan_up — 0, если аплинк ЖИВ по ЖЁСТКИМ ЛОКАЛЬНЫМ признакам: дефолт main есть И физлинк на его
# интерфейсе поднят. Намеренно БЕЗ пинга шлюза: провайдер вправе резать ICMP, а ложное «WAN мёртв»
# подавило бы ЗАКОННЫЙ перебор резервов у сторожа. Вопрос «есть ли интернет ВООБЩЕ» — ДРУГОЙ и
# дороже: на него отвечает wan_probe_ok ниже (реальная egress-проба с биндом к WAN; решение «гасить
# ли перебор» — у сторожа, inet_reachable), и путать их нельзя: авария у провайдера сюда не
# попадает НАМЕРЕННО.
# Копий было ДВЕ — watchdog.sh и его зеркало в support.sh с пометкой DRY; разойдись они, в аварии
# «жив ли аплинк» отвечалось бы по-разному тому, кто чинит, и тому, кто зовёт на помощь. Следит C81.
wan_up() {
    _wu=$(wan_iface)
    [ -n "$_wu" ] || return 1
    if [ -r "/sys/class/net/$_wu/carrier" ]; then
        [ "$(cat "/sys/class/net/$_wu/carrier" 2>/dev/null)" = "1" ] || return 1
    fi
    return 0
}

# wan_probe_ok — 0, если ИНТЕРНЕТ ЧЕРЕЗ WAN ЕСТЬ ПО ФАКТУ: реальная egress-проба, привязанная к WAN.
# Нужна там, где wan_up слеп: при аварии У ПРОВАЙДЕРА линк и дефолт на месте, а интернета нет.
# `--interface` ОБЯЗАТЕЛЕН: роутер сам заворачивает 1.1.1.1/8.8.8.8 в несущую (mangle OUTPUT MARK от
# set_*_dns + ip route dns/32 dev awg0 + оба ∈ iplist_set) ⇒ проба без бинда померяла бы ТУННЕЛЬ, а не
# аплинк. Цена — до двух curl по 4 с, когда WAN мёртв; при живом — доли секунды. Второй адрес другого
# оператора: у части провайдеров Cloudflare заворачивается/режется, и одна цель давала бы вечное
# «интернета нет»; тут важен ФАКТ соединения, а не тело — любой ответ (даже 404) = сеть жива.
# Жила у сторожа; переехала сюда 02.10.2026, когда её понадобилось спрашивать и ИЗНУТРИ перебора
# резервов (xray/hy2): аплинк умирает и посреди 20-минутного свипа, а сторож узнаёт об этом лишь после.
wan_probe_ok() {
    _wpi=$(wan_iface)
    [ -n "$_wpi" ] || return 1
    # Not on the clock of the server being tried: a dead reserve leaves it expired, and a live uplink then read as lost (review 23).
    [ -n "$(IP_PROBE_END=; probe_ext_ip "--interface $_wpi" 4)" ] && return 0
    curl -s -k -o /dev/null --interface "$_wpi" --max-time 4 https://8.8.8.8/ 2>/dev/null
}

# wan_recheck — ВТОРАЯ проба после промаха, через WAN_RECHECK секунд: «промах единичный?» решается
# В ТОМ ЖЕ проходе, а не следующим тиком сторожа. ГРАБЛЯ (BE7000, 02.10.2026): гистерезис считал
# промахи по ТИКАМ, а тик, начавший лестницу, сам длился 26 мин — восемь серверов AmneziaWG, cross на
# xray и ~70 его конфигов при лёгшем провайдере; подтверждающий промах пришёл только после всего
# этого. Пауза — чтобы вторая проба не легла в ту же секундную икоту, что и первая.
# 0 = вторая проба ПРОШЛА (промах был единичным), иначе аплинка нет.
WAN_RECHECK=${WAN_RECHECK:-10}
wan_recheck() {
    sleep "$WAN_RECHECK"
    wan_probe_ok
}

# Parse trafficd counters by MAC and address for both accounting and quotas.
td_snap() (
	_td_hw=$(ubus -t 5 call trafficd hw 2>/dev/null) || { [ "${1:-}" != rates ]; return; }
	[ -n "$_td_hw" ] || { [ "${1:-}" != rates ]; return; }
	printf '%s\n' "$_td_hw" | tr -d '\000-\010\013-\037\\' | awk -v T="$(printf '\t')" -v rates="${1:-}" '
		BEGIN { OFMT = "%.0f"; CONVFMT = "%.0f" }
		function rate(line) {
			sub(/^[ \t]*"[rt]x_rate":[ \t]*/, "", line)
			sub(/,?[ \t]*$/, "", line)
			return (line ~ /^[0-9]+$/ && length(line) <= 15) ? line + 0 : "null"
		}
		/^[ \t]*\{[ \t]*$/ { ip = ""; pk = "" }
		# the device is named by the "hw" of its object, never by the "hw" inside an address entry (round 2: if trafficd keeps
		# the current holder of the address there, the bytes of the next entry would go to another MAC)
		/^[ \t]*"[0-9A-Fa-f:]+": *\{/ { inl = 0 }
		/^[ \t]*"ip_list":/ { inl = 1 }
		/^[ \t]*\][ \t,]*$/ { inl = 0 }   # the list closed: a device object keyed otherwise than by a MAC still names itself (r.3)
		/^[ \t]*"hw":/ { if (inl) next; v = $0; sub(/^[ \t]*"hw": *"/, "", v); sub(/".*/, "", v); mac = tolower(v) }
		/^[ \t]*"hostname":/ { v = $0; sub(/^[ \t]*"hostname": *"/, "", v); sub(/".*/, "", v); if (v == "*") v = ""; gsub(/\t/, " ", v); hn[mac] = v }
		/^[ \t]*"ifname":/ { v = $0; sub(/^[ \t]*"ifname": *"/, "", v); sub(/".*/, "", v); ifn[mac] = v }
		/^[ \t]*"assoc":/ { v = $0; gsub(/[^0-9]/, "", v); as[mac] = v + 0 }
		/^[ \t]*"ip":/ { v = $0; sub(/^[ \t]*"ip": *"/, "", v); sub(/".*/, "", v); ip = v; pk = mac T ip
			if (!(pk in seen)) { seen[pk] = 1; pm[++n] = mac; pi[n] = ip } }
		/^[ \t]*"rx_bytes":/ { v = $0; gsub(/[^0-9]/, "", v); if (length(v) > 15) v = 0; if (pk != "") rx[pk] += v }
		/^[ \t]*"tx_bytes":/ { v = $0; gsub(/[^0-9]/, "", v); if (length(v) > 15) v = 0; if (pk != "") tx[pk] += v }
		rates && pk != "" && /^[ \t]*"rx_rate":/ { rr[pk] = rate($0) }
		rates && pk != "" && /^[ \t]*"tx_rate":/ { rt[pk] = rate($0) }
		END { for (i = 1; i <= n; i++) {
			m = pm[i]; a = pi[i]; k = m T a
			if (m !~ /^[0-9a-f][0-9a-f](:[0-9a-f][0-9a-f])(:[0-9a-f][0-9a-f])(:[0-9a-f][0-9a-f])(:[0-9a-f][0-9a-f])(:[0-9a-f][0-9a-f])$/) continue
			if (a !~ /^[0-9A-Fa-f:.]+$/) a = "-"
			f = ifn[m]; if (f !~ /^[A-Za-z0-9._-]+$/) f = "-"
			printf "%s%s%s%s%.0f%s%.0f%s%d%s%s%s%s", m, T, a, T, rx[k] + 0, T, tx[k] + 0, T, as[m], T, f, T, hn[m]
			if (rates) printf "%s%s%s%s", T, ((k in rr) ? rr[k] : "null"), T, ((k in rt) ? rt[k] : "null")
			printf "\n" } }'
)

# STUN Binding Request formatter used by the AWG configuration owners.
gen_stun() { printf '<b 0x000100182112a442><r 12><b 0x80220014><r 20>'; }   # a Binding Request with a 20-byte SOFTWARE attribute
