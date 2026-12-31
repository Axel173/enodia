#!/bin/sh
# dns-hosts.sh — статические DNS-hosts: оверрайд «домен → конкретный IP» (как «DNS hosts» в
# v2rayNG / файле /etc/hosts, но для ВСЕЙ локалки через dnsmasq). Зачем: прибить домен к
# нужному IP (обход гео-CDN, локальный сервис, тест конкретного зеркала, фикс кривого резолва).
#
#   dns-hosts.sh add <домен> <ip>   — upsert (домен = ключ, IPv4 или IPv6)
#   dns-hosts.sh del <домен>        — убрать
#   dns-hosts.sh list               — JSON for the panel (`bad` marks a row skipped by build, `solo` comes from fam_solo)
#   dns-hosts.sh apply              — перегенерить живой conf из персиста + reload dnsmasq
#   dns-hosts.sh build              — только перегенерить conf (БЕЗ reload; для heal-цепочки)
#
# ГДЕ ЖИВЁТ (грабля adblock disable-leak — НЕ повторять):
#   персист-ИСТОЧНИК  $ENODIA_STATE/.dns-hosts       — строки "домен<TAB>ip", на /data (переживает ребут)
#   живой КОНФИГ      /tmp/dnsmasq.d/08-dns-hosts.conf  — address=/домен/ip, В ЖИВОМ conf-dir
#     (НЕ /etc/dnsmasq.d: стоковый init.d dnsmasq на рестарте cp -a /etc/* → /tmp АДДИТИВНО без
#      чистки → удаление из /etc не убирает копию из /tmp; пишем сразу в /tmp). /tmp=RAM → на
#      буте conf пересобирает heal.sh (`dns-hosts.sh apply`), персист на /data живёт.
#
# reload: `address=` SIGHUP НЕ перечитывает → нужен полный рестарт dnsmasq (как adblock). Блип
# DNS ~1с на весь LAN — терпимо (соединения не рвутся), делаем ТОЛЬКО при реальном изменении.

ENODIA_DIR=${ENODIA_DIR:-/data/usr/app/enodia}
ENODIA_STATE=${ENODIA_STATE:-/data/usr/app/enodia-state}
SRC="$ENODIA_STATE/.dns-hosts"
CONFDIR=/tmp/dnsmasq.d
CONF="$CONFDIR/08-dns-hosts.conf"
TAB=$(printf '\t')
if [ -f "$ENODIA_DIR/label-lib.sh" ]; then . "$ENODIA_DIR/label-lib.sh"; fi   # lbl_commit_out: a file replaced whole or not at all
command -v lbl_commit_out_as >/dev/null 2>&1 || { lbl_commit_out_as() { _lct=$1; _lcf=$2; shift 2; "$@" > "$_lct" && mv -f "$_lct" "$_lcf" && return 0; rm -f "$_lct"; return 1; }; lbl_commit_out() { _lcf=$1; shift; lbl_commit_out_as "$_lcf.$$.new" "$_lcf" "$@"; }; lbl_grep() { grep "$@" || [ "$?" -le 1 ]; }; lbl_without() { if [ -f "$1" ]; then lbl_grep -v -- "$2" "$1" || return 1; fi; [ -z "${3:-}" ] || printf '%s\n' "$3"; }; }   # write-blind: the shim of a missing library is the old line
if [ -f "$ENODIA_DIR/dns-lib.sh" ]; then . "$ENODIA_DIR/dns-lib.sh"; fi
command -v dom_ok >/dev/null 2>&1 || dom_ok() { [ -n "$1" ] && [ "${#1}" -le 253 ] && line_fits "$1" '^[A-Za-z0-9_-]{1,63}(\.[A-Za-z0-9_-]{1,63})*$'; }
command -v is_ipv4 >/dev/null 2>&1 || is_ipv4() { line_fits "$1" '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; }

# Рестарт — ЧЕРЕЗ dns-merge.sh: он объявлен единственной точкой рестарта dnsmasq для подсистем,
# и вторая копия `/etc/init.d/dnsmasq restart` здесь была ровно тем дублем, который эта договорённость
# и запрещает. Прямой вызов остаётся ФОЛБЭКОМ — на роутере старше dns-merge.sh.
reload() {
	if [ -f "$ENODIA_DIR/dns-merge.sh" ]; then
		sh "$ENODIA_DIR/dns-merge.sh" reload >/dev/null 2>&1 && return 0
	fi
	/etc/init.d/dnsmasq restart >/dev/null 2>&1 || killall -HUP dnsmasq 2>/dev/null
}

# Спросить у dnsmasq, поднялся бы он с ЭТИМ файлом. Наш класс ошибки — ПОСТРОЧНЫЙ («Bad address in
# --address»), он виден и на изолированном файле, поэтому спрашивать о ЦЕЛОМ конфиге демона (как в
# dhcp-static.sh, где дубль `dhcp-host` межфайловый и в одиночку НЕ виден) здесь не требуется.
# Судим ПО ВЫВОДУ, а не по коду возврата: у dnsmasq есть классы, где он печатает «syntax check OK»
# и возвращает 0 на заведомо негодном значении (замерено 15.08.2026 на BE7000 и AX3600 — так ведут
# себя битый IP и дубль MAC в `dhcp-host`). Проверить нечем (нет бинаря) ⇒ не блокируем.
conf_test() {   # $1 = файл-кандидат
	[ -x /usr/sbin/dnsmasq ] || return 0
	_ct=$(/usr/sbin/dnsmasq --test -C "$1" 2>&1)
	case "$_ct" in
		*"syntax check OK"*) return 0 ;;
		"") return 0 ;;
	esac
	printf '%s' "$_ct" | tail -2 >&2
	return 1
}

