#!/bin/sh
# net-tune.sh — сетевые тумблеры «Настроек» (группа Сеть/MTU). Флаг-driven, переигрывается на буте
# (heal.sh) и по верб-кнопке (immediate). Оба opt-in, дефолт = поведение стока (ноль регрессий).
#
#   .tun-mtu   = number (1000..1500) → MTU of the main AmneziaWG tunnel (awg0). With no flag, awg_setup sets the MTU.
#                awg_setup ставит сам). Полезно под CGNAT: понизить при «висящих» больших страницах.
#                ТОЛЬКО awg0: у xray/hy2/byedpi несущая = xtun (tun2socks, MTU 8500 — это его норма,
#                трогать НЕЛЬЗЯ). Применяем к awg0, даже если он сейчас не активная несущая (вступит
#                в силу, когда AmneziaWG станет несущей; awg0 существует всегда после установки).
#   .go-memlimit = the Go heap ceiling (GOMEMLIMIT) for EVERY Go daemon of the tunnel: amneziawg-go (awg0,
#                exits awgN, «доступ домой» awgs0), xray (main, exits, the xray-test.sh test) and hysteria
#                (main, exits) — since 26.10.2026, AmneziaWG only before. auto|off|<MiB 16..512>;
#                нет файла = auto. ЗАЧЕМ: amneziawg-go (форк wireguard-go) держит пул пакетных
#                буферов БЕЗ ПОТОЛКА — в апстриме `PreallocatedBuffersPerPool = 0` с авторским
#                «allow for infinite memory growth», буфер = MaxSegmentSize 64 КБ. Куча растёт по
#                объёму прошедшего трафика и ядру НЕ возвращается: замерено 80 МБ пика на 2.25 ГБ
#                при 200 Мбит/с и ровно столько же в покое (стенд local/awg-ram-lab/). BE3600 со
#                176 МБ уходил в ребут КАЖДЫЙ ЧАС. And BE7000 (800 MB) is NOT spared: 22.10.2026 the
#                kernel OOM-killed awg0 twice in five minutes (237 and 205 MB). xray and hysteria have
#                the same runtime: a heap taken under load goes back to the kernel slowly.
#                GOMEMLIMIT — мягкий потолок: агрессивный GC включается лишь на подходе к нему,
#                поэтому ДО потолка он не стоит НИЧЕГО (замер: 64 МиБ → пик 80→37 МБ при ×1.0 CPU).
#                Колено между 64 и 48 МиБ; ниже 48 — обрыв в ×6..8 CPU ради единиц мегабайт.
#                GOGC СОЗНАТЕЛЬНО не трогаем: он ужимает кучу ВСЕГДА и в одиночку даёт те самые
#                ×6..8. Патч самой константы проверен и отвергнут — рабочего окна нет (128 вешает
#                демона на `awg setconf` в WaitPool.Get, 1024 не срабатывает никогда; значение iOS
#                не переносится: там MaxSegmentSize 1700, у нас 65535).
#                Значение вступает в силу при СЛЕДУЮЩЕМ подъёме несущей (демону нельзя сменить
#                потолок на лету) — переигрывать нечего, поэтому в heal.sh replay нас нет.
#                ONE POOL FOR ALL ROLES (MOD-1b): «auto» no longer hands every daemon the model's cap — on 128 MB
#                nine Go daemons at 64 MiB each are a promise the RAM cannot keep. A launch names its role
#                (`memlimit-env <family> <role> [id]`) and gets the cap daemon-lib.sh::go_admit reserved for it from
#                one pool (memlimit_grant: max(128 MiB, half the RAM), main and its road first, then exits and home
#                access, the warm reserve, tests); an optional start that does not fit is DEFERRED with words, its
#                setting kept. Without a role the answer is the old one — the model's cap; manual and off unchanged.
#                Verbs: `memlimit-env [<family> <role> [id]]`, `memlimit-grant <family> <role> <id>` (read-only, the
#                pool's verdict for daemon-lib.sh::go_judge, counts in its environment).
#                КОНТРАКТ ЧИТАТЕЛЯ: наш вывод фильтруется ПО ФОРМЕ на стороне вызывателя
#                (`| grep -E '^GOMEMLIMIT=[0-9]+MiB$'` перед env, `grep '^key='` в CGI). Причина —
#                РАССИНХРОН ВЕРСИЙ: у старой копии этого файла верба нет, она проваливается в `*)`
#                и печатает `usage: …` в STDOUT. Без фильтра это слово встаёт ПЕРВЫМ АРГУМЕНТОМ
#                env — и демон не поднимается вовсе (класс «половинное обновление роняет несущую»).
#                Фильтр живёт РЯДОМ с env у каждого читателя, в библиотеку не выносится: вынесенный,
#                он сам оказался бы устаревшей копией ровно в том сценарии, от которого защищает.
#   .ipv6-block  присутствует = блокировать клиентам выход в ГЛОБАЛЬНЫЙ IPv6 (2000::/3) на форварде.
#                Зачем: сплит-туннель работает по IPv4-ipset; заблок-сайт по IPv6 идёт МИМО (утечка) →
#                ISP его режет. Блок IPv6-интернета клиентам → всё по IPv4 через сплит. LAN-локальный
#                IPv6 (ULA/link-local) НЕ трогаем (2000::/3 = только глобал-юникаст). На стоке без
#                IPv6-аплинка это no-op; у кого провайдер даёт IPv6 — перебивает стоковый lan→wan6 ACCEPT.
#
#   .wired-tso-off присутствует = выключить аппаратную TSO (tcp-segmentation-offload) на проводных портах
#                br-lan (только физические eth*, с маппингом VLAN sub-if → родитель, и только где TSO не [fixed]).
#                Зачем: на BE6500 (IPQ5332) аппаратная TSO вешает крупные GSO-пакеты из TUN (amneziawg-go и др.),
#                роняя скачивание по кабелю до 2–3 Мбит/с при нормальном Wi-Fi. Прежние значения каждого порта
#                пишутся один раз в .wired-tso-orig (iface⇥value, через lbl_commit) и точно возвращаются на `on`/удалении.
#                Без флага — сток байт-в-байт; переигрывается на буте (heal.sh → apply) и сторожем по живому факту ethtool.
#
#   net-tune.sh xray-tcp on|off|status — opt in on the next Xray start. Off immediately withdraws the selectors.
#   net-tune.sh hev-cap-set auto|off|<64..4096> — save only; main and extra exits read it at hev start.
#   net-tune.sh hev-cap-info|hev-cap-value|hev-cap-live|hev-cap-status — saved and live session limits.
#   net-tune.sh wired-tso off|on|status|apply|wired
#   net-tune.sh apply|mtu|mtu-flag|ipv6|detect|memlimit-env|memlimit-info   (mtu-flag — READ-ONLY: ручной MTU или пусто)
#   net-tune.sh mtu-of <config name> — read-only: mtu source road cap exit_mtu exit_source; "-" for absent road/cap.

