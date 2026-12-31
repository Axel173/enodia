#!/bin/sh
# uninstall.sh — ЕДИНСТВЕННАЯ ИСТИНА «как снять систему с роутера».
#
# ЗАЧЕМ ОТДЕЛЬНЫЙ ФАЙЛ. Логика удаления жила ТЕКСТОМ внутри enodia.py (action_uninstall) и по
# определению отставала от роутера: там нет ни слотов, ни awgs0 («доступ домой»), ни zapret/
# NFQUEUE, ни byedpi/xray/hev, ни второго uhttpd с panel-tls, ни цепочек PANEL_WAN/VPNSRV_*, ни
# /tmp/dnsmasq.d, ни 2FA — зато есть `killall amneziawg-go` (ровно тот баг, что вычищен из
# проекта: инстансов НЕСКОЛЬКО, killall уносит VPN-сервер и слот-выходы вместе с awg0) и
# `iptables -t mangle -F PREROUTING`, который сносит и СТОКОВЫЕ правила Xiaomi. Теперь удаление
# живёт РЯДОМ с тем, что удаляет, а панель и ПК-скрипт его ЗОВУТ.
#
# ТРИ УРОВНЯ (третий = второй + стирание файлов):
#   1. компонент      — packages.sh remove (карточка «Компоненты»), сюда не относится;
#   2. `deactivate`   — снять ВСЮ обвязку VPN: правила, демоны, cron, dnsmasq. ФАЙЛЫ И НАСТРОЙКИ
#                       НА МЕСТЕ, панель работает ⇒ можно вернуть всё обратно;
#   3. `purge`        — то же + панель + снос ВСЕХ ТРЁХ наших каталогов (код $ENODIA_DIR,
#                      настройки $ENODIA_STATE, бинари $ENODIA_BIN). Роутер становится стоковым.
# Бэкап настроек (`cgi-bin/backup ?secrets=0|1`) предлагает ВЫЗЫВАЮЩИЙ (панель/ПК) — здесь его
# нет намеренно: сохранять секреты «на всякий случай» без спроса нельзя.
#
# ПОРЯДОК ШАГОВ — не косметика. В `purge` он двухэтапный, с рубежом невозврата на остановке панели:
#   1) Обратимый этап (панель HTTP/HTTPS, её cron-строка, 05-dhcp-static, conf-dir и зона fw3 ЖИВЫ):
#      проба панели (читаемость /proc и снятие вторичных сирот) → фоновые задания → службы прошивки →
#      правила → доборка (keep PANEL_WAN) → демоны (без panel-tls) → NFQUEUE → ipset'ы → cron (keep
#      строки панели) → dnsmasq (keep 05-dhcp-static и conf-dir) → /etc/hosts → сверка VPN и границ
#      монтирования/накопителя. Отказ на любом шаге (включая отказ остановки панели) оставляет панель
#      на :8088 и :8443 живой, чтобы браузер прочитал FAIL, а cron панели и файлы — целыми для повтора.
#   2) Точка невозврата (только после подтверждённого снятия uhttpd панели и заглушки):
#      step_panel → wan-off/tls-off + доборка PANEL_WAN + panel-tls → снятие строки панели в cron →
#      снятие 05-dhcp-static и conf-dir → зона fw3 → копия настроек прошивки → сверка purge →
#      fwzone_reload → hotplug → повторный проход по фоновым заданиям → накопитель → RAM → rm -rf.
#   * правила раньше демонов: снятая несущая с живыми правилами = чёрная дыра (default в
#     table 1000 на мёртвый iface), а не «прямой режим»;
#   * cron панели держится до подтверждённого снятия uhttpd (во время живого `uninstall.sh purge`
#     пятиминутный `web-ui.sh start` сам отказывает по `panel_purge_active`), и снимается сразу за ним;
#   * `fwzone_reload` — строго ПОСЛЕ `step_verify`: `fw3 reload` смывает iptables и сделал бы сверку слепой.
#
# ПЕРЕЖИВАЕТ СМЕРТЬ СВОЕГО uhttpd И СОБСТВЕННОГО ФАЙЛА: `purge` копирует себя в /tmp и
# продолжает ОТТУДА (busybox sh дочитывает скрипт по ходу — снести файл из-под себя = оборвать
# удаление на середине). Панель зовёт нас через `start-stop-daemon -b`, так что смерть uhttpd
# нас не уносит, а отчёт мы пишем в ФАЙЛ (`$REPORT`) — показать его в панели будет уже некому.
#
# rm живёт ЗДЕСЬ (PS-guard на литерал rm). set -e НЕ используем — шаги best-effort: упавший шаг
# не должен оставить систему в полуснятом виде.

ENODIA_DIR=${ENODIA_DIR:-/data/usr/app/enodia}
ENODIA_BIN=${ENODIA_BIN:-/data/usr/app/enodia-bin}
# ЧЕТВЁРТЫЙ каталог — резидентный бутстрап: на него ссылаются ВСЕ cron-строки, и в режиме
# полной установки на накопитель он единственное, что от нас лежит на флеше роутера.
ENODIA_BOOT=${ENODIA_BOOT:-/data/usr/app/enodia-boot}
# Наши следы в /etc: hotplug-хук (вставка накопителя на ходу), init-скрипт раннего подъёма
# шифрованного DNS с его симлинком в rc.d и файл-проба «переживает ли /etc ребут».
# На BE7000 /etc — ramfs (всё исчезнет само), а на AX3600/BE3600 он ПЕРСИСТЕНТЕН ⇒ не снятые
# явно, они переживут удаление навсегда и будут звать пустой путь. Тот же класс, что
# `awg-custom.conf`, переживший ребрендинг.
HOTPLUG_HOOK=/etc/hotplug.d/block/99-enodia-usb
ETC_LEFTOVERS="/etc/init.d/enodia-early /etc/rc.d/S20enodia-early /etc/enodia-persist"
ENODIA_STATE=${ENODIA_STATE:-/data/usr/app/enodia-state}
SELF=/tmp/enodia-uninstall.sh              # копия для purge (см. выше)
if [ "$0" = "$SELF" ]; then
    UN_HERE=${ENODIA_UN_HERE:-$ENODIA_DIR}
else
    UN_HERE=$(dirname "$0")
fi
unset ENODIA_UN_HERE
UN_LOST_STORE=${ENODIA_LOST_STORE:-0}
unset ENODIA_LOST_STORE

un_source() {
    if [ -f "$UN_HERE/$1" ]; then . "$UN_HERE/$1"
    elif [ -f "$ENODIA_DIR/$1" ]; then . "$ENODIA_DIR/$1"; fi
}

# Сброс УЖЕ УСТАНОВЛЕННЫХ соединений — только через ct-lib.sh: на ядре 4.4 (AX3600/BE3600)
# утилиты conntrack в прошивке НЕТ ВООБЩЕ, и прежний `conntrack -F || true` был тихим no-op —
# правило стояло, а поток шёл по-старому через NSS/ECM. Шим = прежнее поведение (частичный
# apply-scripts не должен падать), полноценный сброс живёт в самой библиотеке.
un_source label-lib.sh                    # lbl_commit_out: a file replaced whole or not at all
command -v lbl_commit_out_as >/dev/null 2>&1 || { lbl_commit_out_as() { _lct=$1; _lcf=$2; shift 2; "$@" > "$_lct" && mv -f "$_lct" "$_lcf" && return 0; rm -f "$_lct"; return 1; }; lbl_commit_out() { _lcf=$1; shift; lbl_commit_out_as "$_lcf.$$.new" "$_lcf" "$@"; }; lbl_grep() { grep "$@" || [ "$?" -le 1 ]; }; lbl_without() { if [ -f "$1" ]; then lbl_grep -v -- "$2" "$1" || return 1; fi; [ -z "${3:-}" ] || printf '%s\n' "$3"; }; }   # write-blind: the shim of a missing library is the old line
# A standalone refresh can run with a pre-publisher library or none at all.
command -v lbl_publish >/dev/null 2>&1 || lbl_publish() {
    [ -f "$1" ] && [ ! -L "$1" ] && [ ! -d "$2" ] &&
        chmod "$3" "$1" && sync && mv -f "$1" "$2" && sync
}
un_source clock-lib.sh
un_source daemon-lib.sh
# Ожидание xtables-лока: ipt-lib.sh подменяет команду `iptables` и добавляет `-w`. Лок занят
# чужим кроном ⇒ без ожидания правило МОЛЧА не встаёт. Нет файла — прежний путь байт-в-байт.
un_source ipt-lib.sh
# Load the staged layout before ct-lib can look in a damaged installation.
_pbr_only=1; un_source ip-lib.sh; unset _pbr_only
un_source ct-lib.sh
# The standalone uninstaller also runs against older installations without this library verb.
command -v ipt_device_queue_specs >/dev/null 2>&1 || ipt_device_queue_specs() { sed -nr '/^-A POSTROUTING -s [0-9.]+(\/32)? -p (tcp|udp) (-m (tcp|udp) )?--dport 443 -m connbytes (--connbytes 1:8 --connbytes-mode packets --connbytes-dir original|--connbytes-dir original --connbytes-mode packets --connbytes 1:8) -m mark ! --mark 0x40000000(\/0x40000000)? -j NFQUEUE --queue-num 212( --queue-bypass)?$/p'; }
command -v ct_flush >/dev/null 2>&1 || ct_flush()      { conntrack -F >/dev/null 2>&1 || true; }
# «Жив ли держатель и тот ли это процесс» — единственный ответ у daemon-lib.sh (план спрашивает, идёт ли снятие). Шим —
# прежнее «жив» (частичный apply-scripts не должен ронять план).
un_source panel-job-lib.sh
# One lock around the crontab with its other writers (cron-lib.sh: six of them read-modify-write the file, and the later write
# dropped the earlier one's line); no library (a partial update) — no lock, as before.
un_source cron-lib.sh
command -v cron_hold >/dev/null 2>&1 || { cron_hold() { :; }; cron_drop() { :; }; }
command -v pid_runs >/dev/null 2>&1 || pid_runs() { [ -n "$1" ] && kill -0 "$1" 2>/dev/null; }
command -v pkg_install_alive >/dev/null 2>&1 || pkg_install_alive() { return 1; }
command -v uninstall_alive >/dev/null 2>&1 || uninstall_alive() {
    _ual=$(cat /tmp/enodia-uninstall.pid 2>/dev/null | tr -cd '0-9'); pid_runs "$_ual" 'uninstall\.sh (deactivate|purge)'; }
UN_PID=/tmp/enodia-uninstall.pid           # «идёт снятие» для установщика кода (daemon-lib.sh::uninstall_alive)
# ОТЧЁТ — НА НАШЕМ ТОМЕ И ВНЕ ВСЕГО, ЧТО СНОСИТ purge. Три условия разом:
#  * вне $ENODIA_DIR — purge стирает каталог вместе с логами;
#  * вне $ENODIA_DIR/.. (`/data/usr/app`) — его purge добивает `rmdir`, и файл внутри либо
#    погиб бы, либо помешал каталогу убраться («вернулся к стоку» стало бы неправдой);
#  * на НАШЕМ томе. Прежний `/data/…` — литерал, и на BE10000 (RC01) это ЧУЖОЙ стоковый cfg-том
#    (4.7 МБ, забит Xiaomi, свободно ~700 КБ): отчёт об удалении писался бы туда, где может не
#    оказаться места, ровно тогда, когда он единственный источник правды. `/data/usr` — корень
#    тома, на котором живёт весь наш код (на BE7000/AX3600 это тот же том, что `/data`).
# Префикс `enodia-` обязателен: namespace там общий со стоком (рядом лежит его `log/`).
REPORT=/data/usr/enodia-uninstall.log
STATE="$ENODIA_STATE/.uninstall.state"       # RUNNING|OK|FAIL — панель опрашивает, пока жива

# store-lib.sh — ЕСТЬ ЛИ внешний накопитель и где он: «полное удаление» уносит и хранилище на
# флешке — единственное, что удаление трогает ВНЕ роутера, и экран подтверждения обязан назвать его
# отдельной строкой. Шим (как у всех потребителей): старый роутер без библиотеки отвечает прежним
# путём байт-в-байт. `bin_path` отсюда ушёл вместе с проверкой «стоит ли zapret» ПО ФАКТУ БИНАРЯ:
# про десинк теперь отвечает его владелец (см. `zapret_live`).
un_source store-lib.sh
command -v store_ready >/dev/null 2>&1 || store_ready() { return 1; }
command -v store_root >/dev/null 2>&1 || store_root() { printf ''; }
if ! command -v mount_tree_clear >/dev/null 2>&1; then
    un_source mount-lib.sh
    if ! command -v mount_tree_clear >/dev/null 2>&1 && [ -f "$ENODIA_BOOT/mount-lib.sh" ]; then
        . "$ENODIA_BOOT/mount-lib.sh"
    fi
fi

log() { printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*" >> "$REPORT"; echo "$*"; }
# Итог — АТОМАРНО (рядом + `mv`): `>` сперва обрезает, и гард «удаление уже идёт» в CGI, попав в это окно, читал пусто и пускал
# второе снятие поверх первого (разбор у packages.sh::set_state; следит C105).
set_state() { [ -d "$ENODIA_DIR" ] && { echo "$1" > "$STATE.new" 2>/dev/null && mv -f "$STATE.new" "$STATE" 2>/dev/null; }; return 0; }
# Гард — `-f`, а НЕ `-x`, и запуск через `sh`: снятый бит выполнения (дрейф деплоя, ручная
# копия, распаковка чужим архиватором) означал бы ТИХИЙ пропуск teardown его владельца при
# бодром «Правила сняты» в отчёте. Для `purge` цена особенно велика: файлы мы сотрём, а
# правила и демоны останутся жить, и чинить их будет уже нечем — скриптов нет.
run() { [ -f "$ENODIA_DIR/$1" ] || return 0; _s="$1"; shift; sh "$ENODIA_DIR/$_s" "$@" >> "$REPORT" 2>&1; return 0; }

# --- ЧТО СНОСИМ: списки в ОДНОМ месте ------------------------------------------------
# Новая цепочка/сет/сниппет в проекте = ОДНО слово здесь (тот же приём, что у ZAPRET_SETS и
# BYPASS_SETS). Иначе забытый артефакт переживает удаление и всплывает как «роутер ведёт себя
# странно после того, как я всё снёс».
# Цепочки БЕЗ своего верба-teardown (у кого верб есть — зовём владельца, см. step_rules).
# PANEL_WAN/PANEL_WAN_DNAT здесь НЕТ намеренно: это цепочки ПАНЕЛИ, а не VPN — при деактивации
# панель остаётся жить вместе со входом снаружи; на полном удалении их снимает `web-ui.sh wan-off`.
CHAINS_MANGLE="VPN_EXCLUDE VPN_FORCE VPN_PORTS VPN_KEEP VPN_DEV ENODIA_ZAPRET ENODIA_DNS_EXIT"
# ENODIA_SCHED — access schedules (REJECT per MAC); its owner `access-sched.sh unwire` takes both families in step_rules, the
# word here is the IPv4 safety net for a missing owner (the IPv6 one is a line in step_rules).
CHAINS_FILTER="ENODIA_BLK ENODIA_GEOBLK ENODIA_SCHED ENODIA_SCHED_DNSIN VPNSRV_IN VPNSRV_FWD VPNSRV_WAN"
# nat: ENODIA_SCHED_DNS — the DNS of «limited» devices REDIRECTed to the schedules' filter (the same owner unwires it; this is
# the net for a missing one, both families, with the IPv6 INPUT fallback ENODIA_SCHED_IN6)
CHAINS_NAT="ENODIA_SCHED_DNS"
# Родители, из которых вызываются наши filter-цепочки: штатные INPUT/FORWARD + пустой хук fw3
# `input_wan_rule` (в него вешаются правила «снаружи» — панели и «доступа домой»).
CHAIN_PARENTS="INPUT FORWARD input_wan_rule"
# ipset'ы сносим ПО ПРЕФИКСУ: их имена генерятся (grp_vpn_s3, geo_vpn_s2, *_new от прерванного
# swap) и перечислить их поимённо = гарантированно отстать. Проверено на живом BE7000: чужие
# сеты там только `mwan3_*` (стоковый multi-wan) — наши префиксы с ними не пересекаются.
SET_PREFIXES="enodia_ iplist_ grp_ geo_ zapret_ blocklist_ xiaomi_"
# Демоны: матчим по /proc/*/cmdline с ПОЛНЫМ путём. НИКАКИХ killall: инстансов amneziawg-go
# несколько (awg0 · awgN слотов · awgs0 «доступа домой»).
# ПУТЕЙ ДВА, и это не паранойя: с внешним накопителем xray/hysteria/hev/byedpi/nfqws запускаются
# из `$BIN_DIR` (= <хранилище>/bin), и матч только по каталогу кода не находил их вовсе.
# Резидентно они лежат в `$ENODIA_BIN` — это ТРЕТИЙ путь, и он обязателен: каталог кода
# не содержит ни одного бинаря с тех пор, как состояние и бинари уехали из него. Штатно их
# гасят владельцы по пидфайлу (step_rules выше), но этот шаг — страховка «владелец не сработал»,
# а на `purge` она последняя: каталог с пидфайлами через несколько строк исчезнет, и убивать
# переживший демон будет уже нечем.
DAEMON_DIRS="$ENODIA_DIR $ENODIA_BIN"
[ "${BIN_DIR:-$ENODIA_BIN}" != "$ENODIA_BIN" ] && DAEMON_DIRS="$DAEMON_DIRS $BIN_DIR"
DAEMONS="amneziawg-go xray hysteria trusttunnel-client usque byedpi hev nfqws https-dns-proxy dot-proxy quic-dns-proxy dnsq dns-filter"
# panel-tls — инфраструктура ПАНЕЛИ, а не VPN. `deactivate` обещает «панель работает», а вход в
# неё мог идти по HTTPS: убив терминатор, мы рвём сессию человеку ровно в тот момент, когда он
# нажал кнопку, и вернёт его только cron `web-ui.sh start` (до 5 минут). На `purge` панель и так
# снимается, поэтому там он остаётся в списке — страховкой на случай, если web-ui.sh не отработал.
DAEMONS_PURGE="panel-tls"
# Интерфейсы: awg0/awgN/awgs0 (amneziawg) + xtun/xtunN (tun2socks). Свои таблицы — 1000 и 100N.
IFACES="awg0 awgs0 xtun"
for _un_id in 2 3 4 5 6 7 8 9 10 11 12 13; do
    IFACES="$IFACES awg$_un_id xtun$_un_id"
done
# Neither the table number nor a matching priority alone proves ownership.
un_policy_rows() {
    if [ -n "$PBR_LAYOUT" ] && command -v slot_map >/dev/null 2>&1 && command -v slot_rule_rows >/dev/null 2>&1; then
        slot_rules_show | slot_rule_rows all sweep roads
        return
    fi
    # Standalone fallback for a partial removal. Match the same priority, mark/mask and table tuples as slot_rule_rows.
    { ip -N rule show 2>/dev/null || ip rule show 2>/dev/null; } | awk '
    BEGIN {
        n=split("1 2 3 4 5 6 7 8 9 a b c d", marks, " ")
        for (i=1; i<=n; i++) byMark["0x" marks[i]]=i
    }
    NF==7 && $2=="from" && $3=="all" && ($6=="lookup" || $6=="table") {
        pref=$1+0
        tab=($7=="wan_2_dns" ? 1003 : $7)
        if ($1!=pref ":" || tab!~/^(1000|100[2-9]|101[0-3]|1103)$/) next
        if ($4=="to") {
            id=(pref>=82 && pref<=87 ? pref-80 : (pref>=72 && pref<=77 ? pref-64 : 0))
            if (id && (tab==1000+id || (id==3 && tab==1103)) && $5~/^[0-9.]+(\/32)?$/) print "d",pref,tab,$5
        }
        if ($4=="fwmark") {
            mark=$5; sub(/\/.*/, "", mark); id=byMark[mark]
            if (!id || (id==1 && !(pref==99 && tab==1000))) next
            own_pref=(id==1 ? 99 : (id<=7 ? 90+id : 98))
            if (pref!=own_pref && (pref<104 || pref>115)) next
            mask=substr($5,length(mark)+1)
            if (mask!="" && mask!="/0xf" && mask!="/0xffffffff" && mask!="/0x7") next
            if (id>=8 || tab>=1008 || (pref>=104 && pref<=109)) {
                own_tab=(tab==1000+id || (id==3 && tab==1103))
                if (mask!="/0xf" || (pref==own_pref && !own_tab)) next
            }
            print "raw",pref,tab,$5
        }
    }'
}
un_defaults() {
    [ -n "$PBR_LAYOUT" ] || return 0
    { ip -N route show table all 2>/dev/null || ip route show table all 2>/dev/null; } |   # not-wan: only our tunnel defaults
        awk -v layout="$PBR_LAYOUT" "$PBR_AWK"'
        $1=="default" && $2=="dev" && $4=="table" {
            id=byTab[$5]
            if ($5==1003 || $5=="wan_2_dns") id=3
            if ($5==1000) id=0
            if (id!="" && ($3=="awg" id || $3=="tt" id || $3==(id ? "xtun" id : "xtun"))) print $3,($5=="wan_2_dns" ? 1003 : $5)
        }'
}
# НАШИ `ip rule` ВНЕ таблиц выходов — их доборка по номеру таблицы не видит В ПРИНЦИПЕ: одно смотрит в
# table 200, второе вообще в СТОКОВУЮ main. Обе строки пережили полное удаление на живом AX3600
# (16.08.2026), при том что отчёт обещал «роутер вернулся к стоковому состоянию», а доборка
# насчитала «0 артефактов». Каждое правило — ДВЕ записи, потому что формы РАЗНЫЕ: `ip rule show`
# печатает «lookup», а `ip rule del` понимает «table … pref …».
#   1) гостевая ЦЕЛИКОМ в туннель — ставил вендоренный `awg_setup.sh` (оттуда уже убрано, но у
#      обновившихся роутеров живёт в RAM до ребута);
#   2) гостевая МИМО VPN — ставит `apply-bypass.sh` по флагу `.bypass-guest`, и владельца этого
#      правила удаление не звало НИКОГДА: чужих таблиц у него нет, чужих цепочек тоже.
# В шаблоне ОБЯЗАТЕЛЕН приоритет («^90:»): без него `grep` поймал бы любую чужую строку с той же
# подсетью, а `ip rule del … pref 90` её не снял бы — цикл вышел бы по `|| break`, но счётчик уже
# вырос, и вердикт вечно рапортовал бы «снято не всё» на роутере, где всё чисто.
GUEST_RULE_SHOW="^200:.*from 192.168.33.0/24 lookup 200"
GUEST_RULE_DEL="from 192.168.33.0/24 table 200 pref 200"
GUEST_BYPASS_SHOW="^90:.*from 192.168.33.0/24 lookup main"
GUEST_BYPASS_DEL="from 192.168.33.0/24 lookup main pref 90"
#   3) гостевой DNS мимо туннеля — тоже `awg_setup.sh`, и он ОСТАЁТСЯ в рабочем режиме (без него
#      запрос гостя к 192.168.33.1 уехал бы в туннель), но после удаления он такой же сирота.
#      Замерено на живом BE7000: все три строки стоят одновременно.
GUEST_DNS_SHOW="^100:.*from 192.168.33.0/24 to 192.168.33.1 dport 53 lookup main"
GUEST_DNS_DEL="from 192.168.33.0/24 to 192.168.33.1 dport 53 table main pref 100"
# Наше рантайм-состояние в /tmp (гибнет на ребуте, но «снёс и работаю дальше» — законный сценарий,
# а протухший штамп/лок переживает удаление и встречает ПЕРЕустановку). Список ЯВНЫЙ и по нашим
# префиксам: в /tmp рядом лежат стоковые `messages`, `luci-*`, `TunnelService.*`, `miqos*` —
# маска вроде `/tmp/*.log` унесла бы их (та же грабля, что у RAM_LOGS в clean.sh). Проверено
# по живому листингу BE7000 14.08.2026 и по ПОСТ-PURGE листингу AX3600 16.08.2026 (в `/tmp` из
# точечных файлов остался ровно один чужой — стоковый `.uci`): под эти маски не попадает НИ ОДНОГО
# чужого файла.
# КЭШИ ПРОБ — отдельным поводом дописать сюда, а не «ещё четыре файла». Прогон purge на AX3600
# показал, что список пропускал `.zapret-nfq-cap` (умеет ли ядро NFQUEUE), `.curl-cafile` (нужен ли
# `--cacert`), `.vpnsrv-ext` (внешний IPv4 «доступа домой») и `.cpu-stat` (снимок счётчиков ЦП).
# Это не мусор, а ЗАПОМНЕННЫЕ ОТВЕТЫ: пережив удаление, они встречают ПЕРЕустановку уже готовыми,
# и свежая система принимает их за свои, ничего не перемеряв. `.vpnsrv-ext` вдобавок хранит
# публичный адрес — единственный из четырёх, что несёт данные.
# Сюда же попадает `/tmp/enodia-uninstall.pid` — пидфайл ТЕКУЩЕГО прогона (пишут `spawn_bg` в cgi-bin/action
# и сам un_gate). Читают его панель и установщик кода (`uninstall_alive`: «идёт снятие» — не ставить); снять его
# на ходу безопасно: панели к этому моменту уже нет (step_ram идёт ПОСЛЕ step_panel), а установке ставить некуда —
# тот же шаг сносит пакет ПК в /tmp, а каталоги кода уже сняты. В `deactivate` шаг не работает вовсе.
# СПИСОК СВЕРЕН МАШИННО (01.09.2026) и с тех пор сторожится C61: она вытаскивает ВСЕ литералы
# `/tmp/...` из наших скриптов и CGI и требует, чтобы каждый попадал под маску. Первый же прогон
# нашёл 42 непокрытых имени — локи, пидфайлы и запомненные ответы, которые переживали `purge` и
# встречали ПЕРЕустановку готовыми (свежая система принимала их за свои и ничего не перемеряла).
# А 03.09.2026 список СХЛОПНУЛСЯ до двух масок — и это не упрощение, а следствие: с того дня
# КАЖДОЕ наше имя в /tmp несёт префикс (следит C74), так что перечислять семейства больше нечего.
# Исключение ровно одно и названо в C72 — четыре пути логов xray: они лежат ВНУТРИ
# пользовательских конфигов на /data, и переименование там было бы миграцией хранилища.
RAM_GLOBS="/tmp/enodia-* /tmp/.enodia-*
/tmp/xray.log* /tmp/xray-access.log /tmp/xray-s*.log* /tmp/xray-test.*.log"
# Метка НАШИХ строк в /etc/hosts (dns-lib.sh::seed_hosts_put). Третья копия ответа для server-host
# появилась позже этого файла, и снимать её обязаны МЫ: Go-демоны читают hosts ДО резолвера, то
# есть пережившая удаление строка прибивает домен к нашему старому адресу для ВСЕГО роутера.
# ПРЕЖНИЕ ИМЕНА в /tmp — отдельной переменной, а не строкой внутри RAM_GLOBS: внутри строки
# комментарий не поставить, а пометка обязательна (C54 иначе читает это как ЖИВОГО писателя
# под старым именем). Подбираем и забываем: сами мы таких имён больше не заводим.
RAM_GLOBS_LEGACY="/tmp/.awg-* /tmp/awg-uninstall.sh* /tmp/panel-token /tmp/hev*.yaml
/tmp/doh.log /tmp/notify.log /tmp/support.log /tmp/iplist-update.log /tmp/switch-vpn-setup.log
/tmp/notify-event.log /tmp/transport-awg-setup.log /tmp/panel-tls.log /tmp/xiaomi-bypass.log
/tmp/subs-update.log /tmp/byedpi.log /tmp/byedpi-fetch.log /tmp/byedpi-test-run.log
/tmp/hysteria.log /tmp/zapret-nfqws.log /tmp/hev.log /tmp/hev-s*.log
/tmp/.bin-manifest.* /tmp/.carrier-up.stamp /tmp/.cpu-stat /tmp/.curl-cafile /tmp/.dns-merge.*
/tmp/.doh-* /tmp/.grp-apply.* /tmp/.grp-pairs /tmp/.ip6t-wait /tmp/.ipt-wait /tmp/.lists-reg.*
/tmp/.set-snap* /tmp/.slots.lock /tmp/.support-* /tmp/.totp-* /tmp/.vpnsrv-* /tmp/.zapret-*
/tmp/.05-dhcp-static.conf.stage /tmp/awg0.seen /tmp/awgs0.conf /tmp/byedpi* /tmp/devwatch-stop.*
/tmp/doh.pid /tmp/geo /tmp/geo*.pid /tmp/gh-update.* /tmp/hev.pid /tmp/hev-s*.pid
/tmp/hysteria* /tmp/iplist.txt /tmp/iplist-restore.pid /tmp/lists /tmp/lists-*.pid
/tmp/notify-event.* /tmp/panel-pass.pid /tmp/panel-reboot.pid /tmp/panel-tls.*
/tmp/ping-active-dead /tmp/proto-install.* /tmp/subs-update* /tmp/support-tunnel.pid
/tmp/traffic-acct.lock /tmp/uhttpd-web.pid /tmp/uninstall.pid /tmp/xray.pid /tmp/xray-s*.pid
/tmp/xray-test.*.json /tmp/xray-test.*.out /tmp/xray-test.*.pid /tmp/zapret-*"   # legacy-name: имена до 29.08, до 02.09 и до 03.09.2026
# ТРИ ЭПОХИ, и все три придётся помнить: доребрендинговые `.awg-*`, логи без префикса (02.09.2026)
# и всё остальное без префикса — локи, пидфайлы, отметки, кэши (03.09.2026). Маска `/tmp/enodia-*`
# накрывает только НОВЫЕ имена, а снимают систему с роутера, который до сих пор работал СТАРЫМ
# кодом: там лежат ровно старые файлы. Переименование в общем namespace обязано переезжать и в
# маски снятия — на этом уже обжигались (`awg-custom.conf` пережил `purge`).
# ПЕРЕНОСОМ имён занимается ram-lib.sh (его зовут boot.sh, установщик и apply-scripts), но
# полагаться на него здесь нельзя: снимают и роутер, где перенос ещё не случился, и роутер,
# где часть файлов перенести было некуда (имя уже занято сегодняшним кодом).
HOSTS_TAG="# awg-seed"
# --- ЧЕГО `deactivate` НЕ ТРОГАЕТ (у `purge` этих исключений нет) -----------------------
# Обещание деактивации — «панель работает, включить обратно можно отсюда же», и состоит оно не
# из одного живого uhttpd. К обвязке VPN не относятся ТРИ вещи, и каждая уже стоила бы дорого:
#   * cron-строка ПАНЕЛИ — ЕДИНСТВЕННОЕ, чем панель поднимается после ребута (её pidfile в /tmp).
#     Сняв её, мы делаем обещание ложным ровно до первой перезагрузки, а вернуть панель будет уже
#     нечем, кроме ПК/SSH — то есть «включить обратно отсюда же» перестаёт существовать;
#   * цепочки PANEL_WAN/PANEL_WAN_DNAT — вход в панель СНАРУЖИ (тот же довод, что у panel-tls в
#     DAEMONS_PURGE): их сносила «доборка по факту», рвя сессию тому, кто ровно сейчас нажал кнопку;
#   * `05-dhcp-static.conf` — закрепление адресов за устройствами: это настройка ЛОКАЛКИ, а не VPN.
#     Её пропажа тиха и отложена: аренда доживает срок, потом устройство уезжает на другой адрес, а
#     правила ключуются по IPv4 (см. lease-lib.sh) — то есть уезжают на чужого.
CRON_PANEL="web-ui.sh"
# НАШИ CRON-СТРОКИ — ОДИН ОТВЕТ НА ВСЕХ ЧИТАТЕЛЕЙ (план, снятие, вердикт). Строка идёт ЧЕРЕЗ бутстрап
# (`$ENODIA_BOOT/boot.sh heal.sh`), прежняя форма — прямым путём в каталог кода. Сверка только по
# $ENODIA_DIR совпадала с бутстрапом СЛУЧАЙНО — префиксом (`…/enodia` ⊂ `…/enodia-boot`), а в раскладке
# «всё на накопителе» код лежит на флешке, и ни одна cron-строка его пути не несёт: план показывал
# «заданий 0» при шести строках, деактивация не снимала НИ ОДНОЙ (сторож через две минуты поднимал VPN
# обратно), а вердикт рапортовал «cron-строк не осталось» (замер BE7000 23.09.2026). `-F`: путь — не
# регулярка (точка в имени точки монтирования). Аргументы — ключи grep (`-c`, `-v`) и файл.
cron_ours() { grep -F -e "$ENODIA_BOOT/boot.sh" -e "$ENODIA_DIR/" "$@"; }
DNSMASQ_KEEP="05-dhcp-static.conf"
# Конфиг демона и каталог, на который указывает НАША строка `conf-dir` (её дописывают установщик и
# heal). Именами, а не литералами: ступень атомарной подмены обязана лежать В ТОМ ЖЕ каталоге, что и
# файл, и выводится отсюда же — иначе песочница подменила бы путь конфига, а времянка уехала бы в
# настоящий /etc машины разработчика.
DNSMASQ_CONF=/etc/dnsmasq.conf
DNSMASQ_DIR=/etc/dnsmasq.d
# СТРОКА ЦЕЛИКОМ, а не префикс `conf-dir=<каталог>`: оба наших писателя (install.sh и
# heal.sh) пишут РОВНО эту форму, и сверять по префиксу значило бы взять на себя право сносить
# ЧУЖУЮ строку про тот же каталог. Что стоковая прошивка про него знает, видно по её же init'у
# (`/etc/init.d/dnsmasq`: `mkdir -p /etc/dnsmasq.d/`) — то есть форма без суффикса вполне может
# оказаться не нашей, и тогда мы молча отключили бы чужой конфиг.
DNSMASQ_LINE="conf-dir=$DNSMASQ_DIR,*.conf"
# Шапка-комментарий, которой установщик подписывает эту строку (install.sh) — снимаем
# вместе с ней: иначе в «стоковом» конфиге остаётся подпись, что здесь кто-то был.
DNSMASQ_MARK="добавлено Enodia"
# ...и её ПРЕЖНЯЯ форма. До ребрендинга подпись звучала «добавлено awg-setup-be7000», и роутер,
# на который положили эти скрипты поверх старой установки, несёт в конфиге демона именно её.
# Ищем обе: подпись без строки conf-dir — это и есть «остаток, который никто уже не уберёт».
DNSMASQ_MARK_OLD="добавлено awg-setup-be7000"
# Снятые cron-строки ПОМНИМ: «включить обратно» (vpn-toggle.sh on) возвращает ровно их. Сочинять
# расписание заново нельзя — второй копии списка задач в проекте нет и быть не должно.
CRON_SAVE="$ENODIA_STATE/.cron-saved"
# Зона firewall в uci — НАШ СЛЕД В /etc/config, единственный за пределами dnsmasq. Заводит её
# вендоренный awg_setup.sh (`uci set firewall.awg=zone` + два forwarding с гостевой), а снятие о ней
# не знало вовсе. Итог тот же класс, что чинила строка conf-dir: `/etc/config` персистентен на ВСЕХ
# моделях (на AX3600 это ubifs), ребут не помогает, и fw3 после «полного удаления» продолжает
# разворачивать зону — 8 цепочек и 8 правил с пометкой `!fw3:` в nat/filter, при вердикте «следов
# не осталось» и `plan` с "rules":0 (правила-то не наши, их ставит firewall по нашей записи).
FW_ZONE=awg

# --- ШАГИ ------------------------------------------------------------------------------

# 1. Правила. Каждый владелец снимает СВОЁ (второй копии teardown быть не должно): плагин
#    транспорта — несущую, slots.sh — слот-правила, zapret.sh — NFQUEUE, vpn-server.sh — «доступ
#    домой», mark-core.sh unwire — маркировку и гарды. Здесь остаются лишь цепочки, у которых
#    своего верба нет.
step_rules() {
    log "Снимаю правила…"
    run support.sh down                                   # удалённый доступ («режим поддержки»)
    for _id in 2 3 4 5 6 7 8 9 10 11 12 13; do
        run transport.sh slot-down "$_id"
        run slots.sh unwire "$_id"
    done
    run vpn-server.sh down                                # awgs0 + VPNSRV_* + правила пиров
    run access-sched.sh unwire                            # access schedules: REJECT per MAC, both families
    if command -v ip6tables >/dev/null 2>&1; then         # …and the IPv6 net for a missing owner (CHAINS_FILTER is IPv4)
        while ip6tables -D FORWARD -j ENODIA_SCHED 2>/dev/null; do :; done
        ip6tables -F ENODIA_SCHED 2>/dev/null; ip6tables -X ENODIA_SCHED 2>/dev/null
        while ip6tables -D INPUT -j ENODIA_SCHED_IN6 2>/dev/null; do :; done
        ip6tables -F ENODIA_SCHED_IN6 2>/dev/null; ip6tables -X ENODIA_SCHED_IN6 2>/dev/null
        while ip6tables -D INPUT -j ENODIA_SCHED_DNSIN 2>/dev/null; do :; done
        ip6tables -F ENODIA_SCHED_DNSIN 2>/dev/null; ip6tables -X ENODIA_SCHED_DNSIN 2>/dev/null
    fi
    for _f in iptables ip6tables; do
        command -v "$_f" >/dev/null 2>&1 || continue
        for _c in $CHAINS_NAT; do
            while "$_f" -t nat -D PREROUTING -j "$_c" 2>/dev/null; do :; done
            "$_f" -t nat -F "$_c" 2>/dev/null; "$_f" -t nat -X "$_c" 2>/dev/null
        done
    done
    run zapret.sh src-clear                               # NFQUEUE устройств «целиком в десинк» (по источнику)
    run zapret.sh down                                    # nfqws + NFQUEUE + dnsmasq-сниппет
    _t=$(cat "$ENODIA_STATE/.transport" 2>/dev/null | tr -d ' \r\n')
    [ -n "$_t" ] && run transport.sh down "$_t"           # несущая: default/FORWARD/MASQ/DNS
    [ ! -f "$ENODIA_DIR/dns-fwd.sh" ] || run dns-fwd.sh stop
    run mark-core.sh unwire                               # маркировка, гарды, ip rule
    run road.sh unwire                                    # дороги к серверам (pref 82..87; доборка ниже ловит их и по таблице)
    for _c in $CHAINS_MANGLE; do
        while iptables -t mangle -D PREROUTING -j "$_c" 2>/dev/null; do :; done
        while iptables -t mangle -D OUTPUT -j "$_c" 2>/dev/null; do :; done
        iptables -t mangle -F "$_c" 2>/dev/null; iptables -t mangle -X "$_c" 2>/dev/null
    done
    for _c in $CHAINS_FILTER; do
        for _par in $CHAIN_PARENTS; do
            while iptables -D "$_par" -j "$_c" 2>/dev/null; do :; done
        done
        iptables -F "$_c" 2>/dev/null; iptables -X "$_c" 2>/dev/null
    done
    un_defaults | while read -r _ud_dev _ud_table; do
        ip route del default dev "$_ud_dev" table "$_ud_table" 2>/dev/null
    done
    # Qualcomm NSS/ECM держит УЖЕ установленные соединения по старому пути — без сброса
    # conntrack клиенты продолжат ходить «через VPN», которого больше нет (грабля проекта №1).
    ct_flush
    log "Правила сняты (цепочки, марки, ip rule, маршруты VPN, conntrack сброшен)."
}

# 1b. ДОБОРКА ПО ФАКТУ — то, что владельцы не сняли. ЗАЧЕМ ОТДЕЛЬНЫМ ШАГОМ: шаг 1 зовёт ВЛАДЕЛЬЦЕВ
#     (`mark-core.sh unwire`, `transport.sh down`, `slots.sh unwire`), а `run` молча пропускает
#     ОТСУТСТВУЮЩИЙ файл. На РАННИХ версиях половины этих скриптов нет вовсе (маркировку ставил
#     легаси-генератор split-route.sh, слотов и zapret не существовало), и снос отрабатывал
#     «успешно», оставляя `ip rule` в table 1000 и MARK-правила в mangle: после «полного удаления»
#     трафик продолжал уходить в мёртвый туннель, а чинить было уже нечем — файлы стёрты.
#     Поэтому здесь мы не спрашиваем, КТО это поставил, а смотрим на СОСТОЯНИЕ ядра.
#     Критерий «наше» — ТОЛЬКО собственные имена: ipset'ы по префиксам, интерфейсы awg*/xtun*,
#     переходы в наши цепочки. По МАРКЕ (`--set-xmark 0x1`) не судим НИКОГДА: стоковый mipctld
#     метит пакеты тоже, и «снести все правила с маркой» унесло бы кусок фаервола Xiaomi.
#     Один и тот же критерий обслуживает и подсчёт для экрана подтверждения, и сам снос — иначе
#     план и результат разъехались бы первой же правкой.
# `-w 5` у КАЖДОГО вызова — не украшение: доборка бежит ДО снятия cron, то есть параллельно с
# тиком heal/сторожа, и занятый xtables-лок означал бы пустой `-S` ⇒ «артефактов ноль». А ноль
# здесь читают двое: экран подтверждения и ВЕРДИКТ снятия (step_verify) — оба сказали бы «чисто»
# ровно там, где проверить не вышло. Рядом, в проверке цепочек, этот же урок уже учтён.
sweep_chain() {      # $1=таблица $2=цепочка $3=ERE «наше» $4=count|del ; копит в $_n
    # Индекс правила = его номер СРЕДИ строк `-A` этой цепочки. Так удаление квотинг-безопасно:
    # спека может нести `--comment "…"` с пробелами, и `iptables -D $spec` разъехался бы по словам.
    # Удаляем СВЕРХУ ВНИЗ (sort -nr): удаление сдвигает номера идущих ниже.
    _sc_rules=$(iptables -t "$1" -S "$2" 2>/dev/null) || return 1
    for _sc in $(printf '%s\n' "$_sc_rules" | grep '^-A' | grep -nE "$3" | cut -d: -f1 | sort -nr); do
        _n=$((_n+1))
        [ "$4" = del ] && iptables -t "$1" -D "$2" "$_sc" 2>/dev/null
    done
    # Legacy and partial device rules have no set or chain of ours. Match the
    # source, anti-loop mark and exact queue, and delete by spec: a concurrent
    # insertion must never shift a foreign queue into the selected position.
    if [ "$1 $2" = 'mangle POSTROUTING' ]; then
        while IFS= read -r _spec; do
            [ -n "$_spec" ] || continue
            _n=$((_n+1))
            if [ "$4" = del ]; then
                (set -f; iptables -t mangle -D ${_spec#-A }) || return 1
            fi
        done <<EOF
$(printf '%s\n' "$_sc_rules" | ipt_device_queue_specs)
EOF
    fi
    return 0
}

# Снятие ОДНОГО `ip rule` по ТОЧНОМУ селектору. $1 = count|del · $2 = строка, как её печатает
# `ip rule show` · дальше — аргументы для `ip rule del`. Цикл: дубли реальны (прерванный прогон
# ставит правило второй раз), потолок 20 — страховка от вечного цикла, если `del` не понял селектор.
# Режим передаём АРГУМЕНТОМ, а не читаем `$1` вызывающего: у функции свои позиционные параметры, и
# «унаследовать» их нельзя — та же мина, что уже подрывали на `_id` в srv_rules. Счётчик `$_n`
# общий с sweep_run СОЗНАТЕЛЬНО (в busybox sh нет `local`): доборка обязана отчитаться одним числом.
rule_drop() {
    _rm="$1"; _rp="$2"; shift 2
    _ri=0
    while [ "$_ri" -lt 20 ] && ip rule show 2>/dev/null | grep -qE "$_rp"; do
        _ri=$((_ri+1)); _n=$((_n+1))
        [ "$_rm" = del ] || break        # в режиме подсчёта хватает одного факта
        ip rule del "$@" 2>/dev/null || break
    done
    return 0
}

sweep_run() {        # $1 = count|del ; $2 = keep → цепочки ПАНЕЛИ не наши (deactivate, см. CRON_PANEL)
    _n=0; _sw_err=0
    _sp=$(echo $SET_PREFIXES | sed 's/  */|/g')
    _if=$(echo $IFACES | sed 's/  */|/g')
    # Критерий «наше» и область совпадения — ОДНА строка на подсчёт и на снос: разъедься они, и
    # план обещал бы одно, а снятие делало другое. PANEL_WAN* здесь ровно потому же, почему его
    # нет в CHAINS_FILTER, — а раз доборка судит по СОСТОЯНИЮ ядра, исключение обязано быть и у неё.
    _jump="AWG|VPN_|VPNSRV"
    [ "$2" = keep ] || _jump="$_jump|PANEL_WAN"
    # …and the guests' DNS DNAT of awg_setup.sh (guest_dns: to the router's dnsmasq, or the old form — to the tunnel's resolver): no
    # set, interface or chain of ours to know it by, and it outlived the removal (review s.152 r1 B-L2). Only a DNAT from the guest
    # subnet to port 53 matches — nothing of the stock's own.
    # The conntrack save and temporary GitHub fetch rules carry exact ownership comments.
    _uc='enodia-(ctmark|byedpi-fetch|xray-guard|xray-reply|dns-fwd)'
    _our="match-set ($_sp)|-[io] ($_if)|-j ($_jump)|^-A PREROUTING -s 192\\.168\\.33\\.0/24 .*--dport 53 -j DNAT |--comment ($_uc|\"$_uc\")( |\$)"
    # Цепочки-родители перечислены явно: `-S` без имени отдаёт и наши собственные цепочки, а их
    # содержимое снимается вместе с ними ниже — считать его дважды значит соврать в плане.
    for _pr in "mangle PREROUTING" "mangle OUTPUT" "mangle POSTROUTING" "nat PREROUTING" \
               "nat POSTROUTING" "filter INPUT" "filter FORWARD" "filter OUTPUT"; do
        sweep_chain "${_pr% *}" "${_pr#* }" "$_our" "$1" || _sw_err=1
    done
    # Цепочки НЕ из списков выше — наследие ранних версий (имена менялись). Переходы в них уже
    # сняты циклом выше, поэтому `-X` берёт их без «chain is not empty / in use».
    for _tb in mangle nat filter; do
        for _ch in $(iptables -t "$_tb" -S 2>/dev/null | awk '/^-N/{print $2}'); do
            if [ "$2" = keep ]; then case "$_ch" in PANEL_WAN*) continue ;; esac; fi
            case "$_ch" in
                AWG*|VPN_*|VPNSRV_*|PANEL_WAN*)
                    _n=$((_n+1))
                    if [ "$1" = del ]; then
                        iptables -t "$_tb" -F "$_ch" 2>/dev/null
                        iptables -t "$_tb" -X "$_ch" 2>/dev/null
                    fi ;;
            esac
        done
    done
    _un_rows=$(un_policy_rows)
    while read -r _un_id _un_pref _un_table _un_arg; do
        [ -n "$_un_arg" ] || continue
        _n=$((_n+1))
        [ "$1" = del ] || continue
        if [ "$_un_id" = d ]; then
            ip rule del to "$_un_arg" table "$_un_table" pref "$_un_pref" 2>/dev/null
        elif [ "$_un_id" = raw ]; then
            ip rule del fwmark "$_un_arg" table "$_un_table" pref "$_un_pref" 2>/dev/null
        elif slot_map "$_un_id"; then
            ip rule del fwmark "$SM_MARK$_un_arg" table "$_un_table" pref "$_un_pref" 2>/dev/null
        fi
    done <<EOF
$_un_rows
EOF
    # ГОСТЕВЫЕ ПРАВИЛА (см. $GUEST_*_SHOW выше) — по номеру таблицы их не поймать, поэтому снимаем
    # ТОЧНЫМ селектором. Слепое `ip rule del table 200` (и тем более `table main`!) унесло бы чужую
    # строку, появись такая в прошивке: в стоке AX3600 ни 200, ни 192.168.33.0/24 не упоминаются —
    # проверено грепом по /etc, но полагаться на это у соседних моделей нельзя.
    # Outside TABLES. An interrupted update may have lost mark-core itself.
    if ip rule show 2>/dev/null | grep -qE '^11[67]:[[:space:]]+from all fwmark (0x[1234567](/(0x7|0xf|0xffffffff))?|0x[89a-d]/0xf) '; then
        for _km in 1 2 3 4 5 6 7 8 9 a b c d; do
            for _suffix in /0xffffffff /0x7 /0xf; do
                # High marks have never had an exact or three-bit selector.
                case "$_km" in [89a-d]) [ "$_suffix" = /0xf ] || continue ;; esac
                _show=$_suffix
                [ "$_suffix" != /0xffffffff ] || _show='(/0xffffffff)?'
                rule_drop "$1" "^117:[[:space:]]*from all fwmark 0x$_km$_show (unreachable|7)[[:space:]]*$" fwmark "0x$_km$_suffix" unreachable pref 117
                rule_drop "$1" "^116:[[:space:]]*from all fwmark 0x$_km$_show iif lo (lookup|table) (main|254)[[:space:]]*$" fwmark "0x$_km$_suffix" iif lo lookup main pref 116
            done
        done
    fi
    rule_drop "$1" "$GUEST_RULE_SHOW"   $GUEST_RULE_DEL
    rule_drop "$1" "$GUEST_BYPASS_SHOW" $GUEST_BYPASS_DEL
    rule_drop "$1" "$GUEST_DNS_SHOW"    $GUEST_DNS_DEL
    echo "$_n"
    return "$_sw_err"
}

