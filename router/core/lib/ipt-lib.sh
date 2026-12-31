#!/bin/sh
# ipt-lib.sh — ЕДИНСТВЕННЫЙ владелец ожидания xtables-лока. Сорсится (`. ipt-lib.sh`), сам ничего
# не печатает и не меняет: подменяет команды `iptables`/`ip6tables` одноимёнными функциями, которые
# добавляют `-w <секунды>`. Все 256 мест, где проект ставит правила, остаются как были (счёт — C36).
# Ещё здесь живут (внизу) `ipt_top` — куда в INPUT/FORWARD встаёт наше разрешающее правило, чтобы
# блокировки остались ВЫШЕ него (счёт — C113), — `ipt_jump_state`: стоит ли наш прыжок (вербы `wired`), — и `fw3_gen`:
# делал ли кто-то из наших `firewall reload`, то есть снесено ли всё (переигрывать или нет).
#
# ЗАЧЕМ. iptables держит общий файловый лок на время команды. Если лок занят, а `-w` не задан,
# утилита НЕ ЖДЁТ: печатает «another app is currently holding the xtables lock» и выходит с
# ошибкой. Правило при этом не встаёт. Половина наших вызовов глушит stderr в /dev/null ⇒ отказ
# не виден ВООБЩЕ: панель зелёная, правило есть в персисте, а в ядре его нет. Ровно этот класс
# отказа детектит rule-heal сторожа — то есть мы за него уже платили, только с другого конца.
#
# КТО КОНКУРИРУЕТ. Минуту делят чужие писатели стока (sp_check.sh */5, mobile_accel.sh */3,
# startscene_crontab.lua ежеминутно, mipctld, upnp) и наши (heal.sh */1, watchdog.sh */2,
# traffic-acct */5). На минуте, кратной 30, писателей шесть — а apply-bypass в этот момент кладёт
# до 60 правил подряд: попасть в занятый лок тут не гипотеза, а вопрос времени.
#
# ПОЧЕМУ ПОДМЕНА КОМАНДЫ, А НЕ ОБЁРТКА `ipt_a`/`ipt_d`. Обёртка требует переписать все 256 мест с
# разными редиректами и разбором кодов — механический риск больше пользы. Хуже другое: следующий
# вызов, написанный руками (а их пишут постоянно), обёртку МОЛЧА обойдёт. Функция с именем утилиты
# чинит и уже написанное, и то, что напишут завтра, — и остаётся ровно одним владельцем.
#
# ГЛАВНАЯ ГРАБЛЯ: `-w` — РАЗНОЕ в разных версиях. Секунды у `-w` появились в iptables 1.6.0; в
# 1.4.x `--wait` аргумента НЕ БЕРЁТ, и лишняя «5» падает как «unknown arguments found on
# commandline» с кодом 2 — то есть слепое `-w 5` на старой сборке уронило бы КАЖДОЕ правило
# проекта разом (а роутеров у нас три поколения). Поэтому поддержку СПРАШИВАЕМ у самой утилиты
# (read-only проба), ответ кэшируем в /tmp на загрузку, а «не умеет» = прежний путь БАЙТ-В-БАЙТ.
# Голый `-w` без секунд (ждать ВЕЧНО) сознательно не используем: заклиненный на локе heal или
# сторож в cron хуже не вставшего правила — добудиться его нечем, а cron будет плодить копии.
#
# ЗАЩИТА ОТ РЕКУРСИИ. Функция зовёт бинарь по АБСОЛЮТНОМУ пути, найденному ДО её определения. Не
# нашли бинарь в стандартных каталогах — функцию не определяем вовсе, и `iptables` ищется по PATH
# ровно как раньше: fork-бомба на роутере дороже любой пользы от ожидания лока.

IPT_WAIT_SEC=${IPT_WAIT_SEC:-5}      # сколько ждём лок; 5 с — как в ipt_check_t сторожа
IPT_WAIT_CACHE=/tmp/.enodia-ipt-wait # вердикт пробы (RAM: гибнет с ребутом — как и версия утилиты)
IP6T_WAIT_CACHE=/tmp/.enodia-ip6t-wait

# ПОТОЛОК ДВЕ ЦИФРЫ — и здесь, и при чтении кэша ниже. «Ждать вечно» запрещено шапкой, но запрет
# обходится молча: достаточно, чтобы в переменной или в /tmp-кэше оказалось «99999999», и каждый
# вызов iptables начнёт ждать лок почти бесконечно — правил нет, лога нет, cron копит процессы.
# Поэтому форму проверяем ОБА раза: доверять собственному файлу в /tmp тоже нельзя.
case "$IPT_WAIT_SEC" in [1-9]|[1-9][0-9]) ;; *) IPT_WAIT_SEC=5 ;; esac

# Абсолютные пути ищем ДО определения функций (см. «защита от рекурсии»). Форма `if`, а не
# `[ … ] && …`: под set -e страж последней командой цикла вернул бы 1 и уронил ВЕСЬ source.
: "${IPT_BIN:=}"
: "${IP6T_BIN:=}"
# Унаследованное из окружения значение (форма `:=` берёт что угодно) проверяем на исполнимость:
# иначе обёртка определится поверх НЕСУЩЕСТВУЮЩЕГО пути и роутер молча останется без правил —
# ровно тот отказ, от которого защищает поиск бинаря заранее. Не прошло — чистим и ищем сами.
if [ -n "$IPT_BIN" ]  && [ ! -x "$IPT_BIN" ];  then IPT_BIN=;  fi
if [ -n "$IP6T_BIN" ] && [ ! -x "$IP6T_BIN" ]; then IP6T_BIN=; fi
for _iptdir in /usr/sbin /sbin /usr/bin /bin; do
	if [ -z "$IPT_BIN" ]  && [ -x "$_iptdir/iptables" ];  then IPT_BIN="$_iptdir/iptables";   fi
	if [ -z "$IP6T_BIN" ] && [ -x "$_iptdir/ip6tables" ]; then IP6T_BIN="$_iptdir/ip6tables"; fi
done

# Умеет ли ЭТА сборка `-w <секунды>`: печатает число или `no`. Проба read-only (`-S INPUT` в
# filter) — она ничего не меняет и есть на любом роутере.
# ЧЕСТНАЯ ГРАНИЦА: провал пробы бывает двух родов, и различить их обязательно. Если БЕЗ `-w` та же
# команда проходит — сборка старая, вердикт `no` кэшируем. Если не проходит и без `-w` (нет
# модулей, лок держат дольше пробы, утилиту подменили) — это не ответ про `-w`, и кэш мы НЕ пишем:
# следующий процесс спросит заново. Иначе одна неудачная секунда на буте отключала бы ожидание
# лока до самого ребута.
_ipt_wait_cached() {                 # $1 — the cache file: the probe's verdict of this boot → _iptv, no process started
	_iptv=
	if [ -r "$1" ]; then read -r _iptv < "$1" 2>/dev/null || :; fi
	case "$_iptv" in no|[1-9]|[1-9][0-9]) return 0 ;; esac
	return 1
}
_ipt_wait_probe() {                  # $1 — бинарь, $2 — файл кэша
	_iptw=
	if [ -r "$2" ]; then read -r _iptw < "$2" 2>/dev/null || _iptw=; fi
	# Форма ЖЁСТКАЯ (`no` или 1–2 цифры), а не «начинается с цифры»: кэш лежит в общем /tmp, и
	# значение оттуда уходит прямо в `-w`. См. потолок в шапке.
	case "$_iptw" in
		no|[1-9]|[1-9][0-9]) printf '%s' "$_iptw"; return 0 ;;
	esac
	if "$1" -w "$IPT_WAIT_SEC" -t filter -S INPUT >/dev/null 2>&1; then
		echo "$IPT_WAIT_SEC" > "$2" 2>/dev/null || true
		printf '%s' "$IPT_WAIT_SEC"
		return 0
	fi
	if "$1" -t filter -S INPUT >/dev/null 2>&1; then
		echo no > "$2" 2>/dev/null || true
	fi
	printf 'no'
	return 0
}

# Разбор вердикта в опцию: пусто = зовём как раньше. Считаем ОДИН раз на процесс.
: "${IPT_WOPT:=}"
: "${IPT_WREADY:=}"
: "${IP6T_WOPT:=}"
: "${IP6T_WREADY:=}"

# Advisory writers have no retry budget. Bound the binary itself even
# after it has acquired xtables. $1 is -t for old BusyBox, empty otherwise.
ipt_try_once() {
    _ito_t=$1; shift
    timeout -s KILL $_ito_t 1 "${IPT_BIN:-iptables}" -w 1 "$@"
}