ENODIA_DIR=${ENODIA_DIR:-/data/usr/app/enodia}
ENODIA_STATE=${ENODIA_STATE:-/data/usr/app/enodia-state}
# Ожидание xtables-лока: ipt-lib.sh подменяет команду `iptables` и добавляет `-w`. Лок занят
# чужим кроном ⇒ без ожидания правило МОЛЧА не встаёт. Нет файла — прежний путь байт-в-байт.
case "$1" in
	apply|ipv6|wired|xray-tcp) [ ! -f "$ENODIA_DIR/ipt-lib.sh" ] || . "$ENODIA_DIR/ipt-lib.sh" ;;
esac
if [ -f "$ENODIA_DIR/label-lib.sh" ]; then . "$ENODIA_DIR/label-lib.sh"; fi
case "$1" in
	hev-cap-set|hev-cap-info|hev-cap-value|hev-cap-live|hev-cap-status)
		[ -r "$ENODIA_DIR/slot-tun-lib.sh" ] && . "$ENODIA_DIR/slot-tun-lib.sh" &&
			command -v hev_cap_auto >/dev/null 2>&1 || exit 1 ;;
esac
command -v lbl_conf_mtu >/dev/null 2>&1 || lbl_conf_mtu() { [ -f "$1" ] || return 0; _lcm=$(grep -E '^[[:space:]]*MTU[[:space:]]*=' "$1" 2>/dev/null | head -n 1 | tr -d '\r' | sed 's/^[^=]*=[[:space:]]*//; s/#.*//; s/[[:space:]]*$//'); case "$_lcm" in ''|0*|*[!0-9]*) return 0 ;; esac; printf '%s\n' "$_lcm" | cut -c1-5; }

