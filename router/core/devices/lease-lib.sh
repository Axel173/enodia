#!/bin/sh
# lease-lib.sh — ЕДИНСТВЕННЫЙ ответ «кому принадлежит адрес в локальной сети».
#
# ЗАЧЕМ ОТДЕЛЬНАЯ БИБЛИОТЕКА. Вся политика проекта висит на IPv4 клиента: `.bypass-ips`,
# `.fullvpn-ips`, `.desync-ips`, `.keep-vpn-ips`, `.port-rules`, правила устройства в groups.sh —
# везде ключ это адрес. А адрес НЕ является идентичностью устройства: его выдаёт dnsmasq на
# 12 часов (miot — на час), и телефоны давно ходят с РАНДОМИЗИРОВАННЫМ MAC. Смена MAC = новая
# аренда = новый IP; старая при этом живёт в `/tmp/dhcp.leases` до истечения срока.
#
# Что из этого следует и ради чего написан файл (замерено на живом роутере 10.08.2026, 5 из 11
# клиентов уже с locally administered MAC):
#   1. СПИСОК УСТРОЙСТВ ВРЁТ. Один телефон видно ДВАЖДЫ — под старым и новым адресом, — и
#      родная морда Xiaomi (она смотрит на живые ассоциации, а не на аренды) показывает только
#      новый. Ровно с этого начинается «в панели один IP, в морде другой».
#   2. ПРАВИЛО МОЛЧА УЕЗЖАЕТ. Настроили «этот ноут целиком в VPN» — ноут переподключился с новым
#      MAC, получил другой адрес, и правило осталось на прежнем. У ноутбука политики больше нет,
#      а прилетевший на освободившийся адрес сосед её унаследовал. Ни одна проверка проекта этого
#      не ловит: правило есть, iptables тикает, «всё работает».
#
# КОНТРАКТ. Библиотека только ЧИТАЕТ состояние сети (аренды + neighbor) и ведёт ОДИН свой
# персист — `.ip-owner`, снимок «кому принадлежал адрес в момент, когда на него завели правило».
# Сравнение снимка с текущим владельцем и есть ответ на вопрос «правило ещё про то устройство?».
#   lease_mac_of  <ip>    — MAC из аренды (пусто = аренды нет: статика на клиенте или ушёл срок)
#   lease_host_of <ip>    — имя из аренды («*» = без имени ⇒ пусто)
#   lease_exp_of  <ip>    — unix-время истечения аренды
#   lease_ip_of_mac <mac> — где этот MAC СЕЙЧАС (самая свежая его аренда)
#   neigh_mac_of  <ip>    — MAC из neighbor-таблицы (единственный источник для статики)
#   ip_owner_now  <ip>    — владелец сейчас: аренда, иначе neighbor
#   mac_is_random <mac>   — код 0, если MAC локально администрируемый (privacy-MAC телефона)
#   ip_is_local   <ip>    — код 0, если адрес вообще принадлежит сетям ЭТОГО роутера
#   owner_note    <ip>    — запомнить нынешнего владельца адреса (зовут при заведении правила)
#   owner_get     <ip>    — что запомнили: `MAC<TAB>host<TAB>ts` (пусто = не запоминали)
#
# ПОЧЕМУ СНИМОК, А НЕ ЖУРНАЛ АРЕНД. Журнал требует, чтобы кто-то регулярно его вёл (cron/сторож),
# и всё равно теряет смены между тиками. Нам же нужен ровно один факт — состояние на момент
# заведения правила, — и его знает тот, кто правило заводит.
#
# busybox-замечания: нет `local` ⇒ все переменные с префиксом `_l` (затирать имена вызывающего
# нельзя — грабля с `_id` в vpn-server.sh); у `sort` НЕТ `-k` ⇒ «самая свежая аренда» ищется
# awk-проходом с максимумом, а не сортировкой; MAC везде приводим к НИЖНЕМУ регистру (аренды и
# neighbor печатают строчными, а панель Xiaomi и человек — заглавными, и строки перестали бы
# совпадать сами с собой).

