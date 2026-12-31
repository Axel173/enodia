#!/bin/sh
# ct-lib.sh — ЕДИНСТВЕННЫЙ ответ проекта на вопрос «сбросить УЖЕ УСТАНОВЛЕННЫЕ соединения»,
# чтобы только что поставленное правило начало действовать СЕЙЧАС, а не когда сайт отвиснет сам.
# Сорсится (`. ct-lib.sh`), сам ничего не печатает и не меняет.
# Owns ONE kernel rule (`ct_mark_save`: the packet mark copied into the ct mark) — only so a flush can be scoped to one path
# (`ct_flush_slot`/`ct_flush_route`, the section below).
#
# ЗАЧЕМ ВООБЩЕ. Qualcomm NSS/ECM ускоряет уже установленные потоки в железе: пакеты такого потока
# netfilter БОЛЬШЕ НЕ ВИДИТ. Поэтому у нас инвариант: любая ветка, меняющая mangle/ipset, обязана
# сбросить соединения — иначе правило есть, а эффекта ноль (см. карту проекта, «Грабли»).
#
# ГЛАВНАЯ ГРАБЛЯ (поймано на живом AX3600 17.08.2026). Строчка `conntrack -F >/dev/null 2>&1 ||
# true` жила россыпью по двум десяткам скриптов и МОЛЧА НИЧЕГО НЕ ДЕЛАЛА на ядре 4.4: в стоковой
# прошивке AX3600 утилиты conntrack НЕТ ВООБЩЕ (`sh: conntrack: not found`; на BE7000 она есть —
# /usr/sbin/conntrack). Гасилка `|| true` превращала отсутствие инструмента в «успех», а ускоритель
# при этом жив и работает — замерено в тот же момент: `ecm_db/connection_count` = 25 ускоренных
# потоков, `front_end_ipv4_stop` = 0. То есть на целом классе роутеров КАЖДОЕ изменение правил
# доезжало только до НОВЫХ соединений, а диагностировать это было нечем: ни строчки в логе.
#
# Without the tool, `ecm_db/defunct_all` clears acceleration globally and leaves conntrack and NAT bindings intact.
# On AX3600 (29.12), the first server reply passed FORWARD and immediately reaccelerated both halves of a wired flow.
# A fresh rule that only matches the original direction can still miss the flow after the reset.
#
# ПОЧЕМУ НЕ ЗОВЁМ ЭТУ РУЧКУ ТАМ, ГДЕ УТИЛИТА ЕСТЬ: `conntrack -F` сам дёргает ECM через
# ecm_conntrack_notifier, то есть на BE7000 путь остаётся ПРЕЖНИМ БАЙТ-В-БАЙТ. Новое поведение
# появляется ровно там, где раньше не было никакого.

CT_ECM_DEFUNCT=/sys/kernel/debug/ecm/ecm_db/defunct_all   # ручка ускорителя (debugfs, root, 0644)
CT_PROC=/proc/net/nf_conntrack                            # таблица соединений — читается и без утилиты

_ct_have_tool() { command -v conntrack >/dev/null 2>&1; }

# Снять акселерацию со всех потоков. Молча возвращает 1, если ручки нет (не-NSS сборка) —
# вызывающие это не разбирают: сброс всегда best-effort, ронять из-за него ветку правил нельзя.
_ct_ecm_defunct() {
	[ -w "$CT_ECM_DEFUNCT" ] || return 1
	echo 1 > "$CT_ECM_DEFUNCT" 2>/dev/null || return 1
}

# ct_flush — сбросить ВСЁ. Прежний `conntrack -F >/dev/null 2>&1 || true` слово в слово.
ct_flush() {
	[ "${CT_SLOT_EDIT:-}" != defer ] || return 0
	if _ct_have_tool; then conntrack -F >/dev/null 2>&1 || true; return 0; fi
	_ct_ecm_defunct || true
	return 0
}