xray_tcp_off() { xrd_suspend && rm -f "$ENODIA_STATE/.xray-tcp-redirect"; }
xray_tcp_bridge_prefix() {
	ip -4 -o addr show dev "$1" scope global 2>/dev/null | awk '{print $4; exit}'
}
xray_tcp_bridge_active() {   # pidfile, id, nat_rules, bridge_if, bridge_prefix
	[ -n "$4" ] && [ -n "$5" ] || return 1
	command -v daemon_owns_tcp >/dev/null 2>&1 || return 1
	_xtb_port=$(xrd_port "$2") || return 1
	printf '%s\n' "$3" | awk -v i="$4" -v s="$5" -v p="$_xtb_port" '
		function cidr_net(c,    a,b,k,ip,m,sz,q,o1,o2,o3,o4) {
			if(split(c,a,"/")!=2 || a[2]!~/^[0-9]+$/ || a[2]+0<0 || a[2]+0>32) return c
			if(split(a[1],b,".")!=4) return c
			ip=0; for(k=1;k<=4;k++) ip=ip*256+b[k]
			m=a[2]+0; sz=2^(32-m); q=int(ip/sz)*sz
			o4=q%256; q=int(q/256); o3=q%256; q=int(q/256); o2=q%256; o1=int(q/256)
			return o1 "." o2 "." o3 "." o4 "/" m
		}
		BEGIN { net=cidr_net(s); host=s; sub(/\/32$/,"",host) }
		/^-A / && index($0," -i " i " ") && index($0," -j REDIRECT --to-ports " p) &&
			(index($0," -s " net " ") || index($0," -s " host " ")) { ok=1; exit }
		END { exit !ok }' || return 1
	daemon_owns_tcp "$1" "${5%/*}" "$_xtb_port"
}
xray_tcp_status() {
	_xt_req=off
	if xrd_requested; then _xt_req=on; fi
	echo "requested=$_xt_req"
	if low_memory; then
		echo 'lowmem=1'
	fi
	if ! _xt_raw=$(xrd_active_ids 2>/dev/null); then
		echo 'state=unknown'
		return 0
	fi
	if ! command -v pid_runs >/dev/null 2>&1 && [ -f "$ENODIA_DIR/daemon-lib.sh" ]; then
		. "$ENODIA_DIR/daemon-lib.sh"
	fi
	if ! command -v lan_if >/dev/null 2>&1 && [ -f "$ENODIA_DIR/router-lib.sh" ]; then
		. "$ENODIA_DIR/router-lib.sh"
	fi
	_xt_lanif=$(lan_if 2>/dev/null || echo br-lan)   # lan-lit: fallback when router-lib.sh is absent
	_xt_lan=$(xray_tcp_bridge_prefix "$_xt_lanif")
	_xt_guest=$(xray_tcp_bridge_prefix br-guest)
	_xt_pdir=${XRD_PID_DIR:-/tmp}
	_xt_run=0; _xt_cfg=0; _xt_cfg_ids=; _xt_act_n=0; _xt_act_list=
	if command -v pid_runs >/dev/null 2>&1; then
		for _xt_id in 1 2 3 4 5 6 7; do
			_xt_pf="$_xt_pdir/enodia-xray.pid"
			[ "$_xt_id" = 1 ] || _xt_pf="$_xt_pdir/enodia-xray-s$_xt_id.pid"
			_xt_pid=
			[ -f "$_xt_pf" ] && read -r _xt_pid < "$_xt_pf" 2>/dev/null || :
			if pid_runs "$_xt_pid" 'xray'; then
				_xt_run=$((_xt_run + 1))
				if pid_runs "$_xt_pid" "xray.*enodia-xray-redir(\\.d/|-)$_xt_id\\.json([[:space:]]|\$)"; then
					_xt_cfg=$((_xt_cfg + 1))
					_xt_cfg_ids="${_xt_cfg_ids:+$_xt_cfg_ids }$_xt_id"
					if printf '%s\n' "$_xt_raw" | grep -qxF "$_xt_id" &&
						xrd_input_order "$_xt_id" active &&
						_xt_nat=$(iptables -t nat -S "VPN_XRN$_xt_id" 2>/dev/null) &&
						{ xray_tcp_bridge_active "$_xt_pf" "$_xt_id" "$_xt_nat" "$_xt_lanif" "$_xt_lan" ||
						  xray_tcp_bridge_active "$_xt_pf" "$_xt_id" "$_xt_nat" br-guest "$_xt_guest"; }; then
						_xt_act_list="${_xt_act_list:+$_xt_act_list }$_xt_id"
						_xt_act_n=$((_xt_act_n + 1))
					fi
				fi
			fi
		done
	fi
	for _xt_id in $_xt_act_list; do
		echo "active=$_xt_id"
	done
	echo "running=$_xt_run"
	if [ "$_xt_req" != on ]; then
		echo 'state=off'
		return 0
	fi
	if [ "$_xt_act_n" -gt 0 ]; then
		echo 'state=active'
		return 0
	fi
	if [ "$_xt_run" -eq 0 ]; then
		echo 'state=idle'
	elif [ "$_xt_cfg" -eq 0 ]; then
		echo 'state=pending'
	elif [ -z "$_xt_lan" ] && [ -z "$_xt_guest" ]; then
		echo 'state=unknown'
	else
		_xt_clear=0; _xt_err=0
		for _xt_id in $_xt_cfg_ids; do
			_xt_tun=xtun
			[ "$_xt_id" = 1 ] || _xt_tun="xtun$_xt_id"
			_xt_port=$(xrd_port "$_xt_id")
			xrd_policy_clear "$_xt_lanif" "$_xt_tun" "$_xt_lan" "$_xt_guest" "$_xt_port" >/dev/null 2>&1
			case "$?" in
				0) _xt_clear=1; break ;;
				2) _xt_err=1 ;;
			esac
		done
		if [ "$_xt_clear" = 1 ]; then echo 'state=deferred'
		elif [ "$_xt_err" = 1 ]; then echo 'state=unknown'
		else echo 'state=policy'
		fi
	fi
}
xray_tcp() {
	command -v xrd_locked >/dev/null 2>&1 || return 1
	case "$1" in
		on)
			xrd_locked touch "$ENODIA_STATE/.xray-tcp-redirect" || return 1
			[ -f "$ENODIA_DIR/xray-transport.sh" ] && sh "$ENODIA_DIR/xray-transport.sh" redir-refresh >/dev/null 2>&1 || true ;;
		off) xrd_locked xray_tcp_off ;;
		status) xray_tcp_status ;;
		*) return 2 ;;
	esac
}

mem_total_kb() {
	_mem_total=$(awk '$1=="MemTotal:" && $2~/^[0-9]+$/ {print $2+0; exit}' /proc/meminfo 2>/dev/null)
	case "$_mem_total" in ''|*[!0-9]*) echo 0 ;; *) echo "$_mem_total" ;; esac
}

low_memory() {
	_lm_total=$(mem_total_kb)
	[ "$_lm_total" -gt 0 ] && [ "$_lm_total" -lt 262144 ]  # 256 MiB in KiB
}

HEV_CAP_FLAG="$ENODIA_STATE/.hev-session-cap"
hev_cap_cfg() {
	hc_saved=$(cat "$HEV_CAP_FLAG" 2>/dev/null) || [ ! -e "$HEV_CAP_FLAG" ] || return 1
	hc_mode=auto; hc_value=0
	if [ "$hc_saved" = off ]; then
		hc_mode=off
	elif hev_cap_valid "$hc_saved"; then
		hc_mode=manual; hc_value=$hc_saved
	else
		hc_value=$(hev_cap_auto) || return 1
		hc_value=${hc_value:-0}
	fi
}

hev_cap_set() {
	case "$1" in
		auto) rm -f "$HEV_CAP_FLAG"; return ;;
		off) ;;
		*) hev_cap_valid "$1" || return 2 ;;
	esac
	lbl_commit_out "$HEV_CAP_FLAG" printf '%s\n' "$1"
}

