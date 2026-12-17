#!/bin/sh
# subs-lib.sh — ОБЩИЙ слой подписок: реестр `.subs` + закачка тела + анти-SSRF.
#
# Зачем отдельным файлом. Раньше «скачать подписку» умела ровно одна точка — CGI `fetch_sub`
# (панель), потому что разбор тела жил в БРАУЗЕРЕ. С появлением headless-обновления по cron
# (`subs-update.sh`) потребителей стало два, а копировать гард от SSRF и детект gzip в оба —
# ровно та ситуация, из которой выросла грабля «stale lists-lib» (две копии разъехались).
# Поэтому: примитивы — здесь, потребители сорсят с шим-фолбэком (как ip-lib/dns-lib/router-lib).
#
# Формат реестра `$ENODIA_STATE/.subs` — строки «tag⇥url⇥label» (⇥=TAB, label последним: может
# содержать пробелы). URL = КРЕД: наружу (list/бэкап-без-секретов/diag) не отдаётся, работа
# с подпиской идёт по tag. Файл пишет только CGI (save_sub/rename_sub/edit_sub_url/remove_sub),
# здесь — только ЧТЕНИЕ: cron не должен трогать реестр (иначе гонка с панелью).

: "${ENODIA_STATE:=/data/usr/app/enodia-state}"
# Реестр подписок — ПЕРСИСТ, а прежнее имя переменной указывало на каталог КОДА. Алиас
# каталога — самая незаметная форма такой ошибки: слэша после него нет, поэтому его не
# видит ни grep по `$ENODIA_DIR/`, ни проверка C46. Имя теперь само говорит, где файл.
SUBS_STATE="$ENODIA_STATE"
# Имя WAN — у владельца (ip-lib.sh::wan_iface, следит C81): им биндится вторая попытка закачки
# подписки МИМО туннеля (sub_fetch). Шим = та же строка на случай частичной установки.
if [ -f "$ENODIA_DIR/label-lib.sh" ]; then . "$ENODIA_DIR/label-lib.sh"; fi   # lbl_commit_out: a file replaced whole or not at all
command -v lbl_commit_out_as >/dev/null 2>&1 || { lbl_commit_out_as() { _lct=$1; _lcf=$2; shift 2; "$@" > "$_lct" && mv -f "$_lct" "$_lcf" && return 0; rm -f "$_lct"; return 1; }; lbl_commit_out() { _lcf=$1; shift; lbl_commit_out_as "$_lcf.$$.new" "$_lcf" "$@"; }; lbl_grep() { grep "$@" || [ "$?" -le 1 ]; }; lbl_without() { if [ -f "$1" ]; then lbl_grep -v -- "$2" "$1" || return 1; fi; [ -z "${3:-}" ] || printf '%s\n' "$3"; }; }   # write-blind: the shim of a missing library is the old line
if [ -f "$ENODIA_DIR/ip-lib.sh" ]; then . "$ENODIA_DIR/ip-lib.sh"; fi
command -v wan_iface >/dev/null 2>&1 || wan_iface() { ip route show default 2>/dev/null | awk '/^default/{d=""; for(i=1;i<=NF;i++) if($i=="dev") d=$(i+1); if(d!="" && d !~ /^(awg|xtun|tt[0-9])/){print d; exit}}'; }
if ! command -v curl_ca_opt >/dev/null 2>&1 && [ -f "$ENODIA_DIR/dns-lib.sh" ]; then . "$ENODIA_DIR/dns-lib.sh"; fi
command -v curl_ca_opt >/dev/null 2>&1 || curl_ca_opt() { return 0; }
command -v curl_ca_candidates >/dev/null 2>&1 || curl_ca_candidates() { return 0; }
if ! command -v uptime_s >/dev/null 2>&1 && [ -f "$ENODIA_DIR/clock-lib.sh" ]; then . "$ENODIA_DIR/clock-lib.sh"; fi
command -v uptime_s >/dev/null 2>&1 || uptime_s() { _cl_u=$(awk '{print int($1)}' /proc/uptime 2>/dev/null); case "$_cl_u" in ''|*[!0-9]*) _cl_u=999999999 ;; esac; echo "$_cl_u"; }

SUBS_TAB=$(printf '\t')

# sub_ip_public <адрес> — ЛИТЕРАЛ адреса публичный? Вынесено из sub_host_public по двум
# причинам: тот же вердикт нужен КАЖДОМУ шагу редиректа (см. sub_get_once), и у IPv6 гарда
# не было вовсе — `http://[::1]:8088/…` проезжал мимо проверки целиком (имя с двоеточием шло
# в nslookup, тот литерал не резолвит, а «не зарезолвили» здесь трактуется как «пропускаем»).
sub_ip_public() {
	case "$1" in
		*:*)
			awk -v a="$1" '
				function hex16(h,    k, c, d, n) {
					if (h == "" || length(h) > 4 || h ~ /[^0-9a-f]/) return -1
					n = 0
					for (k = 1; k <= length(h); k++) {
						c = substr(h, k, 1)
						d = index("0123456789abcdef", c) - 1
						n = n * 16 + d
					}
					return n
				}
				function v4priv(a1, a2, a3, a4) {
					if (a1==127 || a1==10 || a1==0) return 1
					if (a1==100 && a2>=64 && a2<=127) return 1
					if (a1==169 && a2==254) return 1
					if (a1==192 && a2==168) return 1
					if (a1==172 && a2>=16 && a2<=31) return 1
					if (a1==255 && a2==255 && a3==255 && a4==255) return 1
					return 0
				}
				BEGIN {
					s = tolower(a)
					if (index(s, "%") > 0 || s == "" || s ~ /[^0-9a-f:.]/) exit 1
					p = index(s, "::")
					if (p > 0) {
						rest = substr(s, p + 2)
						if (index(rest, "::") > 0) exit 1
						left = substr(s, 1, p - 1); right = rest
					} else {
						left = s; right = ""
					}
					has4 = 0
					if (index(s, ".") > 0) {
						if (p > 0) {
							if (right == "") exit 1
							nr = split(right, R, ":"); v4 = R[nr]; nr--
						} else {
							nl = split(left, L, ":"); v4 = L[nl]; nl--
						}
						if (split(v4, O, ".") != 4) exit 1
						for (i = 1; i <= 4; i++) {
							if (O[i] !~ /^[0-9]+$/ || length(O[i]) > 3) exit 1
							if (length(O[i]) > 1 && substr(O[i], 1, 1) == "0") exit 1
							o[i] = O[i] + 0
							if (o[i] > 255) exit 1
						}
						has4 = 1; v4hi = o[1] * 256 + o[2]; v4lo = o[3] * 256 + o[4]
					}
					if (p > 0) {
						nl = (left == "" ? 0 : split(left, L, ":"))
						if (!has4) nr = (right == "" ? 0 : split(right, R, ":"))
						need = (has4 ? 6 : 8) - nl - nr
						if (need < 1) exit 1
					} else {
						if (!has4) nl = split(left, L, ":")
						nr = 0; need = 0
						if (nl != (has4 ? 6 : 8)) exit 1
					}
					idx = 0
					for (i = 1; i <= nl; i++) { v = hex16(L[i]); if (v < 0) exit 1; W[++idx] = v }
					for (i = 1; i <= need; i++) W[++idx] = 0
					for (i = 1; i <= nr; i++) { v = hex16(R[i]); if (v < 0) exit 1; W[++idx] = v }
					if (has4) { W[++idx] = v4hi; W[++idx] = v4lo }
					if (idx != 8) exit 1
					z6 = (W[1]==0 && W[2]==0 && W[3]==0 && W[4]==0 && W[5]==0 && W[6]==0)
					if (z6 && W[7]==0 && (W[8]==0 || W[8]==1)) exit 1
					if (W[1] >= 65152 && W[1] <= 65215) exit 1
					if (W[1] >= 64512 && W[1] <= 65023) exit 1
					if (W[1] >= 65280) exit 1
					mapped = (W[1]==0 && W[2]==0 && W[3]==0 && W[4]==0 && W[5]==0 && W[6]==65535)
					siit   = (W[1]==0 && W[2]==0 && W[3]==0 && W[4]==0 && W[5]==65535 && W[6]==0)
					nat64  = (W[1]==100 && W[2]==65435 && W[3]==0 && W[4]==0 && W[5]==0 && W[6]==0)
					if (mapped || siit || nat64 || z6) {
						if (v4priv(int(W[7]/256), W[7]%256, int(W[8]/256), W[8]%256)) exit 1
					}
					exit 0
				}'
			return $? ;;
	esac
	case "$1" in
		127.*|10.*|169.254.*|192.168.*|0.*|255.255.255.255) return 1 ;;
		100.6[4-9].*|100.[7-9][0-9].*|100.1[01][0-9].*|100.12[0-7].*) return 1 ;;
		172.16.*|172.17.*|172.18.*|172.19.*|172.2[0-9].*|172.3[0-1].*) return 1 ;;
	esac
	return 0
}