step_sweep() {       # $1 = keep → цепочки панели оставляем (deactivate)
    _sw=$(sweep_run del "$1"); _sw_rc=$?
    ct_flush      # сняли правила — вердикт в conntrack протух (грабля №1)
    if [ "$_sw_rc" != 0 ]; then
        log "Доборка не завершена: не удалось прочитать или снять правила. Проверяю, что осталось."
        return 1
    fi
    log "Доборка по факту: снято артефактов $_sw (правила, цепочки, ip rule — независимо от того, кто их ставил)."
}

# 4a'. СИД В /etc/hosts — ОТДЕЛЬНЫМ шагом, а не внутри RAM-следа ниже, и это не косметика.
#      RAM-след в purge идёт ПОСЛЕДНИМ (пидфайл панели лежит в /tmp и нужен живым до `web-ui.sh
#      stop`), а вердикт спрашивает про hosts РАНЬШЕ — и полное удаление на роутере, где сервер
#      задан ИМЕНЕМ, ВСЕГДА кончалось ложным «часть обвязки пережила снятие — ПЕРЕЗАГРУЗИ роутер»
#      и кодом 1, который читают и панель, и программа на ПК (поймано песочницей 16.08.2026).
#      Сама строка опаснее прочего RAM-следа: Go-демоны читают hosts ДО резолвера, то есть она
#      прибивает домен к нашему СТАРОМУ адресу для всего роутера — и снять её, кроме нас, некому.
step_hosts() {
    grep -qF "$HOSTS_TAG" /etc/hosts 2>/dev/null || return 0
    # Whole or not at all (label-lib.sh): grep exits 0 when its write fails, and a stump would replace the router's hosts.
    if lbl_commit_out_as /etc/hosts.enodiatmp /etc/hosts lbl_grep -vF "$HOSTS_TAG" /etc/hosts 2>/dev/null; then
        log "/etc/hosts: строки сида server-host сняты."
    else log "/etc/hosts: строки сида server-host снять не удалось (файл не переписался)."; fi
}

# What this boot saw of a carrier. Deactivation takes it down on purpose, so these marks no longer describe
# anything: left behind, the watchdog read the not-yet-raised awg0 after a restore as «it fell» and said so.
# The watchdog writes them; this is the one place that forgets them (purge removes all of /tmp/enodia-* anyway).
step_carrier_marks() {
    rm -f /tmp/enodia-awg0.seen /tmp/enodia-awg0.firstup /tmp/enodia-carrier-*.seen /tmp/enodia-carrier-*.tries \
        /tmp/enodia-watchdog.state /tmp/enodia-watchdog.xstate
}

# 4b. RAM-СЛЕД. `/tmp` гибнет на ребуте, но «снёс и работаю дальше» — законный сценарий, а
#     пережившие удаление штамп/лок встречают ПЕРЕустановку: heal увидит свой бутовый лок и
#     пропустит первый прогон, склейка dnsmasq — штамп «пары не менялись» и пропустит сборку.
step_nfq_platform() {
    if [ -f "$ENODIA_DIR/speed-cap.sh" ] && ! sh "$ENODIA_DIR/speed-cap.sh" teardown >> "$REPORT" 2>&1; then
        set_state FAIL
        log "Не удалось снять ограничение скорости. Проверьте очереди и повторите."
        return 1
    fi
    # Finalize after consumers and daemons stopped, before deleting a live mount's source.
    [ -f "$ENODIA_DIR/nfq-platform.sh" ] || return 0
    _unp=release; [ "$1" != full ] || _unp=remove
    if ! sh "$ENODIA_DIR/nfq-platform.sh" "$_unp" >> "$REPORT" 2>&1; then
        set_state FAIL
        log "Не сняты ресурсы NFQUEUE — файлы и панель оставлены. Устраните причину и повторите."
        return 1
    fi
}
step_ram() {         # $1 = full → вместе с логами и снимками (только purge)
    [ "$1" = full ] || return 0
    if command -v pj_vpn_clear >/dev/null 2>&1; then pj_vpn_clear; fi
    # Логи спрашиваем у ВЛАДЕЛЬЦА списка (clean.sh ramlogs-list) — второй копии реестра не
    # заводим. Нет файла (старая установка) — не беда: маски ниже перекрывают то же самое.
    if [ -f "$ENODIA_DIR/clean.sh" ]; then
        for _rl in $(sh "$ENODIA_DIR/clean.sh" ramlogs-list 2>/dev/null); do rm -f "$_rl" 2>/dev/null; done
    fi
    _rn=0
    for _rg in $RAM_GLOBS $RAM_GLOBS_LEGACY; do
        for _rf in $_rg; do
            [ -e "$_rf" ] || continue
            # Receipts are cleared under the fence above. Its lock inode stays stable.
            case "$_rf" in "${PJ_ROOT:-}"|"${PJ_FENCE:-}") continue ;; esac
            [ "$_rf" = "$SELF" ] && continue     # мы ИЗ него сейчас и читаемся (busybox дочитывает по ходу)
            case "$UN_HERE/" in "$_rf/"*) continue ;; esac   # The PC owns the package workspace and removes it after this command.
            if [ "$_rf" = "${IMG_ROOT:-/tmp/enodia-img}" ] && grep -q " ${_rf}/" "${ENODIA_MOUNTS:-${MOUNTS:-/proc/mounts}}" 2>/dev/null; then continue; fi
            rm -rf "$_rf" 2>/dev/null; _rn=$((_rn+1))
        done
    done
    log "RAM: удалено объектов в /tmp $_rn (локи, штампы, снимки наборов, логи)."
}

# «Кто из наших ещё жив» — ОДИН матчер на ТРИ места (TERM, добивание KILL, проверка результата).
# Печатает PID'ы по одному в строке. Копий цикла быть не должно: список демонов и путей уже
# менялся дважды (BIN_DIR внешнего накопителя, panel-tls на purge), и третья копия разъехалась бы
# первой — а цена расхождения тут «демон пережил удаление, а отчёт бодро отрапортовал».
# Имена переменных СВОИ (`_dp/_db/_pp`): в busybox sh нет `local`, а зовут нас из циклов,
# которые крутят собственные `_d`/`_b`/`_p` (грабля проекта — та же, что была в srv_rules).
# ОДИН проход по /proc: cmdline процесса читается ОДИН раз, сверка со всеми каталогами и демонами — в самом шелле. Прежде `tr`
# форкался на каждую пару «каталог × демон» для каждого процесса — 18 форков на процесс, а снятие зовёт функцию до 12 раз: на
# роутере с полутора сотнями процессов это десятки тысяч форков, стенд под общей нагрузкой шёл 400 с вместо 46 (замер 24.09.2026).
# Критерий прежний — полный путь бинаря и пробел за ним; pid печатается один раз, даже если совпало несколько пар.
img_holders_pids() {   # live processes holding a mounted or detached squashfs-xz image
    command -v img_procs_from_ls >/dev/null 2>&1 || return 0
    _ihp_p=${UN_PROC:-/proc}
    ls -l "$_ihp_p"/[0-9]*/exe 2>/dev/null | img_procs_from_ls "$_ihp_p" |
        awk -v mode="${1:-}" 'mode=="" || (mode=="masque" && $2=="usque") || (mode=="other" && $2!="usque") {print $1}'
}
daemons_pids() {      # $1 = дополнительные демоны (только purge, см. DAEMONS_PURGE)
    # Only the plugin may kill a MASQUE process. Its paths are also checked when verifying.
    _un_names="$DAEMONS $1" _un_img=other
    if [ "$2" = masque ]; then _un_names=usque _un_img=masque; fi
    _un_ihp=" $(img_holders_pids "$_un_img" | tr '\n' ' ') "
    for _pp in /proc/[0-9]*; do
        [ -r "$_pp/cmdline" ] || continue
        _cl="$(tr '\0' ' ' 2>/dev/null < "$_pp/cmdline") "
        _dh=0
        for _dp in $DAEMON_DIRS; do
            for _db in $_un_names; do
                [ "$_db:${2:-}" != usque: ] || continue
                case "$_cl" in *"$_dp/$_db "*) _dh=1 ;; esac
            done
        done
        if [ "$_dh" = 0 ]; then
            _dir_img=${IMG_ROOT:-/tmp/enodia-img}
            for _db in $_un_names; do
                [ "$_db:${2:-}" != usque: ] || continue
                case "$_cl" in *"$_dir_img/$_db/$_db "*) _dh=1 ;; esac
            done
        fi
        _dpid="${_pp#/proc/}"
        if [ "$_dh" = 0 ]; then
            case "$_un_ihp" in *" $_dpid "*) _dh=1 ;; esac
        fi
        [ "$_dh" = 1 ] && echo "$_dpid"
    done
    return 0
}