# --- A FLUSH SCOPED TO ONE PATH (tester 20.10.2026: «one exit falls — games and RDP of the whole house drop») ---------------
# Every exit's slot-up/slot-down ended with ct_flush: one episode «exit dies → returns» was two house-wide `conntrack -F`. The
# stock wan zone answers an unknown packet with `tcp-reset`, so a server packet that arrived before the client's next one met no
# entry and got an RST: video reconnects quietly, a game or an RDP session drops. The flows that really change path on an exit's
# flap are the exit's own (its mark) and the carriers riding it as a road (`ip rule to <server> lookup 100N`).
#
# HOW A FLOW IS TOLD APART AFTER THE FACT. The packet mark (MARK 0xN in mangle) lives on packets, not on the connection; the ct
# mark is the connection's. ONE rule copies the route bits of the packet mark into the ct mark on every ORIGINAL-direction packet
# (mangle POSTROUTING, the last hook every forwarded and local packet passes — after any MARK+ACCEPT pair, so no family of rules
# changes). Original direction only: a reply carries mark 0 and would wipe the flow's mark. The route bits only: our marks are
# 0x1 (main) and 0x2..0xN (exits); nfqws's own 0x40000000 and anything the stock puts above stay out. Measured 20.10.2026: BE7000
# (5.4, iptables 1.6.2, conntrack 1.4.4) and AX3600 (4.4) take the rule; the ct mark was free on both (every entry mark=0).
#
# FAIL-SAFE. A scoped flush that finds no such rule in the kernel (an fw3 reload wiped mangle, an old mark-core, the rule refused)
# would delete NOTHING — every flow would read mark 0 — so it falls back to the global flush: never less than before. Flows that
# began before the rule went in carry mark 0 too; the kernel paths that put it in (boot heal, repair after an update) flush
# globally themselves. Without the conntrack tool (kernel 4.4) everything degrades to the accelerator knob, as the rest of this file.
#
# WHO STILL FLUSHES GLOBALLY, AND WHY: a transport switch, FAILOPEN, «Отключить VPN» and repair change more than one path at once
# (the DoH anchors' mark form, the tunnel resolver's route, every rule) — unmarked flows move there too; zapret marks nothing.
if [ -z "${PBR_MASK:-}" ] && [ -f "$ENODIA_DIR/ip-lib.sh" ]; then
    _pbr_only=1; . "$ENODIA_DIR/ip-lib.sh"; unset _pbr_only
fi
CT_MARK_MASK=${PBR_MASK:-0xff}  # partial upgrade without ip-lib
# The rule goes in through ipt-lib.sh's wait for the xtables lock (ENODIA_DIR is the includer's, as for doh-lib/slot-tun-lib): a
# lock held by a stock cron would otherwise refuse it silently — and every scoped flush would fall back to the global one.
if ! command -v _ipt_wait_probe >/dev/null 2>&1 && [ -f "$ENODIA_DIR/ipt-lib.sh" ]; then
    . "$ENODIA_DIR/ipt-lib.sh"
fi
CT_SAVE_CHAIN=POSTROUTING
CT_SAVE_BASE="-m conntrack --ctdir ORIGINAL -m comment --comment enodia-ctmark -j CONNMARK --save-mark"
CT_SAVE_SPEC="$CT_SAVE_BASE --nfmask $CT_MARK_MASK --ctmask $CT_MARK_MASK"
CT_SAVE_OLD="$CT_SAVE_BASE --nfmask 0xff --ctmask 0xff"

