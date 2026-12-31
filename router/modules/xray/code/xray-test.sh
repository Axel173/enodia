#!/bin/sh
# xray-test.sh <config-name> — РЕАЛЬНЫЙ тест xray-конфига (не только пинг!).
#
# ЗАЧЕМ: пинг меряет лишь TCP-достижимость host:port — конфиг может «пинговаться», но НЕ
# работать как прокси (битые ключи Reality, сервер спец-назначения «белый список», мёртвый
# backend за живым CDN). Этот тест поднимает xray с конфигом на ОТДЕЛЬНОМ временном socks-порту
# (10812), НЕ трогая активный транспорт (боевой socks 10808 / xtun / .transport / .xray-active),
# и гонит curl ЧЕРЕЗ него на api.ipify.org → подтверждает реальный выход в интернет + внешний IP.
# Печатает JSON: {"ok":true,"ip":"…","ms":N} или {"ok":false,"msg":"…"}.
#
# ГРАБЛИ (busybox): нет nohup/setsid → демон через start-stop-daemon -b -m -p; латентность
# берём из curl %{time_total} (date +%N ненадёжен). Лог-пути конфига переписываем на *-test,
# чтобы не затирать боевой /tmp/xray.log. Второй инстанс xray на 10812 не конфликтует с боевым
# 10808. Изолированность: тест — throwaway, чистим за собой (cleanup по pidfile + trap).

ENODIA_DIR=${ENODIA_DIR:-/data/usr/app/enodia}
ENODIA_BIN=${ENODIA_BIN:-/data/usr/app/enodia-bin}
ENODIA_STATE=${ENODIA_STATE:-/data/usr/app/enodia-state}
# Тот же bin_path, что у боевого плагина (store-lib.sh): тест обязан гонять ТОТ ЖЕ бинарь,
# который поднимется несущей, — иначе «сервер проверен» ничего не значит.
if [ -f "$ENODIA_DIR/store-lib.sh" ]; then . "$ENODIA_DIR/store-lib.sh"; fi
command -v bin_path >/dev/null 2>&1 || bin_path() { printf '%s' "$ENODIA_BIN/$1"; }
# Ожидание СТАРТА демона (daemon-lib.sh) — тот же владелец, что у боевого плагина: тест обязан
# ждать бинарь СТОЛЬКО ЖЕ, сколько ждёт несущая, иначе «сервер не поднялся» приезжает от медленного
# накопителя, а не от сервера (замер 448 КБ/с ⇒ 8-МБ xray читается 18 с при пороге 8).
# Нет файла (частичный apply-scripts) — шим повторяет ПРЕЖНИЙ путь: фиксированный срок.
if [ -f "$ENODIA_DIR/daemon-lib.sh" ]; then . "$ENODIA_DIR/daemon-lib.sh"; fi
command -v daemon_exec_nofile >/dev/null 2>&1 || daemon_exec_nofile() { "$@"; }
command -v go_launch >/dev/null 2>&1 || { go_launch() { daemon_exec_nofile "$@"; }; go_handoff_code() { :; }; go_test_oom_code() { :; }; }
command -v go_test_oom_code >/dev/null 2>&1 || go_test_oom_code() { :; }
command -v daemon_wait_port >/dev/null 2>&1 || daemon_wait_port() {
    DAEMON_WAIT_WHY=''; _dwi=0; while [ "$_dwi" -lt "$3" ]; do netstat -ltn 2>/dev/null | grep -q "$4:$5 " && return 0; sleep 1; _dwi=$((_dwi+1)); done
    netstat -ltn 2>/dev/null | grep -q "$4:$5 " && return 0
    DAEMON_WAIT_WHY="не появился за $3 с"; return 1; }
command -v daemon_ram_room >/dev/null 2>&1 || { daemon_ram_room() { return 0; }; DAEMON_GO_NEED_KB=0; }   # old library: no RAM guard
command -v daemon_wait_gone >/dev/null 2>&1 || daemon_wait_gone() { _dwg=0; while [ -d "/proc/$1" ]; do [ "$_dwg" -ge "${2:-5}" ] && return 1; sleep 1; _dwg=$((_dwg+1)); done; return 0; }
XRAY=$(bin_path xray)
# Канонический IP-литерал trace (ip-lib.sh): DNS-free, отвечает и на ядре 4.4, где hostname
# api.ipify.org молча пустел (egress-тест ложно рапортовал «нет выхода»). Тут нужен ещё и
# time_total (-w), которого probe_ext_ip не отдаёт → берём URL из lib, парс IP инлайн. :- на случай
# запуска без установленной lib.
if [ -f "$ENODIA_DIR/ip-lib.sh" ]; then . "$ENODIA_DIR/ip-lib.sh"; fi
if [ -f "$ENODIA_DIR/xray-profile-lib.sh" ]; then . "$ENODIA_DIR/xray-profile-lib.sh"; fi
if [ -f "$ENODIA_DIR/label-lib.sh" ]; then . "$ENODIA_DIR/label-lib.sh"; fi
command -v xp_pool >/dev/null 2>&1 || xp_pool() { return 1; }
IP_PROBE_TRACE="${IP_PROBE_TRACE:-https://1.1.1.1/cdn-cgi/trace}"