if [ -n "$IPT_BIN" ]; then
iptables() {
	if [ -z "$IPT_WREADY" ]; then
		IPT_WREADY=1
		_ipt_wait_cached "$IPT_WAIT_CACHE" || _iptv=$(_ipt_wait_probe "$IPT_BIN" "$IPT_WAIT_CACHE")
		case "$_iptv" in [1-9]*) IPT_WOPT="-w $_iptv" ;; *) IPT_WOPT= ;; esac
	fi
	[ -z "${_IPT_EXEC:-}" ] || exec "$IPT_BIN" $IPT_WOPT "$@"   # ipt_snap: its subshell becomes the program
	if [ -z "$IPT_WOPT" ]; then "$IPT_BIN" "$@"; return $?; fi
	# shellcheck disable=SC2086
	"$IPT_BIN" $IPT_WOPT "$@"
	_iptrc=$?
	# Код 2 = «неверные параметры»: команда разобрана не была, значит НЕ применилась и повтор
	# безопасен (той же логикой живёт ipt_check_t сторожа). Страховка на сборку, где `-w <сек>`
	# проходит у чтения, но не у записи; на нормальной сборке ветка мертва.
	if [ "$_iptrc" = 2 ]; then "$IPT_BIN" "$@"; _iptrc=$?; fi
	return "$_iptrc"
}
fi

if [ -n "$IP6T_BIN" ]; then
ip6tables() {
	if [ -z "$IP6T_WREADY" ]; then
		IP6T_WREADY=1
		_ipt_wait_cached "$IP6T_WAIT_CACHE" || _iptv=$(_ipt_wait_probe "$IP6T_BIN" "$IP6T_WAIT_CACHE")
		case "$_iptv" in [1-9]*) IP6T_WOPT="-w $_iptv" ;; *) IP6T_WOPT= ;; esac
	fi
	if [ -z "$IP6T_WOPT" ]; then "$IP6T_BIN" "$@"; return $?; fi
	# shellcheck disable=SC2086
	"$IP6T_BIN" $IP6T_WOPT "$@"
	_iptrc=$?
	if [ "$_iptrc" = 2 ]; then "$IP6T_BIN" "$@"; _iptrc=$?; fi
	return "$_iptrc"
}
fi

# A TABLE READ ONCE, FOR LOOKING ONLY. A healthy watchdog tick asked the kernel some forty `-C` one process each, and every answer was
# «in place». `ipt_snap <table>` keeps one `iptables -t <table> -S` in IPT_SNAP (each row between newlines); `ipt_have <table> <chain>
# <spec…>` is `-C` that believes the snapshot ONLY when it says «here»: the row is there word for word, as iptables prints it. Another
# spelling, an unread table, a lock not taken — the kernel is asked as before. The snapshot is used only while IPT_LOOK=1, and whoever
# has changed a rule (or started a script that may have) calls ipt_look_end: nothing is decided on rows older than our own change.
: "${IPT_LOOK:=0}"   # the library is sourced again inside a look (doh-lib.sh brings it): the look goes on
ipt_look_end() { IPT_LOOK=0; IPT_SNAP=; IPT_SNAP_M=; IPT_SNAP_N=; IPT_SNAP_F=; }
ipt_snap() {
	case "$1" in mangle) IPT_SNAP=${IPT_SNAP_M:-} ;; nat) IPT_SNAP=${IPT_SNAP_N:-} ;; filter) IPT_SNAP=${IPT_SNAP_F:-} ;; *) IPT_SNAP=; return 1 ;; esac
	[ -z "$IPT_SNAP" ] || return 0
	IPT_SNAP=$(_IPT_EXEC=1; iptables -t "$1" -S 2>/dev/null) && [ -n "$IPT_SNAP" ] || { IPT_SNAP=; return 1; }
	IPT_SNAP="