# 1b. НАШИ ФОНОВЫЕ ЗАДАНИЯ — и это НЕ демоны. Демоны ниже — БИНАРИ (awg/xray/hev/nfqws…), а
#     параллельно у нас живут фоновые прогоны `sh`: докачка списков после импорта, гео-сборка,
#     iplist, прогрев доменов. Их запускают панель и импорт, и работают они МИНУТАМИ — то есть
#     легко переживают всё удаление целиком.
#     Замерено на AX3600 16.08.2026: удаление кончилось в 13:38:17 с вердиктом «не осталось», а в
#     13:38:19 доживавшая задача создала ЗАНОВО четыре пустых `geo_*`-набора и два пустых сниппета
#     в ЖИВОМ /tmp/dnsmasq.d. Скрипт к тому времени был стёрт, но busybox дочитывает его из
#     ОТКРЫТОГО ИНОДА, реестра гео уже не нашёл — и добросовестно выложил пустой результат.
#     Судим по ФАКТУ (cmdline ведёт в $ENODIA_DIR и это `.sh`), а НЕ по списку пидфайлов: их семь штук
#     в четырёх скриптах, и следующий забудут дописать — тот же приём, что у ram-usage.sh.
#     Себя и ВСЕХ предков не трогаем: `deactivate` бежит из $ENODIA_DIR и попал бы под свой же критерий. «Себя» — по
#     /proc/self, не по `$$`: снятие идёт в подоболочке (pj_vpn_teardown), её pid другой, а командная строка та же — до
#     24.12.2026 шаг убивал сам себя, правила оставались, состояние навсегда висело RUNNING (1.7.0 тоже, замер на AX3600).
#     Шаг стоит ПЕРВЫМ, до снятия правил: задача, убитая позже, успела бы их переиграть.
step_jobs() {
    if [ -f "$ENODIA_DIR/dns-scan.sh" ]; then
        sh "$ENODIA_DIR/dns-scan.sh" teardown || return 1
    fi
    _n=0
    read -r _jp _jrest < /proc/self/stat || return 1
    _jkin=" $$ $PPID $_jp "      # a library older than proc_ancestors: at least ourselves
    if command -v proc_ancestors >/dev/null 2>&1; then proc_ancestors || return 1; _jkin="$_jkin$_pan"; fi
    for _pp in /proc/[0-9]*; do
        _jp=${_pp#/proc/}
        case "$_jkin" in *" $_jp "*) continue ;; esac
        [ -r "$_pp/cmdline" ] || continue
        case "$(tr '\0' ' ' 2>/dev/null < "$_pp/cmdline")" in
            *"$ENODIA_DIR/"*.sh*) kill "$_jp" 2>/dev/null; _n=$((_n+1)) ;;
        esac
    done
    [ "$_n" = 0 ] || sleep 1        # шанс завершиться штатно и отпустить локи
    log "Фоновых заданий остановлено: $_n."
    # Both drains run before file removal. The panel can start another probe between them.
    if [ -f "$ENODIA_DIR/transport-awg.sh" ]; then
        sh "$ENODIA_DIR/transport-awg.sh" try-reap purge &&
            sh "$ENODIA_DIR/transport-awg.sh" try-reap verify ||
            { log "Не удалось снять пробу AmneziaWG. Повторите удаление."; return 1; }
    fi
}

# 2. Демоны. TERM всем нашим, затем добиваем KILL и убираем интерфейсы: TUN переживает смерть
#    демона, а осиротевший xtun/awg0 с default в table 1000 блэкхолит трафик.
step_daemons() {      # $1 = дополнительные демоны (только purge, см. DAEMONS_PURGE)
    log "Гашу демоны…"
    # Only the plugin has the generation and exact argv of our usque child.
    if [ -f "$ENODIA_DIR/transport-masque.sh" ]; then
        run transport-masque.sh down
        for _mq_id in $(sh "$ENODIA_DIR/transport-masque.sh" owned-slots); do
            run transport-masque.sh slot-down "$_mq_id"
        done
    fi
    # TrustTunnel owns its staging child even before a persistent link exists.
    if [ -f "$ENODIA_DIR/transport-trusttunnel.sh" ]; then
        for _tt_un in 0 2 3 4 5 6 7 8 9 10 11 12 13; do
            sh "$ENODIA_DIR/transport-trusttunnel.sh" owned "${_tt_un#0}" || continue
            if [ "$_tt_un" = 0 ]; then run transport-trusttunnel.sh down
            else run transport-trusttunnel.sh slot-down "$_tt_un"; fi
        done
    fi
    _extra="$1"
    _n=0
    for _pid in $(daemons_pids "$_extra"); do kill "$_pid" 2>/dev/null; _n=$((_n+1)); done
    # Секунда на штатное завершение: TERM у наших демонов не декоративен (hev снимает свой tun,
    # amneziawg-go убирает UAPI-сокет). Без паузы цикл ниже добивал KILL-ом через миллисекунды,
    # то есть -9 доставался ВСЕМ и всегда, а осиротевшие сокеты приходилось чистить руками.
    # Никого не гасили — ждать некого (как у step_jobs).
    [ "$_n" = 0 ] || sleep 1
    _i=0
    while [ "$_i" -lt 10 ]; do
        _left=$(daemons_pids "$_extra")
        [ -n "$_left" ] || break
        for _pid in $_left; do kill -9 "$_pid" 2>/dev/null; done
        _i=$((_i+1))
    done
    for _if in $IFACES; do ip link del "$_if" 2>/dev/null; done
    rm -rf /var/run/amneziawg /var/run/wireguard 2>/dev/null   # stale UAPI-сокеты
    log "Демонов остановлено: $_n; интерфейсы сняты."
}

# 2b. Образы squashfs-xz (/tmp/enodia-img/*): размонтируем ПОСЛЕ демонов и ДО удаления файлов.
step_img_unmount() {
    _siu_root=${IMG_ROOT:-/tmp/enodia-img}
    _siu_mf=${ENODIA_MOUNTS:-${MOUNTS:-/proc/mounts}}
    _siu_had=0
    grep -q " ${_siu_root}/" "$_siu_mf" 2>/dev/null && _siu_had=1
    if command -v img_unmount_all >/dev/null 2>&1; then
        img_unmount_all >/dev/null 2>&1 || :
    elif [ -r "$_siu_mf" ]; then
        for _siu_mp in $(awk -v p="${_siu_root}/" 'substr($2, 1, length(p)) == p { print $2 }' "$_siu_mf" 2>/dev/null); do
            umount "$_siu_mp" 2>/dev/null || umount -l "$_siu_mp" 2>/dev/null || :
            rmdir "$_siu_mp" 2>/dev/null || :
        done
        rmdir "$_siu_root" 2>/dev/null || :
    fi
    [ "$_siu_had" = 0 ] || log "Образы бинарей размонтированы ($_siu_root)."
    return 0
}

# 3. Cron. Наши строки узнаются по ПУТИ (`cron_ours`: бутстрап или каталог кода) — перечислять скрипты
#    поимённо нельзя (список менялся при каждой новой фиче: heal, watchdog, traffic-acct, web-ui,
#    iplist-update, subs-update…, и старый uninstall уже отставал на три штуки).
cron_saved_text() { cron_ours "$1" 2>/dev/null | grep -vF "$CRON_PANEL"; }   # our lines but the panel's — what `keep` remembers
step_cron() {        # $1 = keep → строку панели оставляем, снятое помним (deactivate)
    _ct=/etc/crontabs/root
    _kept=""
    [ -f "$_ct" ] || return 0
    cron_hold "$_ct" || return 1   # held through `tasks.sh apply` below: the child passes by ENODIA_CRON_HOLDER, a third writer waits
    _was=$(cron_ours -c "$_ct" 2>/dev/null); [ -n "$_was" ] || _was=0
    # `&& mv` тут был ловушкой: busybox `grep -v`, не напечатав НИ ОДНОЙ строки, возвращает 1 —
    # а это ровно случай «в кроне только наши строки» (файл заводит наш же установщик через
    # `touch`, стоковых записей может не быть вовсе). Тогда `mv` не выполнялся, cron оставался
    # цел, отчёт рапортовал «снято строк N», и через минуту heal.sh переигрывал ВСЁ, что мы
    # только что сняли, — то есть деактивация не работала совсем. Судим по ФАКТУ: черновик
    # создан ⇒ выкладываем (пустой файл — законный результат).
    # ЧЕРНОВИК ПИШЕТ `cat`: grep и awk при неудачной записи (раздел полон — /etc на AX3600 это флеш) выходят с кодом 0, и
    # обрубок лёг бы поверх crontab — вместе с нашими строками ушли бы чужие (замер BE7000 12.10.2026, dev/blind-write-scan.py).
    # Код трубы — код `cat`: он о неудаче говорит. Не записалось — crontab не трогаем вовсе (_cdr).
    _cdr=1
    cron_ours -v "$_ct" 2>/dev/null | cat > "$_ct.new" 2>/dev/null || _cdr=0
    if [ "$1" = keep ]; then
        # Сперва ПОМНИМ, потом снимаем: `$_ct` ещё цел, и снятое можно будет вернуть.
        # Сколько снимаем — считаем по ЖИВОМУ крону, а не по снимку: снимок может и не записаться
        # (см. ниже), а «снято строк» обязано остаться правдой в любом случае.
        _was=$(cron_ours "$_ct" 2>/dev/null | grep -vcF "$CRON_PANEL")
        case "$_was" in ''|*[!0-9]*) _was=0 ;; esac
        # Пустым снимком прежний НЕ затираем — повторная деактивация (в кроне осталась одна
        # строка панели) иначе стёрла бы память о расписании, и возвращать было бы нечего.
        # (grep, не выбрав ни строки, выходит с кодом 1 — владелец тогда ничего не пишет: это и есть «пустым не затираем».)
        lbl_commit_out "$CRON_SAVE" cron_saved_text "$_ct"
        # Запомнить не вышло (нет места на 20-МБ /data, ФС в ro) — молчать нельзя: «включить»
        # вернёт правила и настройки подсистем, а расписание придётся возвращать переустановкой.
        if [ "$_was" != 0 ] && [ ! -s "$CRON_SAVE" ]; then
            log "ВНИМАНИЕ: расписание снято, но запомнить его не вышло ($CRON_SAVE) — после «включить» проверьте cron."
        fi
        cron_ours "$_ct" 2>/dev/null | grep -F "$CRON_PANEL" | cat >> "$_ct.new" 2>/dev/null || _cdr=0
        _kept=" (строка панели оставлена — ею панель поднимается после ребута)"
    fi
    if [ "$_cdr" != 1 ]; then
        rm -f "$_ct.new" 2>/dev/null
        log "ВНИМАНИЕ: новый crontab записать не удалось (нет места?) — расписание НЕ снято, файл оставлен как был."
        cron_drop; return 0
    fi
    # Adopted lines. A task line is ours, the line it replaced was not — the firmware's SSH-access patch among them: removed with
    # ours, SSH closed after the next reboot (review s.106). The crontab without our lines goes to `tasks.sh apply`, and it writes
    # it in the SAME write in the tasks' «off» form — the form is the fact «Enodia's schedule is not in the file» (no task lines,
    # every adopted task as a plain line); cron-restore, install and update put the schedule back, and the next derivation is «on».
    # Not written (busy, volume full) — our lines go anyway, and the report says what the tasks could not give back.
    if [ -f "$_ct.new" ] && [ -f "$ENODIA_DIR/tasks.sh" ] && [ -d "$ENODIA_STATE/tasks" ]; then
        _rel=$(ENODIA_DIR="$ENODIA_DIR" ENODIA_STATE="$ENODIA_STATE" ENODIA_BOOT="$ENODIA_BOOT" sh "$ENODIA_DIR/tasks.sh" apply "$_ct.new" 2>/dev/null)
        if [ $? = 0 ]; then rm -f "$_ct.new"; [ -z "$_rel" ] || log "$_rel"
        else log "ВНИМАНИЕ: ${_rel:-tasks.sh не ответил} — строки, взятые задачами из crontab, не отданы: верните их в «Задачах» или по SSH."; fi
    fi
    if [ -f "$_ct.new" ]; then lbl_publish "$_ct.new" "$_ct" 600 || { cron_drop; return 1; }; fi
    cron_drop
    /etc/init.d/cron restart >/dev/null 2>&1 || /etc/init.d/crond restart >/dev/null 2>&1
    log "Cron: снято строк $_was$_kept."
    # Access schedules once more, now that their tick line is gone: a tick that started between step_rules and here put its
    # rules back, and no tick is left to lift them (review s.112). The owner waits out a tick in flight; with no line in the
    # crontab every later call of it (a panel action) plans nothing.
    run access-sched.sh unwire
}

# Вернуть расписание, снятое деактивацией. ЗАЧЕМ ОТДЕЛЬНЫЙ ВЕРБ: «включить обратно» (панель →
# тумблер → `vpn-toggle.sh on`) возвращает ПРАВИЛА (repair) и ПЕРСИСТ подсистем (heal replay), а
# Restore the removed lines, then fill missing core jobs from the installer's schedule.
cmd_cron_restore() {
    # «Доступ домой», включённый до деактивации, возвращается ТЕМ ЖЕ шагом, что и расписание (разбор у cmd_deactivate): намерение
    # снова становится флагом, поднимет сервер переигрыш вызывателя. Отдельно от cron-строк: их могло и не быть.
    if [ -f "$ENODIA_DIR/vpn-server.sh" ] && [ -f "$ENODIA_STATE/server/.on-deact" ]; then mv -f "$ENODIA_STATE/server/.on-deact" "$ENODIA_STATE/server/.on" 2>/dev/null; fi
    _ct=/etc/crontabs/root
    mkdir -p /etc/crontabs 2>/dev/null
    cron_hold "$_ct" || return 1   # through `tasks.sh apply` below, as step_cron
    [ -f "$_ct" ] || : > "$_ct"
    _n=0; _ctw=""; _cr_saved=/dev/null; _cr_core=0
    [ ! -s "$CRON_SAVE" ] || _cr_saved=$CRON_SAVE
    if [ -f "$ENODIA_STATE/.vpn-deactivated" ] && command -v cron_core_schedule >/dev/null 2>&1; then _cr_core=1; fi
    if [ "$_cr_saved" != /dev/null ] || [ "$_cr_core" = 1 ]; then
    # A working copy next to the file: the restored lines and the tasks' derivation reach the crontab in ONE write (below). Copied
    # line by line — a file without a trailing \n would glue the first restored line onto its last one.
    _ctw="$_ct.restore"
    while IFS= read -r _l || [ -n "$_l" ]; do printf '%s\n' "$_l"; done < "$_ct" > "$_ctw" || { rm -f "$_ctw"; cron_drop; echo "не удалось записать crontab"; return 1; }
    # `|| [ -n "$_l" ]` — файл без хвостового \n иначе потерял бы ПОСЛЕДНЮЮ строку (грабля busybox).
    while IFS= read -r _l || [ -n "$_l" ]; do
        [ -n "$_l" ] || continue
        # Task lines are DERIVED: `tasks.sh apply` below makes every one of them (and takes back the plain lines given back at
        # deactivation). By the script key below they all read «tasks.sh», so only the first one ever came back (review s.106).
        case "$_l" in *"boot.sh tasks.sh run "*) continue ;; esac
        # Сверяем ПО СКРИПТУ, а не по строке целиком. Пока система стояла деактивированной, задачу
        # мог переписать её ВЛАДЕЛЕЦ (панель-то жива: `update-sched.sh` меняет расписание списков и
        # подписок прямо оттуда), и дословный возврат нашей копии дал бы ДВЕ строки на одну задачу —
        # обе тикающие. Чужая строка новее нашей по определению, поэтому уступаем ей.
        # Ключ — ИМЯ ЦЕЛИ (`heal.sh`), а не путь: cron-строка идёт ЧЕРЕЗ бутстрап
        # (`…/enodia-boot/boot.sh heal.sh`), и сверка по $ENODIA_DIR не нашла бы в ней ничего,
        # то есть вернула бы дубль к живой строке владельца. Имя ловит ОБЕ формы — и прежнюю
        # с полным путём, и нынешнюю.
        # `set -f` ОБЯЗАТЕЛЕН: в cron-строке есть `*` (расписание), и без запрета глоббинга шелл
        # раскрывает её по ТЕКУЩЕМУ каталогу — в каталоге кода это сотня файлов `*.sh`, и ключом
        # сверки становился чужой скрипт. Прежняя форма (сверка по $ENODIA_DIR/*) от этого не
        # страдала случайно: раскрытые имена под неё не подходили.
        _sc=""
        set -f
        for _w in $_l; do
            case "$_w" in
                */boot.sh) continue ;;
                *.sh) _sc="${_w##*/}"; break ;;
            esac
        done
        set +f
        if [ "$_sc" = subs-update.sh ] && [ ! -f "$ENODIA_DIR/subs-update.sh" ]; then continue; fi
        # «Already there» = an ACTIVE line of OURS (cron_ours: the bootstrap or the code dir) naming this script as a WHOLE word. A
        # substring anywhere matched a foreign `/root/autoheal.sh` (or a comment): heal never came back, and the tasks — their form
        # is the fact «heal's line is in the file» — stayed off on an active router (review s.106, round 5).
        if [ -n "$_sc" ]; then
            _scre=$(printf '%s' "$_sc" | sed 's/\./\\./g')
            grep -v '^[[:space:]]*#' "$_ctw" 2>/dev/null | cron_ours | grep -qE "[ /]${_scre}( |\$)" && continue
        else
            grep -qxF -- "$_l" "$_ctw" 2>/dev/null && continue
        fi
        printf '%s\n' "$_l" >> "$_ctw" || { rm -f "$_ctw"; cron_drop; return 1; }
        _n=$((_n+1))
    done < "$_cr_saved"
    fi
    if [ "$_cr_core" = 1 ]; then
        for _cr_job in heal.sh watchdog.sh; do
            _cr_live=$(cron_owned_replace "$_ctw" "$ENODIA_BOOT/boot.sh" "$ENODIA_DIR" "$_cr_job" "" read) || { cron_drop; return 1; }
            [ -z "$_cr_live" ] || continue
            printf '%s %s %s >/dev/null 2>&1\n' "$(cron_core_schedule "$_cr_job")" "$ENODIA_BOOT/boot.sh" "$_cr_job" >> "$_ctw" ||
                { rm -f "$_ctw"; cron_drop; return 1; }
            _n=$((_n+1))
        done
    fi
    if [ -n "$_ctw" ] && command -v cron_module_lines >/dev/null 2>&1; then
        _ct_missing=$(cron_module_missing | tr '\n' ' ')
        lbl_commit_out "$_ctw" cron_module_lines "$_ctw" "$_ct_missing" 0 1 || { cron_drop; return 1; }
        if [ "$_n" = 0 ] && ! cmp -s "$_ctw" "$_ct"; then _n=1; fi
    fi
    # The user's tasks: their form is the fact «Enodia's schedule is in the file» — with it back, task lines return and the plain
    # lines given back at deactivation are taken back (tasks.sh apply writes the working copy itself, restarting crond on a change).
    # Called with nothing remembered too: a deactivation that could not write its memory (full flash) must not leave the tasks
    # silent on an active router (review s.106, round 4). Not written — our lines go in anyway; the next derivation (any task
    # save, heal at boot) brings the tasks back.
    if [ -f "$ENODIA_DIR/tasks.sh" ] && [ -d "$ENODIA_STATE/tasks" ]; then
        if ENODIA_DIR="$ENODIA_DIR" ENODIA_STATE="$ENODIA_STATE" ENODIA_BOOT="$ENODIA_BOOT" sh "$ENODIA_DIR/tasks.sh" apply ${_ctw:+"$_ctw"} >/dev/null 2>&1; then
            [ -z "$_ctw" ] || rm -f "$_ctw"; _ctw=""
        fi
    fi
    if [ -n "$_ctw" ]; then
        if [ "$_n" != 0 ]; then lbl_publish "$_ctw" "$_ct" 600 || { cron_drop; return 1; }; /etc/init.d/cron restart >/dev/null 2>&1 || /etc/init.d/crond restart >/dev/null 2>&1
        else rm -f "$_ctw"; fi
    fi
    cron_drop
    if [ ! -s "$CRON_SAVE" ] && [ "$_n" = 0 ]; then echo "расписание не снималось — возвращать нечего"; return 0; fi
    rm -f "$CRON_SAVE"
    echo "Расписание возвращено: строк $_n (сторож, самовосстановление, обновление списков)."
    return 0
}