hev_cap_status() {
	hev_cap_cfg || return 1
	printf 'hev max-session-count (next start): %s (%s)\n' "$hc_value" "$hc_mode"
	if ! hc_rows=$(hev_cap_live); then
		echo 'hev max-session-count (live): unknown'
	elif [ -z "$hc_rows" ]; then
		echo 'hev max-session-count (live): no running instances'
	else
		printf '%s\n' "$hc_rows" | awk '{
			printf "hev max-session-count (%s, live): %s\n", $1 == 1 ? "main" : "exit " $1, $2
		}'
	fi
}

# memlimit_value — ЕДИНСТВЕННЫЙ владелец числа «сколько МиБ разрешить куче демона». Печатает
# число или НИЧЕГО (= не ставить потолок вовсе). Копий этого правила не заводить: the readers are
# awg_setup.sh (awg0), transport-awg.sh (exits awgN, the probe), vpn-server.sh (awgs0),
# xray-transport.sh and transport-hy2.sh (main + exits), xray-test.sh, xray-profile-lib.sh (the import check); разъехавшиеся копии
# дали бы роутер, где одна несущая зажата, а вторая нет.
# With a role (`<family> <role> [id]`, MOD-1b) auto gives the cap daemon-lib.sh::go_admit reserved for THIS start — its lease, named by
# ENODIA_GO_LEASE and matching the role; no lease (an older daemon-lib.sh, accounting unavailable) — the model's cap, as without a role.
# Shared parse of `.go-memlimit` (manual 16..512 / off / auto) and `/proc/meminfo` (<512 MB → 64 MiB soft ceiling, ≥512 MB → 128 MiB).
memlimit_cfg() {
	v=$(cat "$ENODIA_STATE/.go-memlimit" 2>/dev/null | tr -cd 'a-z0-9')
	t=$(mem_total_kb)
	mode=auto; fix=-; top=''
	case "$v" in
		off) mode=off ;;
		[0-9]*) mode=manual; { [ "$v" -ge 16 ] && [ "$v" -le 512 ]; } 2>/dev/null && fix=$v ;;
	esac
	if [ "$t" -lt 524288 ] 2>/dev/null; then top=64; else top=128; fi
}
memlimit_value() {
	case "$mode" in
		off) return 0 ;;
		manual) [ "$fix" != - ] && echo "$fix"; return 0 ;;
	esac
	[ "$t" -gt 0 ] && [ -n "$top" ] || return 0
	if [ -n "${1:-}" ] && [ -n "${ENODIA_GO_LEASE:-}" ] && [ -f "$ENODIA_GO_LEASE" ] && [ ! -L "$ENODIA_GO_LEASE" ]; then
		read -r _ml_f _ml_r _ml_i _ml_c _ml_t < "$ENODIA_GO_LEASE" 2>/dev/null
		if [ "$_ml_f $_ml_r $_ml_i" = "$1 $2 ${3:--}" ]; then
			case "$_ml_c" in ''|*[!0-9]*) ;; *) { [ "$_ml_c" -ge 64 ] && [ "$_ml_c" -le "$top" ]; } 2>/dev/null && { echo "$_ml_c"; return 0; } ;; esac
		fi
	fi
	echo "$top"
	return 0
}

# memlimit_grant <family> <role> <id> — THE SHARED POOL (MOD-1b; dev notes lead-modular «DESIGN-STEP1» §1b). Who is counted comes
# from the caller, daemon-lib.sh::go_judge, under its admission lock: ENODIA_GO_ROWS (live and pending Go identities: «family role id
# cap live|pending rss»), ENODIA_GO_INTENT (the roles the settings want: «family role id»), ENODIA_GO_ROAD (the main carrier's road
# exit). Prints «grant <cap MiB|-> <rank>» or «defer <rank> <words>». Ranks: 0 main and its road (a road counted once, though also
# an exit) · 1 exits, home access · 2 the warm AmneziaWG reserve · 3 tests. Manual and off keep their number (no pool, never deferred
# here — the caller's RSS check still asks). Auto: the pool is max(128 MiB, half of MemTotal) — provisional, until BE3600 numbers;
# every counted identity is charged its cap (a daemon started uncapped — the model's top), a wanted role of a higher rank that is not
# running yet keeps the 64-MiB minimum, and the start takes what is left: never above the model's top (64/128), never below 64. A
# rank-0 start never waits on this (below 64 left — it starts at 64: the route first); a lower one with less than 64 left is deferred.
memlimit_grant() {
	memlimit_cfg
	[ "$mode" = auto ] && [ "$t" -gt 0 ] || mode=fixed
	{ printf '%s\n' "${ENODIA_GO_ROWS:-}"; echo '--'; printf '%s\n' "${ENODIA_GO_INTENT:-}"; } |
	awk -v f="$1" -v r="$2" -v i="${3:--}" -v road="${ENODIA_GO_ROAD:-}" -v t="$t" -v mode="$mode" -v fix="$fix" '
		BEGIN { nr = 0; nw = 0 }
		function rank(ro, id) {
			if (ro == "main") return 0
			if (ro == "exit") return (road != "" && (id "") == (road "")) ? 0 : 1
			if (ro == "home") return 1
			if (ro == "return") return 1
			if (ro == "warm") return 2
			return 3
		}
		function fam(x) { return (x == "awg") ? "AmneziaWG" : (x == "xray") ? "Xray" : (x == "hy2") ? "Hysteria2" : x }
		function label(fa, ro, id) {
			if (ro == "main") return "основного канала (" fam(fa) ")"
			if (ro == "exit") return (road != "" && (id "") == (road "")) ? ("дороги к серверу (выход №" id ")") : ("выхода №" id " (" fam(fa) ")")
			if (ro == "home") return "«доступа домой»"
			if (ro == "warm") return "тёплого резерва AmneziaWG"
			return "проверки (" fam(fa) ")"
		}
		$0 == "--" { sep = 1; next }
		NF < 3 { next }
		!sep { rows[nr++] = $0; have[$1 " " $2 " " $3] = 1; next }
		{ want[nw] = $1 " " $2 " " $3; wf[nw] = $1; wro[nw] = $2; wi[nw] = $3; wr[nw] = rank($2, $3); nw++ }
		END {
			me = rank(r, i)
			if (mode != "auto") { printf "grant %s %d\n", fix, me; exit }
			top = (t < 524288) ? 64 : 128; min = 64
			pool = int(t / 2048); if (pool < 128) pool = 128
			for (k = 0; k < nr; k++) { split(rows[k], c, " "); used += (c[4] ~ /^[0-9]+$/) ? c[4] : top }
			key = f " " r " " i
			peers = 1
			for (k = 0; k < nw; k++) {
				if (want[k] == key || (want[k] in have) || (want[k] in held)) continue
				if (wr[k] < me || (me == 0 && wr[k] == 0)) {
					held[want[k]] = 1; keep += min
					if (names != "") names = names ", "
					names = names label(wf[k], wro[k], wi[k])
				} else if (me > 0 && wr[k] == me && !(want[k] in peer_seen)) {
					peer_seen[want[k]] = 1; peers++
				}
			}
			room = pool - used - keep
			if (me > 0 && room < min) {
				printf "defer %d общий бюджет Go-демонов исчерпан: занято %d из %d МиБ", me, used, pool
				if (keep) printf ", ещё %d МиБ оставлено для %s", keep, names
				printf "\n"
				exit
			}
			cap = int(room / peers); if (cap > top) cap = top; if (cap < min) cap = min
			printf "grant %d %d\n", cap, me
		}'
}