_sub_nslookup() {
	local t
	t=$(sub_time_left 5) || return 124
	case "$(type nslookup 2>/dev/null)" in
		*function*) nslookup "$1" ;;
		*)
			if timeout -t 1 true 2>/dev/null; then timeout -t "$t" nslookup "$1"
			elif command -v timeout >/dev/null 2>&1; then timeout "$t" nslookup "$1"
			else nslookup "$1"
			fi ;;
	esac
}

# The DNS spelling retains the root dot for lookups and for curl's host-only cookie scope.
_sub_url_host() {
	local host root_dot=
	host=$(printf '%s' "$1" | sed -e 's|^[a-zA-Z][a-zA-Z0-9+.-]*://||' -e 's|[/?#].*$||' -e 's|^.*@||' -e 's|\]:[0-9]*$|]|' -e 's|:[0-9]*$||' -e 's|^\[||' -e 's|\]$||' | tr 'A-Z' 'a-z')
	# Reject percent-encoded hostnames, IPv6 scope IDs and whitespace/control characters.
	case "$host" in *%*|*[!\!-~]*) return 1 ;; esac
	case "$host" in *.) [ "${2:-}" != dns ] || root_dot=. ;; esac
	while [ "${host%.}" != "$host" ]; do host=${host%.}; done
	[ -n "$host" ] && printf '%s\n' "$host$root_dot"
}

# sub_host_public <url> — хост URL публичный? Панель и cron ходят под root, поэтому ссылка
# подписки НЕ должна вести на внутренние сервисы (127.0.0.1:8088, роутер 192.168.31.1,
# cloud-metadata 169.254.169.254). Имя резолвим и проверяем полученный IP. 0 = публичный
# (можно), 1 = приватный/loopback/link-local (блок). Не зарезолвили — НЕ блокируем (curl всё
# равно не сходит; ложно отвергать легит-подписку при неготовом DNS не хотим).
sub_host_public() {
	_h=$(_sub_url_host "$1" dns) || return 1
	_hl=${_h%.}
	case "$_hl" in localhost|*.localhost) return 1 ;; esac
	case "$_hl" in
		*:*)       _ip="$_hl" ;;                      # IPv6-литерал (скобки уже сняты)
		*[!0-9.]*)
			# Reject numeric/hex inet_aton IPv4 shorthands (e.g. 0x7f000001, 0x7f.0.0.1, 127.0x1).
			if printf '%s\n' "$_hl" | grep -qE '^(0x[0-9a-f]+|[0-9]+)(\.(0x[0-9a-f]+|[0-9]+))*$'; then
				return 1
			fi
			# Query the original hostname (preserving any trailing root dot) and fail closed on timeout.
			_nsrc=0; _nsout=$(_sub_nslookup "$_h" 2>/dev/null) || _nsrc=$?
			case "$_nsrc" in 124|137|143) return 1 ;; esac
			_ips=$(printf '%s\n' "$_nsout" | awk '/^Name:/{f=1;next} f&&/Address/{for(i=2;i<=NF;i++) if($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ || (($i ~ /::/ || $i ~ /:[0-9A-Fa-f]/) && $i ~ /^[0-9A-Fa-f:.]+$/ && $i !~ /^[0-9]+:$/)) print $i}')
			[ -n "$_ips" ] || return 0
			for _ip in $_ips; do sub_ip_public "$_ip" || return 1; done
			return 0 ;;
		*)
			# Allow only canonical 4-octet decimal IPv4 (reject integer/short/octal forms like 2130706433, 127.1, 0177.0.0.1).
			case "$_hl" in
				0[0-9]*|*.0[0-9]*|*.*.*.*.*) return 1 ;;
				*.*.*.*) _ip="$_hl" ;;
				*) return 1 ;;
			esac ;;
	esac
	[ -n "$_ip" ] || return 0
	sub_ip_public "$_ip"
}

# The response and decompression byte ceiling protects /tmp on 128 MiB routers.
SUB_MAXSIZE=${SUB_MAXSIZE:-4194304}
# Keep the entire fetch (hops, CA retries, WAN retry) inside uhttpd's 120 s CGI ceiling.
SUB_FETCH_BUDGET=${SUB_FETCH_BUDGET:-90}
SUB_HOP_TIMEOUT=${SUB_HOP_TIMEOUT:-25}