# Пуст ли каталог наших сниппетов — ОДИН ответ на двоих (снятие строки conf-dir и вердикт), и он же
# граница безопасности: пока там лежит хоть что-то (в том числе ЧУЖОЕ), конфиг демона не трогаем.
# Глобом, а не `ls -A`: у части сборок busybox ls урезан, а несовпавший глоб `[ -e ]` отсеет сам.
dnsdir_empty() {
    for _dx in "$DNSMASQ_DIR"/* "$DNSMASQ_DIR"/.[!.]*; do
        [ -e "$_dx" ] && return 1
    done
    return 0
}
# Есть ли в конфиге демона НАШ след — строка conf-dir ЛИБО подпись установщика над ней. Два
# признака, а не один: пишутся они по отдельности (heal возвращает только строку), и половинчатый
# остаток — подпись без строки — иначе жил бы в «стоковом» конфиге вечно.
dnsconf_ours() {
    grep -qxF "$DNSMASQ_LINE" "$DNSMASQ_CONF" 2>/dev/null && return 0
    grep -qF -e "$DNSMASQ_MARK" -e "$DNSMASQ_MARK_OLD" "$DNSMASQ_CONF" 2>/dev/null
}

# 4. dnsmasq. НАШИ сниппеты = `NN-*.conf` (00-upstream, 04-zapret, 10-groups, 11-geo…),
#    `enodia-*.conf` (enodia-custom от domain.sh, enodia-domains от старого re-filter) и их
#    ДОРЕБРЕНДИНГОВЫЕ имена `awg-*.conf`; стоковый там один и зовётся иначе
#    (`filter_main_opt.conf` — проверено на железе). Три маски, а не две, — цена переименования:
#    ребрендинг сделал `awg-custom.conf` → `enodia-custom.conf`, а маска осталась прежней, и
#    файл ПЕРЕЖИВАЛ полное удаление (замерено на AX3600 31.08.2026 — причём вместе с ним
#    оставалась и строка conf-dir: каталог-то не пуст). На AX3600/BE3600 `/etc` = UBIFS, то
#    есть «само сотрётся» там неправда, а `verify` при этом печатал «сниппетов не осталось».
#    Каталога ДВА: /etc (персист) и /tmp (живой, init копирует /etc→/tmp аддитивно) —
#    чистка только одного оставляла правило в силе до ребута (грабля проекта).
#    Наш 00-upstream.conf ЗАПИРАЕТ upstream в туннель ⇒ его удаление и есть возврат к стоку:
#    dnsmasq снова берёт резолверы провайдера из /tmp/resolv.conf.d.
#    Маски — ОДИН ответ на троих (снятие, вердикт, диагностика ПК через `ours`): у ПК была своя
#    регулярка, и из шести живых сниппетов BE7000 она показывала два (замер 30.09.2026).
dnsmasq_ours() {     # пути НАШИХ сниппетов обоих каталогов, по одному на строку
    for _dd in /etc/dnsmasq.d /tmp/dnsmasq.d; do
        for _df in "$_dd"/[0-9][0-9]-*.conf "$_dd"/enodia-*.conf "$_dd"/awg-*.conf; do   # legacy-name: awg-* — сниппеты прежних установок
            if [ -f "$_df" ]; then echo "$_df"; fi
        done
    done
}
step_dnsmasq() {     # $1 = keep → сниппет закрепления адресов оставляем (deactivate, см. DNSMASQ_KEEP)
    # Чтение из heredoc, а не труба: цикл обязан бежать в ЭТОМ шелле (вердикт ниже копит `_left` так же).
    _dso=$(dnsmasq_ours)
    while IFS= read -r _f; do
        [ -n "$_f" ] || continue
        if [ "$1" = keep ] && [ "${_f##*/}" = "$DNSMASQ_KEEP" ]; then continue; fi
        rm -f "$_f" 2>/dev/null
    done <<EOF
$_dso
EOF
    # Рабочее состояние склейки ipset=-строк (dns-merge.sh): файл-агрегат снесён маской выше
    # (он тоже `NN-*.conf`), но штамп «пары не менялись» пережил бы удаление и заставил
    # переустановленную систему пропустить первую сборку. Всё в /tmp — просто убираем.
    # `-rf`, а не `-f`: лок склейки — КАТАЛОГ (`.dns-merge.lock`), файловое удаление его не возьмёт.
    rm -rf /tmp/.enodia-dns-merge.* 2>/dev/null
    # …и НАША СТРОКА В САМОМ КОНФИГЕ ДЕМОНА. `conf-dir=/etc/dnsmasq.d` дописывает установка (и
    # каждый бут — heal), а снятие о ней не знало. На BE7000 это самолечится: `/etc` = ramfs. Но на
    # AX3600/BE3600 `/etc` — UBIFS, и след оставался НАВСЕГДА (замерено 16.08.2026: после полного
    # удаления строка от дня установки на месте, каталог пуст). Обещание «роутер вернулся к
    # стоковому состоянию» на этих моделях было неполным.
    # УСЛОВИЕ ЖЁСТКОЕ — каталог ПУСТ. Чужой файл в нём значит, что conf-dir нужен не нам одному, и
    # трогать строку нельзя ни при каком раскладе (у части прошивок она может быть и стоковой).
    # Пустой каталог убираем следом: кто заведёт его снова, тот и вернёт строку.
    # В `keep` не лезем вовсе: система остаётся установленной, сниппеты вернёт heal на ближайшем
    # буте, а без conf-dir они легли бы в каталог, который демон не читает.
    if [ "$1" != keep ] && dnsdir_empty && dnsconf_ours; then
        # Ступень В ТОМ ЖЕ КАТАЛОГЕ: `/tmp` — ДРУГАЯ ФС, оттуда `mv` не атомарен (грабля проекта),
        # а обрыв на записи конфига демона = сеть без DNS до ручного вмешательства. Плюс проверка
        # результата ПЕРЕД подменой: файл непустой и строк в нём стало МЕНЬШЕ, чем было.
        # Снимаем ОБЕ строки: установщик пишет ещё и шапку-комментарий над conf-dir, и без неё в
        # стоковом конфиге остаётся подпись установщика — замерено на AX3600.
        _dnstmp="${DNSMASQ_CONF%/*}/.dnsmasq.conf.uninst.$$"
        _dn0=$(wc -l < "$DNSMASQ_CONF" 2>/dev/null)
        # Through `cat`: grep exits 0 when its write fails, and a stump has fewer lines too — the count below would let it through.
        grep -vxF "$DNSMASQ_LINE" "$DNSMASQ_CONF" | grep -vF -e "$DNSMASQ_MARK" -e "$DNSMASQ_MARK_OLD" | cat > "$_dnstmp" 2>/dev/null || rm -f "$_dnstmp" 2>/dev/null
        _dn1=$(wc -l < "$_dnstmp" 2>/dev/null)
        case "$_dn0" in ''|*[!0-9]*) _dn0=0 ;; esac
        case "$_dn1" in ''|*[!0-9]*) _dn1=0 ;; esac
        if [ -s "$_dnstmp" ] && [ "$_dn1" -lt "$_dn0" ]; then
            mv "$_dnstmp" "$DNSMASQ_CONF" 2>/dev/null
            log "dnsmasq: убрал нашу строку $DNSMASQ_LINE (каталог пуст) — конфиг демона стоковый."
        fi
        rm -f "$_dnstmp" 2>/dev/null
        rmdir "$DNSMASQ_DIR" 2>/dev/null
    fi
    /etc/init.d/dnsmasq restart >/dev/null 2>&1
    log "dnsmasq: наши сниппеты удалены, служба перезапущена (резолверы провайдера вернулись)."
}

# 4b. Зона firewall в uci — ТОЛЬКО на purge. В `deactivate` система остаётся установленной, и
#     зона ей ещё понадобится: снеся её там, мы заставили бы «включить обратно» чинить то, чего
#     оно не ломало.
#     ПОРЯДОК ВНУТРИ ОБЯЗАТЕЛЕН: forwarding-секции ПЕРВЫМИ и С КОНЦА. Они безымянные
#     (`@forwarding[N]`), и удаление любой из них СДВИГАЕТ номера всех, что ниже, — проход сверху
#     вниз снёс бы вторую нашу и чужую вместо неё. Зону — последней: пока на неё ссылается
#     forwarding, uci оставил бы висячую ссылку.
#     ЗАПИСЬ И ПЕРЕЗАГРУЗКА РАЗВЕДЕНЫ ПО РАЗНЫМ ШАГАМ, и это не косметика. `fw3 reload` СМЫВАЕТ ВСЕ
#     iptables (грабля проекта), а между ними стоит `step_verify` — единственное место, где мы
#     судим о снятии ПО ФАКТУ. Сделай reload раньше вердикта — и он читал бы чистое ядро всегда,
#     то есть печатал бы «снято» и тогда, когда шаг снятия правил на самом деле провалился. Так
#     мы теряем ровно ту диагностику, ради которой step_verify и написан. Поэтому здесь только
#     uci (её вердикт как раз проверяет), а перезагрузка — `fwzone_reload` ПОСЛЕ вердикта.
# 4c. The stock settings backup (stock-backup.sh): turned off through us — the flag goes back to what it was before us (user's
# decision 15.10.2026: the router returns to stock; the stock makes its copy again on its next pass). purge only.
step_stockbak() {
    [ -f "$ENODIA_STATE/.stock-backup-off" ] || return 0
    # The log says what the OWNER did (its one word), not what we hoped: a flag that was off before us stays off (review s.139).
    _sbu=""
    [ -f "$ENODIA_DIR/stock-backup.sh" ] && _sbu=$(sh "$ENODIA_DIR/stock-backup.sh" uninstall 2>> "$REPORT")
    case "$_sbu" in
        restored)    log "Копия настроек прошивки: флаг возвращён (1) — прошивка сделает копию сама в ближайшие 6 часов." ;;
        kept)        log "Копия настроек прошивки: до нас она была выключена — так и оставлена." ;;
        kept-absent) log "Копия настроек прошивки: у этой прошивки её больше нет — флаг не трогал." ;;
        "fail-flag 1") log "Копия настроек прошивки: вернуть флаг не вышло (uci set misc.features.sec_cfg_bak=1; uci commit misc)." ;;
        fail-mark*)  # the flag is as it should be (restored or kept); only the marker stayed — said so, no advice to change the flag
                     log "Копия настроек прошивки: флаг на месте (${_sbu#fail-mark }), но запись выбора снять не вышло — её снимет снос каталога настроек." ;;
        *)           # no owner here (the wizard turned it off with the PACKAGE's owner, the install never landed): the choice as it was
                     # recorded goes into the report, so nothing is advised blind (review s.139 r2 — a fixed «=1» could turn ON a copy
                     # the stock had off).
                     log "Копия настроек прошивки: владельца нет — флаг не тронут; запись выбора (was= — значение до нас) ниже."
                     cat "$ENODIA_STATE/.stock-backup-off" >> "$REPORT" 2>/dev/null ;;
    esac
    return 0
}

step_fwzone() {
    FW_RELOAD=0
    command -v uci >/dev/null 2>&1 || { log "firewall: uci не найден — зону не трогаю."; return 0; }
    _fwn=0
    # `grep -E` + два простых `sed`, а не одно выражение с `\|`: BRE-альтернация у busybox sed
    # необязательна, а ошибиться тут значит молча не найти НИ ОДНОЙ секции и отчитаться «чисто».
    _fwi=$(uci show firewall 2>/dev/null \
        | grep -E "^firewall\.@forwarding\[[0-9]+\]\.(src|dest)='$FW_ZONE'\$" \
        | sed 's/^firewall\.@forwarding\[//' | sed 's/\].*$//' | sort -nr | uniq)
    for _fi in $_fwi; do
        uci delete "firewall.@forwarding[$_fi]" 2>/dev/null && _fwn=$((_fwn+1))
    done
    if uci get "firewall.$FW_ZONE" >/dev/null 2>&1; then
        uci delete "firewall.$FW_ZONE" 2>/dev/null && _fwn=$((_fwn+1))
    fi
    if [ "$_fwn" = 0 ]; then
        log "firewall: нашей зоны '$FW_ZONE' нет — конфиг не трогаю."
        return 0
    fi
    # Судим по КОДУ commit, а не по факту delete. Незакоммиченное удаление живёт дельтой в /tmp, и
    # `uci get` из следующего процесса её УЖЕ видит — то есть вердикт ниже сказал бы «следа нет»,
    # а reload поднял бы зону обратно из непереписанного конфига. Такое бывает на забитом флеше.
    if uci commit firewall 2>/dev/null; then
        FW_RELOAD=1
        log "firewall: снята зона '$FW_ZONE' и её forwarding (секций: $_fwn)."
    else
        log "firewall: зону '$FW_ZONE' снять не вышло — uci не записал конфиг (флеш занят?). Убрать вручную: uci delete firewall.$FW_ZONE && uci commit firewall."
    fi
}
# Записи в uci больше нет, но РАЗВЁРНУТЫЕ ею цепочки живут в ядре до перезагрузки firewall — без
# этого сразу после «полного удаления» в `iptables -S` ещё видны zone_awg_*. Зовётся ПОСЛЕ вердикта
# (почему — в шапке шага); сам reload — ТОЛЬКО если мы правда что-то сняли: на стоковой установке
# («только панель») набор правил обязан остаться байт-в-байт прежним, а reload там был бы
# вмешательством на ровном месте. Свои правила к этому моменту сняты шагами выше — смывать нечего.
#
# ЗАМЕРЕНО НА ЖИВОМ AX3600 (16.08.2026): `fw3 reload` снимает ПРАВИЛА зоны, но ПУСТЫЕ ЦЕПОЧКИ от
# неё оставляет — после полного удаления в ядре продолжали висеть восемь штук (`zone_awg_input`,
# `forwarding_awg_rule`, `prerouting_awg_rule`, …). Они инертны (ни одного правила, ни одного
# перехода) и гибнут на ребуте, но отчёт обещал «цепочки убраны», а `iptables -S` их показывал —
# то есть врал ровно там, где мы обещаем возврат к стоку. Добираем их сами.
# `-X` — САМ СЕБЕ ГАРД: непустую цепочку и цепочку, на которую есть переход, он не удалит вовсе
# ⇒ ошибиться маской и снести что-то живое нельзя в принципе. Имена строит fw3 из имени зоны
# (`zone_<имя>_*`, `<хук>_<имя>_rule`), поэтому и критерий выводим из `$FW_ZONE`, а не литералами:
# наши собственные цепочки — В ВЕРХНЕМ регистре (`AWG_*`), их снял `sweep_run` задолго до этого.
# Проход НЕ гейтим на FW_RELOAD: сироты переживают саму запись (её могли снять руками или прошлым
# прогоном), а на стоковом роутере под маску не попадает ничего и ни одного вызова не случится.
fwzone_reload() {
    if [ "$FW_RELOAD" = 1 ]; then
        /etc/init.d/firewall reload >/dev/null 2>&1
    fi
    _fwx=0
    for _tb in filter nat mangle; do
        for _ch in $(iptables -t "$_tb" -S 2>/dev/null | awk '/^-N/{print $2}'); do
            case "$_ch" in
                zone_"$FW_ZONE"|zone_"$FW_ZONE"_*|*_"$FW_ZONE"_rule)
                    iptables -t "$_tb" -X "$_ch" 2>/dev/null && _fwx=$((_fwx+1)) ;;
            esac
        done
    done
    if [ "$FW_RELOAD" = 1 ]; then
        log "firewall: перезагружен, цепочек зоны '$FW_ZONE' убрано: $_fwx."
    elif [ "$_fwx" != 0 ]; then
        log "firewall: убрано осиротевших цепочек зоны '$FW_ZONE': $_fwx."
    fi
}
# Остался ли наш след в uci — ОДИН ответ на двоих (шаг выше и вердикт), как dnsconf_ours.
fwzone_ours() {
    command -v uci >/dev/null 2>&1 || return 1
    uci get "firewall.$FW_ZONE" >/dev/null 2>&1 && return 0
    uci show firewall 2>/dev/null | grep -qE "^firewall\.@forwarding\[[0-9]+\]\.(src|dest)='$FW_ZONE'\$"
}

un_panel_script_resolve() {
    # A PC purge may be removing a version whose stop only knows the pidfile.
    _un_panel_script="$UN_HERE/web-ui.sh"
    [ -f "$_un_panel_script" ] || _un_panel_script="$ENODIA_DIR/web-ui.sh"
}

un_panel() {
    ENODIA_DIR="$ENODIA_DIR" ENODIA_STATE="$ENODIA_STATE" ENODIA_BIN="$ENODIA_BIN" ENODIA_BOOT="$ENODIA_BOOT" \
        sh "$_un_panel_script" "$@"
}