$IPT_SNAP
"
	case "$1" in mangle) IPT_SNAP_M=$IPT_SNAP ;; nat) IPT_SNAP_N=$IPT_SNAP ;; filter) IPT_SNAP_F=$IPT_SNAP ;; esac
}
# Strict report snapshots carry both row boundaries across script stdin.
ipt_report_input() {
	IPT_SNAP=$(cat) && [ -n "$IPT_SNAP" ] || return 3
	IPT_SNAP="
$IPT_SNAP
"
	IPT_REPORT_TABLE=$1
}
ipt_report_read() {
	_irr_dump=$(iptables -t "$1" -S 2>/dev/null && printf .) || return 3
	case "$_irr_dump" in *'
'.) _irr_dump=${_irr_dump%.} ;; *) return 3 ;; esac
	awk -v table="$1" '
		$1=="-P" {policy[$2]=1}
		$1=="-A" && NF>=3 {rules++}
		END {exit !(rules && policy["PREROUTING"] && policy["OUTPUT"] &&
		    (table=="raw" || (policy["INPUT"] && policy["FORWARD"] && policy["POSTROUTING"])))}
	' <<EOF || return 3
$_irr_dump
EOF
	IPT_SNAP="
$_irr_dump"
	IPT_REPORT_TABLE=$1 _irr_dump=
}
ipt_have() {
	_ih_t=$1 _ih_c=$2; shift 2
	if [ "${IPT_REPORT_TABLE:-}" = "$_ih_t" ] || { [ "$IPT_LOOK" = 1 ] && ipt_snap "$_ih_t"; }; then
		# Our three spellings that iptables prints otherwise.
		_ih_r=" $* "
		case "$_ih_r" in *' --set-mark '*) _ih_r="${_ih_r%% --set-mark *} --set-xmark ${_ih_r#* --set-mark }" ;; esac
		case "$_ih_r" in ' -s '*|' -d '*)
			_ih_a=${_ih_r# -? }; _ih_a=${_ih_a%% *}
			case "$_ih_a" in */*) ;; *) _ih_r="${_ih_r%%"$_ih_a"*}$_ih_a/32${_ih_r#* -? "$_ih_a"}" ;; esac ;;
		esac
		case "$_ih_r" in *' -m tcp '*|*' -m udp '*) ;; *' -p tcp --'*) _ih_r="${_ih_r%% -p tcp *} -p tcp -m tcp ${_ih_r#* -p tcp }" ;;
			*' -p udp --'*) _ih_r="${_ih_r%% -p udp *} -p udp -m udp ${_ih_r#* -p udp }" ;; esac
		case "$IPT_SNAP" in *"
-A $_ih_c${_ih_r% }
"*) return 0 ;; esac
		[ "${IPT_REPORT_TABLE:-}" != "$_ih_t" ] || return 1
	fi
	iptables -t "$_ih_t" -C "$_ih_c" "$@" 2>/dev/null
}

# ipt_top_plan <chain> <rule|rule…> < rows of `iptables -S` — what ipt_top (below) would do for each rule, a verdict a line; `ok` = nothing.
ipt_top_plan() {
	awk -v chain="$1" -v rules="$2" '
		BEGIN {k=split(rules,rule,"|")}
		$1!="-A" || $2!=chain {next}
		{
			n++; hook=$0
			gsub(/ -m comment --comment[ ]("[^"]*"|[^ ]+)/,"",hook)
			for(i=1;i<=k;i++) if($0==rule[i]) {count[i]++; if(!first[i]) first[i]=n; last[i]=n}
		}
		/^-A [A-Z]+ -j ENODIA_((GEO)?BLK|SCHED)$/ {for(i=1;i<=k;i++) p[i]=n}
		hook ~ /^-A FORWARD -[jg] forwarding_rule$/ {
			for(i=1;i<=k;i++) {
				if(rule[i] ~ /^-A FORWARD -o [^ ]+ -j ACCEPT$/) p[i]=n
				if(rule[i] ~ /^-A FORWARD -i [^ ]+ -j ACCEPT$/ && !ceiling[i]) ceiling[i]=n
			}
		}
		END {
			for(i=1;i<=k;i++) {
				f=first[i]+0; l=last[i]+0; b=p[i]+0; c=ceiling[i]+0
				if(c && c<=b) print "blocked"
				else if(!f) print "ins",b+1
				else if(f<=b && l>b && (!c || l<c)) print "drop"
				else if(f<=b) print "move_down",b+1
				else if(c && l>c) print "move_up",b+1
				else if(count[i]>1) print "drop"
				else print "ok"
			}
		}'
}

# ipt_top <цепочка> <правило…> — поставить правило В НАЧАЛО INPUT/FORWARD, но НИЖЕ блокировок.
# ЗАЧЕМ. Блокировки по адресам (`ENODIA_BLK` — списки, `ENODIA_GEOBLK` — гео-«Блок») — это DROP, и действуют они, только пока
# их прыжок стоит РАНЬШЕ любого нашего ACCEPT: первое совпавшее правило решает судьбу пакета. А несущие ставили свой
# `FORWARD -o <туннель> -j ACCEPT` голым `-I FORWARD 1` — ВЫШЕ уже стоящих блокировок, то есть после каждой смены протокола
# адрес из списка блокировок, уходящий в туннель, проходил (было всегда; ревью dev233, хвост 11). На буте порядок верный
# случайно: heal кладёт блокировки ПОСЛЕ несущей. Место считаем ОТ ФАКТА ЯДРА: сразу под последним прыжком в блокировку,
# нет прыжков — первое. Access schedules (`ENODIA_SCHED`, access-sched.sh: REJECT per MAC) are a block chain of the same kind. Сами блокировки встают `-I` без номера (то есть первыми) у своих владельцев — им хелпер не нужен.
# Xiaomi installs MAC policy under forwarding_rule. A carrier permit inherited from
# an older build may already sit above it. Check the relative order on a single
# snapshot and retry if concurrent edits moved the insertion point.
ipt_top() {
	_itc=$1; shift
	_it_had=''; _it_added=0; _it_try=0; _it_limit=4
	while [ "$_it_try" -lt "$_it_limit" ]; do
		_it_try=$((_it_try+1))
		_it_rows=$(iptables -S "$_itc" 2>/dev/null) || continue
		_itp=$(ipt_top_plan "$_itc" "-A $_itc $*" <<EOF
$_it_rows
EOF
		) || break
		[ "$_itp" != ok ] || return 0
		_it_ins=${_itp##* }
		case "$_itp" in
			'ins '*) : "${_it_had:=0}" ;;
			'move_up '*|'move_down '*|drop)
				: "${_it_had:=1}"
				# Each inherited copy can require its own move or exact delete.
				if [ "$_it_limit" = 4 ]; then
					_it_copies=$(printf '%s\n' "$_it_rows" | grep -Fxc -- "-A $_itc $*")
					_it_limit=$((4+_it_copies))
				fi ;;
			*) break ;;
		esac
		[ "$_it_try" -lt "$_it_limit" ] || break
		case "$_itp" in
			'move_up '*) ipt_delete_all filter "$_itc" "$@" || continue ;;
		esac
		case "$_itp" in
			'ins '*|'move_up '*|'move_down '*)
				iptables -I "$_itc" "$_it_ins" "$@" 2>/dev/null || continue
				_it_added=1 ;;
		esac
		case "$_itp" in
			'move_down '*|drop)
				iptables -D "$_itc" "$@" 2>/dev/null || continue ;;
		esac
	done
	[ "$_it_had:$_it_added" != 0:1 ] || ipt_delete_all filter "$_itc" "$@" >/dev/null 2>&1
	return 1
}

# Submit only owned changes. The stock restore supports a bounded xtables wait.
ipt_mangle_commit() {
    iptables-restore --noflush --wait="$IPT_WAIT_SEC" <<EOF
*mangle
$1
COMMIT
EOF
}

# Keep the selected prefix in order without ever unhooking it. A leading +
# requires a rule even if it is missing. Other entries are moved only if present.
ipt_mangle_prefix() {
    _imp_chain=$1; shift
    _imp_specs=$(printf '%s\n' "$@")
    _imp_round=0
    while :; do
        _imp_rows=$(iptables -t mangle -S "$_imp_chain" 2>/dev/null) || return 1
        _imp_edit=$(awk -v chain="$_imp_chain" -v specs="$_imp_specs" '
        BEGIN {
            n=split(specs, spec, "\n")
            for (i=1; i<=n; i++) {
                required[i]=sub(/^\+/, "", spec[i]); owned[spec[i]]=i
            }
        }
        $1=="-A" && $2==chain {
            pos++
            rule=substr($0, length(chain)+5)
            if (rule in owned) {
                found[owned[rule]]=1; last=pos
                before=before rule "\n"
                deletes=deletes "-D " chain " " rule "\n"
            }
        }
        END {
            for (i=1; i<=n; i++) if (required[i] || found[i]) {
                after=after spec[i] "\n"; count++
                inserts="-I " chain " 1 " spec[i] "\n" inserts
            }
            if (before!=after || last>count) printf "%s%s", deletes, inserts
        }' <<EOF
$_imp_rows
EOF
        ) || return 1
        [ -n "$_imp_edit" ] || return 0
        [ "$_imp_round" -lt 3 ] || return 1
        case "$_imp_edit" in
            *'
'*) ipt_mangle_commit "$_imp_edit" || return 1 ;;
            *) iptables -t mangle $_imp_edit || return 1 ;;
        esac
        _imp_changed=1
        # Another owner can commit a plan based on the same initial read.
        _imp_round=$((_imp_round+1))
    done
}

# mangle sees the router's WAN address on replies before reverse NAT.
IPT_REPLY_RULE='-m addrtype --dst-type LOCAL -j ACCEPT'
ipt_reply_guard() {
    if [ "$1" = check ]; then
        if [ "$IPT_LOOK" = 1 ] && ipt_snap mangle; then
            case "${IPT_SNAP#*"
-A PREROUTING "}" in "$IPT_REPLY_RULE
"*) return 0 ;; esac
        fi
        iptables -t mangle -S PREROUTING 2>/dev/null | awk -v rule="-A PREROUTING $IPT_REPLY_RULE" '
            /^-A / {ok=($0==rule); exit}
            END {exit !ok}'
        return $?
    fi
    if [ "$1" = 0 ]; then ipt_mangle_prefix PREROUTING "+$IPT_REPLY_RULE"
    else ipt_delete_all mangle PREROUTING $IPT_REPLY_RULE; fi
}

# Only these complete device rules can be safely split into argv for teardown.
ipt_device_queue_specs() { sed -nr '/^-A POSTROUTING -s [0-9.]+(\/32)? -p (tcp|udp) (-m (tcp|udp) )?--dport 443 -m connbytes (--connbytes 1:8 --connbytes-mode packets --connbytes-dir original|--connbytes-dir original --connbytes-mode packets --connbytes 1:8) -m mark ! --mark 0x40000000(\/0x40000000)? -j NFQUEUE --queue-num 212( --queue-bypass)?$/p'; }

# ipt_delete_all <table> <chain> <selector>. Retry a busy read before deciding if the selector is absent.
ipt_delete_all() {
	_ida_table=$1; shift
	while :; do
		iptables -t "$_ida_table" -C "$@" 2>/dev/null && _ida_rc=0 || _ida_rc=$?
		if [ "$_ida_rc" = 4 ]; then
			iptables -t "$_ida_table" -C "$@" 2>/dev/null && _ida_rc=0 || _ida_rc=$?
		fi
		case "$_ida_rc" in 1) return 0 ;; 0) ;; *) return 1 ;; esac
		iptables -t "$_ida_table" -D "$@" || return 1
		_ida_changed=1
	done
}
ipt_slot_pair_delete() {   # chain, set, mark, [journaled]
	if [ "$4" != journaled ]; then ipt_delete_all mangle "$1" -m set --match-set "$2" dst -j ACCEPT || return 1; fi
	for _isp_mark in "$3" "$3/0x7" "$3$PBR_SUFFIX"; do
		ipt_delete_all mangle "$1" -m set --match-set "$2" dst -j MARK --set-mark "$_isp_mark" || return 1
	done
	[ "$4" != journaled ] || ipt_delete_all mangle "$1" -m set --match-set "$2" dst -j ACCEPT
}

# Xray's IPv4 ingress is downstream of the existing mangle classifier. One
# port and two chains per carrier keep publication and teardown independent.
xrd_port() {
    # net-tune can load this library alone, without the carrier prologue.
    if ! command -v slot_map >/dev/null 2>&1 && [ -f "$ENODIA_DIR/ip-lib.sh" ]; then
        _pbr_only=1; . "$ENODIA_DIR/ip-lib.sh"; unset _pbr_only
    fi
    [ "$1" != 0 ] && slot_map "$1" && echo "$SM_REDIRECT"
}
xrd_requested() { [ -f "${1:-$ENODIA_STATE}/.xray-tcp-redirect" ]; }
xrd_live() { iptables -t nat -C PREROUTING -j "VPN_XRN$1" 2>/dev/null; }
xrd_active_ids() {
    _xraid_rules=$(iptables -t nat -S PREROUTING 2>/dev/null) || return 1
    printf '%s\n' "$_xraid_rules" | sed -En 's/^-A PREROUTING -j VPN_XRN(([1-9]|1[0-3]))$/\1/p'
}
XRD_RUNTIME_DIR=/tmp/enodia-xray-redir.d
XRD_LEGACY_PREFIX=/tmp/enodia-xray-redir-
xrd_runtime_file() { printf '%s/%s.json\n' "$XRD_RUNTIME_DIR" "$1"; }
xrd_listener_ids() {
    _xrli_sockets=$(netstat -ltn 2>/dev/null) || return 1
    printf '%s\n' "$_xrli_sockets" | awk '$4 ~ /:109(0[1-9]|1[0-3])$/ {print substr($4,length($4)-1)+0}'
}
# A failed teardown may consume the NAT jump before it reaches the filter
# rules or listener. Check all of them, including the guard left for cached NAT.
# In its awk program:
# - Detached INPUT/OUTPUT counters have no packet path and may await a write retry.
xrd_state_ids() {
    _xrsi_nat=$(iptables -t nat -S 2>/dev/null) || return 1
    _xrsi_filter=$(iptables -t filter -S 2>/dev/null) || return 1
    _xrsi_reply=$(iptables -t mangle -S OUTPUT 2>/dev/null) || return 1
    # The runtime profile is kept until the listener closes. A foreign service
    # on a reserved port prevents a new REDIRECT but must not block fail-open.
    _xrsi_profiles=' '; _xrsi_listeners=''
    for _xrsi_id in 1 2 3 4 5 6 7 8 9 10 11 12 13; do
        if [ -s "$XRD_RUNTIME_DIR/$_xrsi_id.json" ] || [ -f "$XRD_LEGACY_PREFIX$_xrsi_id.json" ]; then
            _xrsi_profiles="$_xrsi_profiles$_xrsi_id "
        fi
    done
    if [ "$_xrsi_profiles" != ' ' ]; then _xrsi_listeners=$(xrd_listener_ids) || return 1; fi
    printf '%s\n' "$_xrsi_nat" "$_xrsi_filter" "$_xrsi_reply" "$_xrsi_listeners" | awk -v profiles="$_xrsi_profiles" '
        /^([1-9]|1[0-3])$/ && index(profiles," " $1 " ") {ids[$1]=1}
        /^-N VPN_XRN([1-9]|1[0-3])$/ || / -[jg] VPN_XR[NIO]([1-9]|1[0-3])$/ {ids[substr($NF,8)]=1}
        / --comment "?enodia-xray-(guard|reply)"? / {
            for(i=2;i<NF;i++)
                if($i ~ /^--[ds]port$/ && $(i+1) ~ /^109(0[1-9]|1[0-3])$/) ids[$(i+1)-10900]=1
        }
        END {for(i=1;i<=13;i++) if(ids[i]) print i}'
}
xrd_absent() {   # 0 absent, 1 teardown needed, 2 unreadable state
    _xrma_ids=$(xrd_state_ids) || return 2
    if printf '%s\n' "$_xrma_ids" | grep -qxF "$1"; then return 1; fi
}
xrd_main_absent() { xrd_absent 1; }
xrd_chain_drop() {   # table, parent, child, optional jump match
    _xrcd_t=$1; _xrcd_p=$2; _xrcd_c=$3; shift 3
    _xrcd_rules=$(iptables -t "$_xrcd_t" -S 2>/dev/null) || return 1
    printf '%s\n' "$_xrcd_rules" | grep -qxF -- "-N $_xrcd_c" || return 0
    ipt_delete_all "$_xrcd_t" "$_xrcd_p" "$@" -j "$_xrcd_c" &&
        iptables -t "$_xrcd_t" -F "$_xrcd_c" && iptables -t "$_xrcd_t" -X "$_xrcd_c"
}
xrd_disarm() {   # retain the per-port reject for a listener or a cached NAT tuple
    _xrdi_port=$(xrd_port "$1") || return 1
    xrd_nat_off "$1" && xrd_filter_off "$@" &&
        ipt_delete_all mangle OUTPUT -p tcp --sport "$_xrdi_port" -m conntrack --ctstate DNAT --ctdir REPLY \
            -m comment --comment enodia-xray-reply -j ACCEPT
}
xrd_nat_off() { xrd_chain_drop nat PREROUTING "VPN_XRN$1"; }
xrd_filter_off() {
    _xrfo_port=$(xrd_port "$1") || return 1
    _xrfo_rules=$(iptables -S 2>/dev/null) || return 1
    _xrfo_input=0; _xrfo_output=0
    if printf '%s\n' "$_xrfo_rules" | grep -qxF -- "-N VPN_XRI$1"; then
        ipt_delete_all filter INPUT -p tcp --dport "$_xrfo_port" -j "VPN_XRI$1" || return 1
        # Release the firmware chain even if final accounting keeps this generation.
        _xrfo_refs=$(printf '%s\n' "$_xrfo_rules" | awk -v chain="VPN_XRI$1" '
            $1=="-A" && $2==chain {n++; if(/ -m comment --comment "?enodia-xray-macfilter"? -j macfilter_wan$/) refs[++k]=n}
            END {while(k) print refs[k--]}') || return 1
        for _xrfo_num in $_xrfo_refs; do
            iptables -D "VPN_XRI$1" "$_xrfo_num" || return 1
        done
        _xrfo_input=1
    fi
    if printf '%s\n' "$_xrfo_rules" | grep -qxF -- "-N VPN_XRO$1"; then
        ipt_delete_all filter OUTPUT -p tcp --sport "$_xrfo_port" -j "VPN_XRO$1" || return 1
        _xrfo_output=1
    fi
    # Detached chains are frozen. Preserve the final sample before replacing them.
    if { [ "$_xrfo_input:$_xrfo_output" = 1:1 ] || [ -n "${2:-}" ]; } && [ -f "$ENODIA_DIR/traffic-acct.sh" ]; then
        # A failed write leaves both chains for cron or the next arm to sample.
        # The hooks are already gone, so the carrier can be released immediately.
        sh "$ENODIA_DIR/traffic-acct.sh" xray-final "$@" </dev/null >/dev/null 2>&1 || return 0
    fi
    [ "$_xrfo_input" = 0 ] || { iptables -F "VPN_XRI$1" && iptables -X "VPN_XRI$1"; } || return 1
    [ "$_xrfo_output" = 0 ] || { iptables -F "VPN_XRO$1" && iptables -X "VPN_XRO$1"; }
}
xrd_reply_rule() {
    # The client-facing reply is local OUTPUT. Do not classify it by client IP.
    iptables -t mangle "$1" OUTPUT ${2:+$2} -p tcp --sport "$3" -m conntrack --ctstate DNAT --ctdir REPLY \
        -m comment --comment enodia-xray-reply -j ACCEPT
}
xrd_drop_rule() {
    _xrdr_op=$1; _xrdr_pos=$2
    set -- -p tcp --dport "$3" -m comment --comment enodia-xray-guard -j ${4:-REJECT --reject-with tcp-reset}
    if [ "$_xrdr_op" = clear ]; then ipt_delete_all filter INPUT "$@"
    else iptables "$_xrdr_op" INPUT ${_xrdr_pos:+$_xrdr_pos} "$@"; fi
}
xrd_unguard() {
    _xru_port=$(xrd_port "$1") || return 1
    xrd_drop_rule clear '' "$_xru_port" && xrd_drop_rule clear '' "$_xru_port" DROP
}
xrd_guard() {
    _xrg_port=$(xrd_port "$1") || return 1
    xrd_input_order "$1" guard || {
        if [ "$?" = 2 ]; then
            # -D by selector removes the FIRST copy, and a line number can
            # drift under a foreign writer. Cover the move with a distinct rule.
            xrd_drop_rule -I 1 "$_xrg_port" DROP &&
                xrd_drop_rule clear '' "$_xrg_port" &&
                xrd_drop_rule -I 1 "$_xrg_port" &&
                xrd_drop_rule clear '' "$_xrg_port" DROP || return 1
        else
            xrd_drop_rule -I 1 "$_xrg_port" || return 1
        fi
        xrd_input_order "$1" guard
    }
}
# In its awk program:
# - Safe Search accepts DNS on its own ports.
xrd_input_order() {   # id, guard|active
    iptables -S INPUT 2>/dev/null | awk -v id="$1" -v want="$2" '
        /^-A / {
            if($0=="-A INPUT -j ENODIA_SCHED_DNSIN") next
            gsub(/ -m tcp /," "); gsub(/"/,"")
            if($0 !~ /^-A INPUT -p tcp --dport 109(0[1-9]|1[0-3]) /) {blocked=1; next}
            p=$6-10900
            permit=($0=="-A INPUT -p tcp --dport " $6 " -j VPN_XRI" p)
            head="-A INPUT -p tcp --dport " $6 " -m comment --comment enodia-xray-guard -j "
            guard=($0==head "REJECT --reject-with tcp-reset")
            if(p==id && (guard || $0==head "DROP")) copies++
            if(!permit && !guard) blocked=1
            if(blocked) next
            if(p!=id) next
            if(permit) allowed=1
            if(guard) ok=(want=="guard" || allowed)
        }
        END {if(copies && (!ok || copies>1)) exit 2; exit !ok}'
}
xrd_locked() (
    # Shared with the route and FORWARD policy owners. Do not call them from an arm callback.
    [ -f "$ENODIA_DIR/label-lib.sh" ] && [ -f "$ENODIA_DIR/daemon-lib.sh" ] || exit 1
    command -v lbl_lock_take >/dev/null 2>&1 || . "$ENODIA_DIR/label-lib.sh"
    command -v pid_runs >/dev/null 2>&1 || . "$ENODIA_DIR/daemon-lib.sh"
    _xrl_lock=${XRD_LOCK:-/tmp/enodia-xray-redir.lock}
    lbl_lock_take "$_xrl_lock" '(xray-transport|xray-redirect-test|apply-bypass|road|access-sched|lists-update|geo|net-tune)\.sh' || exit "${XRD_LOCK_BUSY:-1}"
    trap 'lbl_lock_drop "$_xrl_lock"' EXIT
    trap 'exit 1' HUP INT TERM PIPE
    "$@"
)
xrd_suspend() {
    _xrs_nat=$(iptables -t nat -S 2>/dev/null) || return 1
    _xrs_in=$(iptables -t filter -S 2>/dev/null) || return 1
    for _xrs_id in $(printf '%s\n' "$_xrs_nat" "$_xrs_in" | sed -En 's/^-N VPN_XR[NIO](([1-9]|1[0-3]))$/\1/p' | sort -u); do
        xrd_guard "$_xrs_id" && xrd_disarm "$_xrs_id" || return 1
    done
}
xrd_policy_impl() {
    if xrd_requested; then xrd_suspend || return 1; fi
    "$@"
}
xrd_policy_run() {
    # Serialize even the first opt-in with a publisher already on its way.
    if ! xrd_requested && { [ ! -f "$ENODIA_DIR/label-lib.sh" ] || [ ! -f "$ENODIA_DIR/daemon-lib.sh" ]; }; then
        "$@"; return
    fi
    xrd_locked xrd_policy_impl "$@"
}
# In its awk program:
# - Carry scope only across the stock fw3 dispatch edges. An unrelated
#   visit to the same chain must still audit its denies independently.
# - Only an exact non-negated ingress match can exclude both bridges and the return path.
# - Return 0 for disjoint prefixes, 1 for containment, 2 for overlap or unknown.
# - A quoted argument can itself contain what looks like a jump.
# - Strip the comment as one xtables field, independent of its placement.
xrd_forward_clear() {   # filter snapshot on stdin; LAN interface, carrier, bridge prefixes, redirect port
    awk -v lan="$1" -v carrier="$2" -v lan_net="$3" -v guest_net="$4" -v port="$5" -v detail="${6:-}" '
        function stock_tail(c,    i,r,bridge) {
            if(!known[c]) return 0
            bridge=(c ~ /^zone_lan_/ ? lan : "br-guest")
            for(i=1;i<=num[c];i++) {
                r=rows[c,i]
                if(r!="-o " bridge " -j reject" && r!="-o " bridge " -j DROP") return 0
            }
            return 1
        }
        function ingress_if(r,    a,n,j,neg) {
            n=split(r,a," ")
            j=1
            while(j<=n) {
                neg=0
                if(a[j]=="!") { neg=1; j++ }
                if(j>n || a[j] ~ /["\047\\]/) break
                if(a[j]=="-i") {
                    if(!neg && j<n && a[j+1] ~ /^[A-Za-z0-9][A-Za-z0-9_.-]*$/) return a[j+1]
                    return ""
                }
                if(a[j]=="-s" || a[j]=="-d" || a[j]=="-o" || a[j]=="-p") {
                    if(j>=n || a[j+1] ~ /["\047\\]/) break
                    j+=2; continue
                }
                if(a[j]=="-f") { j++; continue }
                break
            }
            return ""
        }
        function macfilter_wan_ok(    i,octet,mac,deny) {
            if(!known["macfilter_wan"]) return 0
            octet="[0-9a-fA-F][0-9a-fA-F]"
            mac=octet ":" octet ":" octet ":" octet ":" octet ":" octet
            deny="^-m mac --mac-source " mac " -j (DROP|REJECT( --reject-with [a-z0-9-]+)?)$"
            for(i=1;i<=num["macfilter_wan"];i++)
                if(rows["macfilter_wan",i] !~ deny) return 0
            return 1
        }
        function hook_scope(c,r,scope) {
            if(c=="FORWARD" && r=="-j forwarding_rule") return "both"
            if(c=="FORWARD" && r=="-i " lan " -j zone_lan_forward") return "lan-zone"
            if(c=="FORWARD" && r=="-i br-guest -j zone_guest_forward") return "guest-zone"
            if(scope=="lan-zone" && r=="-j forwarding_lan_rule") return "lan"
            if(scope=="guest-zone" && r=="-j forwarding_guest_rule") return "guest"
            return ""
        }
        function jump_target(r) {
            if(r !~ /(^| )-[jg] /) return ""
            sub(/^.*(^| )-[jg] /,"",r); sub(/ .*/,"",r)
            return r
        }
        function chain_can_accept(c,    i,r,t,iif) {
            if(c in can_accept) return can_accept[c]
            can_accept[c]=0
            for(i=1;i<=num[c];i++) {
                r=rows[c,i]; iif=ingress_if(r)
                if(iif!="" && iif!=lan && iif!="br-guest" && iif!=carrier) continue
                t=jump_target(r)
                if(t=="ACCEPT" || (known[t] && chain_can_accept(t))) {can_accept[c]=1; break}
                if(r=="-j RETURN" || r=="-j DROP" || r=="-j REJECT" || r=="-g " t) break
            }
            return can_accept[c]
        }
        function inspect(c,outbound,scope,    i,r,t,scoped,iif,early_bypass) {
            if(seen[c,outbound,scope]) return 1
            seen[c,outbound,scope]=1
            if(!known[c]) return 0
            for(i=1;i<=num[c];i++) {
                r=rows[c,i]
                if(r=="-j macfilter_wan" && (scope=="both" || scope=="lan" || scope=="guest")) {
                    if(early_bypass || !macfilter_wan_ok()) return 0
                    if(scope!="guest") mf_lan=1
                    if(scope!="lan") mf_guest=1
                    continue
                }
                iif=ingress_if(r)
                if(iif!="" && iif!=lan && iif!="br-guest" && iif!=carrier) continue
                t=jump_target(r)
                if(t=="") continue
                if(t=="macfilter_wan") return 0
                if(t=="ACCEPT" || t=="RETURN") {early_bypass=1; continue}
                if(t=="LOG") continue
                if(r ~ /^(-o [A-Za-z0-9_.+-]+ )?-m conntrack --ctstate INVALID -j DROP$/) continue
                if(c=="FORWARD") {
                    if(r=="-j reject" && (std[c,i] || i==num[c])) continue
                    if(t ~ /^(ENODIA_SCHED|ENODIA_BLK|ENODIA_GEOBLK)$/) continue
                    if(r ~ /^-m conntrack --ctstate[ ](RELATED,ESTABLISHED|ESTABLISHED,RELATED) -j FLOWOFFLOAD( --hw)?$/) continue
                }
                scoped=(outbound || carrier!=lan && index(r,"-i " lan " ")==1 ||
                        carrier!="br-guest" && index(r,"-i br-guest ")==1)
                if(scoped && c ~ /^zone_(lan|guest)_forward$/ &&
                   r ~ /^-j zone_(lan|guest)_dest_(REJECT|DROP)$/ && stock_tail(t)) continue
                if(scope ~ /^(both|lan|guest)$/ && chain_can_accept(t)) early_bypass=1
                if(!inspect(t,scoped,hook_scope(c,r,scope))) return 0
            }
            return 1
        }
        function general(r,in_if,out_if,reply,    a,n,i) {
            n=split(r,a," ")
            if(a[n-1]!="-j" || a[n]!="ACCEPT" || n%2) return 0
            for(i=1;i<n-1;i+=2) {
                if(a[i]=="-i" && a[i+1]==in_if || a[i]=="-o" && a[i+1]==out_if ||
                   (a[i]=="-p" || a[i]=="-m") && a[i+1]=="tcp") continue
                if(reply && (a[i]=="-m" && a[i+1]=="conntrack" ||
                   a[i]=="--ctstate" && a[i+1] ~ /^(RELATED,ESTABLISHED|ESTABLISHED,RELATED|ESTABLISHED)$/)) continue
                return 0
            }
            return 1
        }
        function permitted(in_if,out_if,reply,    i,r) {
            for(i=1;i<=num["FORWARD"];i++) {
                r=rows["FORWARD",i]
                if(r=="-j reject") return 0
                if(policy=="DROP" && r ~ /(^| )-j RETURN$|(^| )-g /) return 0
                if(general(r,in_if,out_if,reply)) return 1
            }
            return policy=="ACCEPT"
        }
        function ipnum(ip,    a,n,i,v) {
            n=split(ip,a,".")
            if(n!=4) return -1
            for(i=1;i<=4;i++) {
                if(a[i] !~ /^[0-9]+$/ || a[i]>255) return -1
                v=v*256+a[i]
            }
            return v
        }
        function netmatch(rule,traffic,    a,b,n,m,x,y,sx,sy) {
            n=split(rule,a,"/"); m=split(traffic,b,"/")
            x=ipnum(a[1]); y=ipnum(b[1])
            if(n==1) a[2]=32
            if(m==1) b[2]=32
            if(x<0 || y<0 || n>2 || m>2 || a[2]!~/^[0-9]+$/ || b[2]!~/^[0-9]+$/ || a[2]>32 || b[2]>32) return 2
            sx=2^(32-a[2]); sy=2^(32-b[2])
            x=int(x/sx)*sx; y=int(y/sy)*sy
            if(x+sx<=y || y+sy<=x) return 0
            return x<=y && x+sx>=y+sy ? 1 : 2
        }
        function output_match(opt,v,bridge,net,    addr) {
            if(opt=="-o") {
                if(v ~ /^[A-Za-z0-9_.-]+\+$/) return index(bridge,substr(v,1,length(v)-1))==1
                if(v ~ /^[A-Za-z0-9_.-]+$/) return v==bridge
            }
            if(opt=="-s") { addr=net; sub(/\/.*/,"",addr); return netmatch(v,addr) }
            if(opt=="-d") return netmatch(v,net)
            if(opt=="-p" && v ~ /^[a-z0-9]+$/) return v=="tcp" || v=="6" || v=="all" || v=="0"
            if(opt=="--sport" && v ~ /^[0-9]+$/) return v==port
            if(opt=="-m" && v ~ /^(tcp|conntrack|state)$/) return 1
            if((opt=="--ctstate" || opt=="--state") && v ~ /^[A-Z,]+$/)
                return v ~ /(^|,)ESTABLISHED(,|$)/ || opt=="--ctstate" && v ~ /(^|,)DNAT(,|$)/
            if(opt=="--ctdir" && v ~ /^(REPLY|ORIGINAL)$/) return v=="REPLY"
            return 2
        }
        function output_verdict(c,bridge,net,    i,j,r,a,n,target,matchall,hit,neg,t,op,verdict) {
            if(!known[c] || stack[c]) return "unknown"
            stack[c]=1; verdict="RETURN"
            for(i=1;i<=num[c];i++) {
                r=rows[c,i]
                if(r ~ /["\047\\]/) { verdict="unknown"; break }
                n=split(r,a," "); matchall=1; neg=0
                for(target=1;target<=n;target++) if(a[target]=="-j" || a[target]=="-g") break
                if(target>=n) continue
                op=a[target]; t=a[target+1]
                for(j=1;j<target;j++) {
                    if(a[j]=="!") { neg=1; continue }
                    hit=output_match(a[j],a[j+1],bridge,net); j++
                    if(neg && hit!=2) hit=!hit
                    neg=0
                    if(hit==0) { matchall=0; break }
                    if(hit==2) { matchall=2; break }
                }
                if(matchall==0 || t=="LOG" || t=="NFLOG") continue
                if(op=="-g") { verdict="unknown"; break }
                if(t=="ACCEPT") {
                    if(matchall==1) { verdict=t; break }
                    continue
                }
                if(t=="RETURN") {
                    if(matchall!=1) verdict="unknown"
                    break
                }
                hit=output_verdict(t,bridge,net)
                if(hit=="RETURN") continue
                if(hit=="ACCEPT" && matchall!=1) continue
                verdict=hit; break
            }
            stack[c]=0
            return verdict
        }
        function bridge_ok(bridge,net,    verdict) {
            if(net=="" || !permitted(bridge,carrier,0) || !permitted(carrier,bridge,1)) return 0
            verdict=output_verdict("OUTPUT",bridge,net)
            return verdict=="ACCEPT" || verdict=="RETURN" && output_policy=="ACCEPT"
        }
        $1=="-P" && $2=="FORWARD" {policy=$3}
        $1=="-P" && $2=="OUTPUT" {output_policy=$3}
        $1=="-N" || $1=="-P" { known[$2]=1 }
        $1=="-A" {
            c=$2; known[c]=1
            std[c,num[c]+1]=($0 ~ / --comment[ ]("!fw3"|!fw3)( |$)/)
            sub(/^-A [^ ]+ /,"")
            sub(/(^| )-m comment --comment "([^"\\]|\\.)*"/,"")
            sub(/(^| )-m comment --comment [^ ]+/,"")
            sub(/^ /,"")
            rows[c,++num[c]]=$0
        }
        END {
            if(lan=="" || carrier=="" || policy!~/^(ACCEPT|DROP)$/ ||
               output_policy!~/^(ACCEPT|DROP)$/ || !inspect("FORWARD",0)) exit 1
            if(bridge_ok(lan,lan_net)) {print lan; allowed=1}
            if(bridge_ok("br-guest",guest_net)) {print "br-guest"; allowed=1}
            if(detail=="meta") {
                if(mf_lan) print "mf_lan=1"
                if(mf_guest) print "mf_guest=1"
            }
            exit !allowed
        } '
}
xrd_policy_clear() {
    _xrpc_snapshot=$(iptables -S 2>/dev/null) || return 2
    _xrpc_permits=$(printf '%s\n' "$_xrpc_snapshot" | xrd_forward_clear "$@") || return 1
    _xrpc_filter=$(printf '%s\n' "$_xrpc_snapshot" | sed -n '/^-A FORWARD /p')
    case "$_xrpc_filter" in *ENODIA_BLK*|*ENODIA_GEOBLK*) return 1 ;; esac
    case "$_xrpc_filter" in *ENODIA_SCHED*)
        printf '%s\n' "$_xrpc_snapshot" | grep -qxF -- '-N ENODIA_SCHED' || return 1
        _xrpc_sched=$(printf '%s\n' "$_xrpc_snapshot" | sed -n '/^-A ENODIA_SCHED /p')
        # Only the owner's home RETURN and safe-search TCP/UDP 853 rules are harmless here.
        printf '%s\n' "$_xrpc_sched" | awk '
            $0=="-A ENODIA_SCHED -o br+ -j RETURN" {next}
            /^-A ENODIA_SCHED -d [0-9.]+\/32 ! -i br\+ -o br[a-zA-Z0-9_.:-]* -p[ ](tcp|udp) -m[ ](tcp|udp) --sport 853 -m conntrack --ctdir REPLY -j DROP$/ {next}
            {if(!sub(/ -m mac --mac-source [0-9a-fA-F:]+/,"")) bad=1}
            $0 !~ /^-A ENODIA_SCHED -p[ ](tcp|udp)( -m[ ](tcp|udp))? --dport 853 -j REJECT( --reject-with[ ](tcp-reset|icmp-port-unreachable))?$/ {bad=1}
            END {exit bad}' || return 1 ;;
    esac
    # The jumps may be absent during a firewall reload. Ask the desired-state owners too.
    if [ -f "$ENODIA_DIR/geo.sh" ]; then
        _xrpc_owner=$(sh "$ENODIA_DIR/lists-update.sh" xray-forward-policy ipblock </dev/null 2>/dev/null) && [ "$_xrpc_owner" = clear ] || return 1
        _xrpc_owner=$(sh "$ENODIA_DIR/geo.sh" xray-forward-policy </dev/null 2>/dev/null) && [ "$_xrpc_owner" = clear ] || return 1
    fi
    if [ -f "$ENODIA_DIR/access-sched.sh" ]; then
        _xrpc_owner=$(sh "$ENODIA_DIR/access-sched.sh" xray-forward-policy </dev/null 2>/dev/null) && [ "$_xrpc_owner" = clear ] || return 1
    fi
    printf '%s\n' "$_xrpc_permits"
}
# In its awk program:
# - Older probes may leave a pref 51 without the local-ingress selector.
xrd_exclusions() {
    _xre_rules=$(ip -4 rule show 2>/dev/null) || return 1
    printf '%s\n' "$_xre_rules" | awk '
        ($1 ~ /^[78][2-7]:$/ || $1=="51:" && !($6=="iif" && $7=="lo")) &&
            $2=="from" && $3=="all" && $4=="to" && $5~/^[0-9.]+(\/32)?$/ {print "road",$5}
        $1=="90:" && $2=="from" && $3~/^[0-9.]+\/[0-9]+$/ && $4=="lookup" && $5=="main" {print "guest",$3}
    ' | sort -u
}
xrd_scope_rule() {   # operation, position, id, kind, address
    _xrsr_op=$1; _xrsr_pos=$2; _xrsr_id=$3
    case "$4" in
        road) set -- -d "$5" _ --ctorigdst "$5" ;;
        guest) set -- -s "$5" _ --ctorigsrc "$5" ;;
        *) return 1 ;;
    esac
    iptables -t nat "$_xrsr_op" "VPN_XRN$_xrsr_id" ${_xrsr_pos:+$_xrsr_pos} "$1" "$2" -m comment --comment enodia-xray-scope -j RETURN &&
        iptables "$_xrsr_op" "VPN_XRI$_xrsr_id" ${_xrsr_pos:+$_xrsr_pos} -m conntrack "$4" "$5" -m comment --comment enodia-xray-scope -j RETURN
}
xrd_route_impl() {
    _xrri_kind=$1; _xrri_net=$2; shift 2
    if ! xrd_requested; then "$@"; return; fi
    _xrri_ids=$(xrd_active_ids) || return 1
    for _xrri_id in $_xrri_ids; do
        if ! xrd_scope_rule -C '' "$_xrri_id" "$_xrri_kind" "$_xrri_net" 2>/dev/null; then
            xrd_scope_rule -I 1 "$_xrri_id" "$_xrri_kind" "$_xrri_net" || return 1
        fi
    done
    "$@"
}
xrd_route_run() {
    if ! xrd_requested && { [ ! -f "$ENODIA_DIR/label-lib.sh" ] || [ ! -f "$ENODIA_DIR/daemon-lib.sh" ]; }; then
        shift 2; "$@"; return
    fi
    xrd_locked xrd_route_impl "$@"
}
xrd_ingress_rule() {   # operation, carrier id, interface, address/prefix, live MAC hook
    _xrir_op=$1; _xrir_id=$2; _xrir_if=$3; _xrir_net=$4; _xrir_mf=$5; slot_map "$2" || return 1
    _xrir_port=$SM_REDIRECT; _xrir_mark=$SM_MARK
    # The OUTPUT proof covers this client prefix. Other addresses on the bridge use hev.
    set -- -i "$_xrir_if" -s "$_xrir_net" -d "${_xrir_net%/*}" -p tcp -m mark --mark "$_xrir_mark$PBR_SUFFIX" -m conntrack --ctstate DNAT --ctdir ORIGINAL
    if [ "$_xrir_mf" = 1 ]; then
        iptables "$_xrir_op" "VPN_XRI$_xrir_id" "$@" -m comment --comment enodia-xray-macfilter -j macfilter_wan || return 1
    fi
    ct_redirect_save "$_xrir_op" "VPN_XRI$_xrir_id" "$@" &&
        iptables "$_xrir_op" "VPN_XRI$_xrir_id" "$@" -m comment --comment "xray-tx-$_xrir_id-$_xra_gen" -j ACCEPT &&
        iptables "$_xrir_op" "VPN_XRO$_xrir_id" -o "$_xrir_if" -s "${_xrir_net%/*}" -p tcp \
            -m conntrack --ctstate DNAT --ctdir REPLY -m comment --comment "xray-rx-$_xrir_id-$_xra_gen" &&
        iptables -t nat "$_xrir_op" "VPN_XRN$_xrir_id" -i "$_xrir_if" -s "$_xrir_net" -p tcp -m multiport ! --dports "53,853,$_xrir_port" \
            -m addrtype --dst-type UNICAST -m mark --mark "$_xrir_mark$PBR_SUFFIX" -m conntrack --ctstate NEW --ctdir ORIGINAL \
            -j REDIRECT --to-ports "$_xrir_port"
}
xrd_rules() {   # -C or -A, carrier id, LAN interface, LAN prefix, guest prefix
    while read -r _xrr_kind _xrr_addr; do
        [ -n "$_xrr_kind" ] || continue
        xrd_scope_rule "$1" '' "$2" "$_xrr_kind" "$_xrr_addr" || return 1
    done <<EOF
$_xra_exclusions
EOF
    for _xrr_net in "$4" "$5"; do
        [ -z "$_xrr_net" ] || iptables -t nat "$1" "VPN_XRN$2" -d "$_xrr_net" -j RETURN || return 1
    done
    [ "$_xra_lan" = 0 ] || xrd_ingress_rule "$1" "$2" "$3" "$4" "$_xra_mf_lan" || return 1
    [ "$_xra_guest" = 0 ] || xrd_ingress_rule "$1" "$2" br-guest "$5" "$_xra_mf_guest" || return 1
    return 0
}
xrd_arm() {   # locked; listener ownership and live carrier verified by caller
    _xra_port=$(xrd_port "$1") || return 1
    xrd_guard "$1" || return 1
    if ! xrd_requested || ! _xra_bridges=$(xrd_policy_clear "$2" "$5" "$3" "$4" "$_xra_port" meta); then xrd_disarm "$1"; return 1; fi
    _xra_lan=0; _xra_guest=0
    [ -z "$3" ] || ! printf '%s\n' "$_xra_bridges" | grep -qxF "$2" || _xra_lan=1
    [ -z "$4" ] || ! printf '%s\n' "$_xra_bridges" | grep -qxF br-guest || _xra_guest=1
    [ "$_xra_lan:$_xra_guest" != 0:0 ] || { xrd_disarm "$1"; return 1; }
    case "$_xra_bridges" in *mf_lan=1*) _xra_mf_lan=1 ;; *) _xra_mf_lan=0 ;; esac
    case "$_xra_bridges" in *mf_guest=1*) _xra_mf_guest=1 ;; *) _xra_mf_guest=0 ;; esac
    _xra_exclusions=$(xrd_exclusions) || { xrd_disarm "$1"; return 1; }
    if xrd_live "$1"; then
        _xra_in=$(iptables -S "VPN_XRI$1" 2>/dev/null) || _xra_in=''
        _xra_gen=$(printf '%s\n' "$_xra_in" | sed -n "s/.*--comment \"\{0,1\}xray-tx-$1-\([0-9a-f-]*\)\"\{0,1\} .*/\1/p" | head -n 1)
        _xra_have=$(iptables -t nat -S "VPN_XRN$1" 2>/dev/null) || _xra_have=''
        _xra_rules=$(printf '%s\n' "$_xra_exclusions" | grep -c . || true)
        _xra_in_rules=$((_xra_rules + _xra_lan * (2 + _xra_mf_lan) + _xra_guest * (2 + _xra_mf_guest)))
        [ -z "$3" ] || _xra_rules=$((_xra_rules + 1))
        [ -z "$4" ] || _xra_rules=$((_xra_rules + 1))
        _xra_rules=$((_xra_rules + _xra_lan + _xra_guest))
        if [ -n "$_xra_gen" ] && xrd_input_order "$1" active &&
            [ "$(printf '%s\n' "$_xra_have" | grep -c '^-A ')" = "$_xra_rules" ] &&
            [ "$(printf '%s\n' "$_xra_in" | grep -c '^-A ')" = "$_xra_in_rules" ] &&
            printf '%s\n' "$_xra_have" "$_xra_in" | awk '
                /^-A VPN_XRN/ {
                    if(/ -j REDIRECT /) redirect=1
                    if(redirect && / -j RETURN$/) exit 1
                }
                /^-A VPN_XRI/ {
                    if(/ --comment "?enodia-xray-scope"? -j RETURN$/) {if(ingress) exit 1; next}
                    ingress=1
                    for(i=3;i<NF;i++) if($i=="-i") break
                    bridge=$(i+1)
                    if(/ -j macfilter_wan$/) stage=1
                    else if(/ -j CONNMARK --save-mark( |$)/) stage=2
                    else if(/ -j ACCEPT$/) stage=3
                    else exit 1
                    if(stage<=previous[bridge]) exit 1
                    previous[bridge]=stage
                }' &&
            xrd_reply_rule -C '' "$_xra_port" &&
            iptables -C INPUT -p tcp --dport "$_xra_port" -j "VPN_XRI$1" &&
            iptables -C OUTPUT -p tcp --sport "$_xra_port" -j "VPN_XRO$1" &&
            xrd_rules -C "$@" 2>/dev/null; then return 0; fi
    fi
    _xra_gen=$(cat /proc/sys/kernel/random/uuid 2>/dev/null) || return 1
    case "$_xra_gen" in ''|*[!0-9a-f-]*) return 1 ;; esac
    if xrd_disarm "$1" && xrd_guard "$1" && iptables -N "VPN_XRI$1" &&
        iptables -N "VPN_XRO$1" && iptables -t nat -N "VPN_XRN$1" && xrd_rules -A "$@" &&
        iptables -I INPUT 1 -p tcp --dport "$_xra_port" -j "VPN_XRI$1" &&
        iptables -I OUTPUT 1 -p tcp --sport "$_xra_port" -j "VPN_XRO$1" &&
        xrd_reply_rule -I 1 "$_xra_port" &&
        iptables -t nat -A PREROUTING -j "VPN_XRN$1"; then return 0; fi
    xrd_disarm "$1"
    return 1
}

