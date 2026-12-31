#!/bin/sh
# wifi-lib.sh — ЕДИНСТВЕННЫЙ ответ «какая Wi-Fi сеть живёт на каком интерфейсе».
#
# ЗАЧЕМ ОТДЕЛЬНАЯ БИБЛИОТЕКА. Правила «сеть мимо VPN / сеть целиком в VPN» ставятся по
# `-m physdev --physdev-in wlN` — иначе никак: wlN на BE7000 это slave-порт бриджа, `-i wlN`
# не матчит вовсе. Но ИМЯ `wlN` не является идентичностью сети: сток переклеивает пары
# ifname↔SSID при правке Wi-Fi.
#
# Чем это кончилось на железе 04.08.2026: пользователь включил в штатной панели трёхдиапазонный
# режим, поднялось третье радио, и основная сеть уехала с `wl0` на `wl2` — а на `wl2` висела
# СТАРАЯ отметка «мимо VPN». Итог: awg0 живой, handshake свежий, с роутера выход через туннель
# есть, а ВСЕ клиенты основной 5 ГГц идут напрямую (в панели — домашний IP, заблокированное не
# открывается). Признак в диагностике: MARK-правила mangle PREROUTING с НУЛЁМ пакетов при бодро
# тикающем `VPN_EXCLUDE … --physdev-in`. Разбор — в заметках разработки «грабли-история».
#
# КОНТРАКТ. Хранилища правил (`.bypass-ifaces`, `.fullvpn-ifaces`) держат SSID — то, что человек
# выбирал в панели глазами, — а раскрытие «SSID → живые wlN» происходит В МОМЕНТ ПРИМЕНЕНИЯ.
# Тогда любая перетасовка имён стоком безобидна: правило остаётся на ТОЙ сети, которую отметили.
#   wifi_ssid_of   <iface>  — SSID интерфейса (пусто = не знаем)
#   wifi_ifaces_of <ssid>   — ВСЕ wlN с этим SSID, через пробел (пусто = такой сети сейчас нет)
#   wifi_resolve   <строка> — строка хранилища → список wlN (SSID, иначе legacy-имя интерфейса)
#   wifi_iface_list         — все известные wlN
#
# «ЧТО СЕЙЧАС В ЭФИРЕ» — тоже здесь, и тоже одной копией (читают экран сетей панели и wifi-stats.sh):
#   wifi_live_ifaces        — известные wlN, которые ЕСТЬ в ядре (конфиг выключенной сети лежит, интерфейса нет)
#   wifi_bridge_of <iface>  — мост интерфейса (br-lan · br-guest · br-miot); подсеть моста — wifi_bridge_net <мост>
#   wifi_band_of   <iface>  — диапазон по частоте, которую сообщает драйвер (2.4 · 5 · 6); wifi_mhz_band <МГц>
#   wifi_hidden_of <iface>  — сеть не объявляет имя (код 0)
#   wifi_table              — «iface<TAB>в ядре 1|0<TAB>SSID» на КАЖДЫЙ известный интерфейс одним проходом
#   wifi_key_state <строка> — строка хранилища: live (её сеть в эфире) · off (сеть есть в настройках, но не в
#                             эфире) · gone (сети с таким именем нет вовсе); таблицу берёт из $WIFI_TAB
#
# ПОЧЕМУ SSID, А НЕ СЕКЦИЯ UCI. Секции тоже переезжают (`@wifi-iface[N]` позиционны), а SSID —
# ровно та сущность, которую пользователь видит в панели и выбирает. Побочный выигрыш: две VAP
# с ОДНИМ именем (гостевая 2.4+5 ГГц) — это ОДНА сеть и для правил тоже, раскрытие даёт обе.
#
# ИСТОЧНИКИ И ИХ ПОРЯДОК. Сначала `/var/run/hostapd-<ifc>.conf` — это РАНТАЙМ, то, что реально
# в эфире (и ровно то, по чему панель строит список сетей). Фолбэк — `uci show wireless`: на буте
# нас зовёт heal.sh, и hostapd-конфов может ещё не быть, а без фолбэка правила молча не встали бы
# до следующей правки — то есть ровно тот же класс «сеть тихо вне туннеля», от которого лечим.
#
# busybox-замечания: нет `local` ⇒ все переменные с префиксом `_w` (у вызывающего свои имена
# затирать нельзя, см. грабли про `_id` в vpn-server.sh); имена интерфейсов безопасны для
# словоделения, SSID — НЕТ (пробелы, кириллица, китайский), поэтому SSID ходит только в кавычках
# и целой строкой.