# --- ОСТАТОК ПОДПИСКИ: заголовок `subscription-userinfo` ---------------------------------------
# Сколько трафика осталось и когда кончается срок, провайдер сообщает РОВНО ОДНИМ способом —
# заголовком ОТВЕТА на ту же закачку: `subscription-userinfo: upload=…; download=…; total=…;
# expire=…` (де-факто стандарт v2board и совместимых панелей). В ТЕЛЕ подписки этих чисел нет
# вовсе, а отдельный запрос ради заголовка — это второй поход в сеть за тем же ответом, который у
# части провайдеров ещё и считается обращением. Поэтому ловим его ТУТ ЖЕ, на закачке тела.
# Цифры И потолок длины: число сюда пишет ЧУЖОЙ сервер, а арифметика у busybox 64-битная —
# «total=99999999999999999999999» дальше поехало бы в вычитание остатка и в JSON панели.
sub_ui_num() {
	case "$1" in ''|*[!0-9]*) printf '0'; return ;; esac
	[ "${#1}" -le 18 ] && printf '%s' "$1" || printf '0'
}

# sub_userinfo_read <файл-дампа-заголовков> — разобрать заголовок в SUB_UI_*.
# SUB_UI_HAVE=1 ТОЛЬКО когда заголовок ПРИШЁЛ: `total=0` у провайдера значит «трафик без лимита»,
# и отличить это от «провайдер лимитов не сообщает» можно ровно по ФАКТУ заголовка — иначе панель
# нарисовала бы «осталось 0» там, где ограничения нет вовсе.
sub_userinfo_read() {
	SUB_UI_HAVE=0; SUB_UI_UP=0; SUB_UI_DOWN=0; SUB_UI_TOTAL=0; SUB_UI_EXP=0
	[ -s "$1" ] || return 1
	# ПОТОЛОК НА ДАМП — по той же причине, что SUB_MAXSIZE на тело: заголовки пишет чужой сервер,
	# они лежат в /tmp (ОЗУ), и `--max-filesize` их НЕ ограничивает. Настоящий дамп — единицы
	# килобайт; всё, что крупнее, разбирать незачем (а сам файл вызыватель снимет сразу после).
	_uz=$(wc -c < "$1" 2>/dev/null); case "$_uz" in ''|*[!0-9]*) _uz=0 ;; esac
	[ "$_uz" -le 262144 ] || return 1
	# tail -1 — дамп несёт заголовки ВСЕХ ответов цепочки (у curl `-D` пишет и промежуточные 30x):
	# значение даёт последний, тот, чьё тело мы и взяли. `tr 'A-Z;' 'a-z '` разом снимает регистр
	# ключей и превращает разделитель в пробел — дальше хватает обычного разбиения на слова.
	_ui=$(grep -i '^subscription-userinfo:' "$1" 2>/dev/null | tail -1 | cut -d: -f2- | tr -d ' \r\n' | tr 'A-Z;' 'a-z ')
	[ -n "$_ui" ] || return 1
	SUB_UI_HAVE=1
	# Режем строку САМИ, а не `for _kv in $_ui`: неквотированное раскрытие проходит ГЛОББИНГ, и
	# звёздочка в заголовке (его пишет чужой сервер) превратилась бы в список файлов текущего
	# каталога. `set -f` здесь не годится — библиотеку сорсят чужие скрипты, и менять им режим
	# шелла мы не вправе.
	while [ -n "$_ui" ]; do
		_kv=${_ui%% *}; _ui=${_ui#"$_kv"}; _ui=${_ui# }
		case "$_kv" in
			upload=*)   SUB_UI_UP=$(sub_ui_num "${_kv#upload=}") ;;
			download=*) SUB_UI_DOWN=$(sub_ui_num "${_kv#download=}") ;;
			total=*)    SUB_UI_TOTAL=$(sub_ui_num "${_kv#total=}") ;;
			expire=*)   SUB_UI_EXP=$(sub_ui_num "${_kv#expire=}") ;;
		esac
	done
	return 0
}

# --- ЧТО ПОДПИСКА СООБЩИЛА О СЕБЕ: `$ENODIA_STATE/.sub-info` -----------------------------------
# Строки «tag⇥ok_ts⇥err_ts⇥have⇥upload⇥download⇥total⇥expire[⇥reason[⇥detail]]» (⇥=TAB).
#   ok_ts  — когда тело подписки скачалось В ПОСЛЕДНИЙ РАЗ; это возраст ЧИСЕЛ, а не строки;
#   err_ts — когда сорвалось последнее обновление (0 = последнее прошло);
#   have   — приходил ли заголовок вообще (см. sub_userinfo_read).
# ДВЕ ОТМЕТКИ, А НЕ ОДНА, и это не педантизм: числа провайдера стареют вместе с ЗАКАЧКОЙ, а сбой —
# событие другого дня. С одной отметкой карточка либо старила бы свежие числа («данные 3 дня
# назад» сразу после успешной закачки), либо выдавала месячной давности остаток за сегодняшний.
# ЧИСЛА ПЕРЕЖИВАЮТ СБОЙ НАМЕРЕННО: не скачалось — остаток не изменился, изменился лишь его
# возраст. А вот успешная закачка БЕЗ заголовка числа СНИМАЕТ: провайдер перестал их сообщать.
sub_info_put() {
	_pt="$1"; _ps="$2"
	case "$_pt" in ''|*[!a-z0-9-]*) return 1 ;; esac
	_pf="$SUBS_STATE/.sub-info"
	_reason_field=""
	_pok=0; _perr=0; _phv=0; _pup=0; _pdn=0; _ptt=0; _pex=0
	# Прежнюю строку читаем ЦИКЛОМ ИЗ ФАЙЛА, а не `grep | read`: труба — подоболочка, и все семь
	# полей умерли бы вместе с ней (та же грабля, из-за которой mount-lib отдаёт итог переменными).
	if [ -f "$_pf" ]; then
		while IFS="$SUBS_TAB" read -r _pk _a1 _a2 _a3 _a4 _a5 _a6 _a7 _reason _detail || [ -n "$_pk" ]; do
			[ "$_pk" = "$_pt" ] || continue
			_pok=$_a1; _perr=$_a2; _phv=$_a3; _pup=$_a4; _pdn=$_a5; _ptt=$_a6; _pex=$_a7
			case "$_reason" in
				hwid) _reason_field="${SUBS_TAB}hwid" ;;
				stub) _reason_field="${SUBS_TAB}stub${SUBS_TAB}$_detail" ;;
			esac
		done < "$_pf"
	fi
	# Каждое поле — только цифры: файл переживает обновление, и одна битая строка (обрезанная
	# запись, правка руками) иначе уехала бы в JSON панели как есть.
	case "$_pok"  in ''|*[!0-9]*) _pok=0  ;; esac
	case "$_perr" in ''|*[!0-9]*) _perr=0 ;; esac
	case "$_phv"  in 0|1) : ;; *) _phv=0  ;; esac
	case "$_pup"  in ''|*[!0-9]*) _pup=0  ;; esac
	case "$_pdn"  in ''|*[!0-9]*) _pdn=0  ;; esac
	case "$_ptt"  in ''|*[!0-9]*) _ptt=0  ;; esac
	case "$_pex"  in ''|*[!0-9]*) _pex=0  ;; esac
	_pnow=$(date +%s 2>/dev/null | tr -cd '0-9'); [ -n "$_pnow" ] || _pnow=0
	if [ "$_ps" = ok ] || [ "$_ps" = fetched ]; then
		_pok=$_pnow
		if [ "$_ps" = ok ] || [ -z "$_reason_field" ]; then _perr=0; _reason_field=""; fi
		_phv=${SUB_UI_HAVE:-0}; _pup=${SUB_UI_UP:-0}; _pdn=${SUB_UI_DOWN:-0}
		_ptt=${SUB_UI_TOTAL:-0}; _pex=${SUB_UI_EXP:-0}
	elif [ "$_ps" = imported ]; then
		# A browser relay carries no quota headers. Retain their age and clear only the import failure.
		[ "$_perr" != 0 ] || [ -n "$_reason_field" ] || return 0
		_perr=0; _reason_field=""
	else
		_perr=$_pnow
		[ "$_ps" != import-fail ] || _reason_field=""
		if [ "$_ps" = hwid ]; then
			if [ -n "${3:-}" ]; then _reason_field="${SUBS_TAB}stub${SUBS_TAB}$3"
			else _reason_field="${SUBS_TAB}hwid"; fi
		fi
	fi
	# ЦЕЛИКОМ ЛИБО НИКАК — label-lib.sh::lbl_commit_out (grep при неудачной записи выходит с кодом 0). ИМЯ ВРЕМЕННОГО У НЕГО —
	# С ПИДОМ И С ХВОСТОМ `.new`, и оба нужны. Пид: писателей ДВА и без общего
	# лока (cron и CGI импорта), а с общим именем один успел бы сделать `mv` НЕДОПИСАННОГО файла
	# другого — это уже не потеря отметки, а битая строка. Хвост: `*.new` — то, что `clean.sh`
	# знает как мусор, а обрыв процесса ровно между записью и `mv` иначе оставил бы на флеше
	# файл, которого не опознаёт никто.
	lbl_commit_out "$_pf" lbl_without "$_pf" "^$_pt$SUBS_TAB" \
		"$_pt$SUBS_TAB$_pok$SUBS_TAB$_perr$SUBS_TAB$_phv$SUBS_TAB$_pup$SUBS_TAB$_pdn$SUBS_TAB$_ptt$SUBS_TAB$_pex$_reason_field" 2>/dev/null
	return 0
}