# The local TCP halves never pass through xtun. Sample INPUT/OUTPUT byte
# counters, since the NAT rule counts only the first packet of each flow.
xrd_usage() {   # previous .traffic-last; rows: x<ID> generation RX TX deltaRX deltaTX
    _xus_rules=$(iptables -t filter -L -nvx 2>/dev/null) || return 1
    _xus_old=$(sed -En 's/^x(([1-9]|1[0-3]) )/old \1/p' "$1") || return 1
    printf '%s\n' "$_xus_old" "$_xus_rules" | awk '
        $1=="old" && NF==5 && $3 ~ /^[0-9a-f-]+$/ && $4 ~ /^[0-9]+$/ && $5 ~ /^[0-9]+$/ {
            old[$2]=$3; lr[$2]=$4; lt[$2]=$5; next
        }
        $2 ~ /^[0-9]+$/ {
            for(i=3;i<=NF;i++) if($i ~ /^xray-[rt]x-([1-9]|1[0-3])-[0-9a-f-]+$/) {
                id=substr($i,9); sub(/-.*/,"",id); g=substr($i,10+length(id))
                if(gen[id]!="" && gen[id]!=g) bad[id]=1
                gen[id]=g
                if(substr($i,6,1)=="r") { r[id]+=$2; seen_r[id]=1 }
                else { t[id]+=$2; seen_t[id]=1 }
            }
        }
        END {
            for(id=1;id<=13;id++) if(!bad[id] && seen_r[id] && seen_t[id]) {
                dr=(gen[id]==old[id] && r[id]>=lr[id] ? r[id]-lr[id] : r[id])
                dt=(gen[id]==old[id] && t[id]>=lt[id] ? t[id]-lt[id] : t[id])
                printf "x%s %s %.0f %.0f %.0f %.0f\n",id,gen[id],r[id],t[id],dr,dt
            }
        }'
}
xrd_add_bytes() {   # sample rows, id, raw|delta, existing RX, existing TX
    printf '%s\n' "$1" | awk -v k="x$2" -v mode="$3" -v r="$4" -v t="$5" '
        $1==k { if(mode=="raw") { r+=$3; t+=$4 } else { r+=$5; t+=$6 } }
        END { printf "%.0f %.0f\n",r,t }'
}