# Строка для `env` перед запуском демона: «GOMEMLIMIT=64MiB» либо ПУСТО. Аргументы — роль запуска (см. memlimit_value).
memlimit_env() {
	memlimit_cfg
	m=$(memlimit_value "$@")
	[ -n "$m" ] && echo "GOMEMLIMIT=${m}MiB"
	return 0
}

# Для панели: режим, действующее значение и объём ОЗУ роутера — чтобы экран мог объяснить,
# ПОЧЕМУ здесь стоит именно это.
memlimit_info() {
	memlimit_cfg
	echo "mode=$mode"
	echo "value=$(memlimit_value "$@")"
	echo "total=$((t / 1024))"
}

# One reader for the manual awg0 MTU. A missing or invalid flag leaves the config's MTU in effect.
mtu_flag() {
	m=$(sed 's/^0*//' "$ENODIA_STATE/.tun-mtu" 2>/dev/null | tr -d '\r')
	case "$m" in ''|*[!0-9]*) return 0 ;; esac
	[ "$m" -ge 1000 ] 2>/dev/null && [ "$m" -le 1500 ] 2>/dev/null || return 0
	printf '%s\n' "$m"
}

mtu_of() {
	case "$1" in ''|*[!A-Za-z0-9_.-]*) return 1 ;; esac
	cfg="$ENODIA_STATE/configs/$1.conf"
	[ -f "$cfg" ] || return 1
	# Only awg0 gets the manual setting. An exit on the same config starts from the config line or the project default.
	config_mtu=$(lbl_conf_mtu "$cfg")
	exit_mtu=${config_mtu:-1376}; exit_src=config
	[ -n "$config_mtu" ] || exit_src=default
	mtu=$(mtu_flag); src=tun
	[ -n "$mtu" ] || { mtu=$exit_mtu; src=$exit_src; }
	# The road owner supplies a ceiling only while the road can carry this config.
	road=""; cap=""
	if [ -f "$ENODIA_DIR/road.sh" ]; then
		road=$(sh "$ENODIA_DIR/road.sh" get awg "$1" 2>/dev/null | grep -Ex '[2-7]' | head -n 1)
		if [ -n "$road" ]; then
			cap=$(sh "$ENODIA_DIR/road.sh" mtu-cap awg "$1" 2>/dev/null | grep -Ex '[1-9][0-9]{0,4}' | head -n 1)
		fi
	fi
	if [ -n "$cap" ]; then
		[ "$mtu" -gt "$cap" ] && { mtu=$cap; src=road; }
		[ "$exit_mtu" -gt "$cap" ] && { exit_mtu=$cap; exit_src=road; }
	fi
	printf '%s %s %s %s %s %s\n' "$mtu" "$src" "${road:--}" "${cap:--}" "$exit_mtu" "$exit_src"
}

apply_mtu() {
	m=$(mtu_flag)
	[ -n "$m" ] || return 0
	ip link show awg0 >/dev/null 2>&1 && ip link set awg0 mtu "$m" 2>/dev/null
	# A server riding a road (road.sh) lives inside the road's tunnel: the manual MTU must not climb above the road's ceiling.
	[ -f "$ENODIA_DIR/road.sh" ] && sh "$ENODIA_DIR/road.sh" mtu-fix >/dev/null 2>&1
	return 0
}

apply_ipv6() {
	# идемпотентно снимаем прежнее правило ОБЕИМИ формами: ранние сборки ставили REJECT, и
	# снятие одного лишь DROP оставляло бы старое правило жить — тумблер «выключил», а IPv6 режется.
	while ip6tables -t filter -D FORWARD -d 2000::/3 -j DROP 2>/dev/null; do :; done
	while ip6tables -t filter -D FORWARD -d 2000::/3 -j REJECT 2>/dev/null; do :; done
	if [ -f "$ENODIA_STATE/.ipv6-block" ]; then
		ip6tables -t filter -I FORWARD 1 -d 2000::/3 -j DROP 2>/dev/null \
			&& echo "[net-tune] IPv6-block: FORWARD → 2000::/3 DROP (вкл)"
	fi
}