ENODIA_DIR=${ENODIA_DIR:-/data/usr/app/enodia}
ENODIA_STATE=${ENODIA_STATE:-/data/usr/app/enodia-state}
LEASE_FILE="${LEASE_FILE:-/tmp/dhcp.leases}"
# СНИМОК — СОСТОЯНИЕ, живёт в $ENODIA_STATE (каталог кода заменяется обновлением целиком, C46).
# Вложенная форма `${ENODIA_DIR:-…}/.ip-owner` при переезде 30.08.2026 ускользнула от проверки, и
# снимок жил в коде до 05.09.2026; старую копию подбираем один раз (без неё старые правила
# потеряли бы память «для какого устройства заводили» до следующего пересохранения).
LEASE_OWNER_FILE="${LEASE_OWNER_FILE:-$ENODIA_STATE/.ip-owner}"
if [ ! -f "$LEASE_OWNER_FILE" ] && [ -f "$ENODIA_DIR/.ip-owner" ] && [ -d "$ENODIA_STATE" ]; then   # migrate: см. mv ниже
    mv "$ENODIA_DIR/.ip-owner" "$LEASE_OWNER_FILE" 2>/dev/null || true   # migrate: код → состояние, один раз
fi
LEASE_OWNER_MAX=300          # кольцо: строка ~50 Б, потолок держит файл в пределах 15 КБ на 20-МБ флеше
# «Часы настоящие?» — у владельца (clock-lib.sh::clock_sane, следит C82): отметку времени владельца
# адреса ставим только настоящими часами. Шим той же строки — на случай payload без библиотеки.
if [ -f "$ENODIA_DIR/label-lib.sh" ]; then . "$ENODIA_DIR/label-lib.sh"; fi   # lbl_commit_out: a file replaced whole or not at all
command -v lbl_commit_out_as >/dev/null 2>&1 || { lbl_commit_out_as() { _lct=$1; _lcf=$2; shift 2; "$@" > "$_lct" && mv -f "$_lct" "$_lcf" && return 0; rm -f "$_lct"; return 1; }; lbl_commit_out() { _lcf=$1; shift; lbl_commit_out_as "$_lcf.$$.new" "$_lcf" "$@"; }; lbl_grep() { grep "$@" || [ "$?" -le 1 ]; }; lbl_without() { if [ -f "$1" ]; then lbl_grep -v -- "$2" "$1" || return 1; fi; [ -z "${3:-}" ] || printf '%s\n' "$3"; }; }   # write-blind: the shim of a missing library is the old line
if [ -f "$ENODIA_DIR/clock-lib.sh" ]; then . "$ENODIA_DIR/clock-lib.sh"; fi
command -v clock_sane >/dev/null 2>&1 || clock_sane() { _csn=${1:-$(date +%s 2>/dev/null)}; case "$_csn" in ''|*[!0-9]*) return 1 ;; esac; [ "$_csn" -gt 1700000000 ] 2>/dev/null && [ "$_csn" -lt 4102444800 ] 2>/dev/null; }

# РАЗБОР MAC — ОДНА КОПИЯ на проект (строчными, без пробелов; и «похоже ли это на MAC»). Держали её трое: здесь, в
# dhcp-static.sh (`norm_mac`/`mac_ok`) и в новом dev-names.sh; у двух последних теперь шим одной строкой.
mac_norm() { printf '%s' "$1" | tr 'A-Z' 'a-z' | tr -d ' \t\r\n'; }
mac_ok()   { line_fits "$1" '^[0-9a-f]{2}(:[0-9a-f]{2}){5}$'; }
_lmac_norm() { mac_norm "$1"; }