# sub_info_drop <tag> — снять строку подписки (её удалили). Осиротевшая строка жила бы вечно и
# всплыла бы счётчиками чужой подписки, если тег когда-нибудь заведут заново.
sub_info_drop() {
	_dt="$1"; _df="$SUBS_STATE/.sub-info"
	case "$_dt" in ''|*[!a-z0-9-]*) return 1 ;; esac
	[ -f "$_df" ] || return 0
	lbl_commit_out "$_df" lbl_grep -v "^$_dt$SUBS_TAB" "$_df" 2>/dev/null
	return 0
}

# --- HOW THE ROUTER PRESENTS ITSELF TO A PROVIDER: `$ENODIA_STATE/.sub-client` ---------------------------------------
# Lines «tag⇥client⇥ua⇥hwon⇥hwid⇥hwsrc» (⇥=TAB; an empty field is written `-`: busybox `read` folds consecutive TABs and the
# fields after an empty one would shift). Panels like Remnawave give a subscription only to «their» apps — by the User-Agent —
# and count devices by `x-hwid` (device limit on ⇒ a request without it is refused, 404). The router sent every provider the same
# «enodia-panel/1.0», and such a subscription did not download at all (a provider admitting only Happ — the chat, 28.10.2026).
# PER SUBSCRIPTION: one provider wants Happ, another nothing.
#   client — enodia | happ | v2rayng | custom; the presets' strings live in ONE place, sub_client_ua (an update can follow an
#            app's new version for everyone); `ua` — custom's own line only;
#   hwon   — send `x-hwid` (1/0); hwid — the value, KEPT when switched off: a new one each time would take another of the
#            provider's device slots; hwsrc — gen (made by the router) | own (pasted from an app: the router takes its slot).
# The HWID identifies a device to the provider — the same kind of secret as the link: 600, the dump hides it, the backup carries
# it in its secret part. No line ⇒ enodia without a HWID — the request as before, byte for byte.
SUB_UA_DEFAULT='enodia-panel/1.0'
sub_client_ua() {   # $1 client, $2 custom's own line → the User-Agent to send
	case "$1" in
		happ)    printf '%s' 'Happ/3.0' ;;
		v2rayng) printf '%s' 'v2rayNG/1.10.6' ;;
		custom)  printf '%s' "$2" ;;
		*)       printf '%s' "$SUB_UA_DEFAULT" ;;
	esac
}
# A custom User-Agent and a pasted HWID come from the panel and go out as a request header: printable ASCII only (a CR/LF
# would inject a header of its own, a TAB would break the TSV), bounded.
sub_ua_ok()   { case "$1" in ''|-|*[!\ -~]*) return 1 ;; esac; [ "${#1}" -le 200 ]; }
sub_hwid_ok() { case "$1" in ''|-|*[!A-Za-z0-9._:+/=-]*) return 1 ;; esac; [ "${#1}" -ge 4 ] && [ "${#1}" -le 128 ]; }
# A router-made HWID: 32 hex of the kernel's uuid (none — pid and epoch).
sub_hwid_new() {
	_shn=$(tr -d '\n-' < /proc/sys/kernel/random/uuid 2>/dev/null)
	sub_hwid_ok "$_shn" || _shn=$(printf '%08x%08x' "$$" "$(date +%s 2>/dev/null)")
	printf '%s' "$_shn"
}
# sub_client_read <tag> → SUB_CL SUB_CL_UA SUB_CL_HWON SUB_CL_HWID SUB_CL_HWSRC (defaults: no line, or a field that fails its form).
sub_client_read() {
	SUB_CL=enodia; SUB_CL_UA=''; SUB_CL_HWON=0; SUB_CL_HWID=''; SUB_CL_HWSRC=gen
	[ -f "$SUBS_STATE/.sub-client" ] || return 0
	while IFS="$SUBS_TAB" read -r _sck _scc _scu _sch _sci _scs || [ -n "$_sck" ]; do
		[ "$_sck" = "$1" ] || continue
		case "$_scc" in enodia|happ|v2rayng|custom) SUB_CL=$_scc ;; esac
		sub_ua_ok "$_scu" && SUB_CL_UA=$_scu
		[ "$SUB_CL" = custom ] && [ -z "$SUB_CL_UA" ] && SUB_CL=enodia   # a custom client without its line is no client
		sub_hwid_ok "$_sci" && SUB_CL_HWID=$_sci
		[ "$_sch" = 1 ] && [ -n "$SUB_CL_HWID" ] && SUB_CL_HWON=1
		[ "$_scs" = own ] && SUB_CL_HWSRC=own
	done < "$SUBS_STATE/.sub-client"
	return 0
}
# sub_client_put <tag> <client> <ua> <hwon> <hwid> <hwsrc> — the panel's word checked HERE (each field by its form); 1 = refused.
sub_client_put() {
	case "$1" in ''|*[!a-z0-9-]*) return 1 ;; esac
	case "$2" in enodia|happ|v2rayng|custom) : ;; *) return 1 ;; esac
	_scu=-; if [ "$2" = custom ]; then sub_ua_ok "$3" || return 1; _scu=$3; fi
	_sci=-; if [ -n "$5" ] && [ "$5" != - ]; then sub_hwid_ok "$5" || return 1; _sci=$5; fi
	_sch=0; [ "$4" = 1 ] && _sch=1
	[ "$_sch" = 1 ] && [ "$_sci" = - ] && return 1   # «send a HWID» with none
	_scs=gen; [ "$6" = own ] && _scs=own
	( umask 077; lbl_commit_out "$SUBS_STATE/.sub-client" lbl_without "$SUBS_STATE/.sub-client" "^$1$SUBS_TAB" \
		"$1$SUBS_TAB$2$SUBS_TAB$_scu$SUBS_TAB$_sch$SUBS_TAB$_sci$SUBS_TAB$_scs" ) 2>/dev/null
}
# sub_client_drop <tag> — the subscription is removed: its line goes too (a tag set up again later must not inherit the HWID).
sub_client_drop() {
	case "$1" in ''|*[!a-z0-9-]*) return 1 ;; esac
	[ -f "$SUBS_STATE/.sub-client" ] || return 0
	( umask 077; lbl_commit_out "$SUBS_STATE/.sub-client" lbl_grep -v "^$1$SUBS_TAB" "$SUBS_STATE/.sub-client" ) 2>/dev/null
	return 0
}