# mss_clamp <iface> / mss_unclamp <iface> — THE MSS OF TCP LEAVING THROUGH A CARRIER, one owner (BE7000 10.10.2026).
# The router's OWN connection that goes into a tunnel by MARK is routed twice: first without the mark — to the ISP's interface, and TCP
# writes the MSS of THAT interface (1460) into its SYN, — then mangle OUTPUT marks it and it leaves through the carrier. The far side
# answers with segments the carrier cannot take. With a plain tunnel the VPS clamps the MSS itself and nobody noticed; a server on a
# ROAD lives inside another tunnel (MTU 1188 inside WARP's 1280), the VPS knows nothing about it — and every big answer to the router
# itself was lost: the updater could not fetch its package («нет связи с GitHub»), a TLS handshake to 1.1.1.1 took 4.6 s instead
# of 0.2. Measured on the road: the same file bound to the carrier (`--interface`, MSS by its MTU) — 0.7 s, by mark — a timeout;
# through an exit without a road both ways answer alike. Clients' connections are clamped by the stock rule in FORWARD; this rule
# is for what the router sends itself, so it stands in POSTROUTING — the only mangle hook AFTER the re-route (in OUTPUT the packet
# still looks at the ISP's interface). `--clamp-mss-to-pmtu` reads the interface MTU per packet ⇒ a rider that road.sh lowered needs
# no second rule. It lives and dies with the carrier's NAT rule: whoever adds or removes `-o <iface> -j MASQUERADE` calls these
# (dev/ipt-wait-test.sh counts the pairs). No TCPMSS target in the kernel — the call fails quietly: the old path.
mss_clamp() {
	iptables -t mangle -C POSTROUTING -o "$1" -p tcp -m tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null && return 0
	iptables -t mangle -A POSTROUTING -o "$1" -p tcp -m tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null
	return 0
}
mss_unclamp() {
	iptables -t mangle -D POSTROUTING -o "$1" -p tcp -m tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null
	return 0
}