# --- аренды dnsmasq: <expiry> <mac> <ip> <host> <clientid> -------------------------------
lease_mac_of()  { [ -n "$1" ] || return 1; awk -v w="$1" '$3==w{print $2; exit}' "$LEASE_FILE" 2>/dev/null; }
lease_exp_of()  { [ -n "$1" ] || return 1; awk -v w="$1" '$3==w{print $1; exit}' "$LEASE_FILE" 2>/dev/null; }
# Имя «*» dnsmasq пишет, когда клиент его не прислал — для читателя это ПУСТО, а не звёздочка.
lease_host_of() {
    [ -n "$1" ] || return 1
    _lh=$(awk -v w="$1" '$3==w{print $4; exit}' "$LEASE_FILE" 2>/dev/null)
    [ "$_lh" = "*" ] && _lh=""
    printf '%s' "$_lh"
}

# Где MAC сейчас. Аренд на один MAC бывает НЕСКОЛЬКО (клиент менял client-id, dual-boot),
# поэтому берём с максимальным сроком истечения — она и есть действующая.
lease_ip_of_mac() {
    [ -n "$1" ] || return 1
    _lm=$(_lmac_norm "$1")
    awk -v m="$_lm" '$2==m && $1+0>b {b=$1+0; ip=$3} END{if(ip!="") print ip}' "$LEASE_FILE" 2>/dev/null
}

# --- neighbor: единственный источник для устройства со СТАТИКОЙ на клиенте ---------------
# FAILED/INCOMPLETE — это «спрашивали, никто не ответил», такая запись владельцем не считается.
neigh_mac_of() {
    [ -n "$1" ] || return 1
    ip neigh show 2>/dev/null | awk -v w="$1" '$1==w && /lladdr/ && $NF!="FAILED" && $NF!="INCOMPLETE"{print $5; exit}'
}

# Resolve one display name per MAC. Alias stays separate from the best hostname so
# callers can show both. Stdin is a traffic-dev snapshot (with or without rates).
device_name_rows() (
    {
        if [ -f "$ENODIA_DIR/dev-names.sh" ]; then
            sh "$ENODIA_DIR/dev-names.sh" list 2>/dev/null | awk '{print "A\t" $0}'
        fi
        if [ -r "$LEASE_FILE" ]; then
            awk 'NF >= 4 { print "L\t" $2 "\t" $4 "\t" $1 }' "$LEASE_FILE"
        fi
        awk -F'\t' 'NF >= 7 {print "T\t" $1 "\t" $7}'
        _dn_run=${TD_RUN:-/tmp/enodia-traffic-dev}
        _dn_hosts=${TD_HOSTS:-$ENODIA_STATE/.traffic-dev-hosts}
        if [ -r "$_dn_run/hosts" ]; then awk '{ print "C\t" $0 }' "$_dn_run/hosts"; fi
        if [ -r "$_dn_hosts" ]; then awk '{ print "R\t" $0 }' "$_dn_hosts"; fi
    } | tr -d '\000-\010\013-\037"\\' | awk -F'\t' '
        NF >= 3 && $3 != "" && ($1 == "A" || $3 != "*") {
            mac = tolower($2)
            if (length(mac) != 17 || mac !~ /^[0-9a-f:]+$/) next
            if ($1 == "A") alias[mac] = $3
            else if ($1 == "L") {
                if (!(mac in lease) || $4 + 0 >= expiry[mac]) {
                    lease[mac] = $3; expiry[mac] = $4 + 0
                }
            } else if ($1 == "T") live[mac] = $3
            else if ($1 == "C") cached[mac] = $3
            else if ($1 == "R") remembered[mac] = $3
            seen[mac] = 1
        }
        END {
            for (mac in seen) {
                if (mac in alias) print "A\t" mac "\t" alias[mac]
                h = (mac in lease) ? lease[mac] : ((mac in live) ? live[mac] : ((mac in cached) ? cached[mac] : remembered[mac]))
                if (h != "") print "N\t" mac "\t" h
            }
        }'
)