# ct_mark_save — the ONLY owner of that rule. `on` (mark-core, every wiring) keeps it FIRST in the chain: zapret's
# wiring inserts its NFQUEUE at 1 too (after mark-core at boot), and NFQUEUE's verdict ends the chain for the packets it takes — a
# rule found lower is moved back to the top (review s.153 r1). `off` (mark-core unwire) removes every copy. `check` answers 0 only
# when the rule is there; any other answer of `-C` (lock, no module) is «not there» — the safe direction.
ct_mark_save_first() {   # $1 — rows of `iptables -t mangle -S`: ours is the chain's first rule and the only one with this comment
	_ct_first=${1#*"
-A $CT_SAVE_CHAIN "}
	[ "$_ct_first" != "$1" ] || return 1
	case "$_ct_first" in *enodia-ctmark*enodia-ctmark*) return 1 ;; esac
	case "${_ct_first%%"
"*}" in *"--comment enodia-ctmark "*) return 0 ;; esac
	return 1
}
ct_mark_save() {
	# The previous low-byte save used the same comment. A second copy lower
	# in the chain can still overwrite AX class bit 5, so check the whole dump.
	case "$1" in
		on|ready)
		       _ct_dump=$(iptables -t mangle -S "$CT_SAVE_CHAIN" 2>/dev/null)
		       if ct_mark_save_first "$_ct_dump" && ct_mark_save check; then return 0; fi
		       [ "$1" != ready ] || return 1 ;;
		# Handoff removes only the masked spec. Require a conclusive -C miss after deletion.
		retire) ipt_delete_all mangle "$CT_SAVE_CHAIN" $CT_SAVE_SPEC; return $? ;;
		off)   ;;
		check) iptables -t mangle -C "$CT_SAVE_CHAIN" $CT_SAVE_SPEC 2>/dev/null; return $? ;;
		*)     return 1 ;;
	esac
	while iptables -t mangle -D "$CT_SAVE_CHAIN" $CT_SAVE_BASE --nfmask 0x7 --ctmask 0x7 2>/dev/null; do :; done
	while iptables -t mangle -D "$CT_SAVE_CHAIN" $CT_SAVE_OLD 2>/dev/null; do :; done
	while iptables -t mangle -D "$CT_SAVE_CHAIN" $CT_SAVE_SPEC 2>/dev/null; do :; done
	[ "$1" = off ] || iptables -t mangle -I "$CT_SAVE_CHAIN" 1 $CT_SAVE_SPEC 2>/dev/null
}

# TCP REDIRECT terminates on INPUT, so it never reaches the forwarded mark save.
# Store the same route bits before permitting the original half of a redirected flow.
ct_redirect_save() {
	_ctr_op=$1; _ctr_chain=$2; shift 2
	iptables "$_ctr_op" "$_ctr_chain" "$@" -j CONNMARK --save-mark --nfmask "$CT_MARK_MASK" --ctmask "$CT_MARK_MASK"
}

# ct_flush_mark <mark> — the flows whose ct mark (its route bits) is <mark>.
ct_flush_mark() {
	[ -n "$1" ] || return 0
	if _ct_have_tool; then conntrack -D --mark "$1/$CT_MARK_MASK" >/dev/null 2>&1 || true; return 0; fi
	_ct_ecm_defunct || true
	return 0
}

# iproute2 can print a stock name for an exit table (1003 is wan_2_dns on BE10000 Pro).
# Ask for table IDs before comparing rules. Older ip applets already report IDs and may not accept -N.
slot_rules_v() {   # the same answer into SLOT_RULES, one process
    SLOT_RULES=$(ip -N rule show 2>/dev/null) && [ -n "$SLOT_RULES" ] || SLOT_RULES=$(ip rule show 2>/dev/null)
}
slot_rules_show() {
    if _ct_numeric=$(ip -N rule show 2>/dev/null) && [ -n "$_ct_numeric" ]; then
        printf '%s\n' "$_ct_numeric"
    else
        ip rule show 2>/dev/null
    fi
}

