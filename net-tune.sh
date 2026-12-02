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
#   net-tune.sh xray-tcp on|off|status — opt in on the next Xray start. Off immediately withdraws the selectors.
#   net-tune.sh apply|mtu|mtu-flag|ipv6|detect|memlimit-env|memlimit-info   (mtu-flag — READ-ONLY: ручной MTU или пусто)
#   net-tune.sh mtu-of <config name> — read-only: mtu source road cap exit_mtu exit_source; "-" for absent road/cap.

ENODIA_DIR=${ENODIA_DIR:-/data/usr/app/enodia}
ENODIA_STATE=${ENODIA_STATE:-/data/usr/app/enodia-state}
# Ожидание xtables-лока: ipt-lib.sh подменяет команду `iptables` и добавляет `-w`. Лок занят
# чужим кроном ⇒ без ожидания правило МОЛЧА не встаёт. Нет файла — прежний путь байт-в-байт.
if [ -f "$ENODIA_DIR/ipt-lib.sh" ]; then . "$ENODIA_DIR/ipt-lib.sh"; fi
if [ -f "$ENODIA_DIR/label-lib.sh" ]; then . "$ENODIA_DIR/label-lib.sh"; fi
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

# memlimit_value — ЕДИНСТВЕННЫЙ владелец числа «сколько МиБ разрешить куче демона». Печатает
# число или НИЧЕГО (= не ставить потолок вовсе). Копий этого правила не заводить: the readers are
# awg_setup.sh (awg0), transport-awg.sh (exits awgN, the probe), vpn-server.sh (awgs0),
# xray-transport.sh and transport-hy2.sh (main + exits), xray-test.sh; разъехавшиеся копии
# дали бы роутер, где одна несущая зажата, а вторая нет.
memlimit_value() {
	v=$(cat "$ENODIA_STATE/.go-memlimit" 2>/dev/null | tr -cd 'a-z0-9')
	case "$v" in
		off) return 0 ;;
		[0-9]*)
			# Ручное значение пользователя. Диапазон 16..512: ниже 16 демон не поднимется вовсе,
			# выше 512 потолок бессмысленен (столько ОЗУ нет ни у одной поддержанной модели).
			{ [ "$v" -ge 16 ] && [ "$v" -le 512 ]; } 2>/dev/null && echo "$v"
			return 0 ;;
	esac
	# auto (default) — a ceiling on EVERY model, the number by RAM size (/proc/meminfo; the model is no sign).
	# Until 26.10.2026 auto set nothing at ≥ 256 MB («no problem there») — refuted on BE7000 22.10.2026 (header).
	#   < 512 MB (BE3600 176, BE6500 384, AX3600 393) — 64 MiB: measured free (×1.0 CPU, peak 80→37 MB, local/awg-ram-lab/);
	#     the knee is between 64 and 48, below it ×6..8 CPU;
	#   ≥ 512 MB (BE7000 804, BE10000) — 128 MiB: set by hand on BE7000 since 22.10 — 4 days without one OOM, peak awg0
	#     92 MB, the road awg4 68 MB (the ceiling was not reached: it is there for a burst).
	# The ceiling is SOFT: live data above it is not cut (only more GC), so auto never goes below 64 whatever the RAM.
	t=$(awk '/^MemTotal:/{print $2+0}' /proc/meminfo 2>/dev/null)
	case "$t" in ''|*[!0-9]*) return 0 ;; esac
	if [ "$t" -lt 524288 ] 2>/dev/null; then echo 64; else echo 128; fi
	return 0
}

# Строка для `env` перед запуском демона: «GOMEMLIMIT=64MiB» либо ПУСТО.
memlimit_env() {
	m=$(memlimit_value)
	[ -n "$m" ] && echo "GOMEMLIMIT=${m}MiB"
	return 0
}

# Для панели: режим, действующее значение и объём ОЗУ роутера — чтобы экран мог объяснить,
# ПОЧЕМУ здесь стоит именно это.
memlimit_info() {
	v=$(cat "$ENODIA_STATE/.go-memlimit" 2>/dev/null | tr -cd 'a-z0-9')
	case "$v" in
		off)    mode=off ;;
		[0-9]*) mode=manual ;;
		*)      mode=auto ;;
	esac
	t=$(awk '/^MemTotal:/{print int($2/1024)}' /proc/meminfo 2>/dev/null)
	echo "mode=$mode"
	echo "value=$(memlimit_value)"
	echo "total=${t:-0}"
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

case "$1" in
	apply)  apply_mtu; apply_ipv6 ;;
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
	memlimit-env)  memlimit_env ;;
	memlimit-info) memlimit_info ;;
	xray-tcp) xray_tcp "$2" ;;
	*)      echo "usage: net-tune.sh apply|mtu|mtu-flag|mtu-of <config name>|ipv6|detect|memlimit-env|memlimit-info|xray-tcp on|off|status" ;;
esac