# КТО СЕЙЧАС В СЕТИ, КОГДА АРЕНДЫ НЕТ ВООБЩЕ — `ip⇥mac` построчно, только клиентские сети.
# Адрес бывает задан НА САМОМ устройстве (телевизор по кабелю, NAS, камера): аренды у такого нет
# и не будет, и до этой функции его не видел никто — ни список устройств панели, ни склейка
# Wi-Fi-станций. Потребителей ДВА (web/cgi-bin/data и wifi-stats.sh), поэтому разбор живёт ЗДЕСЬ:
# вторая копия разъехалась бы с первой же прошивкой, где формат строки другой.
# Формат `ip neigh` (замер BE7000 04.09.2026): `<ip> dev <ifc> lladdr <mac> [router|proxy] <STATE>`
#   * состояние — ПОСЛЕДНЕЕ поле, а не шестое: между MAC и им вклинивается флаг `router`;
#   * запись без lladdr («<ip> dev br-lan  FAILED») — это неудачная проба, а не устройство;
#   * IPv4 отбираем регуляркой: busybox-awk без index()/split(), а IPv6-соседей вдвое больше.
_LR_TAB='	'
_LR_GEN=0
_LR_SUB=""

# Strict plain-case IPv4 route cache for batches of candidate rows (one batch per argument, field 1 = IP).
# Checks all three `ip` exit codes and caches ONLY `local <ip>` entries and unique connected bridge prefixes
# with no equal/more-specific route in `main`, under a plain rule table (0: local -> non-zero fwmark / iif!=lo / /32 to -> main).
# Stores generation-tagged per-IP vars (`_lr_A_B_C_D=<gen>:<dev>:<self>`) for O(1) lookup; everything else asks `ip route get`.
lease_route_prepare() {
    _LR_GEN=$((_LR_GEN + 1))
    _LR_SUB=""
    if [ -r "$ENODIA_STATE/server/subnet" ]; then
        IFS= read -r _LR_SUB < "$ENODIA_STATE/server/subnet" 2>/dev/null || :
    fi
    [ -n "$_LR_SUB" ] || _LR_SUB=10.77.0
    [ "$#" -gt 1 ] || [ -n "${1:-}" ] || return 0
    _lr_r=$(ip rule show 2>/dev/null) || return 0
    _lr_l=$(ip route show table local 2>/dev/null) || return 0   # not-wan: local-table snapshot for client route cache
    _lr_m=$(ip route show 2>/dev/null) || return 0   # not-wan: main-table snapshot for client route cache
    _lr_out=$({ printf '__R__\n%s\n__L__\n%s\n__M__\n%s\n__C__\n' "$_lr_r" "$_lr_l" "$_lr_m"; printf '%s\n' "$@"; } | awk -v g="$_LR_GEN" '
        function ip2n(s,  a,k) { if (split(s,a,".")!=4) return -1; for (k=1;k<=4;k++) if (a[k]!~/^[0-9]+$/||a[k]~/^0[0-9]/||a[k]+0>255) return -1; return ((a[1]+0)*256+a[2]+0)*65536+(a[3]+0)*256+a[4]+0 }
        function pfx(p,o,  i,b,n) { i=index(p,"/"); b=32; if (i>0) { b=substr(p,i+1); p=substr(p,1,i-1); if (b!~/^[0-9]+$/||b+0>32) return 0; b+=0 }; n=ip2n(p); if (n<0) return 0; o[1]=n; o[2]=b; return 1 }
        function hit(ip,n,b,  d) { if (b==0) return 1; if (b==32) return ip==n; d=2^(32-b); return int(ip/d)==int(n/d) }
        function nz(s,  h) { sub(/\/.*/,"",s); if (s~/^0[xX][0-9a-fA-F]+$/) { h=substr(s,3); return h~/[1-9a-fA-F]/ }; return s~/^[0-9]+$/ && s+0>0 }
        function act(k) { return (NF==k+1 && ($k=="lookup"||$k=="table") && $(k+1)~/^[A-Za-z0-9_.-]+$/) || (NF==k && ($k=="unreachable"||$k=="blackhole"||$k=="prohibit")) }
        $0~/^__[RLMC]__$/ { sec=substr($0,3,1); next }
        sec=="R" && NF && !mseen {
            if ($1=="0:" && $2=="from" && $3=="all" && ($4=="lookup"||$4=="table") && ($5=="local"||$5=="255") && NF==5) { lseen=1; next }
            if (!lseen) { bad=1; next }
            if ($1~/^[0-9]+:$/ && $2=="from" && $3=="all" && ($4=="lookup"||$4=="table") && ($5=="main"||$5=="254") && NF==5) { mseen=1; next }
            if ($1~/^[0-9]+:$/ && $2=="from" && $3=="all" && $4=="fwmark" && nz($5) && act(6)) next
            if ($1~/^[0-9]+:$/ && $2=="from" && $3=="all" && $4=="iif" && $5!="lo" && $5~/^[A-Za-z0-9_.-]+$/ && act(6)) next
            if ($1~/^[0-9]+:$/ && $2=="from" && $3=="all" && $4=="to" && act(6)) { t=$5; sub(/\/32$/,"",t); if (ip2n(t)>=0) { ex[t]=1; next } }
            bad=1; next
        }
        sec=="L" && NF {
            if ($1=="local") {
                t=$2; sub(/\/32$/,"",t)
                if (ip2n(t)>=0) { loc[t]=1; has_loc=1; next }
                if (pfx($2,tp)) { lp++; lpn[lp]=tp[1]; lpb[lp]=tp[2]; has_loc=1; next }
            } else if ($1=="broadcast" && ip2n($2)>=0) ex[$2]=1
            next
        }
        sec=="M" && NF {
            if ($1=="default") { rn++; rnet[rn]=0; rbits[rn]=0; next }
            p=($1=="blackhole"||$1=="unreachable"||$1=="prohibit"||$1=="throw") ? $2 : $1
            if (p=="default") { rn++; rnet[rn]=0; rbits[rn]=0; next }
            if (!pfx(p,tp)) { bad=1; next }
            rn++; rnet[rn]=tp[1]; rbits[rn]=tp[2]
            if (p==$1 && tp[2]>=1 && tp[2]<=30) {
                d=""; sl=0; ok=1
                for (i=2;i<=NF;i++) { if ($i=="dev" && i<NF) d=$(++i); else if ($i=="scope" && i<NF && $(i+1)=="link") { sl=1; i++ } else if ($i=="via"||$i=="tos"||$i=="linkdown"||$i=="dead"||$i=="nexthop") ok=0 }
                if (ok && sl && d~/^br-[A-Za-z0-9_.-]+$/) { bn++; bi[bn]=rn; bnet[bn]=tp[1]; bbits[bn]=tp[2]; bdev[bn]=d }
            }
            next
        }
        sec=="C" && NF {
            if (!prep) {
                prep=1; if (bad||!lseen||!mseen||!has_loc) { bad=1; next }
                for (i=1;i<=bn;i++) for (j=1;j<=rn;j++) if (j!=bi[i] && rbits[j]>=bbits[i] && hit(rnet[j],bnet[i],bbits[i])) { bdev[i]=""; break }
            }
            if (bad) next
            a=$1; sub(/\/32$/,"",a); if (a in done || a in ex) next; done[a]=1
            n=ip2n(a); if (n<0) next
            k=a; gsub(/\./,"_",k)
            if (a in loc) { print "_lr_" k "=" g ":lo:1"; next }
            for (i=1;i<=lp;i++) if (hit(n,lpn[i],lpb[i])) next
            for (i=1;i<=bn;i++) if (bdev[i]!="" && hit(n,bnet[i],bbits[i])) { print "_lr_" k "=" g ":" bdev[i] ":0"; next }
        }
    ')
    [ -n "$_lr_out" ] && eval "$_lr_out"
}

_lease_route_lookup() {
    _ldev=""; _lself=""
    [ "${_LR_GEN:-0}" -gt 0 ] || return 1
    _lrk=${1%/32}
    case "$_lrk" in ''|*[!0-9.]*|.*|*.|*..*) return 1 ;; esac
    _lro=$IFS; IFS=.; set -- $_lrk; IFS=$_lro
    [ $# -eq 4 ] || return 1
    _lra=$1; _lrb=$2; _lrc=$3; _lrd=$4
    eval "_lrv=\${_lr_${_lra}_${_lrb}_${_lrc}_${_lrd}:-}"
    case "$_lrv" in
        "$_LR_GEN":*)
            _lrv=${_lrv#"$_LR_GEN":}
            _ldev=${_lrv%:*}
            _lself=${_lrv#*:}
            return 0 ;;
    esac
    return 1
}

# Client neighbors must be advertised and routed on client bridges.
neigh_pairs() (
    if ! command -v ip_is_self >/dev/null 2>&1; then
        [ -f "$ENODIA_DIR/ip-lib.sh" ] || return 0
        . "$ENODIA_DIR/ip-lib.sh"
    fi
    if [ "$#" -gt 0 ]; then
        _ln_wan=$1
    else
        _ln_wan=$(wan_iface 2>/dev/null)
    fi
    _ln_raw=$(ip neigh show 2>/dev/null | awk -v wan="$_ln_wan" '
        $1 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ && $4=="lladdr" &&
        $3 ~ /^br-/ && $3!="br-docker" && $3!="br-wan" && $3!=wan &&
        $NF!="FAILED" && $NF!="INCOMPLETE" {print $1"\t"tolower($5)}')
    [ -n "$_ln_raw" ] || exit 0
    if [ "${_LR_GEN:-0}" = 0 ]; then
        lease_route_prepare "$_ln_raw"
    fi
    while IFS="$_LR_TAB" read -r _ln_ip _ln_mac; do
        [ -n "$_ln_ip" ] || continue
        if _lease_route_lookup "$_ln_ip"; then
            [ "$_lself" = 0 ] && _lr_dev_is_client "$_ldev" "$_ln_wan" || continue
        else
            neigh_route_is_client "$_ln_ip" "$_ln_wan" && ! ip_is_self "$_ln_ip" || continue
        fi
        printf '%s\t%s\n' "$_ln_ip" "$_ln_mac"
    done <<EOF
$_ln_raw
EOF
)

_lease_route_dev_v() {
    _lease_route_lookup "$1" && return 0
    _ldev=$(ip route get "$1" 2>/dev/null | sed -n '1s/.* dev \([^ ]*\).*/\1/p')   # not-wan: look up the client route
}

lease_ip_is_self() {
    if _lease_route_lookup "$1"; then
        [ "$_lself" = 1 ]
        return
    fi
    ip_is_self "$1"
}

_lr_dev_is_client() {
    case "$1" in
        br-docker|br-wan) return 1 ;;
        br-*) [ "$1" != "$2" ] ;;
        *) return 1 ;;
    esac
}