# ВЫГРУЗКА `uci show wireless` — одна на вызывателя, который спрашивает про МНОГО интерфейсов (экран сетей: секция отвечала 17
# запусками uci, из них 11 полных выгрузок — ревью шага 5b, круг 2). Задал `WIFI_UCI` — функции ниже берут её, не задал —
# выгружают сами, как раньше (apply-bypass на бутовом пути ничего не кэширует: конфиг мог смениться между его вызовами).
wifi_uci_show() { if [ -n "${WIFI_UCI+x}" ]; then printf '%s\n' "$WIFI_UCI"; else uci show wireless 2>/dev/null; fi; }

# Older station readers may still call these functions during a package swap.
wifi_json_lib() {
    case "${_JL_AWK:-}" in *'function j_data('* ) return 0 ;; esac
    _wjson=${ENODIA_DIR:-/data/usr/app/enodia}/json-lib.sh
    [ -s "$_wjson" ] && . "$_wjson"
    case "${_JL_AWK:-}" in *'function j_data('* ) return 0 ;; *) return 1 ;; esac
}

# Parse the UCI section and its radio together. A leading newline anchors interface lookups.
wifi_cache() {
    wifi_json_lib || return 1
    WIFI_FS=$(printf '\037')
    WIFI_CONFIG="
$(wifi_uci_show | LC_ALL=C awk "$_JL_AWK"'
    BEGIN { q=sprintf("%c",39); quoted=q "\\" q q }
    /^wireless\..*=/ {
        p=index($0,"="); key=substr($0,10,p-10); v=substr($0,p+1)
        dot=index(key,"."); if (!dot) next
        s=substr(key,1,dot-1); k=substr(key,dot+1)
        sub(/^\047/,"",v); sub(/\047$/,"",v)
        if (k=="ifname" && v~/^wl[0-9][A-Za-z0-9_-]*$/ && !(v in sec)) { sec[v]=s; ids[++n]=v }
        if (k=="ssid") while ((p=index(v,quoted))) v=substr(v,1,p-1) q substr(v,p+length(quoted))
        if (k~/^(ssid|device|mode|network|encryption|band|disabled|hidden)$/) a[s,k]=j_clean(v)
    }
    END {
        OFS="\037"
        for(i=1;i<=n;i++){
            w=ids[i]; s=sec[w]; r=a[s,"device"]; b=a[r,"band"]; ssid=a[s,"ssid"]
            gsub(/["\\]/,"",ssid)
            print w,"wireless." s,ssid,a[s,"mode"],a[s,"network"],a[s,"encryption"],(b=="2g"?"2.4":b=="5g"?"5":b=="6g"?"6":""), \
                (a[s,"disabled"]=="1" || a[r,"disabled"]=="1")+0,(a[s,"hidden"]=="1")+0
        }
    }')"
}
wifi_config_get() {
    _wcfg_key="
$1$WIFI_FS"
    _wcfg_row=${WIFI_CONFIG#*"$_wcfg_key"}
    [ "$_wcfg_row" != "$WIFI_CONFIG" ] || _wcfg_row=
    IFS="$WIFI_FS" read -r _wcf_sec _wcf_ssid _wcf_mode _wcf_net _wcf_auth _wcf_band _wcf_off _wcf_hidden <<EOF
$_wcfg_row
EOF
}
# The optional last fields are a runtime bridge, band, hidden flag and on-air flag.
wifi_ap_json() {
    LC_ALL=C awk -F '\037' -v inspect="${1:-0}" "$_JL_AWK"'
    BEGIN { printf "[" }
    NF>=9 && (!inspect || ($2 !~ /^wireless\.bh_/ && ($4=="" || $4=="ap") && $3!="")) {
        printf "%s{\"ifc\":\"%s\",\"ssid\":\"%s\",\"network\":\"%s\",\"br\":\"%s\",\"band\":\"%s\",\"auth\":\"%s\",\"on\":%d,\"hidden\":%s,\"disabled\":%s,\"ap\":%s}", \
            (n++ ? "," : ""),$1,j_data($3),j_data($5),j_data($10),($11!=""?$11:$7),j_data($6),$13, \
            ($12+$9?"true":"false"),($8?"true":"false"),($2!~/^wireless\.bh_/ && ($4=="" || $4=="ap")?"true":"false")
    }
    END { printf "]" }'
}

# Секция uci, которой принадлежит интерфейс (`wireless.bh_ap`, `wireless.@wifi-iface[1]`). Пусто + код 1 = не знаем.
wifi_uci_sec_of() {
    if [ -n "${WIFI_CONFIG+x}" ]; then
        wifi_config_get "$1"; [ -n "$_wcf_sec" ] && printf '%s\n' "$_wcf_sec"
        return
    fi
    case "$1" in
        wl[0-9]*) : ;;
        *) return 1 ;;
    esac
    _wus=$(wifi_uci_show | sed -n "s/\.ifname='$1'\$//p" | head -1)
    [ -n "$_wus" ] || return 1
    printf '%s\n' "$_wus"
}

# SSID интерфейса. Пусто + код 1 = не знаем (сеть выключена, чужой ifname, hostapd ещё не поднят).
# "set" returns the same SSID in _wS without a command substitution in a scan.
wifi_ssid_of() {
    _wS=
    case "$1" in wl[0-9]*) ;; *) return 1 ;; esac
    if [ -f "/var/run/hostapd-$1.conf" ]; then
        _wS=$(sed -n '/^[[:space:]]*[sS][sS][iI][dD]=/{s/^[^=]*=//;s/["\\]//g;p;q;}' "/var/run/hostapd-$1.conf" 2>/dev/null)
    fi
    if [ -z "$_wS" ]; then
        if [ -n "${WIFI_CONFIG+x}" ]; then
            wifi_config_get "$1"; _wS=$_wcf_ssid
        else
            _wsec=$(wifi_uci_sec_of "$1") || return 1
            _wS=$(uci -q get "$_wsec.ssid" 2>/dev/null | tr -d '"\\')
        fi
    fi
    [ -n "$_wS" ] || return 1
    [ "${2:-}" = set ] || printf '%s\n' "$_wS"
}