# Re-verify a single PID right before signaling so a recycled PID is never harmed.
un_panel_match_pid() {   # $1 = pid ; $2 = docroot (default $ENODIA_DIR/web)
    [ -r "/proc/$1/cmdline" ] || return 1
    tr '\000' '\n' 2>/dev/null < "/proc/$1/cmdline" | awk -v root="${2:-$ENODIA_DIR/web}" '
        NR == 1 { httpd = ($0 ~ /(^|\/)uhttpd$/); next }
        httpd && previous == "-h" && $0 == root { found = 1; exit }
        { previous = $0 }
        END { exit !found }
    '
}

# Stop verified panel/stub uhttpd PIDs directly (SIGTERM -> wait -> SIGKILL -> wait),
# so stubborn processes and degraded/package-less purges against old web-ui.sh do not loop.
un_panel_kill_pids() {   # $1 = space-separated pids ; $2 = docroot (default $ENODIA_DIR/web)
    _un_kroot="${2:-$ENODIA_DIR/web}"
    _un_ksent=""
    for _un_kp in $1; do
        un_panel_match_pid "$_un_kp" "$_un_kroot" || continue
        kill "$_un_kp" 2>/dev/null
        _un_ksent="$_un_ksent $_un_kp"
    done
    [ -n "$_un_ksent" ] || return 0
    _un_kleft=""
    for _un_kp in $_un_ksent; do
        if command -v daemon_wait_gone >/dev/null 2>&1; then
            daemon_wait_gone "$_un_kp" 2 || _un_kleft="$_un_kleft $_un_kp"
        else
            _un_kw=0
            while [ -d "/proc/$_un_kp" ] && [ "$_un_kw" -lt 2 ]; do sleep 1; _un_kw=$((_un_kw + 1)); done
            [ -d "/proc/$_un_kp" ] && _un_kleft="$_un_kleft $_un_kp"
        fi
    done
    [ -n "$_un_kleft" ] || return 0
    for _un_kp in $_un_kleft; do
        un_panel_match_pid "$_un_kp" "$_un_kroot" && kill -9 "$_un_kp" 2>/dev/null
    done
    for _un_kp in $_un_kleft; do
        if command -v daemon_wait_gone >/dev/null 2>&1; then
            daemon_wait_gone "$_un_kp" 3 || :
        else
            _un_kw=0
            while [ -d "/proc/$_un_kp" ] && [ "$_un_kw" -lt 3 ]; do sleep 1; _un_kw=$((_un_kw + 1)); done
        fi
    done
    return 0
}

# Fall back to the process table for an unreadable answer. Include the tracked PID:
# `orphans` excludes it, even if stop failed to clear the pidfile.
un_panel_live() {   # $1 = optional docroot (default $ENODIA_DIR/web)
    [ -r /proc/self/cmdline ] || return 1
    _un_root="${1:-$ENODIA_DIR/web}"
    for _un_pc in $(grep -l '[u]httpd' /proc/[0-9]*/cmdline 2>/dev/null); do  # argv0: prefilter by executable name; awk verifies argv0 and the exact docroot
        if tr '\000' '\n' 2>/dev/null < "$_un_pc" | awk -v root="$_un_root" '
            NR == 1 { httpd = ($0 ~ /(^|\/)uhttpd$/); next }
            httpd && previous == "-h" && $0 == root { found = 1; exit }
            { previous = $0 }
            END { exit !found }
        '; then
            _un_pp=${_un_pc#/proc/}
            printf '%s\n' "${_un_pp%/cmdline}"
        fi
    done
    return 0
}

un_panel_parse_pids() {
    awk '{
        gsub(/[[:space:]]/, " ")
        for (i = 1; i <= NF; i++) {
            if ($i !~ /^[0-9]+$/ || $i !~ /[1-9]/) exit 1
            printf "%s%s", (n++ ? " " : ""), $i
        }
    }'
}

un_panel_probe() {
    if [ -f "$_un_panel_script" ]; then
        if _un_answer=$(un_panel orphans 2>/dev/null) &&
           _un_panel_pids=$(printf '%s\n' "$_un_answer" | un_panel_parse_pids); then
            [ -z "$_un_panel_pids" ] || return 0
        else
            log "[!] Не удалось получить список осиротевших процессов панели из web-ui.sh. Проверяю процессы uhttpd."
        fi
    fi
    if _un_answer=$(un_panel_live) &&
       _un_panel_pids=$(printf '%s\n' "$_un_answer" | un_panel_parse_pids); then
        return 0
    fi
    log "[!] Не удалось подтвердить остановку панели."
    return 1
}

# Pre-panel readiness check BEFORE destructive purge steps (F3-R1):
#  1) Confirm /proc verification works before wiping anything (else abort cleanly while :8088/:8443 stay up).
#  2) When a tracked panel uhttpd is running, clear any secondary orphans FIRST (without touching tracked :8088
#     or HTTPS :8443). If a secondary orphan refuses to die, fail cleanly with the panel still reachable.
step_panel_preflight() {
    un_panel_script_resolve
    _un_live_all=$(un_panel_live) || {
        log "[!] Не удалось подтвердить остановку панели."
        return 1
    }
    _un_tpid=$(cat /tmp/enodia-uhttpd-web.pid 2>/dev/null | tr -cd '0-9')
    [ -n "$_un_tpid" ] || return 0
    _un_tracked_live=0
    _un_sec=""
    for _un_p in $_un_live_all; do
        if [ "$_un_p" = "$_un_tpid" ]; then _un_tracked_live=1
        else _un_sec="$_un_sec $_un_p"; fi
    done
    [ "$_un_tracked_live" = 1 ] && [ -n "$_un_sec" ] || return 0
    log "Обнаружены осиротевшие процессы панели (pid $(echo $_un_sec)) — снимаю до остановки основной панели…"
    un_panel_kill_pids "$_un_sec" "$ENODIA_DIR/web"
    _un_live_all=$(un_panel_live) || {
        log "[!] Не удалось подтвердить остановку панели."
        return 1
    }
    _un_sec_left=""
    for _un_p in $_un_live_all; do
        [ "$_un_p" = "$_un_tpid" ] || _un_sec_left="$_un_sec_left $_un_p"
    done
    if [ -n "$_un_sec_left" ]; then
        log "[!] панель не остановилась: жив сирота uhttpd с каталогом панели (pid $(echo $_un_sec_left))"
        return 1
    fi
    return 0
}

# 5. Остановка uhttpd панели (и заглушки накопителя) — точка невозврата purge.
#    Закрытие WAN-правил и HTTPS-терминатора (`step_panel_finish`) идёт ТОЛЬКО после подтверждённого
#    снятия uhttpd: при отказе здесь HTTPS-вкладка :8443 остаётся живой и читает FAIL вместо ложного
#    «Панель удалена».
step_panel() {
    log "Снимаю панель…"
    un_panel_script_resolve
    if [ -f "$_un_panel_script" ]; then
        un_panel stop >> "$REPORT" 2>&1
    fi
    # ЗАГЛУШКА — второй uhttpd на том же порту (её поднимает boot.sh, когда код на накопителе, а
    # накопителя нет). `web-ui.sh stop` о ней не знает: у неё свой pidfile. Снимаем и по pidfile, и
    # сирот по docroot `$ENODIA_BOOT/stub` с ожиданием выхода и эскалацией SIGKILL.
    if [ -f /tmp/enodia-stub.pid ]; then
        _un_sp=$(cat /tmp/enodia-stub.pid 2>/dev/null | tr -cd '0-9')
        start-stop-daemon -K -p /tmp/enodia-stub.pid -x /usr/sbin/uhttpd >/dev/null 2>&1
        if [ -n "$_un_sp" ]; then
            if command -v daemon_wait_gone >/dev/null 2>&1; then
                daemon_wait_gone "$_un_sp" 2 || un_panel_kill_pids "$_un_sp" "$ENODIA_BOOT/stub"
            else
                un_panel_kill_pids "$_un_sp" "$ENODIA_BOOT/stub"
            fi
        fi
        rm -f /tmp/enodia-stub.pid 2>/dev/null
        log "Заглушка накопителя остановлена."
    fi
    if _un_stub_raw=$(un_panel_live "$ENODIA_BOOT/stub") &&
       _un_stub_pids=$(printf '%s\n' "$_un_stub_raw" | un_panel_parse_pids) &&
       [ -n "$_un_stub_pids" ]; then
        un_panel_kill_pids "$_un_stub_pids" "$ENODIA_BOOT/stub"
        if ! _un_stub_raw=$(un_panel_live "$ENODIA_BOOT/stub") ||
           ! _un_stub_pids=$(printf '%s\n' "$_un_stub_raw" | un_panel_parse_pids); then
            log "[!] Не удалось подтвердить остановку заглушки панели."
            return 1
        fi
        if [ -n "$_un_stub_pids" ]; then
            log "[!] заглушка панели не остановилась: жив uhttpd (pid $_un_stub_pids)"
            return 1
        fi
        log "Заглушка накопителя остановлена."
    fi
    un_panel_probe || return 1
    if [ -n "$_un_panel_pids" ]; then
        if [ -f "$_un_panel_script" ]; then
            un_panel stop >> "$REPORT" 2>&1
        fi
        un_panel_kill_pids "$_un_panel_pids" "$ENODIA_DIR/web"
        un_panel_probe || return 1
    fi
    if [ -n "$_un_panel_pids" ]; then
        log "[!] панель не остановилась: жив uhttpd с каталогом панели (pid $_un_panel_pids)"
        return 1
    fi
    log "Панель остановлена."
}

step_panel_finish() {
    un_panel_script_resolve
    if [ -f "$_un_panel_script" ]; then
        un_panel wan-off >> "$REPORT" 2>&1
        un_panel tls-off >> "$REPORT" 2>&1
    fi
}

# 5b. HOTPLUG-ХУК. Только на purge: при деактивации система остаётся стоять, и хук ей не мешает
#     (он лишь зовёт boot.sh). Снимаем ЯВНО, потому что /etc персистентен на AX3600 и BE3600 —
#     тот же класс, что `awg-custom.conf`, переживший переименование и оставшийся навсегда.
step_hotplug() {
    _hn=0
    for _hf in "$HOTPLUG_HOOK" $ETC_LEFTOVERS; do
        # Симлинк проверяем через -e ИЛИ -L: у битого симлинка (цель уже снесли строкой выше)
        # `-e` ложен, и файл пережил бы удаление — ровно тот случай, ради которого шаг заведён.
        { [ -e "$_hf" ] || [ -L "$_hf" ]; } || continue
        rm -f "$_hf" 2>/dev/null
        if [ -e "$_hf" ] || [ -L "$_hf" ]; then log "ВНИМАНИЕ: $_hf удалить не вышло."; else _hn=$((_hn+1)); fi
    done
    [ "$_hn" = 0 ] && return 0
    log "Следы в /etc сняты: $_hn (hotplug-хук, ранний старт, проба персистентности)."
    return 0
}

# 6. ipset'ы — ПОСЛЕ правил (сет, на который ссылается правило, не удаляется).
step_sets() {
    _n=0
    for _s in $(ipset list -n 2>/dev/null); do
        for _pref in $SET_PREFIXES; do
            case "$_s" in "$_pref"*) ipset destroy "$_s" 2>/dev/null && _n=$((_n+1)); break ;; esac
        done
    done
    log "ipset: удалено сетов $_n."
}

# 7. ВНЕШНИЙ НАКОПИТЕЛЬ — только на purge и только СВОЙ подкаталог. Флешка чужая: на ней лежат
#    файлы человека, и «полное удаление» роутера не даёт нам права трогать что-то, кроме
#    enodia-store. Идём ДО `rm -rf $ENODIA_DIR`: путь к хранилищу знает маркер, который лежит внутри
#    каталога — снесём каталог первым и потеряем адрес, оставив 13 МБ бинарей сиротами.
#    Накопителя нет (выдернут) — молча пропускаем: удаление роутера не должно упираться в флешку.
#    Имя подкаталога и своей точки монтирования берём из store-lib.sh ($STORE_SUB/$STORE_MNT), а не
#    литералами: их же знает движок, и третья копия строки «enodia-store» разъехалась бы первой.
#    ПРЕЖНИЕ ИМЕНА ЗНАЕМ ТОЖЕ ($STORE_SUB_OLD/$STORE_MNT_OLD): каталог лежит на ЧУЖОМ диске, и
#    переименование, не доехавшее до масок снятия, оставляет его там навсегда — ровно то, что уже
#    случилось с `awg-custom.conf`, пережившим `purge`. Флешку не форматируем: сносим ТОЛЬКО тот
#    каталог, на который смотрит маркер, и только если он назван одним из ДВУХ наших имён.
step_store() {
    if [ "${UN_LOST_STORE:-0}" = 1 ]; then
        log "Режим без накопителя: внешний накопитель не трогаю."
        return 0
    fi
    _sr=$(store_root)
    if [ -z "$_sr" ]; then
        # Admission can refuse a mounted store. Preserve the installation and
        # its marker in that case so a later purge can be retried.
        if [ -n "$STORE_MARK" ] && [ -f "$STORE_MARK" ]; then
            IFS= read -r _sr < "$STORE_MARK" || :
            if [ -n "$_sr" ] && fs_of_mount "${_sr%/*}" >/dev/null; then
                log "Хранилище недоступно для безопасного удаления: $_sr."
                return 1
            fi
        fi
        log "Внешний накопитель: не подключён — на нём ничего не трогаю."
        return 0
    fi
    if ! mount_tree_clear "$_sr" "$_sr"; then
        log "В хранилище $_sr есть отдельное монтирование. Полное удаление остановлено."
        return 1
    fi
    if command -v internal_store_path >/dev/null 2>&1 && internal_store_path "$_sr"; then
        internal_store_safe "$_sr" || { log "Внутреннее хранилище недоступно: $_sr."; return 1; }
        rm -rf "$_sr" 2>/dev/null || { log "Не удалось удалить хранилище $_sr."; return 1; }
        log "Внутреннее хранилище $_sr удалено."
        return 0
    fi
    _ssub=
    case "$_sr" in */"$STORE_SUB") _ssub="$STORE_SUB" ;; esac
    if [ -z "$_ssub" ] && [ -n "$STORE_SUB_OLD" ]; then
        case "$_sr" in */"$STORE_SUB_OLD") _ssub="$STORE_SUB_OLD" ;; esac
    fi
    [ -n "$_ssub" ] || { log "Внешний накопитель: неожиданный путь ($_sr) — не трогаю."; return 0; }
    _mp=${_sr%/$_ssub}
    rm -rf "$_sr" 2>/dev/null
    if [ -d "$_sr" ]; then log "Внешний накопитель: $_sr удалить не вышло."; return 1
    else log "Внешний накопитель: хранилище $_sr удалено, остальное на флешке не тронуто."; fi
    # Свою точку монтирования отпускаем, стоковую (/mnt/usb-*) не трогаем: её монтировали не мы.
    # Своих имён два — прежнее оставленное монтирование держало бы ФС занятой и после удаления.
    # Пустой $STORE_MNT_OLD (нет store-lib.sh, работает шим) даёт пустой шаблон: он не совпадёт
    # с непустым $_mp никогда, отдельного гарда не нужно. `return 0` — чтобы итог шага не зависел
    # от кода `umount` (точку могли размонтировать раньше нас): шаги снятия best-effort и
    # намеренно молчаливы, вердикт даёт step_verify ПО ФАКТУ, а не по их кодам.
    case "$_mp" in
        "$STORE_MNT"|"$STORE_MNT_OLD") umount "$_mp" 2>/dev/null ;;
    esac
    return 0
}