# IP rule selectors shared by mark-core, reporting and scoped retirement. Prefs 104–115 are hop positions.
slot_rule_rows() {
	# Exit id, or `all`: the rows of every exit, each led by its id — the text `slots.sh slot-plan` prints.
	# `only` in the roads argument gives road.sh its priority, address and table rows.
	awk -v layout="$PBR_LAYOUT" -v want="$1" -v suffix="$PBR_SUFFIX" -v mode="${2:-}" -v roads="${3:-}" "$PBR_AWK"'
        roads && NF==7 && $2=="from" && $3=="all" && $4=="to" && ($6=="lookup" || $6=="table") {
            id=byRoad[$1+0]
            if (id+0>=2 && $1==road[id] ":" && ($7==tab[id] || (id==3 && $7==1003)) && $5~/^[0-9.]+(\/32)?$/) {
                if (roads=="only") { sub(/\/32$/, "", $5); print $1+0 "\t" $5 "\t" $7 }
                else print "d", $1+0, $7, $5
            }
        }
        roads!="only" && $2=="from" && $3=="all" && $4=="fwmark" && NF==7 && ($6=="lookup" || $6=="table") {
            if (!($7 in byTab) && $7!=1003) next
            m=$5; sub(/\/.*/, "", m); id=byMark[m]
            if (id+0<2 && !(id==1 && mode=="sweep" && $1=="99:" && $7==1000)) next
            if (want!="all" && want!=id) next
            if ($1!=prefOf[id] ":" && $1 !~ /^(10[4-9]|11[0-5]):$/) next
            actual=substr($5,length(m)+1)
            if (actual=="") actual="/0xffffffff"
            # Older versions wrote neither these ids and tables nor hops at 104-109.
            if ((id+0>=8 || $7+0>=1008 || $1~/^10[4-9]:$/) && (actual!=suffix || ($1==prefOf[id] ":" && $7!=tab[id]))) next
            if (actual!=suffix && actual!="/0xffffffff" && !(actual=="/0x7" && id+0<=7)) next
			row=$1+0 " " $7
			if (mode!="" && actual!=mode) row=row " " actual
			if (want=="all") rows[id]=rows[id] id " " row "\n"
			else print row
		}
		END { if (want=="all") for (id=1; id<=13; id++) printf "%s", rows[id] }'
}

slot_route_default() { ip route show table "$1" 2>/dev/null | grep -q '^default[[:space:]]'; }   # not-wan: owned table
# The same question to one `ip route show table all` read for every exit: yes only by its own line, anything else — ask that table.
slot_routes_v() { SLOT_ROUTES=$(ip route show table all 2>/dev/null); }   # not-wan: the exits' own tables
# AX3600's ip rejects -N with 255 and no output. Other failures belong to the report's retry.
slot_report_ip() {
    SLOT_REPORT_IP=$(LC_ALL=C ip -N "$@" 2>&1; _sri_rc=$?; printf .; exit "$_sri_rc")
    case "$?:$SLOT_REPORT_IP" in
        0:*) ;;
        255:*) SLOT_REPORT_IP=$(LC_ALL=C ip "$@" 2>&1 && printf .) || return 3 ;;
        *) return 3 ;;
    esac
    case "$SLOT_REPORT_IP" in *'Dump was interrupted'*) return 3 ;; ?*'
'.) SLOT_REPORT_IP=${SLOT_REPORT_IP%.} ;; *) return 3 ;; esac
}
slot_default_in() {   # rows, id, transport
	slot_map "$2" || return 1
    case "$3" in awg) _sdi_if=$SM_AWG ;; masque) _sdi_if=$SM_MQ ;; trusttunnel) _sdi_if=$SM_TT ;; xray|hy2|byedpi) _sdi_if=$SM_TUN ;; *) return 1 ;; esac
	case "
$1
" in *"
default dev $_sdi_if table $SM_TABLE "*|*"
default dev $_sdi_if table $SM_TABLE
"*) return 0 ;; esac
	return 1
}
slot_owned_default() {   # id, transport
	slot_map "$1" || return 1
    case "$2" in awg) set -- "$1" "$SM_AWG" ;; masque) set -- "$1" "$SM_MQ" ;; trusttunnel) set -- "$1" "$SM_TT" ;; xray|hy2|byedpi) set -- "$1" "$SM_TUN" ;; *) return 1 ;; esac
	ip route show table "$SM_TABLE" 2>/dev/null | grep -qE "^default .*dev $2( |$)"   # not-wan: owned table
}