# Все известные интерфейсы: рантайм ∪ конфиг (дедуп). Порядок — как отдал источник.
wifi_iface_list() {
    _wl=""
    for _wf in /var/run/hostapd-*.conf; do
        [ -f "$_wf" ] || continue
        _wi=${_wf##*/hostapd-}; _wi=${_wi%.conf}
        case "$_wi" in wl[0-9]*) : ;; *) continue ;; esac
        case " $_wl " in *" $_wi "*) continue ;; esac
        _wl="$_wl${_wl:+ }$_wi"
    done
    for _wi in $(if [ -n "${WIFI_CONFIG+x}" ]; then printf '%s\n' "$WIFI_CONFIG" | cut -d "$WIFI_FS" -f1
                 else wifi_uci_show | sed -n "s/^wireless\..*\.ifname='\(wl[0-9A-Za-z_-]*\)'\$/\1/p"; fi); do
        case " $_wl " in *" $_wi "*) continue ;; esac
        _wl="$_wl${_wl:+ }$_wi"
    done
    printf '%s\n' "$_wl"
}

# ВСЕ интерфейсы с данным SSID. Сравнение строковое (`=`), не регуляркой: в SSID бывает что угодно.
wifi_ifaces_of() {
    [ -n "$1" ] || return 1
    _wout=""
    for _wc in $(wifi_iface_list); do
        [ "$(wifi_ssid_of "$_wc")" = "$1" ] || continue
        _wout="$_wout${_wout:+ }$_wc"
    done
    [ -n "$_wout" ] || return 1
    printf '%s\n' "$_wout"
}

# Строка хранилища → список интерфейсов, к которым ставить правило.
# Порядок проверок: СНАЧАЛА как SSID (новый формат), потом как имя интерфейса — legacy-строки
# (до 04.08.2026) и сети, которых сейчас нет в эфире, продолжают работать ровно как раньше.
wifi_resolve() {
    [ -n "$1" ] || return 1
    _wr=$(wifi_ifaces_of "$1") && { printf '%s\n' "$_wr"; return 0; }
    case "$1" in
        wl[0-9]*) printf '%s\n' "$1"; return 0 ;;
    esac
    return 1
}

# ── ЧТО СЕЙЧАС В ЭФИРЕ ──────────────────────────────────────────────────────────────────────────
# «Известный» интерфейс ≠ «живой»: конфиг третьего радио и hostapd-конф выключенной сети лежат, а интерфейса в ядре
# нет (замер BE7000 22.09.2026: `hostapd-wl2.conf` от выключенного трёхдиапазонного режима, wl14–wl17 гостевой и IoT
# в uci — при четырёх живых). Экран сетей, строивший список по hostapd-конфам, показывал выключенную сеть как
# работающую и склеивал её с живой одноимённой. Для ПРАВИЛ мёртвое имя безвредно (physdev на отсутствующий
# интерфейс не матчит), для ПОКАЗА — ложь.
wifi_live_ifaces() {
    if [ -n "${WIFI_LIVE+x}" ]; then printf '%s\n' "$WIFI_LIVE"; return; fi
    for _wv in $(wifi_iface_list); do
        [ -d "/sys/class/net/$_wv" ] && printf '%s\n' "$_wv"
    done
    return 0
}
wifi_peer_mac() {
    [ -n "${REMOTE_ADDR:-}" ] && command -v neigh_mac_of >/dev/null 2>&1 || return 0
    _wpeer=$(neigh_mac_of "$REMOTE_ADDR")
    if mac_ok "$_wpeer"; then printf '%s' "$_wpeer"; fi
}