neigh_route_is_client() {
    _lease_route_dev_v "$1"
    _lr_dev_is_client "$_ldev" "$2"
}

# Владелец адреса СЕЙЧАС. Порядок источников: аренда (там же имя), затем neighbor.
ip_owner_now() {
    _lo=$(lease_mac_of "$1")
    [ -n "$_lo" ] || _lo=$(neigh_mac_of "$1")
    [ -n "$_lo" ] || return 1
    _lmac_norm "$_lo"
}

# Batch equivalent of ip_owner_now (and emit_devices' lease/neigh table pass): reads $LEASE_FILE and `ip neigh show` ONCE.
# Precedence matches ip_owner_now: first lease for an IP wins over first live neighbour (FAILED/INCOMPLETE ignored).
# With $2="dev", reads `ip neigh show` from stdin (using ${3:-$LEASE_FILE}) and also emits N (online), S (stale), M (mac->ip).
# With $2="wifi", reads filtered neigh_pairs and emits MAC, IP and host together for the station editor.
ip_owners_now() (
    _ion_lf=${3:-$LEASE_FILE}
    [ -r "$_ion_lf" ] || _ion_lf=""
    _ion_view=${2:-}
    _ion_run() {
        awk -v pfx="${1:-}" -v view="$_ion_view" '
            BEGIN {dev=(view=="dev"); wifi=(view=="wifi")}
            !nb {
                if (dev) {
                    ln++; le[ln] = $1 + 0; li[ln] = $3; lh[ln] = $4
                    if ($4 != "*" && $1 + 0 > me[$4] + 0) me[$4] = $1 + 0
                }
                if (dev || wifi) {
                    m=(wifi ? tolower($2) : $2)
                    if ($1 + 0 > be[m] + 0) { be[m]=$1+0; bi[m]=$3; if (wifi) host[m]=$4 }
                    if (wifi && $3 in own && own[$3]!=m) conflict[$3]=1
                }
                if ($3 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ && !($3 in own) && $2 != "") own[$3] = tolower($2)
                next
            }
            wifi {
                if (!($1 in own)) {
                    if ($1 in arpOwner && arpOwner[$1]!=$2) conflict[$1]=1
                    arpOwner[$1]=$2
                    if (!($2 in bi)) arp[$2]=$1
                }
                next
            }
            /lladdr/ && $NF != "FAILED" && $NF != "INCOMPLETE" {
                if (dev) neigh = neigh " " $1 "|" tolower($5)
                if ($1 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ && !($1 in own) && $5 != "") own[$1] = tolower($5)
            }
            END {
                if (wifi) {
                    for (m in bi) if (own[bi[m]]==m && !conflict[bi[m]]) print m "\t" bi[m] "\t" host[m]
                    for (m in arp) if (!conflict[arp[m]]) print m "\t" arp[m] "\t*"
                    exit
                }
                if (dev) {
                    for (i = 1; i <= ln; i++) if (lh[i] != "*" && le[i] < me[lh[i]] + 0) stale = stale " " li[i]
                    print "N\t" neigh " "
                    print "S\t" stale " "
                    for (m in bi) print "M\t" m "\t" bi[m]
                }
                for (ip in own) {
                    m = own[ip]; gsub(/[ \t\r\n]/, "", m)
                    if (m != "") print pfx ip "\t" m
                }
            }' ${_ion_lf:+"$_ion_lf"} nb=1 -
    }
    if [ "$_ion_view" = dev ] || [ "$_ion_view" = wifi ]; then _ion_run "${1:-}"
    else ip neigh show 2>/dev/null | _ion_run "${1:-}"; fi
)