# 8. ПРОВЕРКА ПО ФАКТУ — сняли ли на самом деле. Раньше `deactivate` ВСЕГДА писал `OK` и
#    возвращал 0, а `FAIL` не писался нигде и никогда: любой провал (cron не переписался, демон
#    пережил KILL, сниппет dnsmasq не удалился) доезжал до человека как бодрое «VPN снят, интернет
#    идёт напрямую» — и он шёл искать причину куда угодно, только не сюда. Судим НЕ по кодам шагов
#    (они best-effort и намеренно молчаливы — упавший шаг не должен обрывать снятие), а по
#    состоянию системы ПОСЛЕ них: что из нашего ещё живо.
#    Список проверок — зеркало списков сноса выше; новая цепочка/сет/сниппет добавляется ТАМ и
#    проверяется здесь автоматически, отдельного перечня заводить не нужно.
step_verify() {      # $1 = дополнительные демоны (как у step_daemons) ; $2 = keep → см. CRON_PANEL
    _left=""
    if [ -f "$ENODIA_DIR/dns-scan.sh" ]; then
        sh "$ENODIA_DIR/dns-scan.sh" verify || _left="$_left dns-scan"
    fi
    if [ -f "$ENODIA_DIR/transport-awg.sh" ]; then
        sh "$ENODIA_DIR/transport-awg.sh" try-reap verify || _left="$_left awgt0"
    fi
    # Цепочки. Код `-C`/`-L` у iptables трёхзначен (грабля проекта): 0 = цепочка есть, 1 = нет,
    # прочее (4 = xtables-лок) = «не смог проверить» — и молчать об этом нельзя, иначе занятый
    # лок читался бы как «всё чисто». `-w 5` даёт шанс дождаться лока прежде, чем сдаться.
    for _c in $CHAINS_MANGLE; do
        iptables -t mangle -n -L "$_c" >/dev/null 2>&1
        case $? in 0) _left="$_left mangle/$_c" ;; 1) ;; *) _left="$_left mangle/$_c(?)" ;; esac
    done
    for _c in $CHAINS_FILTER; do
        iptables -n -L "$_c" >/dev/null 2>&1
        case $? in 0) _left="$_left filter/$_c" ;; 1) ;; *) _left="$_left filter/$_c(?)" ;; esac
    done
    for _c in $CHAINS_NAT; do
        iptables -t nat -n -L "$_c" >/dev/null 2>&1
        case $? in 0) _left="$_left nat/$_c" ;; 1) ;; *) _left="$_left nat/$_c(?)" ;; esac
    done
    # Маркировка без цепочек так же смертельна: живое `ip rule` в нашу таблицу = трафик уходит
    # в несуществующую несущую (чёрная дыра вместо «прямого режима»).
    [ -z "$(un_policy_rows)" ] || _left="$_left ip-rule"
    # Гостевые правила (см. $GUEST_*_SHOW) вердикт тоже касаются: доборка их снимает, значит
    # уцелевшее = снятие отработало не до конца, а не «так и было».
    ip rule show 2>/dev/null | grep -q "$GUEST_RULE_SHOW" && _left="$_left ip-rule/guest"
    ip rule show 2>/dev/null | grep -q "$GUEST_BYPASS_SHOW" && _left="$_left ip-rule/guest-bypass"
    ip rule show 2>/dev/null | grep -q "$GUEST_DNS_SHOW" && _left="$_left ip-rule/guest-dns"
    for _if in $IFACES; do ip link show "$_if" >/dev/null 2>&1 && _left="$_left iface/$_if"; done
    # `_dl`, а НЕ `_dp`: этим именем крутит цикл внутри daemons_pids. Подстановка команды бежит в
    # субшелле и нас бы не задела, но имя, совпадающее с внутренним у callee, — та самая мина,
    # которую в busybox sh (нет `local`) уже подрывали в srv_rules.
    _mq_left=""
    # Claims survive a dead client, and a damaged plugin cannot answer for them.
    for _mq_dir in /tmp/enodia-masque-main /tmp/enodia-masque-s[2-9] /tmp/enodia-masque-s1[0-3]; do
        [ -e "$_mq_dir/claim" ] || [ -L "$_mq_dir/claim" ] || [ -e "$_mq_dir/live" ] || [ -L "$_mq_dir/live" ] || continue
        _mq_left=claim; break
    done
    [ -n "$_mq_left" ] || [ -z "$(daemons_pids "" masque)" ] || _mq_left=live
    [ -z "$_mq_left" ] || _left="$_left MASQUE"
    _tt_left=""
    if [ -f "$ENODIA_DIR/transport-trusttunnel.sh" ]; then
        for _tt_un in 0 2 3 4 5 6 7 8 9 10 11 12 13; do
            if sh "$ENODIA_DIR/transport-trusttunnel.sh" owned "${_tt_un#0}"; then
                _left="$_left iface/tt$_tt_un"
                _tt_left="$_tt_left tt$_tt_un"
            fi
        done
    fi
    _dl=$(daemons_pids "$1")
    [ -n "$_dl" ] && _left="$_left демоны($(echo "$_dl" | tr '\n' ',' | sed 's/,$//'))"
    if grep -q " ${IMG_ROOT:-/tmp/enodia-img}/" "${ENODIA_MOUNTS:-${MOUNTS:-/proc/mounts}}" 2>/dev/null; then
        _left="$_left образы(${IMG_ROOT:-/tmp/enodia-img})"
    fi
    _ih=$(img_holders_pids)
    [ -n "$_ih" ] && _left="$_left образы-держатели($(echo "$_ih" | tr '\n' ',' | sed 's/,$//'))"
    # Строку панели, оставленную намеренно, считать «не снятым» нельзя: иначе честная деактивация
    # подписывалась бы вердиктом FAIL, а человек шёл искать несуществующий недоснятый хвост.
    if [ "$2" = keep ]; then _cn=$(cron_ours /etc/crontabs/root 2>/dev/null | grep -vcF "$CRON_PANEL")
    else _cn=$(cron_ours -c /etc/crontabs/root 2>/dev/null); fi
    case "$_cn" in ''|*[!0-9]*) _cn=0 ;; esac
    [ "$_cn" = 0 ] || _left="$_left cron($_cn)"
    # The stock settings backup the person turned off through us: purge puts the flag back (step_stockbak) and the owner drops its
    # marker only after that — a marker still here = the router left with a stock setting we changed. Not on deactivate (keep):
    # files and settings stay, the person's choice with them.
    [ "$2" = keep ] || { [ -f "$ENODIA_STATE/.stock-backup-off" ] && _left="$_left копия-настроек-прошивки"; }
    # Wired LAN TSO (net-tune.sh wired-tso): purge restores each port's recorded original value (step_wiredtso) and removes both
    # files only after readback matches — a leftover flag or record means at least one port was not returned to stock.
    [ "$2" = keep ] || { if [ -f "$ENODIA_STATE/.wired-tso-off" ] || [ -f "$ENODIA_STATE/.wired-tso-orig" ]; then _left="$_left wired-tso"; fi; }
    # Сниппеты dnsmasq — самое дорогое из уцелевшего: наш 00-upstream.conf ЗАПИРАЕТ upstream в
    # туннель, которого больше нет, то есть «деактивация» оставила бы сеть вообще без DNS.
    _dso=$(dnsmasq_ours)
    while IFS= read -r _f; do
        [ -n "$_f" ] || continue
        if [ "$2" = keep ] && [ "${_f##*/}" = "$DNSMASQ_KEEP" ]; then continue; fi
        _left="$_left dnsmasq/$_f"
    done <<EOF
$_dso
EOF
    # Уцелевший ipset — это не «лишние килобайты в ядре», а СЛЕД: сет не удаляется, пока на него
    # ссылается хоть одно правило, значит правило пережило снятие.
    for _s in $(ipset list -n 2>/dev/null); do
        for _pref in $SET_PREFIXES; do
            case "$_s" in "$_pref"*) _left="$_left ipset/$_s"; break ;; esac
        done
    done
    # Тем же критерием, каким доборка сносила, спрашиваем «осталось ли». Цепочки выше проверяются
    # ПОИМЁННО и ловят только известные имена — а доборка берёт и наследие ранних версий, и
    # одиночные правила в стоковых цепочках, у которых своей цепочки нет вовсе.
    _sw=$(sweep_run count "$2") || _left="$_left iptables(?)"
    case "$_sw" in ''|0) ;; *) _left="$_left правила($_sw)" ;; esac
    # The PC wizard updates only this file. An older src-list can mistake another queue for 212.
    # A table in the kernel's list exists already; querying it cannot autoload raw on stock firmware.
    if [ -e /proc/net/ip_tables_names ]; then
        _tables=$(cat /proc/net/ip_tables_names) || _left="$_left iptables(?)"
        if printf '%s\n' "$_tables" | grep -qx raw; then
            _raw=$(iptables -t raw -S) || _left="$_left NFQUEUE(?)"
            if printf '%s\n' "$_raw" | grep -Eq '^-A ENODIA_NFQ_RAW .* --helper enodia_noflow( |$)'; then
                _left="$_left NFQUEUE"
            fi
        fi
    fi
    # Строка сида в /etc/hosts переживает всё остальное и продолжает прибивать домен к нашему
    # старому адресу для КАЖДОГО процесса на роутере (Go читает hosts раньше резолвера).
    grep -qF "$HOSTS_TAG" /etc/hosts 2>/dev/null && _left="$_left /etc/hosts"
    # Наша строка conf-dir в конфиге демона — ОТДЕЛЬНОЙ строкой лога, а НЕ в `_left`, и это не
    # мягкотелость. `_left` = «часть ОБВЯЗКИ пережила снятие»: он печатает совет перезагрузиться и
    # отдаёт код 1, который панель и программа на ПК читают как «удаление не удалось». Здесь же
    # остаток КОСМЕТИЧЕСКИЙ — каталог пуст, демон читает пустоту, ничего не сломано, — а ребут его
    # на UBIFS-моделях и не уберёт. Случиться это может от забитого флеша (перезапись не прошла) или
    # от heal, успевшего дописать строку обратно; в обоих случаях честнее назвать факт, чем
    # объявлять чистое удаление провалившимся. Спрашиваем тем же критерием, что и снятие: непустой
    # каталог значит, что строку держит не наш файл, и оставить её ПРАВИЛЬНО. В `keep` не задаём —
    # там она нужна и остаётся намеренно.
    if [ "$2" != keep ] && dnsdir_empty && dnsconf_ours; then
        log "Мелочь: наша строка в $DNSMASQ_CONF осталась (перезапись не прошла). Ничего не ломает; убрать вручную: grep -v '$DNSMASQ_LINE'."
    fi
    # Зона firewall — по той же мерке и ОТДЕЛЬНОЙ строкой, а не в `_left`: остаток косметический
    # (зона указывает на несуществующий awg0, трафика не трогает), ребут его не уберёт, а объявлять
    # из-за него удаление провалившимся значило бы врать в другую сторону. В `keep` не спрашиваем —
    # там зона остаётся намеренно.
    if [ "$2" != keep ] && fwzone_ours; then
        log "Мелочь: зона '$FW_ZONE' в /etc/config/firewall осталась (uci не отдал запись). Трафика не трогает; убрать вручную: uci delete firewall.$FW_ZONE && uci commit firewall."
    fi
    if [ -n "$_left" ]; then
        log "Проверка не пройдена:$_left"
        return 1
    fi
    log "Проверка: правил, марок, демонов, cron-строк и сниппетов dnsmasq не осталось."
    return 0
}

# --- ВЕРБЫ -----------------------------------------------------------------------------

# СНЯТИЕ И УСТАНОВКА КОДА ВЗАИМОИСКЛЮЧАЮТСЯ (ревью ветки pkg-update, круг 2). Установщик посреди purge пересоздаёт снесённые
# каталоги (замена кладёт файл с `mkdir -p`) и, успей его install.sh, возвращает cron, бутстрап и панель: половина дерева кода на
# роутере, про который отчёт сказал «стоковый»; посреди деактивации install.sh будит сторожа и heal на «снятом» роутере.
# Ответ «идёт ли» — у владельцев (daemon-lib.sh::pkg_install_alive, апдейтер `upd-busy`); печатает причину, код 0 = занят.
un_busy() {
    if pkg_install_alive; then echo "идёт установка кода"; return 0; fi
    if [ -f "$ENODIA_DIR/gh-update.sh" ] && sh "$ENODIA_DIR/gh-update.sh" upd-busy >/dev/null 2>&1; then
        echo "идёт обновление или откат кода"; return 0
    fi
    return 1
}
# Гард снятия. Свой пид — ПЕРВЫМ, вопрос — ВТОРЫМ: установщик делает то же в обратном порядке сторон (лок, потом вопрос про нас),
# и из двух стартовавших разом хотя бы один видит другого — дойти до конца вдвоём они не могут. У снятия из панели пидфайл уже
# записал CGI (тем же pid), у снятия с ПК его иначе не было вовсе. Отказ — КОДОМ 4 у вербов снятия (не 1 «сняли не всё»): по нему
# ПК говорит «роутер занят», а не советует перезагрузку посреди живой установки (ревью ветки, круг 3).
un_gate() {   # $1 — имя снятия для отчёта
    echo $$ > "$UN_PID" 2>/dev/null
    if command -v mod_recovery_guard >/dev/null 2>&1 && ! mod_recovery_guard; then
        rm -f "$UN_PID"
        return 1
    fi
    _ubw=$(un_busy) || return 0
    rm -f "$UN_PID" 2>/dev/null
    : > "$REPORT"
    set_state FAIL
    log "ОТМЕНЕНО ($1): $_ubw — снятие посреди неё оставило бы половину системы. Ничего не тронуто; дождитесь конца и повторите."
    return 1
}

cmd_deactivate() {
    un_gate "деактивация" || return 4
    : > "$REPORT"
    set_state RUNNING
    # Publish the same intent as the panel toggle before teardown so the watchdog and heal do not
    # revive the VPN. The panel toggle still brings back the rules and schedule via cron-restore.
    mkdir -p "$ENODIA_STATE" 2>/dev/null
    : > "$ENODIA_STATE/.vpn-deactivated" || { set_state FAIL; return 1; }
    if command -v lbl_off_write >/dev/null 2>&1; then
        lbl_off_write "$ENODIA_STATE/.vpn-off" deactivate
    else
        lbl_commit_out "$ENODIA_STATE/.vpn-off" date +%s
    fi || :
    # «ДОСТУП ДОМОЙ» ВКЛЮЧЁН — ЭТО НАСТРОЙКА, А НЕ ОБВЯЗКА. `vpn-server.sh down` гасит сервер и стирает флаг `server/.on` (для
    # тумблера панели это и есть «выключить»), а «включить обратно» (`heal.sh replay`) поднимает сервер только по флагу — после
    # деактивации телефон больше не заходил домой и после включения (ревью шага 6d). Демон и правила снимаем, флаг возвращаем.
    # …в том числе ОТЛОЖЕННЫЙ прошлой деактивацией (`.on-deact`): «Повторить» после FAIL снимал бы его `vpn-server.sh down`, и после
    # «Включить VPN» телефон домой больше не заходил (ревью шага 6d, круг 3).
    _srv_on=0; if [ -f "$ENODIA_STATE/server/.on" ] || [ -f "$ENODIA_STATE/server/.on-deact" ]; then _srv_on=1; fi
    log "=== ДЕАКТИВАЦИЯ: снимаю обвязку VPN, файлы и настройки ОСТАВЛЯЮ ==="
    step_jobs || { set_state FAIL; return 1; }           # ПЕРВЫМ: фоновая задача, убитая позже, успела бы переиграть снятое
    step_rules
    [ ! -f "$ENODIA_DIR/events.sh" ] || daemon_fork_sh "" "$ENODIA_DIR/events.sh" add vpn-off 0 deactivate || :
    # Намерение — ПОД ДРУГИМ ИМЕНЕМ (`server/.on-deact`): под `.on` его видят сторож и heal, и первое же горячее подключение
    # накопителя (hotplug-tick → тик сторожа, в `full` — heal целиком) поднимало сервер с портом наружу на роутере, про который экран
    # сказал «снято»; план и экран «Доступ домой» при этом звали его включённым (ревью шага 6d, круг 2). Обратно в `.on` его
    # превращает только «включить обратно» — `cron-restore` (зовут `vpn-toggle on` и `transport switch`), а поднимает `heal.sh replay`.
    # Right after `step_rules` (its `vpn-server.sh down` removed both flags), before any step that can refuse: a FAIL return below
    # would otherwise lose the setting — the retry reads `_srv_on=0`.
    if [ "$_srv_on" = 1 ] && [ -d "$ENODIA_STATE/server" ]; then : > "$ENODIA_STATE/server/.on-deact"; fi
    # `keep` — область снятия: панель (её цепочки, её cron-строка) и закрепление адресов в локалке
    # к обвязке VPN не относятся, см. CRON_PANEL. Тот же аргумент обязан дойти до ВЕРДИКТА, иначе
    # оставленное намеренно вернулось бы строкой «НЕ СНЯТО».
    step_sweep keep     # то, что владелец не снял (его может не быть — ранние версии)
    step_daemons
    step_img_unmount
    step_nfq_platform || return 1
    step_sets
    step_cron keep
    step_dnsmasq keep
    step_hosts          # ДО вердикта: он про hosts спрашивает
    step_carrier_marks  # after daemons and cron: no tick is left to write them again
    # RAM-след при деактивации НЕ чистим СОЗНАТЕЛЬНО: система остаётся установленной, логи и штампы
    # ещё нужны для разбора. Единственное, что снималось тут раньше, — сид в /etc/hosts, и у него
    # теперь свой шаг выше; вызов `step_ram` без `full` стал бы пустым, а читался бы как работа.
    if ! step_verify "" keep; then
        set_state FAIL
        log "Полное отключение VPN не подтверждено. Подробности проверки приведены выше."
        log "Интернет может идти всё ещё через VPN или не идти вовсе. Повторите деактивацию;"
        log "не помогло — перезагрузите роутер (правила живут в RAM и на буте их ставит cron, который снят)."
        return 1
    fi
    set_state OK
    log "Готово. VPN снят, интернет идёт напрямую через провайдера."
    log "Файлы и настройки на месте ($ENODIA_DIR), панель работает (и переживёт ребут) — вернуть всё"
    log "можно оттуда же: «включить» вернёт правила, настройки подсистем и расписание."
    return 0
}

step_stocksvc() {
    [ -s "$ENODIA_STATE/.stock-svc" ] || return 0
    if [ -f "$ENODIA_DIR/stock-svc.sh" ] && sh "$ENODIA_DIR/stock-svc.sh" return-all >> "$REPORT" 2>&1; then
        return 0
    fi
    log "Не удалось вернуть службы прошивки. Повторите удаление."
    set_state FAIL
    return 1
}