# detect_v6uplink — есть ли у роутера РЕАЛЬНЫЙ провайдерский IPv6 (dual-stack), а не только стоковый
# ULA (fd00::/8) без выхода. Признак: дефолт-роут v6 (провайдер раздаёт через RA/DHCPv6-PD) ИЛИ
# глобал-юникаст-адрес 2000::/3 на интерфейсе (ULA fc/fd и link-local fe80 отсеяны префиксом 2/3).
# На стоке Xiaomi без v6-аплинка — пусто → uplink=0. Read-only (ip … show), безопасно звать из панели:
# по нему панель контекстно подсказывает, актуален ли тумблер .ipv6-block или это no-op.
detect_v6uplink() {
	up=0
	if ip -6 route show 2>/dev/null | grep -q '^default'; then   # not-wan: IPv6-аплинк, а не WAN-интерфейс/несущая — вопрос другой
		up=1
	elif ip addr show 2>/dev/null | grep -qE 'inet6 [23][0-9a-f]{3}:'; then
		up=1
	fi
	echo "uplink=$up"
}

WT_SYS_NET=${WT_SYS_NET:-/sys/class/net}
WT_VLAN_CFG=${WT_VLAN_CFG:-/proc/net/vlan/config}
WT_TAB=$(printf '\t')
WT_NL='
'

wt_real_dev() {
	_wrd=$1; _wrh=0
	while [ "$_wrh" -lt 4 ]; do
		_wrh=$((_wrh + 1))
		_wrp=""
		if [ -f "$WT_VLAN_CFG" ]; then
			_wrp=$(awk -F'|' -v d="$_wrd" 'NF>=3 { a=$1; gsub(/^[ \t]+|[ \t]+$/,"",a); if ((a "") == (d "")) { p=$3; gsub(/^[ \t]+|[ \t]+$/,"",p); print p; exit } }' "$WT_VLAN_CFG" 2>/dev/null)
		fi
		if [ -z "$_wrp" ]; then
			for _wrl in "$WT_SYS_NET/$_wrd"/lower_*; do
				if [ -e "$_wrl" ] || [ -L "$_wrl" ]; then
					_wrp=${_wrl##*/lower_}
					break
				fi
			done
		fi
		if [ -z "$_wrp" ] || [ "$_wrp" = "$_wrd" ]; then break; fi
		_wrd=$_wrp
	done
	printf '%s\n' "$_wrd"
}

WT_ETH_RE='^eth[0-9]+$'
WT_FLAG="$ENODIA_STATE/.wired-tso-off"
WT_ORIG="$ENODIA_STATE/.wired-tso-orig"
WT_LOCK=${WT_LOCK:-/tmp/enodia-wired-tso.lock}

# TSO is an aggregate. A fixed on child keeps it on even if a different child can change.
wt_probe_port() {
	ethtool -k "$1" 2>/dev/null | awk '
		/^tcp-segmentation-offload:/ { tso=$2; fixed=($0 ~ /\[fixed\]/); in_tso=1; next }
		in_tso && /^[ \t]+tx-tcp/ {
			f=($0 ~ /\[fixed\]/)
			if (!f && $2 == tso) mutable=1
			if (f && $2 == "on") fixed=1
			next
		}
		{ in_tso=0 }
		END {
			if (tso != "on" && tso != "off") exit 1
			print tso, (!fixed && mutable ? "mutable" : "fixed")
		}'
}

wt_br_eth_ports() {
	[ ! -f "$ENODIA_DIR/router-lib.sh" ] || . "$ENODIA_DIR/router-lib.sh"
	_wt_br=$(lan_if 2>/dev/null || echo br-lan)   # lan-lit: fallback when router-lib.sh is absent
	for _wt_e in "$WT_SYS_NET/$_wt_br/brif"/*; do
		[ -e "$_wt_e" ] || [ -L "$_wt_e" ] || continue
		_wt_member=${_wt_e##*/}
		_wt_p=$(wt_real_dev "$_wt_member")
		[ -d "$WT_SYS_NET/$_wt_p" ] && printf '%s\n' "$_wt_p"
	done | grep -E "$WT_ETH_RE" | sort -u
}

wt_originals() {
	lbl_list "$WT_ORIG" "$WT_ETH_RE" | awk -F '\t' '$2 == "on" || $2 == "off"'
}

wt_csv() { printf '%s' "$*" | tr ' ' ','; }