lease_wifi_owners() { neigh_pairs 2>/dev/null | ip_owners_now "" wifi "$1"; }

# Локально администрируемый MAC = бит 0x02 первого октета. Практически всегда это privacy-MAC
# телефона: он МЕНЯЕТСЯ, и закрепление адреса за таким MAC бессмысленно — панель обязана про это
# сказать, иначе человек «закрепит IP» и получит тот же дрейф через неделю.
mac_is_random() {
    case "$(_lmac_norm "$1")" in
        ?[2367abef]:*) return 0 ;;
    esac
    return 1
}

# АДРЕС ИЗ ЭТОЙ СЕТИ ВООБЩЕ? Третий вопрос про адрес — после «чей он» и «не уехал ли»:
# СУЩЕСТВУЕТ ли он здесь. Правила ключуются по IPv4, а бэкап настроек носят МЕЖДУ роутерами, и
# с чужого приезжают адреса чужой локалки (замерено на импорте BE7000→AX3600: три правила на
# 192.168.31.x при нашей сети 192.168.28.0/24). Сработать они не могут НИКОГДА, но в списке
# устройств выглядят обычной строкой «мимо VPN» — человек уверен, что настройка на месте.
# Спрашиваем ЯДРО (`ip route get`): оно одно знает маски ВСЕХ мостов, и своего разбора CIDR на
# busybox заводить не надо. Локальный = ведёт в мост (br-lan/br-guest/br-miot) ЛИБО лежит в
# подсети «доступа домой»: режимы пиров хранит apply-bypass по адресу пира, а несущей awgs0 при
# выключенном сервере нет вовсе ⇒ по маршруту адрес пира неотличим от чужого (проверено: уходит
# в WAN через шлюз). Дефолт подсети — тот же, что у vpn-server.sh::subnet().
ip_is_local() {
    [ -n "$1" ] || return 1
    # Маршрут спрашиваем ПЕРВЫМ: подавляющее большинство адресов — обычные клиенты локалки, и
    # они отвечают здесь же, не читая файлов. `lo` — адрес САМОГО роутера (`ip route get` печатает
    # `local … dev lo`): он местный, и правило на нём бессмысленно по другой причине, чужой сетью
    # его звать нельзя. Берём ПЕРВУЮ строку: у `ip route get` за ней идёт `cache`-хвост.
    _lease_route_dev_v "$1"
    # The device list passes its WAN snapshot so alternate WAN bridges also count as foreign.
    case "$_ldev" in
        br-wan) return 1 ;;
        br-*) [ "$_ldev" != "${2:-}" ]; return ;;
        awgs0|lo) return 0 ;;
    esac
    # Не мост — но, возможно, пир «доступа домой»: при ВЫКЛЮЧЕННОМ сервере несущей awgs0 нет
    # вовсе, и адрес пира по маршруту неотличим от чужого (проверено: уходит в WAN через шлюз).
    # Подсеть пишет vpn-server.sh в $ENODIA_STATE/server/subnet; до 05.09.2026 читали из каталога
    # КОДА (вложенная форма `${ENODIA_DIR:-…}/` ускользнула от C46 при переезде состояния 30.08) —
    # то есть своя подсеть «доступа домой» тут не действовала никогда, работал только дефолт.
    _lsub=$_LR_SUB
    if [ -z "$_lsub" ]; then
        if [ -r "$ENODIA_STATE/server/subnet" ]; then
            IFS= read -r _lsub < "$ENODIA_STATE/server/subnet" 2>/dev/null || :
        fi
        [ -n "$_lsub" ] || _lsub=10.77.0
    fi
    case "$1" in "$_lsub".*) return 0 ;; esac
    return 1
}