sub_time_left() {
	local cap="${1:-$SUB_HOP_TIMEOUT}" now left
	[ -n "${_sub_deadline:-}" ] || { printf '%s' "$cap"; return 0; }
	command -v uptime_s >/dev/null 2>&1 || { printf '%s' "$cap"; return 0; }
	now=$(uptime_s)
	case "$now" in ''|*[!0-9]*|999999999) printf '%s' "$cap"; return 0 ;; esac
	left=$((_sub_deadline - now))
	[ "$left" -gt 0 ] || return 1
	[ "$left" -lt "$cap" ] && printf '%s' "$left" || printf '%s' "$cap"
}

_sub_hdr_status() {
	[ -s "$1" ] || return 1
	awk '/^HTTP\/[0-9.]*[[:space:]]+[0-9][0-9][0-9]/{c=$2} END{if(c!=""){print c; exit 0}; exit 1}' "$1" 2>/dev/null
}
_sub_hdr_is_redir() {
	case "$(_sub_hdr_status "$1")" in 3[0-9][0-9]) return 0 ;; esac
	return 1
}

# Fetch one already admitted hop. Stock curl can reject a valid site until its
# system CA file is named explicitly; try verified system bundles directly on the
# admitted GET (rc 60/77 fails during TLS handshake before any HTTP bytes are sent)
# so providers that drop/reset HEAD / still work and the shared CA cache stays clean.
sub_get_hop() {
	local url="$1" out="$2" iface="$3" ca="" tried="" tried_def=0 cached="" cand="" ciph="" tried_ciph=0 t loc rc
	shift 3
	SUB_HOP_LOC=""
	[ -z "$iface" ] || set -- "$@" --interface "$iface"
	[ -z "${_sub_cjar:-}" ] || set -- "$@" -b "$_sub_cjar" -c "$_sub_cjar.next"
	# Reuse a CA bundle already verified during an earlier hop of this fetch, but
	# always keep curl's default trust as a fallback for this hop if it fails.
	case "$url" in [Hh][Tt][Tt][Pp][Ss]://*) ca="${_sub_ca:-}" ;; esac
	[ -n "$ca" ] || tried_def=1
	while :; do
		t=$(sub_time_left "$SUB_HOP_TIMEOUT") || return 28
		rc=0
		loc=$(
			umask 077
			[ -z "$ciph" ] || set -- "$@" --ciphers "$ciph"
			[ -z "$ca" ] || set -- "$@" --cacert "$ca"
			curl -q -s -g --max-time "$t" --max-filesize "$SUB_MAXSIZE" -A "$SUB_UA_DEFAULT" \
				"$@" -D "$out.hdr" -o "$out" -w '%{redirect_url}' "$url" 2>/dev/null
		) || rc=$?
		case "$rc" in
			35)
				# Stock OpenSSL 1.1.1l (no-tls1_3) with curl 8.4.0 omits ECDHE-ECDSA-AES256-SHA
				# from its default cipher list; retry once with OpenSSL's DEFAULT list on HTTPS.
				[ -z "${_sub_cjar:-}" ] || rm -f "$_sub_cjar.next" 2>/dev/null
				rm -f "$out" "$out.hdr" 2>/dev/null
				case "$url" in [Hh][Tt][Tt][Pp][Ss]://*) ;; *) return "$rc" ;; esac
				if [ "$tried_ciph" = 0 ]; then
					tried_ciph=1
					ciph=DEFAULT
					continue
				fi
				return "$rc" ;;
			60|77)
				# A handshake failure can still write a jar. Retry with the last completed hop's cookies.
				[ -z "${_sub_cjar:-}" ] || rm -f "$_sub_cjar.next" 2>/dev/null
				rm -f "$out" "$out.hdr" 2>/dev/null
				case "$url" in [Hh][Tt][Tt][Pp][Ss]://*) ;; *) return "$rc" ;; esac
				[ -z "$ca" ] || tried="$tried|$ca|"
				ca=""
				if [ "$tried_def" = 0 ]; then
					tried_def=1
					continue
				fi
				if [ -z "$cached" ]; then
					cached="-"
					# Require the allowlist validator (guards against a mixed deploy with an older dns-lib.sh).
					if command -v curl_ca_is_candidate >/dev/null 2>&1; then
						cand=$(curl_ca_opt)
						case "$cand" in
							'--cacert '?*)
								cand=${cand#--cacert }
								if curl_ca_is_candidate "$cand"; then
									case "$tried" in *"|$cand|"*) ;; *) ca="$cand" ;; esac
								fi ;;
						esac
					fi
				fi
				if [ -z "$ca" ]; then
					for cand in $(curl_ca_candidates); do
						case "$tried" in *"|$cand|"*) continue ;; esac
						ca="$cand"; break
					done
				fi
				[ -n "$ca" ] || return "$rc" ;;
			*)
				# If a non-OpenSSL curl build rejects --ciphers (e.g. rc=2/48/59), keep
				# the original TLS handshake failure (35) instead of turning it into a new error.
				if [ -n "$ciph" ] && [ "$rc" != 0 ] && [ ! -s "$out.hdr" ] && [ ! -s "$out" ]; then
					case "$rc" in
						2|48|59)
							[ -z "${_sub_cjar:-}" ] || rm -f "$_sub_cjar.next" 2>/dev/null
							rm -f "$out" "$out.hdr" 2>/dev/null
							return 35 ;;
					esac
				fi
				if [ -n "${_sub_cjar:-}" ]; then
					if [ "$rc" = 0 ] && [ -s "$out.hdr" ]; then
						# Older curl omits its output jar when the last cookie expires.
						if [ -f "$_sub_cjar.next" ]; then
							mv -f "$_sub_cjar.next" "$_sub_cjar"
						else
							(umask 077; : > "$_sub_cjar")
						fi 2>/dev/null || { rm -f "$out" "$out.hdr" "$_sub_cjar.next" 2>/dev/null; return 23; }
					else
						rm -f "$_sub_cjar.next" 2>/dev/null
					fi
				fi
				if [ -s "$out.hdr" ]; then _sub_ca="$ca"; fi
				SUB_HOP_LOC="$loc"
				return "$rc" ;;
		esac
	done
}