# Мост интерфейса = сеть в терминах правил: гостевая и умный дом Xiaomi — ДРУГИЕ мосты и другие подсети.
wifi_bridge_of() {
    _wbr=
    for _wb in /sys/class/net/br-*; do
        [ -d "$_wb/brif/$1" ] || continue
        _wbr=${_wb##*/}
        [ "${2:-}" = set ] || printf '%s\n' "$_wbr"
        return 0
    done
    return 1
}

# Подсеть моста. Сперва маршрут ядра (факт); у моста без портов (гостевая с выключенным Wi-Fi) маршрута нет вовсе —
# тогда адрес роутера на мосту, сведённый к адресу сети (`ipcalc` в busybox этой прошивки нет — замер).
wifi_bridge_net() {
    _wn=$(ip -4 route show dev "$1" proto kernel scope link 2>/dev/null | awk 'NR==1{print $1}')   # not-wan: подсеть МОСТА локальной сети, а не WAN
    case "$_wn" in */*) printf '%s\n' "$_wn"; return 0 ;; esac
    _wa=$(ip -4 addr show dev "$1" 2>/dev/null | sed -n 's/.*inet \([0-9.]*\)\/\([0-9]*\).*/\1 \2/p' | head -1)
    [ -n "$_wa" ] || return 1
    _wq=${_wa#* }; _wa=${_wa% *}; _wo=""; _wk=0
    for _wx in $(printf '%s' "$_wa" | tr . ' '); do
        _wm=$((_wq - _wk*8)); [ "$_wm" -gt 8 ] && _wm=8; [ "$_wm" -lt 0 ] && _wm=0
        _wo="$_wo${_wo:+.}$((_wx & (256 - (1 << (8 - _wm)))))"
        _wk=$((_wk + 1))
    done
    printf '%s/%s\n' "$_wo" "$_wq"
}

# Частота → «диапазон канал» (`2437` → `2.4 6`). Пусто + код 1 — частота вне диапазонов Wi-Fi.
wifi_mhz_band() {
    case "$1" in ''|*[!0-9]*) return 1 ;; esac
    if   [ "$1" -ge 2400 ] && [ "$1" -lt 2500 ]; then printf '2.4 %s\n' $(( ($1 - 2407) / 5 ))
    elif [ "$1" -ge 4900 ] && [ "$1" -lt 5900 ]; then printf '5 %s\n' $(( ($1 - 5000) / 5 ))
    elif [ "$1" -ge 5925 ]; then printf '6 %s\n' $(( ($1 - 5950) / 5 ))
    else return 1; fi
}
# Диапазон интерфейса — по частоте, которую сообщает ДРАЙВЕР (стоковый Xiaomi — qcawifi: `iwconfig`), а не по
# `hw_mode` конфига: у 5 и 6 ГГц он один и тот же (`a`). Пусто — не знаем (другой драйвер, радио не поднято).
wifi_band_of() {
    _wg=$(iwconfig "$1" 2>/dev/null | sed -n 's/.*Frequency:\([0-9.]*\) GHz.*/\1/p' | head -1)
    [ -n "$_wg" ] || return 1
    _wg=$(awk -v f="$_wg" 'BEGIN{printf "%d", f*1000+0.5}')
    _wg=$(wifi_mhz_band "$_wg") || return 1
    printf '%s\n' "${_wg%% *}"
}

# Сеть не объявляет имя: hostapd `ignore_broadcast_ssid` 1 (пустое имя) или 2 (нули вместо имени).
wifi_hidden_of() {
    grep -qE '^[[:space:]]*ignore_broadcast_ssid=[12]' "/var/run/hostapd-$1.conf" 2>/dev/null
}

# ТАБЛИЦА ОДНИМ ПРОХОДОМ: «iface<TAB>в ядре 1|0<TAB>SSID» на каждый известный интерфейс. Нужна тому, кто спрашивает про
# МНОГО строк хранилища разом (экран сетей): wifi_resolve на каждую строку заново перебирает все интерфейсы и зовёт uci
# на каждом без hostapd-конфа — семь строк хранилища BE7000 давали сотню запусков uci на один ответ панели. SSID —
# ПОСЛЕДНИМ полем (в нём законны пробелы, в том числе ведущие: у гостевой стока это «  小米共享WiFi_…»), таб из него
# вычищен: он разделитель.
wifi_table() {
    for _wt in $(wifi_iface_list); do
        _wtl=0; [ -d "/sys/class/net/$_wt" ] && _wtl=1
        printf '%s\t%s\t%s\n' "$_wt" "$_wtl" "$(wifi_ssid_of "$_wt" | tr '\t' ' ')"
    done
}
# СТРОКА ХРАНИЛИЩА ПРОТИВ ТАБЛИЦЫ — та же лестница, что у wifi_resolve (сперва как имя сети, потом как legacy-имя
# интерфейса), только без повторного перебора. live — хоть один её интерфейс есть в ядре (правило действует); off —
# сеть есть в настройках, но не в эфире (выключена в родной панели, радио не поднято): правило встанет само, когда сеть
# появится; gone — сети с таким именем нет вовсе (переименовали, или это legacy-имя интерфейса, которого больше нет).
# Строку отдаём awk ОКРУЖЕНИЕМ, а не через -v: -v разбирает escape-последовательности, и имя с `\` приехало бы другим.
wifi_key_state() {
    _wkt=${WIFI_TAB-$(wifi_table)}
    # Сравнение СТРОКОВОЕ (`""` к обеим сторонам): поле и ENVIRON у awk — «строка-число», и имя «7» иначе совпало бы с сетью
    # «007» (ревью шага 5b, круг 2).
    _wks=$(printf '%s\n' "$_wkt" | WK="$1" awk -F'\t' 'BEGIN{k=ENVIRON["WK"]} ($3"")==(k""){m=1; if($2==1) l=1} END{if(m) print (l ? "live" : "off")}')
    [ -n "$_wks" ] && { printf '%s\n' "$_wks"; return 0; }
    case "$1" in
        wl[0-9]*)
            [ -d "/sys/class/net/$1" ] && { echo live; return 0; }
            printf '%s\n' "$_wkt" | cut -f1 | grep -qxF "$1" && { echo off; return 0; } ;;
    esac
    echo gone
}