# --- снимок «кому принадлежал адрес, когда на него завели правило» -----------------------
# Файл: IP<TAB>MAC<TAB>host<TAB>unix-время. Одна строка на адрес, перезапись — целиком.
owner_get() {
    [ -n "$1" ] || return 1
    [ -f "$LEASE_OWNER_FILE" ] || return 1
    awk -F'\t' -v w="$1" '$1==w{print $2"\t"$3"\t"$4; exit}' "$LEASE_OWNER_FILE" 2>/dev/null
}

# Записываем ТОЛЬКО когда владелец известен: строка без MAC ничего не доказывает, а по её наличию
# читатель судит «правило заводили вот для этого устройства». Часы роутера до ntpsetclock врут
# (RTC нет) — метку времени в таком случае не ставим, читателю она нужна лишь для показа.
owner_note() {
    [ -n "$1" ] || return 1
    _lom=$(ip_owner_now "$1") || return 1
    _loh=$(lease_host_of "$1")
    _lot=$(date +%s 2>/dev/null); clock_sane "$_lot" || _lot=0   # порог — у clock-lib.sh (C82)
    _lof=$(dirname "$LEASE_OWNER_FILE")
    [ -d "$_lof" ] || return 1
    # Whole or not at all — label-lib.sh::lbl_commit_out (awk exits 0 when its write fails).
    lbl_commit_out "$LEASE_OWNER_FILE" _owner_text "$1" "$_lom" "$_loh" "$_lot" 2>/dev/null || return 1
    return 0
}
_owner_text() {   # the snapshot's new text: the other addresses' newest lines, then this address's (ip, mac, host, time)
    # A snapshot that could not be READ is a failure (the writer leaves the file as it was): through the pipe into `tail` awk's
    # code was lost, and this address's line alone would have replaced three hundred others.
    if [ -f "$LEASE_OWNER_FILE" ]; then
        _lox=$(awk -F'\t' -v w="$1" '$1!=w' "$LEASE_OWNER_FILE" 2>/dev/null) || return 1
        [ -z "$_lox" ] || printf '%s\n' "$_lox" | tail -n "$LEASE_OWNER_MAX"
    fi
    printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4"
}