# sub_get_once <url> <файл> <интерфейс или пусто> [доп. опции curl] — одна попытка со следованием редиректам ВРУЧНУЮ.
# Почему не `-L --max-redirs 3`: короткая цепочка от подмены не защищает НИСКОЛЬКО — гард
# sub_host_public проверяет только ИСХОДНУЮ ссылку, а ОДНОГО хопа `Location: http://127.0.0.1:8088/…`
# довольно, чтобы root-curl сходил во внутренний сервис (комментарий тут прежде утверждал
# обратное). Теперь каждый хоп проходит тот же гард ДО перехода.
# `-f` намеренно НЕТ: тело ошибки провайдера («No keys available after processing») читает
# update_one и показывает человеку ЕГО СЛОВА вместо «не распознали серверов».
# Status 2 is an admission refusal. The previous hop's body and headers belong to the redirect.
sub_get_once() {
	local _sub_parent=${2%/*} _sub_template=/tmp/.enodia-subck.XXXXXX _sub_state _sub_attempt_rc=0
	SUB_FETCH_PARTIAL=0
	rm -f "$2" "$2.hdr" 2>/dev/null
	# Prefer the caller's temporary workspace so its EXIT trap can also clean up the jar.
	# curl treats any -b argument containing '=' as cookie text. Keep that case and shared paths on the fallback.
	case "$_sub_parent" in
		*'='*) ;;
		/tmp/*)
			if [ -d "$_sub_parent" ] && [ ! -L "$_sub_parent" ] &&
			   [ "$(CDPATH= cd -P "$_sub_parent" 2>/dev/null && pwd -P)" = "$_sub_parent" ]; then
				case "$(stat -c '%u:%a' "$_sub_parent" 2>/dev/null)" in
					"$(id -u)":7[0145][0145]) _sub_template=$_sub_parent/.enodia-subck.XXXXXX ;;
				esac
			fi ;;
	esac
	# The attempt owns even a fallback jar when the caller exits on a signal. Its traps are private.
	# Return the partial flag and verified CA (reused on WAN retry) separately from the admission status.
	_sub_state=$(
		umask 077
		_sub_ckdir=''
		trap '[ -z "$_sub_ckdir" ] || { rm -f "$_sub_ckdir/cookies" "$_sub_ckdir/cookies.next"; rmdir "$_sub_ckdir"; }' EXIT
		trap 'exit 1' TERM HUP INT
		_sub_ckdir=$(mktemp -d "$_sub_template" 2>/dev/null) || exit 1
		_sub_cjar=$_sub_ckdir/cookies
		: > "$_sub_cjar" || exit 1
		_sub_get_hops "$@" >/dev/null || _sub_attempt_rc=$?
		printf '%s:%s' "$SUB_FETCH_PARTIAL" "${_sub_ca:-}"
		exit "$_sub_attempt_rc"
	) || _sub_attempt_rc=$?
	if [ -n "$_sub_state" ]; then
		SUB_FETCH_PARTIAL=${_sub_state%%:*}
		_sub_ca=${_sub_state#*:}
	else
		# A signalled worker can leave bytes before it has classified the response.
		rm -f "$2" "$2.hdr" 2>/dev/null
	fi
	return "$_sub_attempt_rc"
}

_sub_get_hops() {
	local _from_host _to_host
	_gu="$1"; _go="$2"; local _gwan="$3" _ghttps=0; shift 3
	_hop=0
	while [ "$_hop" -le 3 ]; do
		case "$_gu" in
			[Hh][Tt][Tt][Pp][Ss]://*) _ghttps=1 ;;
			[Hh][Tt][Tt][Pp]://*) [ "$_ghttps" = 0 ] || return 2 ;;
			*) return 2 ;;
		esac
		sub_time_left 1 >/dev/null || return 1
		sub_host_public "$_gu" || return 2
		_grc=0; sub_get_hop "$_gu" "$_go" "$_gwan" "$@" || _grc=$?
		_loc=$SUB_HOP_LOC
		if [ "$_grc" != 0 ]; then
			if [ -n "$_loc" ] || _sub_hdr_is_redir "$_go.hdr"; then
				# An interrupted 3xx redirect body is never terminal feed/list data.
				rm -f "$_go" "$_go.hdr" 2>/dev/null
				break
			fi
			if [ "$_grc" = 63 ] || [ -s "$_go" ]; then SUB_FETCH_PARTIAL=1; fi
			break
		fi
		if [ -z "$_loc" ]; then
			case "$(_sub_hdr_status "$_go.hdr")" in
				3[0-9][0-9]) rm -f "$_go" "$_go.hdr" 2>/dev/null; return 1 ;;
				206) SUB_FETCH_PARTIAL=1; rm -f "$_go" "$_go.hdr" 2>/dev/null; return 1 ;;
			esac
			break
		fi
		if [ "$_hop" = 3 ]; then SUB_FETCH_PARTIAL=1; rm -f "$_go" "$_go.hdr"; return 1; fi
		# Only the terminal response may supply quota or subscription bytes, including on admission refusal.
		rm -f "$_go" "$_go.hdr" 2>/dev/null
		_from_host=$(_sub_url_host "$_gu" dns) || return 2
		_to_host=$(_sub_url_host "$_loc" dns) || return 2
		# Firmware curl can accept cookies for a public suffix. Scope the jar to this host ourselves.
		if [ "$_from_host" != "$_to_host" ]; then
			(umask 077; : > "$_sub_cjar") 2>/dev/null || return 1
		fi
		_gu="$_loc"; _hop=$((_hop+1))
	done
	# --max-filesize молчит, когда сервер не сказал Content-Length (chunked), поэтому размер
	# сверяем и по факту: усечь по месту нечем (тело пишет сам curl), но принять — тем более.
	if [ -s "$_go" ]; then
		_sz=$(wc -c < "$_go" 2>/dev/null); case "$_sz" in ''|*[!0-9]*) _sz=0 ;; esac
		[ "$_sz" -gt "$SUB_MAXSIZE" ] && { SUB_FETCH_PARTIAL=1; rm -f "$_go" "$_go.hdr" 2>/dev/null; return 1; }
	fi
	[ -s "$_go" ]
}

# The extra byte distinguishes an exact fit. Keep gunzip's status too: an incomplete gzip can emit a useful prefix.
sub_unpack_body() {
	[ "$(head -c 2 "$1" | base64 | tr -d '\r\n')" = H4s= ] || return 0
	if ! ( gunzip -c "$1" 2>/dev/null; echo "$?" > "$1.gz.status" ) | head -c "$((SUB_MAXSIZE+1))" > "$1.gz"; then
		SUB_FETCH_PARTIAL=1
		rm -f "$1" "$1.gz" "$1.gz.status"
		return 1
	fi
	if [ "$(wc -c < "$1.gz")" -gt "$SUB_MAXSIZE" ]; then
		SUB_FETCH_PARTIAL=1
		head -c "$SUB_MAXSIZE" "$1.gz" > "$1" || rm -f "$1"
	else
		[ "$(cat "$1.gz.status" 2>/dev/null)" = 0 ] || SUB_FETCH_PARTIAL=1
		mv -f "$1.gz" "$1" || { SUB_FETCH_PARTIAL=1; rm -f "$1"; }
	fi
	rm -f "$1.gz" "$1.gz.status"
	[ -s "$1" ]
}

# sub_fetch <url> <файл> [доп. опции curl] — скачать тело подписки в файл. Возврат 0 = непустое тело.
# Доп. опции нужны НЕ подписке, а второму потребителю — пакетному импорту списка доменов/адресов из
# панели: там `-f` ОБЯЗАТЕЛЕН. Для подписки тело ошибки осмысленно (её показывают человеку словами
# провайдера), а для списка страница 404 — это «список», и её текст молча превращается в правила
# (замер: из типовой строки ошибки парсер достаёт ДВА «домена»). Один загрузчик, разная политика
# у вызывающего — вместо второй копии закачки.
# Тело качаем В ФАЙЛ, а не в переменную: часть панелей (durev) отдаёт gzip БЕЗУСЛОВНО, а
# NUL-байты обрезали бы shell-переменную. Возврат 0 = есть тело, SUB_FETCH_PARTIAL=1 = остаток неизвестен.
#
# ДВЕ ПОПЫТКИ, и это не перестраховка (замер на живом BE7000 29.07.2026): хост подписки часто
# сам лежит в `iplist_set` (opencck) ⇒ router-локальный curl метится в mangle OUTPUT и уходит
# ВНУТРЬ ТУННЕЛЯ, а VPS этот хост не отдаёт — `http=000` при живой подписке. Тот же корень, что
# у пинга серверов подписки. Порядок попыток осознан: сперва как есть (у кого подписка ЗАБЛОКИРОВАНА
# провайдером, её достаёт как раз туннель), затем принудительно через WAN (`--interface` = SO_BINDTODEVICE,
# мимо fwmark-роутинга).
sub_fetch() {
	_u="$1"; _o="$2"
	[ -n "$_u" ] && [ -n "$_o" ] || return 1
	shift 2
	local _sub_ca="" _sub_deadline="" _sub_now
	if command -v uptime_s >/dev/null 2>&1; then
		_sub_now=$(uptime_s)
		case "$_sub_now" in ''|*[!0-9]*|999999999) ;; *) _sub_deadline=$((_sub_now + SUB_FETCH_BUDGET)) ;; esac
	fi
	rm -f "$_o" "$_o.gz" "$_o.hdr" 2>/dev/null
	SUB_FETCH_VIA=""
	SUB_UI_HAVE=0; SUB_UI_UP=0; SUB_UI_DOWN=0; SUB_UI_TOTAL=0; SUB_UI_EXP=0
	sub_get_once "$_u" "$_o" "" "$@" || [ "$?" -ne 2 ] || return 1
	if [ ! -s "$_o" ] && [ "$SUB_FETCH_PARTIAL" = 0 ] && sub_time_left 1 >/dev/null; then
		# Имя WAN — у владельца (ip-lib.sh::wan_iface, следит C81). До 05.09.2026 тут стояло
		# `ip route get 8.8.8.8`: в awg-режиме плагин кладёт `<DNS>/32 dev awg0`, и при `DNS = 8.8.8.8`
		# в конфиге «вторая попытка через WAN» биндилась В туннель — ровно в том случае, ради
		# которого заведена (хост подписки ∈ iplist_set, VPS его не отдаёт).
		_wan=$(wan_iface)
		if [ -n "$_wan" ]; then
			sub_get_once "$_u" "$_o" "$_wan" "$@" || [ "$?" -ne 2 ] || return 1
			[ -s "$_o" ] && SUB_FETCH_VIA="$_wan"
		fi
	fi
	# Заголовки разбираем ТОЛЬКО у принятого тела и тут же снимаем файл: дамп лежит в /tmp (ОЗУ),
	# а заголовки отвергнутого ответа (30x сверх лимита, обрезка по размеру, сбой) не должны
	# обновлять квоту. Пустой/отсутствующий дамп = «заголовка не было» — SUB_UI_* уже обнулены.
	if [ -s "$_o" ]; then
		sub_userinfo_read "$_o.hdr"
		rm -f "$_o.hdr" 2>/dev/null
	else
		rm -f "$_o" "$_o.hdr" 2>/dev/null
		return 1
	fi
	sub_unpack_body "$_o"
}

# sub_fetch_tag <tag> <url> <файл> — sub_fetch AS THIS SUBSCRIPTION'S CLIENT: its User-Agent (a later `-A` wins over
# sub_get_once's default) and, when on, its `x-hwid`. Every download of a registry subscription goes here (subs-update.sh); the bulk
# list import and Amnezia's API are no registry subscriptions and keep plain sub_fetch.
sub_fetch_tag() {
	sub_client_read "$1"
	_sft_ua=$(sub_client_ua "$SUB_CL" "$SUB_CL_UA")
	if [ "$SUB_CL_HWON" = 1 ]; then sub_fetch "$2" "$3" -A "$_sft_ua" -H "x-hwid: $SUB_CL_HWID"
	else sub_fetch "$2" "$3" -A "$_sft_ua"; fi
}

# sub_tags — все теги реестра (по одному в строке).
sub_tags() { [ -f "$SUBS_STATE/.subs" ] && cut -d"$SUBS_TAB" -f1 "$SUBS_STATE/.subs" 2>/dev/null; }
# sub_url_of <tag> / sub_label_of <tag> — поля реестра (пусто = подписки нет).
sub_url_of()   { [ -f "$SUBS_STATE/.subs" ] && grep "^$1$SUBS_TAB" "$SUBS_STATE/.subs" 2>/dev/null | head -1 | cut -d"$SUBS_TAB" -f2; }
sub_label_of() { [ -f "$SUBS_STATE/.subs" ] && grep "^$1$SUBS_TAB" "$SUBS_STATE/.subs" 2>/dev/null | head -1 | cut -d"$SUBS_TAB" -f3-; }
sub_url_revision() { printf '%s' "$1" | lbl_sha256; }
# The relay can retry a local verification failure without blaming a changed URL.
sub_check_revision() {
	_scr_hash=$(sub_url_revision "$1") || return 5
	[ "$_scr_hash" = "$2" ] || return 4
}
sub_revision_error() {
	if [ "$1" = 4 ]; then printf '%s\n' 'Ссылка подписки изменилась — скачайте подписку заново.'
	else printf '%s\n' 'Не удалось проверить адрес подписки.'; fi
}
sub_names_from_form() {
	sub_names_keep_other "$1" "$3" || return 1
	printf '%s' "$2" | base64 -d 2>/dev/null | awk '{print}'
}

# sub_owner_tag <имя-конфига> — ЧЬЯ это подписка. Теги бывают префиксами друг друга
# («liberty» ⊂ «liberty-vpn»), а «-» встречается и ВНУТРИ тега ⇒ голый префикс `sub-<tag>-`
# ловит чужие файлы. Владелец = ДЛИННЕЙШИЙ подходящий тег среди всех тегов реестра
# (зеркало ownerTag() в panel.js; им же судит subs-update.sh — prune_stale и cmd_drop).
sub_owner_tag() {
	_b="$1"; _own=""; _ol=-1
	for _g in $(sub_tags); do
		case "$_b" in sub-"$_g"-*) _gl=${#_g}; [ "$_gl" -gt "$_ol" ] && { _own="$_g"; _ol=$_gl; } ;; esac
	done
	printf '%s' "$_own"
}

# sub_names_keep_other <tag> [файл] — строки `.sub-names`, владелец которых НЕ <tag> (stdout).
# Голый `grep -v "^sub-<tag>-"` здесь ошибочен ровно по причине sub_owner_tag, и цена ошибки
# выше, чем у конфигов: `.sub-names` — КАРТА ИДЕНТИЧНОСТИ, по ней сервер находит СВОЙ файл.
# Потеряв строку, следующий прогон заводит серверу НОВЫЙ файл, а старый (если он активный —
# его prune_stale намеренно не трогает) остаётся сиротой и не обновляется больше никогда.
# Замерено на живом роутере: теги «liberty» и «liberty-vpn», активный `sub-liberty-vpn-12`
# без строки имени. Тег передаём явно — в remove_sub его в реестре уже нет.
# Строки с ЧУЖИМ/неопознанным владельцем сохраняем: чистим только своё.
sub_names_keep_other() {
	_kt="$1"; _nf="${2:-$SUBS_STATE/.sub-names}"
	[ -f "$_nf" ] || return 0
	_tl=$(sub_tags 2>/dev/null | tr '\n' ' ')
	case " $_tl " in *" $_kt "*) : ;; *) _tl="$_tl $_kt" ;; esac
	# read БЕЗ хвостового перевода строки теряет последнюю запись (busybox, замерено) ⇒ `|| [ -n ]`.
	while IFS= read -r _ln || [ -n "$_ln" ]; do
		[ -n "$_ln" ] || continue
		_nb=${_ln%%"$SUBS_TAB"*}; _own=""; _ol=-1
		for _g in $_tl; do
			case "$_nb" in sub-"$_g"-*) _gl=${#_g}; [ "$_gl" -gt "$_ol" ] && { _own="$_g"; _ol=$_gl; } ;; esac
		done
		[ "$_own" = "$_kt" ] && continue
		printf '%s\n' "$_ln"
	done < "$_nf"
	return 0
}

# sub_sum_cut <лимит байт> — сводка прогона (stdin) → строка для `.subs-last`, не длиннее лимита. РЕЖЕМ ПО ЗАПИСИ, А НЕ
# ПО БАЙТУ: сводка — цепочка ««метка»: …. » на КАЖДУЮ подписку, и прежний `cut -c1-300` на четвёртой подписке обрывал
# слово (««aps-test»: серверо»). Обрывок ещё и ломал перевод: правила панели берут запись целиком, и кириллический хвост
# возвращал под английским ВСЮ строку по-русски (приёмка 24.09.2026, живой BE7000). Что не влезло — многоточием, а не
# молча. Граница записи — «. «» (точка, пробел и кавычка следующей метки), а не любая «. »: точка с пробелом бывает и внутри
# записи — в метке («Mr. Proxy») и в причине сбоя, — и тогда висело бы начало записи с незакрытой «ёлочкой» (ревью приёмки,
# круг 1). Запись длиннее лимита (длинная причина сбоя) режем по последнему пробелу: он всегда стоит ПЕРЕД недобитой
# буквой, которую оставил бы `cut -c` (у busybox он режет байтами). Длину меряем арифметикой: `wc -c` у busybox
# печатает число с отступом, а `[` такое число числом не считает.
sub_sum_cut() {
	_sc=$(tr -d '\t\r\n')
	# Хвостовые пробелы — вон: записи сводки кончаются «. », и последний пробел уезжал в `.subs-last` (ревью приёмки, круг 3).
	_sc="${_sc%"${_sc##*[! ]}"}"
	_sn=$(printf '%s' "$_sc" | wc -c)
	[ $((_sn)) -le "$1" ] && { printf '%s' "$_sc"; return 0; }
	_sc=$(printf '%s' "$_sc" | cut -c1-$(($1 - 4)))
	case "$_sc" in
		*'. «'*) _sc="${_sc%. «*}." ;;
		*' '*)  _sc="${_sc% *}" ;;
		*)      _sc='' ;;
	esac
	printf '%s …' "$_sc"
}