# One scan with station TSV (json), per-radio count (radio), or cap evidence (ids).
# JSON columns: mac ifc net band chan tx rx max rssi snr nrx ntx assoc idle std width mode ssid.
# MLO adds the primary link MAC and optional peer fields. @failed records a failed VAP.
_WS_VIEWS=1
# In its awk program:
# - A partner missing from the entire poll may just have left.
#   Any visible partner must reciprocate on the same bridge.
# - ASSOCTIME = ДЛИТЕЛЬНОСТЬ «Ч:ММ:СС», часов бывает и больше суток. Разбираем
#   substr-ом от КОНЦА строки: минуты и секунды всегда двузначны, часы — нет.
# - Only a plain station can prove single-radio coverage. Rejected
#   and incomplete MLO blocks still count as evidence against it.
# - Ловушка 6: порядок проверок обязателен, «HT» есть внутри VHT и EHT.
# - Ширина канала = хвостовые цифры MODE (HT20/VHT80/HE160/EHT320). У легаси-режима
#   (11B/11G) их нет вовсе — тогда честный ноль, а не выдуманные 20.
ws_collect() {
    # The producer and parser share one scan. The cap only visits other VAPs
    # when wl0 reports a partner. The radio view counts one explicitly named AP.
    case "${1:-json}" in
        ids) _ws_live="wl0 ${2-${WIFI_LIVE-$(wifi_live_ifaces)}}" ;;
        radio) _ws_live=$2 ;;
        *) _ws_live=${WIFI_LIVE-$(wifi_live_ifaces)} ;;
    esac
    [ -n "$_ws_live" ] || return 0
    wifi_json_lib || return 1
    _ws_timer=
    case "$(LC_ALL=C timeout --help 8>&- 2>&1)" in
        *'-t SECS'*|*'[-t SEC'*) _ws_timer='timeout -s KILL -t 1' ;;
        *'DURATION COMMAND'*|*'SECS PROG'*) _ws_timer='timeout -s KILL 1' ;;
    esac
    _ws_seen_wl0=
    for _sc in $_ws_live; do
        if [ "${1:-}" = ids ] && [ "$_sc" = wl0 ]; then
            [ -z "$_ws_seen_wl0" ] || continue
            _ws_seen_wl0=1
        fi
        if ! _ws_rows=$($_ws_timer wlanconfig "$_sc" list sta 8>&- 2>/dev/null); then
            printf '@failed\t%s\n' "$_sc"
            [ "${1:-}:$_sc" != ids:wl0 ] || break
            continue
        fi
        _wS= _wbr=
        if [ -n "$_ws_rows" ] && [ "${1:-}" != radio ]; then
            wifi_bridge_of "$_sc" set || :
            [ "${1:-}" = ids ] || wifi_ssid_of "$_sc" set 2>/dev/null || :
        fi
        printf '@vap\t%s\t%s\t%s\n%s\n' "$_sc" "$_wbr" "$_wS" "$_ws_rows"
        # Under the cap lock only wl0 can request a partner lookup.
        if [ "${1:-}:$_sc" = ids:wl0 ]; then
            case "$_ws_rows" in *"Partner link "*) ;; *) break ;; esac
            printf '%s\n' "$_ws_rows" | awk '
                /^[^ \t]/ {m=0}
                $1=="MLO" {m=($NF=="Yes")}
                m && $1=="Partner" && $2=="link" {found=1}
                END {exit !found}' || break
        fi
    done | LC_ALL=C awk -v view="${1:-json}" "${_JL_AWK:-}"'
        function unicast(a) {
            return length(a)==17 && a!="00:00:00:00:00:00" && a ~ /^[0-9a-f][02468ace](:[0-9a-f][0-9a-f])+$/
        }
        function valid(x, a) {
            a=mld[x]
            if (yes[x]!="Yes" || bad[x] || !unicast(a) || !unicast(mac[x]) || net[x]=="" ||
                copies[mac[x]]!=1 || copies[a]) return 0
            if (num[x]=="0") return !peer[x]
            return num[x]=="1" && unicast(peer[x]) && peer[x]!=mac[x] && peer[x]!=a && refs[peer[x]]==1
        }
        function resolve(x, y) {
            if (!valid(x)) return -1
            y=pos[peer[x]]
            if (!y) return claims[mld[x]]==1 && !refs[mac[x]] ? 0 : -1
            if (claims[mld[x]]!=2 || !valid(y) || mld[y]!=mld[x] || peer[y]!=mac[x] ||
                vap[y]==vap[x] || net[y]!=net[x]) return -1
            return y
        }
        function prefer(x,y, a,b) {
            if ((idle[x]>600)!=(idle[y]>600)) return idle[x]<=600
            a=(rx[x]>0 || tx[x]>6); b=(rx[y]>0 || tx[y]>6)
            return a!=b ? a : rssi[x]>rssi[y]
        }
        /^@failed\t/ { failed=1; if (view != "radio") print; current=0; next }
        /^@vap\t/ {
            split($0,v,"\t"); ssid=$0; sub(/^[^\t]*\t[^\t]*\t[^\t]*\t/,"",ssid)
            if (view != "radio" && view != "ids") ssid=j_clean(ssid)
            current=0; next
        }
        /^ADDR/ { current=0; next }
        length($1)==17 && $1 ~ /^[[:xdigit:]][[:xdigit:]](:[[:xdigit:]][[:xdigit:]])+$/ {
            current=++n
            if (view=="radio") next
            mac[n] = tolower($1); chan[n] = $3 + 0;
            vap[n]=v[2]; net[n]=v[3]; name[n]=ssid
            pos[mac[n]]=n; copies[mac[n]]++
            if (view=="ids") next
            t = $4; sub(/M$/, "", t); tx[n] = t + 0;
            t = $5; sub(/M$/, "", t); rx[n] = t + 0;
            rssi[n] = $6 + 0; idle[n] = $9 + 0;
            snr[n] = ""; band[n] = ""; mx[n] = 0; asc[n] = 0; mode[n] = ""; nrx[n] = 0; ntx[n] = 0;
            at = 0;
            for (i = 10; i <= NF; i++) if ($i ~ /^[0-9]+:[0-9][0-9]:[0-9][0-9]$/) { at = i; break }
            if (at) {
                s = $at; L = length(s);
                asc[n] = substr(s, 1, L - 6) * 3600 + substr(s, L - 4, 2) * 60 + substr(s, L - 1, 2);
                for (j = at - 1; j >= 10; j--) if ($j ~ /^[0-9]+$/) { mx[n] = $j + 0; break }   # ловушка 4
                for (k = at + 1; k <= NF; k++) if ($k ~ /^IEEE80211_MODE_/) {
                    mode[n] = $k; nrx[n] = $(k + 1) + 0; ntx[n] = $(k + 2) + 0; break
                }
            }
            next
        }
        !current || view=="radio" { next }
        /^[ \t]*SNR[ \t]*:/ { snr[n]=$NF+0; next }
        /^[ \t]*Operating band[ \t]*:/ { band[n]=$NF; next }
        /^[ \t]*MLO[ \t]*:/ {
            if (n in yes) bad[n]=1
            sub(/^[^:]*:[ \t]*/,""); sub(/[ \t]+$/,""); yes[n]=$0; next
        }
        /^[ \t]*MLD Addr[ \t]*:/ {
            if (n in mld) bad[n]=1
            sub(/^[^:]*:[ \t]*/,""); sub(/[ \t]+$/,""); mld[n]=tolower($0); claims[mld[n]]++; next
        }
        /^[ \t]*Num Partner links[ \t]*:/ {
            if (n in num) bad[n]=1
            sub(/^[^:]*:[ \t]*/,""); sub(/[ \t]+$/,""); num[n]=$0; next
        }
        /^[ \t]*Partner link / {
            if (peer[n] || $0 !~ /^[ \t]*Partner link 0: ADDR[ \t]*:[^,]+, Link ID: [0-9]+[ \t]*$/) bad[n]=1
            sub(/^.*ADDR[ \t]*:[ \t]*/,""); sub(/,.*/,"")
            peer[n]=tolower($0); refs[peer[n]]++
        }
        END {
            if (view=="radio") { if (failed) exit 1; print n+0; exit }
            for (i=1;i<=n;i++) if (band[i]=="")
                band[i]=(chan[i]>0 && chan[i]<=14) ? "2.4GHz" : (chan[i]>0 ? "5GHz" : "")
            for (row=1; row<=n; row++) {
                i=row
                hint=(view=="ids" && (bad[i] || (i in yes && yes[i]!="No") || i in mld ||
                      i in num || i in peer || mac[i] in claims || mac[i] in refs))
                j=(yes[i]=="Yes" ? resolve(i) : -1)
                if (j>0 && j<i) continue
                key=(j<0 ? mac[i] : mld[i])
                if (view=="ids") {
                    if (!hint && plain[key,vap[i],chan[i],band[i]]++) continue
                    print key, vap[i], (band[i] ? band[i] : "-"), (j>0 ? vap[j] : (hint ? "?" : "-")), (j>0 ? band[j] : "-")
                    continue
                }
                if (j>0 && prefer(j,i)) { i=j; j=row }
                m = mode[i];
                if (m ~ /EHT/)      std = 7;
                else if (m ~ /HE/)  std = 6;
                else if (m ~ /VHT/) std = 5;
                else if (m ~ /HT/)  std = 4;
                else                std = 0;
                w = ""; L = length(m); p = L;
                while (p > 0 && substr(m, p, 1) >= "0" && substr(m, p, 1) <= "9") { w = substr(m, p, 1) w; p-- }
                if (w == "") w = 0;
                printf "%s\t%s\t%s\t%s\t%d\t%d\t%d\t%d\t%d\t%s\t%d\t%d\t%d\t%d\t%d\t%d\t%s\t%s", \
                    key, vap[i], net[i], band[i], chan[i], tx[i], rx[i], int(mx[i] / 1000), rssi[i], \
                    (snr[i] == "" ? "" : snr[i]), nrx[i], ntx[i], asc[i], idle[i], std, w + 0, m, name[i]
                if (j>=0) { printf "\t%s", mac[i]; grouped=1 }
                if (j>0) printf "\t%s\t%s\t%s\t%d\t%d\t%d\t%d", mac[j],vap[j],band[j],chan[j],tx[j],rx[j],rssi[j]
                printf "\n"
            }
            if (grouped) print "@mlo"
        }'
}