# Валидация (значения уходят В ФАЙЛ конфига, не в шелл; всё равно строго — чтобы не сломать
# синтаксис dnsmasq и не пустить мусор). Домен: метки [A-Za-z0-9-], ≥2 (есть точка). IP: v4 или
# «голый» v6 (hex+двоеточия) — dnsmasq сам добьёт валидацию, нам важно отсечь спецсимволы/слэш.
# Проверка ЗДЕСЬ СТРОЖЕ общей `dns-lib.sh::dom_ok` (та — синтаксический пол для ЛЮБОЙ dnsmasq-строки:
# метка ≤63) и остаётся своей сознательно: `address=` прибивает домен к адресу на всю сеть, поэтому
# «_» и метку, начинающуюся с дефиса, тут не пускаем. Общий пол она не нарушает — те же 63.
valid_domain() { line_fits "$1" '^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)+$'; }
# IP. Регулярка отвечает только за ФОРМУ и про диапазон октета не знает — `192.168.31.999` ей
# нравится, а «dnsmasq сам добьёт валидацию» оказалось опасным допущением: он её добивает ОТКАЗОМ
# СТАРТОВАТЬ. ЗАМЕРЕНО 15.08.2026 на обоих роутерах (`dnsmasq --test`): `192.168.31.999`,
# `256.256.256.256`, `ffff`, `::::::::` и `deadbeef` старую проверку ПРОХОДИЛИ, а демон на таком
# `address=` падает с «Bad address in --address» — то есть ОДНА опечатка в поле «домен → IP»
# оставляла БЕЗ DNS всю локальную сеть, и лечилось это только по SSH. Путь из панели был открыт
# полностью: cgi-bin/action значение не проверяет вовсе и передаёт его сюда как есть.
# Поэтому: у IPv4 октеты сверяем ЧИСЛОМ, у IPv6 требуем хотя бы одно двоеточие (это отсекает
# `ffff`/`deadbeef`), а последнее слово всё равно за `conf_test` — он ловит и то, чего мы не учли.
valid_ipv4() {
	is_ipv4 "$1" || return 1
	_vr="$1"
	for _vi in 1 2 3 4; do
		_vo=${_vr%%.*}; _vr=${_vr#*.}
		[ "$_vo" -ge 0 ] 2>/dev/null && [ "$_vo" -le 255 ] 2>/dev/null || return 1
	done
	return 0
}
valid_ip() {
	valid_ipv4 "$1" && return 0
	case "$1" in *:*) : ;; *) return 1 ;; esac
	line_fits "$1" '^[0-9A-Fa-f:]{2,45}$'
}