# ipt_jump_state <цепочка> <цель> — стоит ли наш прыжок: 0 — стоит, 1 — нет (или нет самой цели: её снёс reload), 2 — проверить
# не удалось. Отвечает вербам `wired` владельцев (их спрашивает сторож при выключенном VPN): чинит он ТОЛЬКО по 1 — «не смог
# проверить» (лок занят, сбой вызова) ≠ «снесено», иначе ложная починка кончается сбросом соединений. Цели нет, а саму цепочку
# прочесть можно ⇒ утилита работает, и цель правда снесена; `-C` на несуществующую цель — код 2 у части сборок, а не 1.
ipt_jump_state() {
	if ! iptables -nL "$2" >/dev/null 2>&1; then
		iptables -S "$1" >/dev/null 2>&1 && return 1
		return 2
	fi
	iptables -C "$1" -j "$2" 2>/dev/null; _ijs=$?
	case "$_ijs" in 0|1) return "$_ijs" ;; *) return 2 ;; esac
}

# ПОКОЛЕНИЕ «firewall reload»: снёс ли кто-то из НАС все iptables, пока мы ждали. Стоковый reload флашит ВСЁ (наши вырезы,
# выходы, блокировки, «доступ домой»), и кто его сделал, тот обязан переиграть снесённое (`vpn-toggle.sh repair`, ~1.4 с на
# BE7000). Раньше вызыватели `awg_setup.sh` считали reload СЛУЧИВШИМСЯ всегда — а он нужен лишь для рождения uci-зоны `awg`,
# то есть раз на загрузку; каждая смена сервера платила reload + полный переигрыш (замер BE7000 02.10.2026: смена 9.8 с, один
# переигрыш — 1.4 с). Теперь тот, кто перезагрузил, отмечает это (`fw3_gen_new`), а вызыватель сверяет отметку ДО и ПОСЛЕ.
# Отметка — случайный uuid ядра, а не счётчик и не время: «прочитал N, записал N+1» у двух одновременных писателей дал бы одно N+1,
# и читатель, заставший первое, не увидел бы второе. Чужой reload (вебморда Xiaomi) отметки не ставит — его ловит сторож (rule-heal).
FW3_GEN_FILE=/tmp/enodia-fw3.gen
fw3_gen() { cat "$FW3_GEN_FILE" 2>/dev/null; }
fw3_gen_new() { { cat /proc/sys/kernel/random/uuid 2>/dev/null || echo "$$-$RANDOM-$RANDOM"; } > "$FW3_GEN_FILE" 2>/dev/null; }

# ipt_wait_mode — ЧЕМ мы ждём лок на этом роутере: число секунд или `no`. Нужен диагностике
# (dump.sh: «правило не встало» и «правило не поставили» выглядят одинаково), а не тем, кто
# ставит правила: у них ответ один — best-effort.
ipt_wait_mode() {
	if [ -z "$IPT_BIN" ]; then echo no; return 0; fi
	# Пробу зовём В ПОДОБОЛОЧКЕ: в busybox sh нет `local`, и её внутренняя `_iptw` иначе затирала бы
	# одноимённую переменную ВЫЗЫВАЮЩЕГО (в проекте на этом уже горели — цикл `while read -r _id`
	# внутри srv_rules ронял `_id` у вызвавшей команды). Диагностику зовут раз, лишний форк не жалко.
	( _ipt_wait_probe "$IPT_BIN" "$IPT_WAIT_CACHE" )
	echo
}