# If a carrier has just restarted, test its position even if its default was already withdrawn.
slot_rule_path() (
	while read -r _ct_pref _ct_table; do
		[ -n "$_ct_table" ] || continue
		if [ "$_ct_table" = "$1" ] || slot_route_default "$_ct_table"; then echo "$_ct_table"; exit 0; fi
	done
)

# ct_flush_route <mark> <table> — the flows whose path goes through <table>: <mark> itself (asked even when its ip rule points
# elsewhere right now — a down exit with fallback=main sends its mark to 1000 until it is back) and, by the kernel's own rules
# (`ip rule`), every other mark and every destination (a road: `to <server> lookup 100N`) that leads into <table>.
ct_flush_route() (
	if ! _ct_have_tool || ! ct_mark_save check; then
		if [ "$3" = strict ]; then ct_flush_mark "$1"; else ct_flush; fi
		return 0
	fi
	ct_flush_mark "$1"
	[ -n "$2" ] || return 0
	_ct_rules=$(slot_rules_show) || return 0
	printf '%s\n' "$_ct_rules" | slot_rule_rows all '' roads | awk -v t="$2" '
		$3==t && $1=="d" && !seen[$4]++ {print "d", $4}
		$3==t && $1!="d" && !seen[$1]++ {printf "m 0x%x\n",$1}
	' | while read -r _ctk _ctv; do
		case "$_ctk" in
			m) [ "$_ctv" != "$1" ] || continue
			   _ct_path=$(printf '%s\n' "$_ct_rules" | slot_rule_rows "$((_ctv))" | slot_rule_path "$2")
			   [ "$_ct_path" != "$2" ] || ct_flush_mark "$_ctv" ;;
			d) ct_flush_dst "${_ctv%/32}" ;;
		esac
	done
	return 0
)

# A carrier restart also affects users of its table. A policy change affects only the origin mark.
ct_flush_slot() {
	case "$1" in [2-9]|1[0-3]) ;; *) return 1 ;; esac
	case "${CT_SLOT_EDIT:-}" in
		defer) return 0 ;;
		[2-9]|1[0-3]) [ "$1" = "$CT_SLOT_EDIT" ] || return 0 ;;
	esac
	slot_map "$1" || return 1
	if [ "$2" = origin ]; then ct_flush_mark "$SM_MARK"; else ct_flush_route "$SM_MARK" "$SM_TABLE" strict; fi
}

# ct_flush_src <ip> [scoped] — reset one source. A device policy edit skips the
# global fallback without conntrack. New flows start under the new rule.
ct_flush_src() {
	[ "${CT_SLOT_EDIT:-}" != defer ] || return 0
	[ -n "$1" ] || return 0
	if [ "$2" = strict ]; then
		# A scheduler batch handles ECM once. Never promote a targeted failure to a global reset.
		_ct_src_err=$(conntrack -D --src "$1" 2>&1 >/dev/null) && return 0
		case "$_ct_src_err" in *" 0 flow entries have been deleted"*) return 0 ;; *) return 1 ;; esac
	fi
	if _ct_have_tool; then conntrack -D --src "$1" >/dev/null 2>&1 || true; return 0; fi
	[ "${2:-}" = scoped ] || _ct_ecm_defunct || true
	return 0
}

# ct_flush_src_n <ip> — то же, что ct_flush_src, но ПЕЧАТАЕТ число снятых записей. Отдельный верб,
# потому что число есть только у утилиты: без неё печатаем ПУСТО, и вызывающий не показывает
# человеку строку вовсе (прежний код печатал «Сброшено conntrack-записей: 0» там, где не сбрасывал
# ничего и сбросить не мог, — это ровно та ложь, которой в проекте не место).
ct_flush_src_n() {
	[ -n "$1" ] || return 0
	if _ct_have_tool; then conntrack -D --src "$1" 2>/dev/null | wc -l; return 0; fi
	_ct_ecm_defunct || true
	return 0
}