# РЕЖИМ: обычный вызов `xray-test.sh <name> [port]` = egress-тест (выход+внешний IP, деф.).
# `xray-test.sh speed <name> [port] [streams] [dur]` = тест СКОРОСТИ: МНОГОПОТОЧНО (несколько
# соединений, как speedtest.net) DUR секунд через socks конфига → агрегатные Мбит/с. Общий каркас
# temp-socks — один (DRY);
# отличается лишь финальная проба. Egress-ветка байт-в-байт прежняя (проверенный путь не трогаем).
# Режим — ЯВНЫМ словом первым аргументом: конфиг с именем `speed` иначе читался как режим, а номер порта — как имя (ревью
# пачки 2, круг 3: такой конфиг «не найден» навсегда и уезжал в «удалить мёртвые»). Без слова — прежний вызов, egress.
MODE=egress
case "$1" in speed) MODE=speed; shift ;; egress) shift ;; esac
name="$1"
# Порт временного socks-инбаунда. По умолчанию 10812; вторым аргументом можно задать другой
# (10812..10819). ЗАЧЕМ: панель гоняет ПАКЕТНЫЙ тест группы серверов ПАРАЛЛЕЛЬНО — каждый
# throwaway-инстанс xray на СВОЁМ порту, иначе они столкнулись бы на одном socks-порту и общих
# /tmp-файлах (конфиг/pid/лог/access-лог). Порт входит в имена ВСЕХ temp-файлов → изоляция
# параллельных прогонов. Диапазон валидируем — порт идёт в sed/netstat, мусор не пропускаем.
TPORT="$2"; case "$TPORT" in 1081[2-9]) : ;; *) TPORT=10812 ;; esac
# Параметры speed-режима: 3-й арг = число ПОТОКОВ (1..8, деф. 4), 4-й = ДЛИТЕЛЬНОСТЬ секунд
# (5..30, деф. 12). Многопоточно + подольше = ближе к speedtest.net (одиночный поток на дальнем
# VPS занижает). Кап бережёт трафик/время (тест жжёт реальные байты через VPS).
STREAMS="$3"; case "$STREAMS" in ''|*[!0-9]*) STREAMS=4 ;; esac
[ "$STREAMS" -lt 1 ] 2>/dev/null && STREAMS=1; [ "$STREAMS" -gt 8 ] 2>/dev/null && STREAMS=8
DUR="$4"; case "$DUR" in ''|*[!0-9]*) DUR=12 ;; esac
[ "$DUR" -lt 5 ] 2>/dev/null && DUR=5; [ "$DUR" -gt 30 ] 2>/dev/null && DUR=30
TSOURCE=/tmp/enodia-xray-test.$TPORT.source.json
TCONF=/tmp/enodia-xray-test.$TPORT.json
TPID=/tmp/enodia-xray-test.$TPORT.pid
TLOG=/tmp/xray-test.$TPORT.log
TACC=/tmp/xray-test.$TPORT.access.log

TLOCK=/tmp/enodia-xray-test.$TPORT.lock
TOUT=$TLOCK/speed.$$
_xt_road_lock=0; _xt_rules=0