# The mutation lock also prevents a reconnect poll from accepting a flag while a write is in flight.
wt_status() {
	off=false; [ ! -f "$WT_FLAG" ] || off=true
	ready=true; [ ! -d "$WT_LOCK" ] || ready=false
	[ "$off" = false ] || wt_apply_intent || ready=false
	available=false; eligible=; ports=; missing=; fixed=; originals=; seen=
	if command -v ethtool >/dev/null 2>&1; then
		available=true
		orig=$(wt_originals)
		for p in $(wt_br_eth_ports) $(printf '%s\n' "$orig" | cut -f1); do
			case " $seen " in *" $p "*) continue ;; esac
			seen="$seen $p"
			if [ ! -d "$WT_SYS_NET/$p" ]; then missing="${missing:+$missing }$p"; continue; fi
			probe=$(wt_probe_port "$p") || { ready=false; continue; }
			case "$probe" in
				*fixed) fixed="${fixed:+$fixed }$p"; continue ;;
				'on mutable') [ "$off" = false ] || ready=false ;;
				'off mutable') [ "$off" = true ] || continue ;;
			esac
			eligible="${eligible:+$eligible }$p"
			ports="${ports:+$ports }$p:${probe%% *}"
		done
		originals=$(printf '%s\n' "$orig" | tr '\t' ':')
	fi
	[ "$off" = false ] || [ -n "$ports" ] || ready=false
	[ ! -d "$WT_LOCK" ] || ready=false
	if [ "$1" = json ]; then
		printf '{"supported":true,"available":%s,"off":%s,"ready":%s,"eligible":[' "$available" "$off" "$ready"
		wt_json_list "$eligible" names
		printf '],"ports":['; wt_json_list "$ports" ports
		printf '],"missing":['; wt_json_list "$missing" names
		printf ']}\n'
	else
		printf 'available=%s\nflag=%s\neligible=%s\nports=%s\norig=%s\nmissing=%s\nfixed=%s\n' \
			"$([ "$available" = true ] && echo 1 || echo 0)" "$([ "$off" = true ] && echo 1 || echo 0)" \
			"$(wt_csv "$eligible")" "$(wt_csv "$ports")" "$(printf '%s' "$originals" | tr '\n' ',')" \
			"$(wt_csv "$missing")" "$(wt_csv "$fixed")"
	fi
}

wt_json_list() {
	# Names come from WT_ETH_RE, states from wt_probe_port.
	printf '%s\n' "$1" | awk -v mode="$2" '{
		for (i=1; i<=NF; i++) {
			if (i>1) printf ","
			if (mode=="names") printf "\"%s\"", $i
			else { split($i,p,":"); printf "{\"if\":\"%s\",\"tso\":\"%s\"}",p[1],p[2] }
		}
	}'
}

wt_set() {
	ethtool -K "$1" tso "$2" >/dev/null 2>&1
	_wt_check=$(wt_probe_port "$1")
	[ "${_wt_check%% *}" = "$2" ]
}

wt_apply_intent() {
	[ -f "$WT_FLAG" ] || return 1
	read -r intent < "$WT_FLAG"
	[ "$intent" != restore ]
}

wt_wired() {
	wt_apply_intent && command -v ethtool >/dev/null 2>&1 || return 0
	_wt_rc=0
	for p in $(wt_br_eth_ports); do
		probe=$(wt_probe_port "$p") || { _wt_rc=2; continue; }
		[ "$probe" != 'on mutable' ] || return 3
	done
	return "$_wt_rc"
}

wt_disable() {
	[ "$mode" != apply ] || wt_apply_intent || return 0
	if ! command -v ethtool >/dev/null 2>&1; then
		[ "$mode" = apply ] && return 0
		result=unavailable; return 1
	fi
	orig=$(wt_originals); todo=; stock_off=
	for p in $(wt_br_eth_ports); do
		case "$(wt_probe_port "$p")" in
			'on mutable') todo="$todo $p" ;;
			'off mutable') stock_off="$stock_off $p" ;;
		esac
	done
	if [ "$mode" = off ]; then
		if [ -z "$todo$orig" ] && [ ! -f "$WT_FLAG" ]; then result=no_eligible; return 1; fi
		wt_apply_intent || lbl_commit "$WT_FLAG" 1 || { result=error; return 1; }
	fi
	new=$orig; rollback=
	for p in $todo $stock_off; do
		value=off
		case "$todo " in
			*" $p "*)
				wt_set "$p" off || { failed="${failed:+$failed }$p"; continue; }
				changed="${changed:+$changed }$p"; value=on ;;
		esac
		ports="${ports:+$ports }$p:off"
		case "$WT_NL$orig" in
			*"$WT_NL$p$WT_TAB"*) continue ;;
		esac
		new="${new:+$new$WT_NL}$p$WT_TAB$value"
		[ "$value" = off ] || rollback="$rollback $p"
	done
	# Persist verified changes and their stock-off siblings together. A failed retry writes nothing.
	if [ "$new" != "$orig" ] && { [ "$mode" = off ] || [ -n "$changed" ]; }; then
		if ! lbl_commit "$WT_ORIG" "$new"; then
			for p in $rollback; do wt_set "$p" on; done
			result=error; return 1
		fi
	fi
	[ -z "$failed" ] || { result=error; return 1; }
}

wt_restore() {
	orig=$(wt_originals)
	if [ -n "$orig" ]; then
		command -v ethtool >/dev/null 2>&1 || { result=unavailable; return 1; }
		# Keep the entire snapshot for retry, and pause boot/watchdog replay before restoring anything.
		if wt_apply_intent || [ ! -f "$WT_FLAG" ]; then
			lbl_commit "$WT_FLAG" restore || { result=error; return 1; }
		fi
		while IFS="$WT_TAB" read -r p value; do
			if [ ! -d "$WT_SYS_NET/$p" ]; then skipped="${skipped:+$skipped }$p"; continue; fi
			probe=$(wt_probe_port "$p")
			if [ "${probe%% *}" = "$value" ] || wt_set "$p" "$value"; then
				ports="${ports:+$ports }$p:$value"
			else
				failed="${failed:+$failed }$p"
			fi
		done <<EOF
$orig
EOF
	fi
	[ -z "$failed" ] && rm -f "$WT_ORIG" "$WT_FLAG" || { result=error; return 1; }
}