# A preview can outlive an unplug/replug. Verify flash paths and reject a
# mounted store before taking the uninstall lock or starting teardown.
un_lost_store_missing() {
    [ -f "$ENODIA_BOOT/boot.sh" ] && [ -f "$UN_HERE/boot.sh" ] &&
        command -v fs_of_mount >/dev/null 2>&1 || return 1
    [ -r "$MOUNTS" ] || return 1
    _ulm_paths=$(sh "$UN_HERE/boot.sh" paths mounted 2>/dev/null)
    for _ulm_line in mode=none "data_dir=$ENODIA_DIR" "data_state=$ENODIA_STATE" "data_bin=$ENODIA_BIN"; do
        printf '%s\n' "$_ulm_paths" | grep -Fxq "$_ulm_line" || return 1
    done
    if [ -f "$STORE_MARK" ]; then
        IFS= read -r _ulm_store < "$STORE_MARK" || [ -n "$_ulm_store" ] || return 1
        case "$_ulm_store" in
            /*/*) if fs_of_mount "${_ulm_store%/*}" >/dev/null; then return 1; fi ;;
            *) return 1 ;;
        esac
    fi
    return 0
}

step_wiredtso() {
    if [ ! -f "$ENODIA_STATE/.wired-tso-off" ] && [ ! -f "$ENODIA_STATE/.wired-tso-orig" ]; then
        return 0
    fi
    if [ -f "$ENODIA_DIR/net-tune.sh" ]; then
        # The owner restores direct ports and retires VLAN-parent state without changing the NIC.
        _un_wt_rc=0
        _un_wt_reply=$(sh "$ENODIA_DIR/net-tune.sh" wired-tso on 2>&1) || _un_wt_rc=$?
        printf '%s\n' "$_un_wt_reply" >> "$REPORT"
        if [ "$_un_wt_rc" -ne 0 ]; then
            log "Проводные порты (TSO): вернуть прежние значения не удалось (подробности выше)."
        elif printf '%s\n' "$_un_wt_reply" | grep -qx 'result=retired'; then
            log "Проводные порты (TSO): настройка сброшена без изменения портов."
        elif printf '%s\n' "$_un_wt_reply" | grep -q '^restored=.'; then
            log "Проводные порты (TSO): прежние значения возвращены."
        else
            log "Проводные порты (TSO): настройка сброшена."
        fi
    else
        log "Проводные порты (TSO): владельца net-tune.sh нет — прежние значения портов не возвращены."
    fi
    return 0
}

cmd_purge() {
    if [ "$UN_LOST_STORE" = 1 ] && ! un_lost_store_missing; then
        echo "Не подтверждено, что накопитель отсутствует. Удаление не начато."
        return 5
    fi
    # Гард — и до прыжка в /tmp (копия не нужна, если снимать нельзя), и после: exec сохраняет pid, а пидфайл перепишется тем же.
    un_gate "полное удаление" || return 4
    # Перепрыгиваем в /tmp: дальше мы стираем каталог, в котором лежим (busybox sh дочитывает
    # скрипт по ходу выполнения — снести файл из-под себя = оборвать удаление на середине).
    if [ "$0" != "$SELF" ]; then
        cp "$0" "$SELF" 2>/dev/null && chmod +x "$SELF" 2>/dev/null
        # `-s`, а не `-x`: запускаем себя через `sh "$SELF"` (бит не нужен), а проверить надо
        # ровно то, о чём говорит сообщение — что копия ДОЕХАЛА и не пуста. С `-x` провалившийся
        # chmod отменял бы полное удаление при целой копии, и человек читал бы «не смог
        # скопировать» про файл, который на месте.
        [ -s "$SELF" ] || { log "не смог скопировать себя в $SELF — полное удаление отменено"; return 1; }
        ENODIA_UN_HERE=$UN_HERE ENODIA_LOST_STORE=$UN_LOST_STORE exec sh "$SELF" purge
    fi
    : > "$REPORT"
    set_state RUNNING
    log "=== ПОЛНОЕ УДАЛЕНИЕ: обвязка + панель + файлы ==="
    if [ -s "$ENODIA_STATE/.masque-profile" ] || [ -s "$ENODIA_STATE/.masque-pending/receipt" ]; then
        log "Регистрация WARP · MASQUE в Cloudflare не удалена. Удаляются только данные на роутере."
    fi
    if [ -d "$ENODIA_STATE" ]; then
        : > "$ENODIA_STATE/.vpn-deactivated" || { set_state FAIL; return 1; }
    fi
    # --- Stage 1: reversible teardown & pre-panel gates (HTTP :8088, HTTPS :8443, PANEL_WAN*,
    #     panel cron line, 05-dhcp-static.conf, dnsmasq conf-dir and firewall zone stay intact) ---
    step_panel_preflight || { set_state FAIL; return 1; }
    step_jobs || { set_state FAIL; return 1; }           # ПЕРВЫМ: иначе доживающая задача пересоздаёт сеты и сниппеты ПОСЛЕ нас
    step_stocksvc || return 1
    if [ -f "$ENODIA_STATE/.stocklogs-mode" ] || [ -f "$ENODIA_STATE/.stocklogs-original" ]; then
        if ! sh "$ENODIA_DIR/clean.sh" stocklogs-restore >> "$REPORT" 2>&1; then
            log "Не удалось вернуть правило системного лога. Повторите удаление."
            set_state FAIL
            return 1
        fi
    fi
    step_rules
    step_sweep keep     # PANEL_WAN* stays alive until step_panel succeeds (WAN HTTPS verdict)
    step_daemons        # panel-tls stays alive until step_panel succeeds (HTTPS :8443 verdict)
    step_img_unmount
    step_nfq_platform full || return 1
    step_sets
    step_cron keep      # panel cron stays intact until step_panel succeeds (survives reboot on FAIL)
    step_dnsmasq keep   # 05-dhcp-static and conf-dir stay intact until step_panel succeeds
    step_hosts          # ДО вердикта: RAM-след ниже идёт последним, а вердикт про hosts спрашивает
    _vr=0
    step_verify "" keep || { _vr=1; set_state FAIL; }
    if [ -n "$_mq_left" ]; then
        log "WARP · MASQUE ещё не снят. Повторите удаление."
        set_state FAIL
        return 1
    fi
    if [ -n "$_tt_left" ]; then
        log "Интерфейсы TrustTunnel${_tt_left} остались в системе. Повторите удаление."
        set_state FAIL
        return 1
    fi
    for _od in "$ENODIA_STATE" "$ENODIA_BIN" "$ENODIA_BOOT" "$ENODIA_DIR"; do
        [ -d "$_od" ] || continue
        if ! mount_tree_clear "$_od" "$_od"; then
            log "Не удалось подтвердить границы монтирования $_od. Полное удаление остановлено."
            set_state FAIL; return 1
        fi
    done
    # --- Stage 2: point of no return (panel shutdown -> purge-only cleanup -> file deletion) ---
    # A live panel can still launch jobs. Preserve panel HTTP/HTTPS, panel cron, conf-dir,
    # firewall zone and all files until panel shutdown is confirmed.
    step_panel || { set_state FAIL; return 1; }
    step_panel_finish
    step_sweep
    step_daemons "$DAEMONS_PURGE"
    step_img_unmount
    step_cron
    step_dnsmasq
    step_fwzone         # ДО вердикта: он про uci-след спрашивает (и только purge — см. шаг 4b)
    step_stockbak       # ДО вердикта и ДО сноса каталога настроек: метка «выключена вами» лежит там
    step_wiredtso       # ДО вердикта и ДО сноса каталога настроек: прежние значения TSO портов лежат там
    # Проверяем ДО стирания каталога: `set_state` пишет ВНУТРЬ $ENODIA_DIR, после rm писать будет
    # некуда, а отметка «снялось не всё» нужна ровно тому, кто потом придёт разбираться.
    step_verify "$DAEMONS_PURGE" || { _vr=1; set_state FAIL; }
    [ -z "$_mq_left" ] || return 1
    fwzone_reload       # ПОСЛЕ вердикта: reload смывает iptables и сделал бы его слепым
    step_hotplug
    # ВТОРОЙ проход по фоновым заданиям — и он не дубль. Первый бежит ДО снятия правил, но панель
    # живёт до `step_panel` выше, а снятие длится десятки секунд: человек, нажавший «Удалить», в
    # это время волен открыть гео-экран или «Обновить списки», и CGI родит фоновый прогон уже
    # ПОСЛЕ первой зачистки. Итог был бы ровно тот, что чинит этот шаг: задача переживает удаление
    # и пересоздаёт сеты и сниппеты. Здесь панель уже мертва — породить новое некому.
    step_jobs || { set_state FAIL; return 1; }
    for _od in "$ENODIA_STATE" "$ENODIA_BIN" "$ENODIA_BOOT" "$ENODIA_DIR"; do
        [ -d "$_od" ] || continue
        if ! mount_tree_clear "$_od" "$_od"; then
            log "Не удалось подтвердить границы монтирования $_od. Полное удаление остановлено."
            set_state FAIL; return 1
        fi
    done
    step_store || { set_state FAIL; return 1; }
    # RAM-след — ПОСЛЕДНИМ из чисток и обязательно ПОСЛЕ step_panel: пидфайл панели лежит в /tmp,
    # и снеси мы его раньше, `web-ui.sh stop` не нашёл бы, кого гасить, — uhttpd пережил бы
    # «полное удаление» и держал порт 8088 без единого файла за спиной.
    step_ram full
    # The private Proton upload and its measurements live inside ENODIA_STATE.
    # Порядок: настройки и бинари ПЕРЕД кодом. Скрипт исполняется из каталога кода, и снеся
    # его первым, мы рискуем остаться без собственного продолжения; заодно провал на любом
    # из каталогов виден до того, как чинить станет нечем.
    for _od in "$ENODIA_STATE" "$ENODIA_BIN" "$ENODIA_BOOT" "$ENODIA_DIR"; do
        [ -d "$_od" ] || continue
        mount_tree_clear "$_od" "$_od" || { set_state FAIL; return 1; }
        rm -rf "$_od" 2>/dev/null
        if [ -d "$_od" ]; then
            log "ВНИМАНИЕ: $_od удалить не вышло (занят?). Повторите: rm -rf $_od"
            return 1
        fi
    done
    # РОДИТЕЛЬСКИЙ каталог тоже наш: `/data/usr/app` заводит установщик (`mkdir -p $ENODIA_DIR`), в
    # стоке этого пути нет — проверено грепом по `/usr/sbin`, `/usr/bin`, `/etc/init.d` на AX3600
    # 16.08.2026. Пустая папка на ФЛЕШЕ переживает ребут, то есть «вернулся к стоковому» было
    # неправдой ровно на один каталог. `rmdir` — сам себе гард: непустой он не возьмёт, поэтому
    # ошибиться и снести чужое нельзя. ВЫШЕ НЕ ЛЕЗЕМ: рядом в `/data/usr` лежит стоковый `log/`
    # (тот самый `/data/usr/log/messages`, единственный лог, переживающий ребут) — там `rmdir`
    # честно провалится, но и пробовать незачем.
    # В РАСКЛАДКЕ «ВСЁ НА НАКОПИТЕЛЕ» ФЛЕШ ДЕРЖИТ НЕ КАТАЛОГ КОДА: родитель $ENODIA_DIR там — хранилище на флешке
    # (его уже снял step_store), а на флеше рядом с бутстрапом лежат пустые двойники прежних путей
    # (`enodia-state`, `enodia-bin` — заводит установщик до переезда; замер BE7000 23.09.2026). Их `rm -rf` выше не
    # видит (переменные смотрят на накопитель), и «вернулся к стоковому» оставалось неправдой на три каталога. Снимаем
    # их `rmdir` — только ПУСТЫЕ: наполненный двойник чужим не станет, но и сносить вслепую то, что мы не клали, нельзя.
    _bpar=${ENODIA_BOOT%/*}
    for _par in "$_bpar/enodia" "$_bpar/enodia-state" "$_bpar/enodia-bin" "$_bpar" "${ENODIA_DIR%/*}"; do
        case "$_par" in
            ''|/|/data|/data/usr|/*/) ;;              # страховка от обрезки до корня системных путей
            *) [ -d "$_par" ] && rmdir "$_par" 2>/dev/null && log "Пустой каталог $_par убран." ;;
        esac
    done
    log "Каталоги $ENODIA_DIR, $ENODIA_STATE, $ENODIA_BIN и $ENODIA_BOOT удалены. Роутер вернулся к стоковому состоянию."
    log "Отчёт: $REPORT (панели уже нет — читать по SSH)."
    # Файлы стёрты, а правила/демоны пережили снятие — самый неприятный исход: чинить их уже
    # нечем (скриптов нет), и единственный честный совет — ребут, после которого RAM-правила
    # исчезнут сами, а поднять их будет некому (cron снят).
    [ "$_vr" = 0 ] || { log "Файлы удалены. Полная очистка сетевых настроек не подтверждена. Подробности проверки приведены выше."; return 1; }
    return 0
}

# «Zapret будет снят» — вопрос НЕ про бинарь на диске. Судили по `-x nfqws`, а его кладёт
# бутстрап ПК на КАЖДОЙ установке (десинк — ещё и аварийный канал до GitHub), поэтому экран
# подтверждения обещал снять Zapret даже там, где его не включали ни разу, — и на AX3600, где
# ядро 4.4 без NFQUEUE и десинк невозможен ВООБЩЕ. Человек читает это как «у меня стояло».
# Владелец ответа один — `zapret.sh wired`. Код 2 = копия скрипта СТАРШЕ верба (не «нет»!) ⇒
# только тогда судим сами, по следу в ядре: наш jump в mangle и флаг транспорта.
zapret_live() {
    if [ -f "$ENODIA_DIR/zapret.sh" ]; then
        sh "$ENODIA_DIR/zapret.sh" wired >/dev/null 2>&1
        _zrc=$?
        [ "$_zrc" = 0 ] && return 0
        [ "$_zrc" = 1 ] && return 1
    fi
    [ -f "$ENODIA_STATE/.zapret-on" ] && return 0
    iptables -t mangle -S PREROUTING 2>/dev/null | grep -q ENODIA_ZAPRET
}

# Наше на роутере, что человек ищет глазами, — для «Диагностики установки» ПК (enodia.py): cron-строки и
# сниппеты dnsmasq ТЕМИ ЖЕ ответами, какими их снимает удаление. Свои регулярки ПК не знали строки подписок
# и сниппетов гео/групп (замер BE7000 30.09.2026: пять строк cron из шести, два сниппета из шести). Только ЧТЕНИЕ.
cmd_ours() {
    echo "cron:"
    _oc=$(cron_ours /etc/crontabs/root 2>/dev/null)
    if [ -n "$_oc" ]; then printf '%s\n' "$_oc"; else echo "  (пусто — после ребута ничего не поднимется)"; fi
    echo "dnsmasq:"
    _od=$(dnsmasq_ours)
    [ -n "$_od" ] || echo "  (наших сниппетов нет — на установке «только панель» это норма)"
    while IFS= read -r _f; do
        [ -n "$_f" ] || continue
        ls -la "$_f" 2>/dev/null
    done <<EOF
$_od
EOF
    return 0
}

# Что будет снято — для экрана подтверждения в панели. Только ЧТЕНИЕ, ничего не трогаем.
cmd_plan() {
    _t=$(cat "$ENODIA_STATE/.transport" 2>/dev/null | tr -d ' \r\n')
    _slots=0
    [ -s "$ENODIA_STATE/.slots" ] && _slots=$(grep -c . "$ENODIA_STATE/.slots" 2>/dev/null)
    case "$_slots" in ''|*[!0-9]*) _slots=0 ;; esac
    _cron=0
    [ -f /etc/crontabs/root ] && _cron=$(cron_ours -c /etc/crontabs/root 2>/dev/null)
    case "$_cron" in ''|*[!0-9]*) _cron=0 ;; esac
    # `-x` обязателен (инвариант проекта, clean.sh): без него чужая ФС, смонтированная
    # внутрь каталога, попадает в счёт и экран подтверждения обещает освободить не своё.
    _size=$(du -xsk "$ENODIA_DIR" 2>/dev/null | awk '{printf "%.0f", $1*1024}')
    case "$_size" in ''|*[!0-9]*) _size=0 ;; esac
    _sets=0
    for _s in $(ipset list -n 2>/dev/null); do
        for _pref in $SET_PREFIXES; do
            case "$_s" in "$_pref"*) _sets=$((_sets+1)); break ;; esac
        done
    done
    # ЗАНЯТО НА ФЛЕШЕ РОУТЕРА — не то же, что «весит каталог кода»: в раскладке «всё на накопителе» код лежит на
    # флешке, а экран подписывал его вес «Занято на флеше» (7 МБ при бутстрапе в полмегабайта). Наш след на флеше —
    # это ВСЁ под родителем бутстрапа (`/data/usr/app`: его заводит установщик, в стоке пути нет) в любой раскладке;
    # `-x` не пускает счёт на смонтированное внутрь. `size_b` остаётся прежним (панель старше поля читает его).
    _fl=$(du -xsk "${ENODIA_BOOT%/*}" 2>/dev/null | awk '{printf "%.0f", $1*1024}')
    case "$_fl" in ''|*[!0-9]*) _fl=$_size ;; esac
    printf '{"engine":true,"dir":"%s","size_b":%s,"flash_b":%s,"transport":"%s","slots":%s,"cron":%s,"sets":%s' \
        "$ENODIA_DIR" "$_size" "$_fl" "$_t" "$_slots" "$_cron" "$_sets"
    printf ',"server":%s'    "$([ -f "$ENODIA_STATE/server/.on" ] && echo true || echo false)"
    printf ',"zapret":%s'    "$(zapret_live && echo true || echo false)"
    # Накопитель — отдельной строкой экрана подтверждения: «полное удаление» унесёт и хранилище
    # на флешке, а это единственное, что удаление трогает ВНЕ роутера. Размер считаем ОТДЕЛЬНО и
    # с проверкой: пустой ответ du (путь исчез между проверкой и замером) внутри printf дал бы
    # `"store_b":,` — сломанный JSON вместо экрана подтверждения.
    _stb=0
    if store_ready; then
        _stb=$(du -xsk "$(store_root)" 2>/dev/null | awk '{printf "%.0f", $1*1024}')
        case "$_stb" in ''|*[!0-9]*) _stb=0 ;; esac
    fi
    printf ',"store":%s,"store_b":%s' "$(store_ready && echo true || echo false)" "$_stb"
    # Артефакты, которые снимет доборка по факту. Для экрана подтверждения это единственная цифра,
    # честная на ЛЮБОЙ версии: остальные поля читают наши файлы, а их на ранней установке может не
    # быть вовсе — при том, что правила в ядре стоят.
    _swp=$(sweep_run count); case "$_swp" in ''|*[!0-9]*) _swp=0 ;; esac
    printf ',"rules":%s' "$_swp"
    printf ',"hosts_seed":%s' "$(grep -qF "$HOSTS_TAG" /etc/hosts 2>/dev/null && echo true || echo false)"
    # Зона firewall в uci — ОТДЕЛЬНЫМ полем, а не внутри "rules": те правила ставит fw3 по нашей
    # записи, доборка их не видит и не должна (они помечены `!fw3:` и снимаются перезагрузкой
    # firewall, а не iptables -D). Без этого поля экран обещал «rules: 0» на роутере, где зона
    # разворачивает полтора десятка строк.
    printf ',"fwzone":%s' "$(fwzone_ours && echo true || echo false)"
    printf ',"panel_tls":%s' "$([ -f "$ENODIA_STATE/.panel-tls" ] && echo true || echo false)"
    printf ',"twofa":%s'     "$([ -f "$ENODIA_STATE/.totp" ] && echo true || echo false)"
    # Вердикт ПРОШЛОГО снятия (RUNNING|OK|FAIL|IDLE) — тем же срезом, что и факты экрана. Иначе
    # честный код возврата некуда девать: `deactivate` запускается ОТВЯЗАННО (панель гасят на
    # purge, и ответ CGI обязан уехать раньше), а значит узнать, чем всё кончилось, можно только
    # спросив состояние потом. Панель опрашивает эту строку после запуска деактивации.
    _st=$(cat "$STATE" 2>/dev/null | tr -d ' \r\n'); [ -n "$_st" ] || _st=IDLE
    printf ',"state":"%s"' "$_st"
    # ИДЁТ ЛИ СНЯТИЕ СЕЙЧАС — по ЖИВОМУ держателю, а не по строке: RUNNING лежит на флеше и переживает ребут посреди
    # снятия, и экран, открытый потом, ждал бы конца операции, которой нет. Держатель — процесс ИМЕННО uninstall.sh
    # (pid переиспользуется; тот же вопрос, что у движка компонентов — `pid_runs`, шим без библиотеки — «жив»).
    # Шаблон — со СНЯТИЕМ в argv: короткоживущие `uninstall.sh plan` и `cron-restore` (последний зовёт каждый `transport switch`) на
    # переиспользованном pid сироты отвечали бы «идёт» (ревью шага 6d, круг 2).
    _run=false
    if [ "$_st" = RUNNING ] && uninstall_alive; then _run=true; fi
    printf ',"running":%s' "$_run"
    # КАКОЕ снятие идёт — его знает только тот, кто его запустил (CGI пишет режим рядом с пидфайлом). Экран, открытый посреди снятия
    # из другой вкладки, без этого не отличал отключение от полного удаления, и мигнувший Wi-Fi превращался в «Панель удалена».
    _um=""
    if [ "$_run" = true ]; then _um=$(cat /tmp/enodia-uninstall.mode 2>/dev/null | tr -d ' \r\n'); fi
    case "$_um" in deactivate|purge) : ;; *) _um="" ;; esac
    printf ',"mode":"%s"' "$_um"
    printf '}\n'
}

un_vpn_teardown() {
    if command -v pj_vpn_teardown >/dev/null 2>&1; then
        pj_vpn_teardown "$@"
    else
        "$@"
    fi
}

case "$1" in
    plan)         cmd_plan ;;
    ours)         cmd_ours ;;
    deactivate)   un_vpn_teardown cmd_deactivate ;;
    purge)        if [ "$0" = "$SELF" ]; then un_vpn_teardown cmd_purge; else cmd_purge; fi ;;
    cron-restore) cmd_cron_restore ;;
    state)        cat "$STATE" 2>/dev/null || echo IDLE ;;
    busy)         un_busy ;;
    *) echo "usage: $0 plan | ours | deactivate | purge | cron-restore | state | busy"
       echo "  ours         — наши cron-строки и сниппеты dnsmasq (для диагностики; только чтение)"
       echo "  deactivate   — снять VPN (правила/демоны/cron/dnsmasq), файлы и панель ОСТАВИТЬ"
       echo "  purge        — то же + панель + снос каталогов кода/настроек/бинарей (роутер станет стоковым)"
       echo "  cron-restore — вернуть расписание, снятое деактивацией (зовёт vpn-toggle.sh on)"
       echo "  busy         — снимать сейчас нельзя? (идёт установка/обновление кода: печатает причину, код 0)"
       exit 2 ;;
esac