# One input stream: owners, optional names, then the already collected stations.
# In its awk program:
# - Свои имена (dev-names.sh, `mac⇥имя`) — метка панели: список устройств и список станций обязаны звать устройство ОДНИМ
#   именем, иначе в одном месте «Алиса», а в другом голый MAC.
ws_emit() {
    wifi_json_lib || return 1
    WS_FMT="$1"; export WS_FMT
    LC_ALL=C awk -v FS='\t' "$_JL_AWK"'
    BEGIN { fmt = ENVIRON["WS_FMT"]; part = 0; if (fmt == "snapshot") printf "\"sta\":[" }
    $0 == "###STA###" { part = 1; next }
    $0 == "###OWNERS###" { owners = 1; next }
    $0 == "###NAMES###" { part = 2; next }
    part == 2 { if ($1 != "") al[tolower($1)] = $2; next }
    part == 0 {
        # /tmp/dhcp.leases: <expiry> <mac> <ip> <host> <clientid>. Имя «*» = аренда без имени.
        if (owners) { lip[$1] = $2; lho[$1] = ($3 == "*" ? "" : $3) }
        else if (NF >= 4) { lip[tolower($2)] = $3; lho[tolower($2)] = ($4 == "*" ? "" : $4) }
        next
    }
    $1 == "@failed" { failed = failed (failed == "" ? "" : ",") "\"" j_data($2) "\""; next }
    $0 == "@mlo" { next }
    function link_json(mac, ifc, band, chan, tx, rx, rssi) {
        return sprintf("{\"mac\":\"%s\",\"ifc\":\"%s\",\"band\":\"%s\",\"chan\":%s,\"tx\":%s,\"rx\":%s,\"rssi\":%s}", \
            j_data(mac),j_data(ifc),j_data(band),chan,tx,rx,rssi)
    }
    {
        n++;
        mac = $1; ifc = $2; net = $3; band = $4; chan = $5; tx = $6; rx = $7; mx = $8;
        rssi = $9; snr = $10; nrx = $11; ntx = $12; asc = $13; idle = $14; std = $15;
        width = $16; mode = $17; ssid = $18;
        ip = lip[mac]; host = lho[mac]; alias = al[mac];
        if (fmt == "tsv") {
            printf "%s\t%s\t%s\t%s\t%s\t%s\t%s/%s Mbps\tmax %s\t%s dBm\tSNR %s\t%sx%s\tstd %s\tw %s\tup %ss\tidle %ss\n", \
                mac, (ip == "" ? "-" : ip), (host == "" ? "-" : host), ifc, (ssid == "" ? "-" : ssid), \
                band, tx, rx, mx, rssi, snr, nrx, ntx, std, width, asc, idle;
            next
        }
        extra = ""
        if ($19 != "") {
            extra = ",\"links\":[" link_json($19,ifc,band,chan,tx,rx,rssi)
            if ($20 != "") extra = extra "," link_json($20,$21,$22,$23,$24,$25,$26)
            extra = extra "]"
        }
        printf "%s{\"mac\":\"%s\",\"ip\":\"%s\",\"host\":\"%s\",\"alias\":\"%s\",\"ifc\":\"%s\",\"ssid\":\"%s\",\"net\":\"%s\",\"band\":\"%s\",\"chan\":%s,\"tx\":%s,\"rx\":%s,\"max\":%s,\"rssi\":%s,\"snr\":%s,\"nrx\":%s,\"ntx\":%s,\"assoc\":%s,\"idle\":%s,\"std\":%s,\"width\":%s,\"mode\":\"%s\"%s}", \
            (n == 1 ? "" : ","), j_data(mac), j_data(ip), j_data(host), j_data(alias), j_data(ifc), j_data(ssid), j_data(net), j_data(band), chan, tx, rx, mx, rssi, \
            (snr == "" ? "null" : snr), nrx, ntx, asc, idle, std, width, j_data(mode), extra;
    }
    END {
        if (fmt == "snapshot") printf "],\"n\":%d,\"failed\":[%s]", n, failed
        else if (fmt == "json") printf "\n"
    }
    '
}
ws_snapshot() { ws_stream "$(ws_collect json)" | ws_emit snapshot; }