emit() { printf '%s\n' "$1"; }
# ЗАМОК ПОРТА — СВОЙ У КАЖДОГО ПОРТА, И ДЕРЖИТ ЕГО ЖИВОЙ ПРОГОН. Прежде второй прогон на том же порту начинал с `cleanup` и
# убивал xray первого: тот писал «недоступен» про живой сервер, а на выходе его ловушка гасила уже xray второго — два живых
# сервера мёртвыми (ревью пачки 2, круг 2: одиночные проверки двух разных серверов идут на один порт по умолчанию). Теперь занятый
# ЖИВЫМ держателем порт — отказ словами (`busy` — панель не пишет вердикт); держатель мёртв (CGI убит, прогон оборван) — замок наш.
_lk=0
# Живость держателя — владельцем `daemon-lib.sh::pid_runs` (NUL строки запуска → пробел: busybox без EXTRA_COMPAT видит в сыром
# cmdline только argv[0], и живой прогон считался бы мёртвым). Замок без pid-файла — это держатель между `mkdir` и записью pid:
# ждём его секунду, а не уводим. Увод мёртвого — ПЕРЕИМЕНОВАНИЕМ (атомарно: из двух одновременных уводов удаётся один), а не `rm`,
# который снёс бы замок, только что взятый соседом (ревью пачки 2, круг 3).
command -v pid_runs >/dev/null 2>&1 || pid_runs() { [ -n "$1" ] && [ -r "/proc/$1/cmdline" ] && tr '\000' ' ' 2>/dev/null < "/proc/$1/cmdline" | grep -qE "$2"; }
_xt_tok=''
_xt_seq=0
# Keep the partial-install shim compatible with daemon-lib's process refs.
command -v proc_start_id >/dev/null 2>&1 || proc_start_id() {
	awk '{sub(/^.*\) /,""); if ($1!="Z") print $20}' "/proc/$1/stat" 2>/dev/null
}
command -v proc_ref_alive >/dev/null 2>&1 || proc_ref_alive() { [ -n "$2" ] && [ "$(proc_start_id "$1")" = "$2" ]; }
_xt_birth=$(proc_start_id "$$")
xt_cancelled() {
	[ -z "$XRAY_TEST_JOB" ] || { [ -d "$XRAY_TEST_JOB" ] && [ ! -f "$XRAY_TEST_JOB/stop" ]; } || return 0
	[ "$MODE" = batch ] || return 1
	[ -f "$XRAY_BATCH_DIR/../stop" ] || [ ! -d "$XRAY_BATCH_DIR" ] ||
		{ [ -n "${XRAY_BATCH_LEASE:-}" ] && ! daemon_lease_live "$XRAY_BATCH_LEASE" 6; } ||
		{ [ -n "$XRAY_BATCH_OWNER" ] && ! proc_ref_alive "$XRAY_BATCH_OWNER" "$XRAY_BATCH_START"; } ||
		{ [ "$_xt_id" = speed-10818 ] && probe_carrier_busy && : > "$XRAY_BATCH_DIR/speed-yield"; }
}
xt_wait_live() { ! xt_cancelled; }
xt_lock() {   # $1 = lock dir, $2 = who may hold it alive (regex, default a test run) → 0 taken (our pid in it); 1 held by a live run
	_xt_seq=$((_xt_seq+1))
	_xt_t="$$:$_xt_birth:$_xt_seq"
	if (
		_xt_fd="$(dirname "$1")/.enodia-flock.d"; _xt_fb=$(basename "$1")
		_xt_fu=$(id -u 2>/dev/null)
		case "$_xt_fu" in ''|*[!0-9]*) exit 1 ;; esac
		if [ ! -e "$_xt_fd" ] && [ ! -L "$_xt_fd" ]; then ( umask 077; mkdir "$_xt_fd" ) 2>/dev/null || :; fi
		[ ! -L "$_xt_fd" ] && [ -d "$_xt_fd" ] && [ "$(stat -c '%u %a' "$_xt_fd" 2>/dev/null)" = "$_xt_fu 700" ] || exit 1
		if command -v flock >/dev/null 2>&1; then
			_xt_ff="$_xt_fd/$_xt_fb.flock"
			if [ -e "$_xt_ff" ] || [ -L "$_xt_ff" ]; then
				[ ! -L "$_xt_ff" ] && [ -f "$_xt_ff" ] && [ "$(stat -c '%u' "$_xt_ff" 2>/dev/null)" = "$_xt_fu" ] || exit 1
			fi
			( umask 077; [ -e "$_xt_ff" ] || : >> "$_xt_ff" ) 2>/dev/null || exit 1
			[ ! -L "$_xt_ff" ] && [ -f "$_xt_ff" ] || exit 1
			exec 9>>"$_xt_ff" || exit 1
			flock -x -n 9 || exit 1
		else
			_xt_ml="$_xt_fd/$_xt_fb.mlock"
			if ! mkdir "$_xt_ml" 2>/dev/null; then
				_xt_mm=$(date -r "$_xt_ml" +%s 2>/dev/null)
				case "$_xt_mm" in ''|*[!0-9]*) exit 1 ;; esac
				[ $(( $(date +%s) - _xt_mm )) -gt 10 ] || exit 1   # clock-raw: meta-lock lives milliseconds
				mv "$_xt_ml" "$_xt_ml.stale.$$" 2>/dev/null && rm -rf "$_xt_ml.stale.$$" 2>/dev/null
				mkdir "$_xt_ml" 2>/dev/null || exit 1
			fi
			trap 'rmdir "$_xt_ml" 2>/dev/null' EXIT
			trap 'exit 1' INT TERM HUP PIPE
		fi
		if [ -d "$1" ]; then
			if ! command -v lbl_lock_live >/dev/null 2>&1 || lbl_lock_live "$1" "${2:-xray-test}"; then
				exit 1
			fi
			if [ -f "$1/guard" ] && read -r _xt_gp _xt_gs < "$1/guard" && proc_ref_alive "$_xt_gp" "$_xt_gs"; then
				exit 1
			fi
			if [ -f "$1/sup.pid" ]; then
				_xt_sp=$(cat "$1/sup.pid" 2>/dev/null | tr -cd '0-9')
				[ -n "$_xt_sp" ] && pid_runs "$_xt_sp" "${2:-xray-test}|sh|ash|bash" && exit 1
			fi
			if [ -f "$1/xray.pid" ]; then
				_xt_xp=$(cat "$1/xray.pid" 2>/dev/null | tr -cd '0-9')
				[ -n "$_xt_xp" ] && pid_runs "$_xt_xp" 'xray' && exit 1
			fi
			mv "$1" "$1.stale.$$" 2>/dev/null && rm -rf "$1.stale.$$" 2>/dev/null || exit 1
		fi
		_xt_created=0
		if mkdir "$1" 2>/dev/null; then
			_xt_created=1
			if printf '%s\n' "$$" > "$1/pid" 2>/dev/null && printf '%s\n' "$_xt_t" > "$1/tok" 2>/dev/null; then
				exit 0
			fi
		fi
		[ "$_xt_created" != 1 ] || [ ! -d "$1" ] || rm -rf "$1" 2>/dev/null
		exit 1
	); then
		_xt_tok=$_xt_t
		return 0
	fi
	return 1
}
xt_road_sweep() { lbl_rule_sweep 88 iif lo; }
xt_road_busy() { emit "{\"ok\":false,\"busy\":true,\"queue\":true,\"msg\":\"$1\"}"; }
# A manually checked Premium profile can already have a live SOCKS listener.
# Its published owner and process generation must still match after the sample.
xt_live_owner() {
	[ ! -f "$ENODIA_STATE/.vpn-off" ] &&
	[ "$(cat "$ENODIA_STATE/.transport" 2>/dev/null)" = xray ] &&
	[ "$(cat "$ENODIA_STATE/.xray-active" 2>/dev/null)" = "$name" ]
}
xt_live_ready() {
	if [ "$_xt_live_slot" = main ]; then
		xt_live_owner || return 1
	else
		_xt_live_holders=$(sh "$ENODIA_DIR/slots.sh" holders xray "$name" on 2>/dev/null) || return 1
		case ",$_xt_live_holders," in *,"$_xt_live_slot",*) ;; *) return 1 ;; esac
	fi
	daemon_xray_ready "$_xt_live_pidf" "$_xt_live_cfg" "$_xt_socks" &&
	[ "$_xt_live_pid" = "$(cat "$_xt_live_pidf" 2>/dev/null)" ] &&
	proc_ref_alive "$_xt_live_pid" "$_xt_live_birth"
}
xt_live_select() {
	[ "$src" = "$ENODIA_STATE/xray-configs/$name.json" ] && sub_premium_parts "$name" || return 0
	if xt_live_owner; then
		_xt_live_slot=main
		_xt_socks=10808
		_xt_live_cfg="$ENODIA_STATE/xray.json"
		_xt_live_pidf=/tmp/enodia-xray.pid
	elif [ -f "$ENODIA_DIR/slots.sh" ]; then
		_xt_live_holders=$(sh "$ENODIA_DIR/slots.sh" holders xray "$name" on 2>/dev/null) || return 1
		_xt_live_slot=${_xt_live_holders%%,*}
		[ -n "$_xt_live_slot" ] || return 0
		_xt_socks=$(slot_socks_port "$_xt_live_slot") || return 1
		_xt_live_cfg="$ENODIA_STATE/xray-s$_xt_live_slot.json"
		_xt_live_pidf="/tmp/enodia-xray-s$_xt_live_slot.pid"
	else
		return 0
	fi
	_xt_live_pid=$(cat "$_xt_live_pidf" 2>/dev/null)
	_xt_live_birth=$(proc_start_id "$_xt_live_pid") && [ -n "$_xt_live_birth" ] && xt_live_ready
}
xt_road_valid() {
	if [ -n "$_xt_live_slot" ]; then
		xt_live_ready || { emit '{"ok":false,"busy":true}'; return 1; }
	fi
	[ "$_xt_rules" = 0 ] || [ "$(ip rule show 2>/dev/null | grep -cE '^88:.* iif lo( |$)')" = "$_xt_rules" ] ||
		{ xt_road_busy "адрес сервера уже используется работающим выходом"; return 1; }
}
xt_road_drop() {
	[ "$_xt_road_lock" = 1 ] || return 0
	xt_road_sweep
	rm -rf "$XT_ROAD_LOCK" 2>/dev/null
	_xt_road_lock=0
}
xt_road_prepare() {
	_xt_via=''
	if [ "$MODE" = batch ]; then
		# Preserve even stale pref 88 destinations for single attribution.
		ip rule show > "$XRAY_BATCH_DIR/roads" 2>/dev/null || return 3
	elif [ -z "$XRAY_TEST_ALIASES" ]; then
		[ -f "$ENODIA_DIR/road.sh" ] || return 0
		# A published profile already follows the live kernel path.
		if [ -s "$ENODIA_STATE/.cfg-via" ]; then
			_xt_via=$(sh "$ENODIA_DIR/road.sh" get xray "$name")
		fi
		[ -z "$XRAY_TEST_ROAD" ] || [ "$XRAY_TEST_ROAD" = "${_xt_via:-direct}" ] || return 6
		if [ -n "$_xt_via" ] && [ "$src" = "$ENODIA_STATE/xray-configs/$name.json" ] &&
		    [ "$(lbl_endpoint_key "$ENODIA_STATE/.endpoint-bypass")" = "xray/$name" ]; then _xt_via=''; fi
		if [ -z "$_xt_via" ] && ! ip rule show 2>/dev/null | grep -q '^88:'; then return 0; fi
	fi
	# Hold through every batch and shared trace wave, even with no
	# initial rules. A rider could redirect later dials after admission.
	xt_lock "$XT_ROAD_LOCK" || return 3
	_xt_road_lock=1
	xt_road_sweep
	[ "$MODE" != batch ] && [ -z "$XRAY_TEST_ALIASES" ] || return 0
	[ -n "$_xt_via" ] || { xt_road_drop; return 0; }
	[ ! -f "$ENODIA_DIR/dns-lib.sh" ] || . "$ENODIA_DIR/dns-lib.sh"
	_xt_ips=$(
		xp_members "$TCONF" hosts | while IFS= read -r _xt_host; do
			case "$_xt_host" in *:*) exit 1 ;; esac
			_xt_addrs=$({ seed_ipv4_rows "$_xt_host" "" shared; case "$_xt_host" in *[!0-9.]*) ns_ips "$_xt_host" 2 ;; esac; } | sort -u)
			[ -n "$_xt_addrs" ] || exit 1
			printf '%s\n' "$_xt_addrs"
		done
	) && [ -n "$_xt_ips" ] || return 4
	_xt_rules=$(sh "$ENODIA_DIR/road.sh" probe-wire "xray/$name" "$_xt_via" $_xt_ips)
}
lock_take() { xt_lock "$TLOCK" && _lk=1; }
# RAM FOR ONE MORE XRAY (BE6500 tester, OOM 24.10.2026: the main xray 68 MB + a server test's own 39 MB on a 393-MB router, and the
# kernel killed the TUNNEL; the panel checks up to six servers side by side). A test's xray is let in by RAM (daemon-lib.sh::
# daemon_ram_room) and the admission is SERIAL: one start at a time, holding the admission until its port listens — the next asks
# what is left AFTER this one loaded; six at once would all read the same free memory and all pass. No room while other tests run —
# wait for them (a test lasts seconds), so a tight router checks one by one instead of falling; no room with nobody to wait for, or
# not within XT_ADMIT_MAX — refuse as `busy`: no verdict about the SERVER (the panel and premium.sh read busy as «not now»).
XT_ADMIT=/tmp/enodia-xray-test.admit
XT_ADMIT_MAX=${XT_ADMIT_MAX:-60}
_adm=0; XT_ADMIT_WHY=''; XT_ADMIT_MEM=0
# The admission is also held by a tight-flash update swapping xray in place (packages.sh::inpl_admit): its holder is the ENGINE, and
# read as a dead test it was taken from under the swap by a test already queued here — one that passed the swap marker before it
# existed started xray mid-swap (review s.166 r2).
XT_ADMIT_HOLDERS='xray-test|packages\.sh|subs-import|subs-update|cgi-bin/action'
# Waited for is a test whose XRAY runs (its memory comes back when it ends) — not one waiting for the admission like us: counted, the
# waiters all waited for each other the full minute and refused «идут другие проверки» where the truth was «мало памяти» (review
# s.166 r1).
xt_others() {   # another run's test xray is alive → 0
	for _xo in /tmp/enodia-xray-test.1081[2-9].pid; do
		[ -f "$_xo" ] && [ "$_xo" != "$TPID" ] || continue
		_xop=$(cat "$_xo" 2>/dev/null | tr -cd '0-9')
		[ -n "$_xop" ] && pid_runs "$_xop" 'xray' && return 0
	done
	return 1
}
_adm_tok=''
# The test's share of the shared Go pool (daemon-lib.sh::go_admit, MOD-1b): the lowest rank — a test never takes the room the
# carrier, its road, the exits, home access or the warm reserve need, and it asks the RSS loan like every optional start; its lease
# goes once the port listens (xt_admit_drop) or with this run. An older library — the plain RAM check.
xt_room() {
	XT_ROOM_WHY=''
	if command -v go_admit >/dev/null 2>&1; then
		go_admit xray test "$_xt_id"
		case "$?" in
			0) return 0 ;;
			1) XT_ROOM_WHY=$GO_WHY; return 1 ;;
		esac
	fi
	daemon_ram_room "$DAEMON_GO_NEED_KB" && return 0
	XT_ROOM_WHY="мало свободной памяти ($DAEMON_RAM_WHY)"
	return 1
}
xt_admit() {
	_xai=0
	while :; do
		xt_cancelled && return 1
		if xt_lock "$XT_ADMIT" "$XT_ADMIT_HOLDERS"; then
			_adm=1; _adm_tok=$_xt_tok
			xt_room && return 0
			xt_admit_drop; XT_ADMIT_MEM=1
			xt_others || { XT_ADMIT_WHY="$XT_ROOM_WHY — проверка не начата"; return 1; }
		fi
		# «Short of memory» (`mem`) only when memory WAS the reason: a run that never got the admission within the minute waited for
		# other runs — the panel said «роутеру мало памяти» on a roomy router (review s.166 r2).
		if [ "$_xai" -ge "$XT_ADMIT_MAX" ]; then
			if [ "$XT_ADMIT_MEM" = 1 ]; then XT_ADMIT_WHY="$XT_ROOM_WHY, идут другие проверки — повторите, когда они кончатся"
			else XT_ADMIT_WHY="идут другие проверки — повторите, когда они кончатся"; fi
			return 1
		fi
		sleep 1; _xai=$((_xai + 1))
	done
}
xt_admit_drop() {
	[ "$_adm" = 1 ] || return 0
	_adm=0
	command -v go_release >/dev/null 2>&1 && go_release
	if command -v daemon_admit_drop >/dev/null 2>&1 && [ -n "$_adm_tok" ]; then
		daemon_admit_drop "$XT_ADMIT" "$_adm_tok"
	elif [ -z "$_adm_tok" ] || [ "$(cat "$XT_ADMIT/tok" 2>/dev/null)" = "$_adm_tok" ]; then
		rm -rf "$XT_ADMIT" 2>/dev/null
	fi
	_adm_tok=''
	return 0
}
# A pidfile can outlive its process. Match the launch receipt, generation
# and this port's exact config argument before either signal.
xt_engine() {
	[ -s "$TLOCK/engine" ] && read -r _xp _xs < "$TLOCK/engine" &&
		[ "$_xp" = "$(cat "$TPID" 2>/dev/null)" ] && proc_ref_alive "$_xp" "$_xs" &&
		tr '\000' '\n' 2>/dev/null < "/proc/$_xp/cmdline" | grep -qxF "$TCONF"
}
cleanup() {
	[ "$_lk" = 1 ] || return 0
	# The run's xray is GONE before the lock goes (xt_done removes it next): `kill` returns before the process dies, and a run
	# that took the freed lock at once found the port still held by the old xray (s.143: the stand's check 7 under a full run).
	# TERM not heard in 3 s — KILL, and only OUR xray (a pid from the file may have been reused), as slot-tun-lib.sh does with hev.
	if xt_engine; then
		kill "$_xp" 2>/dev/null
		if ! daemon_wait_gone "$_xp" 3; then
			xt_engine && { kill -9 "$_xp" 2>/dev/null; daemon_wait_gone "$_xp" 2; }
		fi
	fi
	rm -f "$TPID" "$TPID.pool-ready" "$TPID.oom-refused" "$TCONF" "$TSOURCE" "$TACC" 2>/dev/null
	[ "$_xt_fp_level" != info ] && [ "$MODE" != batch ] || rm -f "$TLOG"
	return 0
}
# Замок снимаем ПОСЛЕДНИМ и только свой: чужой (держатель жив) не наш, и снять его — ровно та гонка, от которой он.
# Сигнал — выход после уборки: ловушка busybox на сигнале без `exit` вернула бы управление в середину скрипта.
xt_done() { cleanup; xt_road_drop; xt_admit_drop; [ "$_lk" = 1 ] && rm -rf "$TLOCK" 2>/dev/null; _lk=0; return 0; }
# This shell has separate lifetime and no CGI descriptors. Its own PID
# keeps xt_lock from handing this generation's files to a new port user
# while it reaps an orphan. Normal completion removes the token first.
xt_guard() {
	trap - EXIT INT TERM HUP PIPE
	while [ -f "$TLOCK/tok" ] && [ "$(cat "$TLOCK/tok" 2>/dev/null)" = "$_xt_port_tok" ]; do
		if ! proc_ref_alive "$$" "$_xt_birth"; then
			[ "$(cat "$TLOCK/tok" 2>/dev/null)" = "$_xt_port_tok" ] || return
			cleanup
			rm -f "$TLOG"
			rm -rf "$TLOCK"
			return
		fi
		# A killed ticket cannot stop its launcher through normal traps.
		if [ -n "$XRAY_BATCH_OWNER" ] && ! proc_ref_alive "$XRAY_BATCH_OWNER" "$XRAY_BATCH_START" &&
		   proc_ref_alive "$$" "$_xt_birth"; then
			kill -TERM "$$" 2>/dev/null
		fi
		sleep 1
	done
}
trap xt_done EXIT
trap 'exit 1' INT TERM HUP PIPE