# ct_flush_dst <ip> [порт] — точечно по НАЗНАЧЕНИЮ (зациклившиеся сессии к endpoint'у VPS; с портом
# — конкретный сервис, напр. обратный SSH релея поддержки).
ct_flush_dst() {
	[ "${CT_SLOT_EDIT:-}" != defer ] || return 0
	[ -n "$1" ] || return 0
	if _ct_have_tool; then
		if [ -n "$2" ]; then conntrack -D -p tcp -d "$1" --dport "$2" >/dev/null 2>&1 || true
		else                 conntrack -D -d "$1" >/dev/null 2>&1 || true; fi
		return 0
	fi
	_ct_ecm_defunct || true
	return 0
}

# ct_flush_dport <порт> — по ПОРТУ НАЗНАЧЕНИЯ, адрес не важен (сессии к сервису самого роутера:
# «закрыл доступ снаружи» обязан оборвать уже открытые снаружи соединения, иначе закрытие ложное).
ct_flush_dport() {
	[ -n "$1" ] || return 0
	if _ct_have_tool; then conntrack -D -p tcp --dport "$1" >/dev/null 2>&1 || true; return 0; fi
	_ct_ecm_defunct || true
	return 0
}

# ct_list_src <ip> — строки активных соединений клиента в формате `conntrack -L`. Без утилиты
# читаем ту же таблицу из /proc: строка там несёт те же поля `src=/dst=/sport=/dport=` плюс два
# ЛИШНИХ впереди (`ipv4 2`), а все потребители разбирают поля ПО ИМЕНИ, а не по номеру, — поэтому
# отдаём как есть. Фильтруем по ПЕРВОМУ `src=` (исходное направление), как `-s` у утилиты: полей
# src= в строке ДВА (оригинал и обратка), и голый grep поднял бы ещё и соединения, где наш адрес —
# ОТВЕТНАЯ сторона. У клиента за NAT это безобидно (первым dst= там идёт его же приватный адрес и
# он отсеется), но при порт-форварде снаружи первым dst= стоит WAN-адрес РОУТЕРА — и в списке
# устройства появился бы сам роутер. awk без index()/split() — busybox (см. карту проекта).
ct_list_src() {
	[ -n "$1" ] || return 0
	if _ct_have_tool; then conntrack -L -s "$1" 2>/dev/null; return 0; fi
	[ -r "$CT_PROC" ] || return 0
	awk -v ip="$1" '{ for(i=1;i<=NF;i++) if (substr($i,1,4)=="src=") { if (substr($i,5)==ip) print; break } }' \
		"$CT_PROC" 2>/dev/null
	return 0
}

# ct_list_all — ВСЕ строки таблицы, без фильтра по источнику. Нужен тем, кто смотрит за СЕТЬЮ, а
# не за одним клиентом (сэмплер окна наблюдения в devwatch.sh). Отдельный верб, а не «ct_list_src
# без аргумента»: пустой аргумент у ct_list_src — это ошибка вызова, и молча возвращать ВСЮ таблицу
# вместо соединений одного клиента опаснее, чем ничего.
ct_list_all() {
	if _ct_have_tool; then conntrack -L 2>/dev/null; return 0; fi
	[ -r "$CT_PROC" ] || return 0
	cat "$CT_PROC" 2>/dev/null
	return 0
}

# ct_tool — ЧЕМ мы вообще умеем сбрасывать на этом роутере: conntrack | ecm | none. Нужен тем, кто
# ОБЪЯСНЯЕТ человеку («список соединений недоступен»), а не тем, кто сбрасывает: у сброса ответ
# один — best-effort. Печатает одно слово.
ct_tool() {
	if _ct_have_tool; then echo conntrack
	elif [ -w "$CT_ECM_DEFUNCT" ]; then echo ecm
	else echo none; fi
}