# Поток «аренды + сентинел + станции». Аренды приводим к табам ТЕМ ЖЕ разделителем, что у среза;
# сжимаем любую серию пробелов, а не одиночный пробел, — иначе двойной разделитель сдвинул бы поля.
# Срез станций берём из уже СНЯТОГО текста: второй прогон wlanconfig дал бы другой набор станций
# (кто-то отвалился между вызовами), и счётчик разошёлся бы с содержимым.
ws_stream() {
    case "$1" in
        *'
@mlo')
            # Keep the editor tied to a single owner when links share an MLD.
            # During a package swap the older lease library cannot resolve it.
            printf '###OWNERS###\n'
            if command -v lease_wifi_owners >/dev/null 2>&1; then
                lease_wifi_owners "$LEASES"
            fi ;;
        *)
            # Preserve the ordinary station join: leases overwrite neighbours.
            if command -v neigh_pairs >/dev/null 2>&1; then
                neigh_pairs 2>/dev/null | awk -v FS='\t' -v OFS='\t' '{print 0, $2, $1, "*", "-"}'
            fi
            [ -f "$LEASES" ] && sed 's/[ \t][ \t]*/\t/g' "$LEASES" 2>/dev/null ;;
    esac
    # Свои имена устройств — отдельной частью потока, у ВЛАДЕЛЬЦА (`dev-names.sh list`, один запуск на срез): разбор персиста
    # у него один. Прямое чтение файла тут расходилось с cgi-bin/data (регистр MAC, повтор строки) и
    # пропускало CR ручной правки в JSON (ревью 27.09.2026).
    if [ -f "$ENODIA_DIR/dev-names.sh" ]; then printf '###NAMES###\n'; sh "$ENODIA_DIR/dev-names.sh" list 2>/dev/null; fi
    printf '###STA###\n'
    # An empty scan has no station rows. Printing a blank record would produce invalid JSON.
    [ -z "$1" ] || printf '%s\n' "$1"
}