# Все строки, КРОМЕ домена $1, — ТОЧНЫМ сравнением поля, а не регуляркой `grep -v "^$d⇥"`: точка в домене у
# grep — «любой символ», и правка `a.b` молча сносила соседнее `axb` (ревью шага 5a, круг 1; стенд
# dev/dns-hosts-cgi-test.sh). Нет файла — пусто.
# A name reaches awk through ENVIRON: `-v` rewrites backslashes, and a broken row holding one could not be matched by its own text.
# A row is compared the way `list` shows it: leading tabs folded, control bytes gone. A hand edit with CR endings was shown and
# could not be removed. The address, when GIVEN (an empty one too), picks one row out of several with the same name.
DH_HIT='function cl(s) { gsub(/[[:cntrl:]]/, "", s); return s "" }
function hit(  l, n, r) {
	l = $0; sub(/^\t+/, "", l); n = index(l, "\t")
	r = n ? substr(l, n + 1) : ""; if (n) l = substr(l, 1, n - 1)
	return cl(l) == (ENVIRON["DH_D"] "") && (ENVIRON["DH_P"] == "" || cl(r) == (ENVIRON["DH_I"] ""))
}
'
others_than() { [ -f "$SRC" ] && DH_D="$1" DH_I="${2:-}" DH_P="${2+x}" LC_ALL=C awk "$DH_HIT"'!hit()' "$SRC"; }
row_has() { DH_D="$1" DH_I="${2:-}" DH_P="${2+x}" LC_ALL=C awk "$DH_HIT"'hit() {f=1} END{exit !f}' "$SRC" 2>/dev/null; }
# The store's new text: the other names, then this one. A store that could not be READ is a failure — else the new line alone
# would replace it (the writer then leaves the file as it was).
others_with() { if [ -f "$SRC" ]; then others_than "$1" || return 1; fi; printf '%s\t%s\n' "$1" "$2"; }
# ДРУГАЯ СЕМЬЯ АДРЕСОВ. `address=/дом/<IPv4>` задаёт ответ на A, а что будет с AAAA, решает ВЕРСИЯ dnsmasq: с 2.86 запрос
# другой семьи уходит к upstream как обычно (замер BE7000, 2.86, 21.09.2026: заглушка 0.0.0.0 — AAAA от провайдера, `::` —
# A от провайдера); раньше, по документации, другая семья получала пустой ответ (AX3600 с 2.80 не замерен). Экран говорит
# «по IPv6 имя по-прежнему резолвится» ТОЛЬКО по этому ответу — на старом dnsmasq это было бы неправдой (ревью 5a, круг 2).
# 0 = с 2.86 и новее; 1 = старше или версию не разобрать (тогда экран о другой семье молчит).
fam_solo() {
	_fv=$(/usr/sbin/dnsmasq -v 2>/dev/null | sed -n '1s/^Dnsmasq version \([0-9][0-9]*\)\.\([0-9][0-9]*\).*/\1 \2/p')
	[ -n "$_fv" ] || return 1
	set -- $_fv
	[ "$1" -gt 2 ] || { [ "$1" -eq 2 ] && [ "$2" -ge 86 ]; }
}

# Нормализация домена: срезать схему/www/путь, в нижний регистр.
norm_domain() { printf '%s' "$1" | tr 'A-Z' 'a-z' | sed -E 's|^https?://||; s|^www\.||; s|/.*$||'; }   # «WWW.» too: lower case first

# A field of a broken row on its way into JSON: no control bytes, quotes and backslashes escaped.
json_field() { printf '%s' "$1" | LC_ALL=C tr -d '\000-\037\177' | sed 's/\\/\\\\/g; s/"/\\"/g'; }

# Validate restored or hand-edited rows before writing to dnsmasq: one overlong label or bad IP kills DNS for the LAN.
row_ok() { dom_ok "$1" && valid_ip "$2"; }
build_emit() {
	while IFS="$TAB" read -r _be_d _be_ip || [ -n "$_be_d" ]; do
		[ -z "$_be_d" ] && [ -z "$_be_ip" ] && continue
		if row_ok "$_be_d" "$_be_ip"; then
			printf 'address=/%s/%s\n' "$_be_d" "$_be_ip"
		else
			[ "${1:-}" != strict ] || return 1
			printf 'dns-hosts: пропущена битая строка «%s»\n' "$_be_d" >&2
		fi
	done < "$SRC"
}

build() {   # $1 = куда писать; по умолчанию ЖИВОЙ conf
	_bt="${1:-$CONF}"
	mkdir -p "$CONFDIR"
	if [ -s "$SRC" ]; then
		# каждая валидная строка "домен<TAB>ip" → address=/домен/ip
		# Целиком либо никак (label-lib.sh: обрубок `address=`-строки dnsmasq не примет). Черновик — ВНЕ conf-dir:
		# тот объявлен без маски, демон читает в нём всё подряд; /tmp — та же ФС.
		lbl_commit_out_as "/tmp/.enodia-dns-hosts.draft.$$" "$_bt" build_emit || return 1
		[ -s "$_bt" ] || rm -f "$_bt" 2>/dev/null
	else
		rm -f "$_bt" 2>/dev/null
	fi
}