[ -n "$name" ] || { emit '{"ok":false,"msg":"не задано имя конфига"}'; exit 0; }
src="$ENODIA_STATE/xray-configs/$name.json"
# A CONFIG NOT LAID OUT YET (premium.sh wait_live: a new Amnezia key is asked by the result BEFORE it replaces the file in use) — by
# its path in the caller's environment; the name stays the run's label. The CGI cannot set it: uhttpd passes no environment.
case "${XRAY_TEST_SRC:-}" in /*) src=$XRAY_TEST_SRC ;; esac
# A speed batch retains its admission identity while using the batch launcher.
_xt_id=$TPORT
[ "$MODE" != speed ] || _xt_id=speed-$TPORT
if [ -n "${XRAY_BATCH_DIR:-}" ] && [ "$src" = "$XRAY_BATCH_DIR/config.json" ] && [ "$TPORT" = 10818 ]; then
	MODE=batch
fi
# A tight-flash update is putting the new xray in place of the old (packages.sh::inpl_swap): no verdict about any server now. The swap
# is live while its ENGINE runs — the marker carries packages.sh's pid: one left by an engine killed mid-swap (OOM on a tight model,
# no exit trap) answered «идёт замена» to every test until a reboot (review s.166 r2).
xt_swap_live() { _xsp=$(cut -d' ' -f1 /tmp/enodia-pkg-inplace 2>/dev/null | tr -cd '0-9'); [ -n "$_xsp" ] && pid_runs "$_xsp" 'packages\.sh'; }
xt_swap_live && { emit '{"ok":false,"busy":true,"msg":"идёт замена программы на месте — повторите через минуту"}'; exit 0; }
# No program — no verdict about the SERVER either (`nobin`: the panel neither caches nor counts it dead; premium.sh ends in these
# words). The swap's failed copy leaves exactly this, and «Удалять мёртвые» deleted live servers for it (review s.166 r2).
XT_NOBIN='{"ok":false,"nobin":true,"msg":"xray не установлен на роутере"}'
[ -x "$XRAY" ] || { emit "$XT_NOBIN"; exit 0; }
[ -s "$src" ]  || { emit '{"ok":false,"msg":"конфиг не найден"}'; exit 0; }

lock_take || { emit "{\"ok\":false,\"busy\":true,\"msg\":\"на временном порту $TPORT идёт другая проверка — повторите, когда она кончится\"}"; exit 0; }
cleanup
_xt_port_tok=$_xt_tok
[ -n "$_xt_birth" ] || exit 1
xt_guard </dev/null >/dev/null 2>&1 &
_xt_guard=$!
_xt_gstart=$(proc_start_id "$_xt_guard")
[ -n "$_xt_gstart" ] && printf '%s %s\n' "$_xt_guard" "$_xt_gstart" > "$TLOCK/guard" || exit 1
xt_cold_start() {
_xt_profile=$src
# Keep the speed identity visible to go_role_of after the lease hands off to the PID.
if [ "$_xt_id" != "$TPORT" ]; then
	: > "$TLOCK/speed" || { emit '{"ok":false,"busy":true}'; exit 0; }
fi
if [ -n "${XRAY_TEST_EXPECTED:-}" ]; then
	# The expected digest names the bytes used to build the runtime config.
	( umask 077; set -C; cat "$src" > "$TSOURCE" ) 2>/dev/null &&
	    lbl_cfg_matches "$TSOURCE" "$XRAY_TEST_EXPECTED" ||
	    { emit '{"ok":false,"stale":true,"msg":"Конфиг изменился. Обновите список серверов."}'; exit 0; }
	_xt_profile=$TSOURCE
fi

# Identical direct profiles may share the cold start, never a negative
# result. Validate every name against the actual launch snapshot. Roads
# depend on the name even when the JSON is identical.
xt_twins() {
	[ "$MODE" = egress ] && [ "$#" -le 4 ] || return 1
	[ "$(wc -c < "$_xt_profile")" -le 16384 ] &&
		! xp_file_unsupported_transport "$_xt_profile" &&
		xp_batch_outbound 1 /dev/null < "$_xt_profile" > /dev/null || return 1
	for _xt_name do
		case "$_xt_name" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
		if [ -s "$ENODIA_STATE/.cfg-via" ] && grep -qF "xray/$_xt_name$(printf '\t')" "$ENODIA_STATE/.cfg-via"; then return 1; fi
		cmp -s "$_xt_profile" "$ENODIA_STATE/xray-configs/$_xt_name.json" || return 1
	done
}
if [ -n "${XRAY_TEST_ALIASES:-}" ]; then
	xt_twins "$name" $XRAY_TEST_ALIASES || { emit '{"ok":false,"busy":true,"queue":true}'; exit 0; }
fi

# Retry summaries (including the TLS 1.3 refusal) are Info. Enable that level
# only in an egress check and discard the bounded diagnostic log at teardown.
_xt_fp= _xt_fp_level= _xt_fp_rev= _xt_fp_class=
[ "$MODE" = egress ] && _xt_fp=$(xp_reality_fp "$_xt_profile") && _xt_fp_class=$(xp_reality_class "$_xt_fp") &&
    _xt_fp_rev=$(xp_reality_rev "$_xt_profile") && _xt_fp_level=info

# Копия конфига: socks-инбаунд 10808 -> временный $TPORT; лог-пути -> порт-уникальные *-test
# (не трогаем боевой /tmp/xray.log И не пересекаемся с параллельными тест-инстансами на др. портах).
# Access-лог гасим ВСЕГДА («none»), даже у СТАРОГО конфига с путём внутри: он пишет каждое
# соединение в ОЗУ и никем не ротируется (~15 МБ/сут, замер 29.08.2026), а тест его не читает —
# вердикт выносится по коду curl через временный socks. $TACC остаётся только в cleanup: подчищает
# файлы, оставшиеся от прогонов ДО этой правки.
# The copy holds the server's credential (an Amnezia Premium standby key among them, probed on explicit refresh): born closed
# and new — the caller's umask made it 0644, and a name planted in shared /tmp would be followed by `>` (review s.136 r2, L5).
( umask 077; rm -f "$TCONF"; set -C
  if [ "$MODE" = batch ]; then
	# The worker owns every top-level field, including the authenticated listener.
	cat "$_xt_profile" > "$TCONF"
  else
	_xt_doc=$(xp_runtime "$_xt_profile" "$TPORT" "$TLOG" '' "$_xt_fp_level") || exit "$?"
	lbl_commit_out "$TCONF" printf '%s\n' "$_xt_doc"
  fi ) 2>/dev/null
_xt_rc=$?
if [ "$_xt_rc" = 42 ]; then
	emit "{\"ok\":false,\"busy\":true,\"geo\":true,\"msg\":\"$(xp_geo_reason)\"}"; exit 0
fi
[ "$_xt_rc" = 0 ] && [ -s "$TCONF" ] || { emit '{"ok":false,"busy":true,"msg":"не удалось подготовить тест-конфиг"}'; exit 0; }
[ -z "$_xt_fp_rev" ] || { [ "$_xt_fp_rev" = "$(xp_reality_rev "$_xt_profile")" ] &&
    [ "$_xt_fp" = "$(xp_reality_fp "$TCONF")" ]; } || _xt_fp_rev=

rm -f "$TSOURCE"

( umask 077; rm -f "$TLOG"; set -C; : > "$TLOG" ) 2>/dev/null ||
    { emit '{"ok":false,"busy":true,"msg":"не удалось подготовить лог проверки"}'; exit 0; }
# The same Go heap ceiling as the working xray (owner net-tune.sh, form filtered next to the launch — its reader contract): up to
# eight tests run side by side, and each took memory with no ceiling (26.10.2026).
# `mem` — the refusal is about the router's MEMORY, not a busy port: the panel counts it apart, premium.sh stops waiting on it.
# `queue` — not memory: other runs held the admission the whole minute; the panel checks such a server again, one at a time (s.166 r3).
_xt_oom_flag="$TPID.oom-refused"
rm -f "$_xt_oom_flag"
_xt_norelax=0
while :; do
	GO_NO_RELAX=$_xt_norelax
	if ! xt_admit; then
		xt_cancelled && exit 0
		GO_NO_RELAX=0
		_xm=',"queue":true'; [ "$XT_ADMIT_MEM" = 1 ] && _xm=',"mem":true'
		emit "{\"ok\":false,\"busy\":true$_xm,\"msg\":\"$XT_ADMIT_WHY\"}"
		exit 0
	fi
	GO_NO_RELAX=0
	# The cap of THIS test from the lease xt_admit reserved (the shared Go pool): asked after the admission, not before it.
	_tgc=$(sh "$ENODIA_DIR/net-tune.sh" memlimit-env xray test "$_xt_id" 2>/dev/null | grep -E '^GOMEMLIMIT=[0-9]+MiB$')
	# A swap that started while this run waited for the admission has ended (it held the admission) — on the new build, or with none.
	[ -x "$XRAY" ] || { emit "$XT_NOBIN"; exit 0; }
	xt_road_prepare
	case "$?" in
		1) emit '{"ok":false,"busy":true,"msg":"дорога к серверу не поднята"}'; exit 0 ;;
		2) emit '{"ok":false,"busy":true,"msg":"адрес сервера уже используется работающим выходом"}'; exit 0 ;;
		3) xt_road_busy "идёт другая проверка через дорогу — повторите, когда она кончится"; exit 0 ;;
		4) emit '{"ok":false,"busy":true,"msg":"для проверки через дорогу не найден IPv4-адрес сервера"}'; exit 0 ;;
		6) emit '{"ok":false,"stale":true}'; exit 0 ;;
		5) emit '{"ok":false,"busy":true,"msg":"не удалось направить проверку через дорогу"}'; exit 0 ;;
	esac
	rm -f "$_xt_oom_flag"
	# Safety net: right before exec, daemon-lib.sh::go_test_oom_arm checks panic_on_oom=0, oom_kill_allocating_task=0, and
	# verified victim-bias readback (1000). Any failure on a relaxed grant aborts without exec and falls back to strict admission.
	# Publish the detached child's own generation before exec. A delayed
	# child must not start once its owner has gone or the port changed.
	_xt_bind='
		if ! command -v proc_start_id >/dev/null 2>&1 && [ -f "$1" ]; then . "$1"; fi
		if command -v proc_start_id >/dev/null 2>&1; then
			_born=$(proc_start_id "$$") && [ -n "$_born" ] || exit 1
			[ "$(cat "$5/tok" 2>/dev/null)" = "$6" ] || exit 1
			echo "$$ $_born" > "$5/engine" && proc_ref_alive "$7" "$8" || exit 1
		else
			_born=$(cut -d " " -f22 "/proc/$$/stat") || exit 1
			echo "$$ $_born" > "$5/engine" || exit 1
		fi
	'
	xt_cancelled && exit 0
	go_launch start-stop-daemon -S -b -m -p "$TPID" -x /bin/sh -- -c "$(go_handoff_code)$_xt_bind$(go_test_oom_code)${_xt_fp_level:+ulimit -f 128 || exit 1; }XRAY_LOCATION_ASSET='$(xp_asset_dir "$XRAY")' exec ${_tgc:+env $_tgc }'$XRAY' run -c '$TCONF' >>'$TLOG' 2>&1" enodia-go "$ENODIA_DIR/daemon-lib.sh" "${GO_RANK:-}" "${GO_RELAXED:-0}" "$_xt_oom_flag" "$TLOCK" "$_xt_port_tok" "$$" "$_xt_birth"

	# Ждём тестовый socks, ПОКА ЖИВ ПРОЦЕСС (daemon-lib.sh). Прежний фиксированный срок делал
	# ровно ту ошибку, ради которой библиотека и заведена: на накопителе бинарь читается дольше,
	# чем мы ждали, и панель говорила «сервер не поднялся» про исправный сервер — с ПУСТЫМ логом,
	# потому что демону нечего было сказать. Пустой лог теперь замещаем причиной отказа.
	[ -z "${XRAY_BATCH_LEASE:-}" ] && [ "$MODE:$_xt_id" != batch:speed-10818 ] || DAEMON_WAIT_CHECK=xt_wait_live
	if daemon_wait_port "$TPID" xray 8 127.0.0.1 "$TPORT" && [ ! -f "$_xt_oom_flag" ]; then
		break
	fi
	xt_cancelled && exit 0
	if [ "$_xt_norelax" = 0 ] && [ -f "$_xt_oom_flag" ]; then
		rm -f "$_xt_oom_flag" "$TPID"
		GO_LAUNCHING=0
		xt_road_drop
		xt_admit_drop
		_xt_norelax=1
		continue
	fi
	xt_road_valid || exit 0
	[ "$MODE" != batch ] || { emit split; exit 0; }
	err=$(tail -n 4 "$TLOG" 2>/dev/null | sed "s/$(printf '\033')\[[0-9;]*m//g" | tr -d '\r\033' | tr '\n' ' ' | sed 's/\\/\\\\/g; s/"/\\"/g' | cut -c1-300)
	emit "{\"ok\":false,\"msg\":\"xray не поднялся с этим конфигом: ${err:-$DAEMON_WAIT_WHY}\"}"
	exit 0
done
# The loader no longer needs admission once listening. Holding it during egress
# could block the DNS daemon a cold pool needs in order to finish its probes.
xt_admit_drop
if [ "$MODE" = batch ]; then
	xt_cancelled && exit 0
	# A foreign listener or an engine killed during the probes is no verdict.
	daemon_owns_tcp "$TPID" 127.0.0.1 "$TPORT" &&
		sh "$ENODIA_DIR/xray-batch.sh" probe "$XRAY_BATCH_DIR" &&
		daemon_owns_tcp "$TPID" 127.0.0.1 "$TPORT" && emit ready
	exit 0
fi
if command -v daemon_xray_ready >/dev/null 2>&1; then
    if ! daemon_xray_ready "$TPID" "$TCONF" "$TPORT"; then
        xt_road_valid || exit 0
        emit '{"ok":false,"msg":"pool has no usable egress after observatory warm-up"}'
        exit 0
    fi
fi

}
_xt_socks=$TPORT; _xt_live_slot=
xt_live_select || { emit '{"ok":false,"busy":true}'; exit 0; }
[ -n "$_xt_live_slot" ] || xt_cold_start

# SPEED-режим: качаем известный размер через socks конфига (сервер тянет файл из CDN → мерим
# ПРОПУСКНУЮ способность выхода). speed.cloudflare.com/__down?bytes=N отдаёт ровно N байт (HTTPS,
# без авторизации). Count bytes from successful responses, including partial transfers at --max-time.
# Divide the total by the shared elapsed time. The router's own throughput is the ceiling.
if [ "$MODE" = speed ]; then
	# Многопоточно + ПО ВРЕМЕНИ (как speedtest.net): STREAMS воркеров-подоболочек качают чанки в ЦИКЛЕ
	# до дедлайна t0+DUR, лимит curl по ОСТАТКУ времени → быстрый канал делает много чанков, медленный
	# один частичный (без потерь). CHUNK=75МБ — предел cloudflare __down (100МБ отдаёт 403). Каждый
	# воркер копит байты в свой файл; агрегат = сумма/факт.время (awk double: сумма сотен МБ вне 32-бит).
	_xt_stream_pids=
	# Find the first usable source once. After a refusal each stream advances through the remaining URLs.
	[ ! -f "$ENODIA_DIR/dns-lib.sh" ] || . "$ENODIA_DIR/dns-lib.sh"
	set -- "https://speed.cloudflare.com/__down?bytes=$((75*1024*1024))" $CURL_SPEED_URLS
	_xt_proxy="127.0.0.1:$_xt_socks"
	deadline=$(( $(date +%s)+DUR ))
	xt_speed_left() { rem=$((deadline-$(date +%s))); [ "$rem" -gt 0 ]; }
	if command -v curl_cut >/dev/null 2>&1; then
		while [ "$#" -gt 0 ] && xt_speed_left; do
			[ "$rem" -le 3 ] || rem=3
			case "$(curl_cut 1000 --max-time "$rem" -k --socks5-hostname "$_xt_proxy" "$1")" in '200 '*) break ;; esac
			shift
		done
	fi
	t0=$(date +%s); k=0
	while [ "$#" -gt 0 ] && [ "$k" -lt "$STREAMS" ]; do
		( tot=0; _xt_used=; _xt_service=$(speed_source_id "$1" 2>/dev/null)
		  while [ "$#" -gt 0 ] && xt_speed_left; do
			# -k: the body is discarded, only its size counts — and on a build whose curl finds no issuer (AX3600: ANY https
			# = rc=60, dns-lib.sh::curl_ca_opt) every server measured «скачивание не пошло» (s.162, measured).
			# Require 2xx: an HTTP error body (e.g. 429 rate-limit HTML) is not throughput and must not report 0.0 Mbps.
			_xt_r=$(curl -s -k -L --max-redirs 2 --max-time "$rem" -o /dev/null --socks5-hostname "$_xt_proxy" \
			      -w '%{http_code} %{size_download}' "$1" 2>/dev/null)
			_xt_hc=${_xt_r%% *}; got=${_xt_r#* }
			case "$_xt_hc" in 2[0-9][0-9]) ;; 000|'') got=0 ;;
				*) shift; _xt_service=$(speed_source_id "$1" 2>/dev/null); continue ;; esac
			got=${got%.*}; case "$got" in ''|*[!0-9]*) got=0 ;; esac
			# An immediate empty 2xx otherwise retries in a tight loop until the deadline.
			[ "$got" -gt 0 ] || { xt_speed_left && sleep 1; continue; }
			tot=$((tot+got))
			case "$_xt_used" in *"$_xt_service"*) ;; *) _xt_used="$_xt_used $_xt_service" ;; esac
		  done
		  printf '%s %s\n' "$tot" "$_xt_used" > "$TOUT.$k" ) &
		_xt_stream_pids="$_xt_stream_pids $!"
		k=$((k+1))
	done
	for _xt_stream in $_xt_stream_pids; do wait "$_xt_stream"; done
	# clock-raw: длительность ВНУТРИ одного прогона (обе точки сняты этими же часами за секунды) —
	# кламп по аптайму тут нечего исправлять, а age_since требует отметку-эпоху, не интервал.
	el=$(( $(date +%s)-t0 )); [ "$el" -gt 0 ] || el=1
	set -- $(awk '{s+=$1; for(i=2;i<=NF;i++) used[$i]=1}
		END {printf "%.0f %s%s%s",s+0,used["cloudflare"]?"cloudflare":"",
			used["cloudflare"] && used["google"]?",":"",used["google"]?"google":""}' "$TOUT".* 2>/dev/null)
	total=$1; _xt_service=$2
	xt_road_valid || exit 0
	if [ "${total:-0}" -gt 0 ] 2>/dev/null; then
		mbps=$(awk -v b="$total" -v t="$el" 'BEGIN{ printf "%.1f", b*8/t/1000000 }')
		emit "{\"ok\":true,\"mbps\":${mbps:-0},\"bytes\":$total,\"streams\":$STREAMS,\"secs\":$el${_xt_service:+,\"speed_source\":\"$_xt_service\"}}"
	else
		emit '{"ok":false,"msg":"скачивание через этот сервер не пошло"}'
	fi
	exit 0
fi

# реальная egress-проба ЧЕРЕЗ socks конфига (--socks5-hostname: имя резолвит xray на выходе).
# -w добавляет '|<time_total>' в хвост тела trace; IP выдёргиваем из строки `ip=...`. -k: старый
# OpenSSL к 1.1.1.1 по IP не всегда валиден, из ответа берём лишь IP (не секрет).
xt_trace() {
	# Bound chunked bodies too, before ash sees any bytes. Count the
	# extra byte before command substitution can strip NULs or newlines.
	_xt_body="$TLOCK/body.$1"
	if ! curl -s -k --max-time 12 --socks5-hostname "127.0.0.1:$_xt_socks" -w '|%{time_total}' "$IP_PROBE_TRACE" 2>/dev/null |
		head -c 4097 > "$_xt_body" || ! [ "$(wc -c < "$_xt_body")" -le 4096 ]; then
		emit '{"ok":false,"busy":true}'
		return
	fi
	out=$(cat "$_xt_body") || { emit '{"ok":false,"busy":true}'; return; }
	xt_road_valid || exit 0
	tt=${out##*|}; body=${out%|*}
	ip=$(printf '%s\n' "$body" | sed -n 's/^ip=\([0-9.]*\).*/\1/p' | head -1)
	if echo "$ip" | grep -Eq '^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$'; then
		ms=$(awk -v t="$tt" 'BEGIN{ if(t+0>0) printf "%.0f", t*1000 }')
		emit "{\"ok\":true,\"ip\":\"$ip\",\"ms\":${ms:-0}}"
	else
		emit "{\"ok\":false,\"msg\":\"нет реального выхода через этот сервер (пинг не значит рабочий)\"$(xp_reality_failure "$_xt_fp" "$_xt_fp_class" "$_xt_fp_rev" "$TLOG")}"
	fi
}
if [ -n "${XRAY_TEST_ALIASES:-}" ]; then
	set -- "$name" $XRAY_TEST_ALIASES
	# Stay within the same post-load curl budget as the batch. A refusal
	# goes back to ordinary, individually admitted checks.
	[ -z "$_xt_via" ] && go_test_lanes 0 ||
		{ emit '{"ok":false,"busy":true,"queue":true}'; exit 0; }
	_xt_pids=; _xt_n=0
	for _xt_name do
		_xt_n=$((_xt_n+1))
		xt_trace "$_xt_n" > "$TLOCK/trace.$_xt_n" &
		_xt_pids="$_xt_pids $!"
		if [ $((_xt_n % GO_TEST_LANES)) = 0 ]; then
			for _xt_pid in $_xt_pids; do wait "$_xt_pid" || exit 1; done
			_xt_pids=
			xt_cancelled && exit 0
		fi
	done
	for _xt_pid in $_xt_pids; do wait "$_xt_pid" || exit 1; done
	xt_engine || exit 1
	_xt_n=0
	for _xt_name do
		_xt_n=$((_xt_n+1))
		cat "$TLOCK/trace.$_xt_n" || exit 1
	done
else
	xt_trace
fi
exit 0