wt_reply() {
	if [ "$1" != json ]; then
		printf 'result=%s\nchanged=%s\nports=%s\nrestored=%s\nskipped=%s\nfailed=%s\n' \
			"$result" "$(wt_csv "$changed")" "$(wt_csv "$ports")" "$(wt_csv "$ports")" \
			"$(wt_csv "$skipped")" "$(wt_csv "$failed")"
		return
	fi
	ok=false
	case "$result:$mode" in
		ok:*)
			ok=true; ons=; offs=
			for pair in $ports; do
				case "$pair" in
					*:on) ons="${ons:+$ons, }${pair%:*}" ;;
					*:off) offs="${offs:+$offs, }${pair%:*}" ;;
				esac
			done
			detail="${ons:+$ons — включена}"
			[ -z "$offs" ] || detail="${detail:+$detail; }$offs — выключена"
			# All ports in the verb's own state ⇒ just the ports («TSO выключена: eth2, eth3»): repeating «— выключена» after
			# them read as a stutter (eye walk 04.12). The per-port state stays only when the ports differ (a restore can leave
			# a port that was off before off).
			[ -z "$offs" ] || [ -n "$ons" ] || [ "$mode" != off ] || detail="$offs"
			[ -z "$ons" ] || [ -n "$offs" ] || [ "$mode" != on ] || detail="$ons"
			case "$mode" in
				off) msg="TSO выключена${detail:+: $detail}" ;;
				on) if [ -n "$detail" ]; then msg="TSO возвращена: $detail"
				    elif [ -n "$skipped" ]; then msg="Флаг снят"
				    else msg="Флаг снят — прежних значений портов не было"; fi ;;
			esac
			[ -z "$skipped" ] || msg="$msg (пропущены пропавшие: $(wt_csv "$skipped" | sed 's/,/, /g'))" ;;
		unavailable:*) msg="На роутере нет утилиты ethtool — изменить TSO нельзя" ;;
		no_eligible:*) msg="Нет проводных портов с управляемой TSO" ;;
		*:on) msg="Не удалось вернуть прежние значения TSO" ;;
		*) msg="Не удалось выключить TSO на проводных портах" ;;
	esac
	if [ -n "$failed" ]; then
		verb=изменить; [ "$mode" != on ] || verb=вернуть
		msg="Не удалось $verb TSO на портах: $(wt_csv "$failed" | sed 's/,/, /g')"
	fi
	off=false; [ ! -f "$WT_FLAG" ] || off=true
	printf '{"ok":%s,"code":%s,"msg":"%s","off":%s}\n' "$ok" "$2" "$msg" "$off"
}

wired_tso() {
	mode=$1
	case "$mode" in
		status) wt_status "$2"; return ;;
		wired) wt_wired; return ;;
		apply) wt_apply_intent && command -v ethtool >/dev/null 2>&1 || return 0 ;;
		off|on) ;;
		*) return 2 ;;
	esac
	result=ok; changed=; ports=; skipped=; failed=; rc=0
	if [ -f "$ENODIA_DIR/daemon-lib.sh" ]; then . "$ENODIA_DIR/daemon-lib.sh"; fi
	if ! command -v pid_runs >/dev/null 2>&1 || ! lbl_lock_take "$WT_LOCK" 'net-tune\.sh'; then
		result=error; rc=1
	else
		trap 'lbl_lock_drop "$WT_LOCK"' EXIT
		trap 'exit 1' HUP INT TERM
		case "$mode" in
			on) wt_restore; rc=$? ;;
			*) wt_disable; rc=$? ;;
		esac
	fi
	if [ "$mode" != apply ] || [ "$rc" != 0 ]; then wt_reply "$2" "$rc"
	elif [ -n "$changed" ]; then printf '[net-tune] wired-tso: off (%s)\n' "$changed"; fi
	return "$rc"
}

case "$1" in
	apply)  apply_mtu; apply_ipv6; wired_tso apply ;;
	mtu)    apply_mtu ;;
	mtu-flag) mtu_flag ;;
	mtu-of) mtu_of "$2" ;;
	ipv6)   apply_ipv6 ;;
	# Снесён ли запрет IPv6, который обязан стоять: 0 — стоит (или тумблер выключен), 3 — снесён, иное — не знаю («не смог проверить» ≠
	# «снесено»). Спрашивает сторож при выключенном VPN: чужой reload иначе заметить не по чему (хвост 10 ревью dev233).
	wired)
		[ -f "$ENODIA_STATE/.ipv6-block" ] || exit 0
		ip6tables -t filter -C FORWARD -d 2000::/3 -j DROP 2>/dev/null; _nwr=$?
		case "$_nwr" in 0) exit 0 ;; 1) exit 3 ;; *) exit 2 ;; esac ;;
	detect) detect_v6uplink ;;
	# Оба верба READ-ONLY: их зовут из горячего пути подъёма несущей и из CGI панели.
	memlimit-env)  shift; memlimit_env "$@" ;;
	memlimit-info) shift; memlimit_info "$@" ;;
	memlimit-grant) memlimit_grant "$2" "$3" "$4" ;;
	hev-cap-set) hev_cap_set "$2" && printf 'saved=1\n' ;;
	hev-cap-info) hev_cap_cfg && printf 'mode=%s\nvalue=%s\ndefault=%s\n' "$hc_mode" "$hc_value" "$HEV_CAP_AUTO" ;;
	hev-cap-value) hev_cap_cfg && printf '%s\n' "$hc_value" ;;
	hev-cap-live) hev_cap_live ;;
	hev-cap-status) hev_cap_status ;;
	xray-tcp) xray_tcp "$2" ;;
	wired-tso) wired_tso "$2" "$3" ;;
	*)      echo "usage: net-tune.sh apply|mtu|mtu-flag|mtu-of <config name>|ipv6|detect|memlimit-env|memlimit-info|xray-tcp on|off|status|wired-tso off|on|status|apply|wired|hev-cap-set|hev-cap-info|hev-cap-value|hev-cap-live|hev-cap-status" ;;
esac