publish() {
	if ! command -v dns_deactivated >/dev/null || ! dns_deactivated; then
		build || return 1
		if [ "${2:-}" = parked ]; then
			# The merger can intentionally skip an unsafe restart and return zero.
			dns_restart_checked sh "$ENODIA_DIR/dns-merge.sh" reload || return 1
		elif [ "$1" != build ]; then
			reload || return 1
		fi
	fi
	echo ok
}

case "$1" in
	validate)
		SRC=$2
		_dhc=$(mktemp /tmp/.enodia-dns-hosts.XXXXXX) || exit 1
		trap 'rm -f "$_dhc"' EXIT
		lbl_commit_out "$_dhc" build_emit strict && [ -s "$_dhc" ] && conf_test "$_dhc"
		exit $? ;;
	add)
		case "$2" in *"$LBL_NL"*|*$'\r'*) echo "плохой домен"; exit 1 ;; esac
		d=$(norm_domain "$2"); ip="$3"
		valid_domain "$d" || { echo "плохой домен"; exit 1; }
		valid_ip "$ip"    || { echo "плохой IP"; exit 1; }
		mkdir -p "$ENODIA_STATE"
		# Ступень отката: персист правим сразу, но КАНДИДАТА конфига собираем в /tmp и в живой
		# conf-dir кладём лишь после вердикта dnsmasq. Так негодная строка не появляется в
		# каталоге демона ВООБЩЕ — иначе чужой рестарт (нас зовут шесть подсистем) мог бы
		# подхватить её в это окно и оставить сеть без DNS.
		_dhb=/tmp/.enodia-dns-hosts.bak.$$
		[ -f "$SRC" ] && cp "$SRC" "$_dhb" 2>/dev/null
		lbl_commit_out "$SRC" others_with "$d" "$ip" 2>/dev/null || { rm -f "$_dhb" 2>/dev/null; echo "не удалось записать — нет места?"; exit 1; }
		_dhc=/tmp/.enodia-dns-hosts.cand.$$
		build "$_dhc"
		if [ -f "$_dhc" ] && ! conf_test "$_dhc"; then
			if [ -f "$_dhb" ]; then mv "$_dhb" "$SRC" 2>/dev/null; else rm -f "$SRC" 2>/dev/null; fi
			rm -f "$_dhc" "$_dhb" 2>/dev/null
			echo "dnsmasq не принял такой адрес — запись откачена, DNS не трогали"
			exit 1
		fi
		rm -f "$_dhc" "$_dhb" 2>/dev/null
		publish ;;
	del)
		# Убирать НЕЧЕГО — так и сказать, а не «ок» с лишним рестартом DNS всей сети: панель писала «убрано» про
		# имя, которого уже не было (сняли с другого устройства). Сверка ТОЧНАЯ (awk по полю), а не регуляркой:
		# точка в домене у grep — «любой символ».
		# A broken row (`list` marks it) is removed by the text it holds, not by the normalised one.
		case "$2${3:-}" in *"$LBL_NL"*|*$'\r'*) echo "такого имени нет"; exit 1 ;; esac
		if row_has "$2" ${3+"$3"}; then d="$2"; else d=$(norm_domain "$2"); fi
		# Only the shown pair can identify a malformed row with no displayable name.
		if [ -z "$d" ] && [ -z "${3:-}" ]; then echo "нет домена"; exit 1; fi
		row_has "$d" ${3+"$3"} || { echo "такого имени нет"; exit 1; }
		if [ -f "$SRC" ]; then lbl_commit_out "$SRC" others_than "$d" ${3+"$3"} 2>/dev/null || { echo "не удалось записать — нет места?"; exit 1; }; fi
		publish ;;
	apply|build) publish "$1" "${2:-}" ;;
	list)
		# `solo` — запрос ДРУГОЙ семьи по этому имени dnsmasq отвечает как обычно (разбор у fam_solo); нет поля — неизвестно.
		solo=false; fam_solo && solo=true
		printf '['
		first=1
		if [ -f "$SRC" ]; then
			while IFS="$TAB" read -r d ip || [ -n "$d" ]; do
				_lb=
				if ! row_ok "$d" "$ip"; then
					d=$(json_field "$d"); ip=$(json_field "$ip")
					[ -n "$d$ip" ] || continue # an empty line with a CR is no row
					_lb=',"bad":true'
				fi
				[ "$first" -eq 1 ] || printf ','
				printf '{"domain":"%s","ip":"%s","solo":%s%s}' "$d" "$ip" "$solo" "$_lb"
				first=0
			done < "$SRC"
		fi
		printf ']\n' ;;
	*) echo "usage: dns-hosts.sh add <домен> <ip> | del <домен> [ip] | list | apply | build" ;;
esac
