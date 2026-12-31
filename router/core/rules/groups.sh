#!/bin/sh
# groups.sh — ИМЕНОВАННЫЕ ГРУППЫ правил «в VPN / мимо VPN».
#
# ЗАЧЕМ. Плоские списки панели («Домены через VPN», «Сайты мимо VPN») не дают смысловых пачек:
# «bybit» = десяток доменов биржи, «игры» = свой набор. Такую пачку хочется ВКЛЮЧАТЬ/ВЫКЛЮЧАТЬ и
# СНОСИТЬ целиком, а не выковыривать по строке, и видеть, ЧТО это за набор, спустя полгода.
#
# АРХИТЕКТУРА — кладём на СУЩЕСТВУЮЩИЕ рельсы, нового слоя маршрутизации НЕ вводим:
#   группа = { имя, направление dir=vpn|bypass, вкл/выкл, члены (домены и/или IP/CIDR) }
#   Все ВКЛЮЧЁННЫЕ группы сводятся в ДВА ipset:
#     grp_vpn — «в VPN»:    его метит mark-core.sh тем же циклом, что enodia_list/iplist_set → MARK 0x1
#                           (добавление сета в цикл — одно слово; ветвление по mipctld там уже есть).
#     grp_out — «мимо VPN»: ACCEPT по dst в цепочке VPN_EXCLUDE (apply-bypass.sh set-dst-ensure).
#                           Цепочка стоит ПЕРВОЙ в mangle PREROUTING → ACCEPT рвёт обход mangle
#                           РАНЬШЕ mark-правил, т.е. группа «мимо VPN» перебивает общий CIDR-список.
#   Домены-члены НЕ резолвим в снимок IP (так делает старый dom_bypass — CDN крутит адреса, и снимок
#   протухает через час). Пишем dnsmasq `ipset=/дом/grp_vpn|grp_out` → dnsmasq САМ кладёт каждый
#   свежерезолвленный A-адрес в нужный set. Это динамика, а не фотография.
#
# ПОЧЕМУ ДВА ОБЩИХ СЕТА, А НЕ ПО СЕТУ НА ГРУППУ. Сет на группу дал бы точечную пересборку, но
# требовал бы ДИНАМИЧЕСКИХ iptables-правил (по правилу на группу, с логикой mipctld-вставки из
# mark-core) — это дубль ядра и рост числа правил на каждый чих пользователя. Два сета = два
# статичных правила, которые ставятся один раз и переигрываются heal/repair как всё остальное.
#
# --- ГРУППА, ПРИВЯЗАННАЯ К УСТРОЙСТВУ (поле src) ---------------------------------------
# ЗАЧЕМ. «Этому ТВ — ютуб через выход №3, остальным — как обычно». Общие сеты такое не выражают:
# они действуют на ВСЮ сеть. Значит правило обязано матчить источник, а адреса назначения держать
# в СВОЁМ сете — отсюда группа с непустым src: её члены едут в `grp_dev_<id>`, а правило
# `-s <ip> -m set --match-set grp_dev_<id> dst` ставит apply-bypass.sh в цепочке VPN_DEV (владелец
# цепочек mangle — он; мы отдаём ему машинный список вербом `dev-rules`). Направление у такой
# группы — vpn (в туннель/доп-выход), bypass (напрямую) или block (не выпускать вовсе).
#
# ПОЧЕМУ ЭТО ГРУППА, А НЕ СВОЯ ПОДСИСТЕМА. Не «DRY ради DRY»: домен устройства и домен глобального
# правила ОБЯЗАНЫ жить в одном dnsmasq-conf — см. следующий абзац. Заодно даром достаются
# нормализация членов, персист, бэкап, прогрев и переигрыш на буте.
#
# ГРАБЛЯ, ЗАДАЮЩАЯ ФОРМУ ФАЙЛА: dnsmasq кладёт адрес РОВНО В ОДИН сет на домен. При двух строках
# `ipset=/youtube.com/grp_vpn_s2` и `ipset=/youtube.com/grp_dev_g7` он не сливает их, а ВЫБИРАЕТ
# одну (2.86: выигрывает самый длинный домен, при равенстве — ПЕРВАЯ прочитанная строка, а файлы
# conf-dir читаются по алфавиту; замерено на железе 03.08.2026 изолированным инстансом) ⇒
# второй сет не наполнится НИКОГДА, и правило по нему станет вечно мёртвым. Поэтому conf пишется
# АГРЕГИРОВАННО: одна строка на домен, сеты через запятую (`ipset=/дом/a,b`), и в неё же
# подмешиваются сеты РОДИТЕЛЬСКИХ доменов — правило `/youtube.com/` дnsmasq применит к
# `m.youtube.com` только если у того нет своей, более длинной строки (то же «выигрывает длинный»).
# Читатели этого conf (devwatch.sh, slots.sh) обязаны разбирать СПИСОК через запятую, а не
# анкорить имя сета на конец строки.
# Здесь агрегируется только СВОЙ файл. Домены, названные ЕЩЁ И в чужих conf'ах (гео, одиночные
# правила, пул десинка), склеивает общий агрегатор dns-merge.sh — он же и перечитывает dnsmasq
# (см. dns_reload ниже); панель про такой домен лишь пишет «есть и в других списках».
#
# ГРАБЛИ (полностью — в карте проекта):
#  - conf пишем в ЖИВОЙ /tmp/dnsmasq.d (RAM!), НЕ в /etc/dnsmasq.d: стоковый init.d dnsmasq на
#    рестарте КОПИРУЕТ /etc/dnsmasq.d/* в /tmp АДДИТИВНО и НЕ чистит → выключенная группа
#    воскресала бы после каждого рестарта. /tmp стирается на ребуте → переигрывает heal.sh.
#  - ПЕРЕСБОРКА сета стирает уже резолвленные dnsmasq'ом IP. Прогрев резолвом (в конце do_apply)
#    закрывает это ЛИШЬ ЧАСТИЧНО — он знает только имена ИЗ СОСТАВА, а у CDN резолвятся не они, а
#    живые хосты, известные одним клиентам. Поэтому пересборкой ведает set_sync из set-lib.sh: состав не
#    менялся — сет не трогаем вовсе, домены те же — динамику возвращаем. Разбор — в его шапке.
#    Ровно эта грабля ловилась на domain.sh (флаш enodia_list без прогрева = «добавил домен, а он не
#    идёт через VPN», пока клиент не перерезолвит — а с DoH/кэшем он может не сделать этого никогда).
#  - apply_ipset() из lists-lib.sh тут НЕ годится: он СОЗНАТЕЛЬНО не трогает сет при нуле записей
#    (страховка от кривой закачки блоклиста). Здесь источник — воля пользователя, а не сеть:
#    «убрал все IP из группы» ДОЛЖНО означать пустой сет. Поэтому свой swap — set_fill() из set-lib.sh.
#
# Персист (переживает ребут): $ENODIA_STATE/groups/groups.tsv (реестр) + <id>.list (члены).
# Всё эфемерное (сеты, dnsmasq-conf, правила) собирается из персиста командой `apply`.

ENODIA_DIR=${ENODIA_DIR:-/data/usr/app/enodia}
ENODIA_STATE=${ENODIA_STATE:-/data/usr/app/enodia-state}
# Сброс УЖЕ УСТАНОВЛЕННЫХ соединений — только через ct-lib.sh: на ядре 4.4 (AX3600/BE3600)
# утилиты conntrack в прошивке НЕТ ВООБЩЕ, и прежний `conntrack -F || true` был тихим no-op —
# правило стояло, а поток шёл по-старому через NSS/ECM. Шим = прежнее поведение (частичный
# apply-scripts не должен падать), полноценный сброс живёт в самой библиотеке.
if [ -f "$ENODIA_DIR/daemon-lib.sh" ]; then . "$ENODIA_DIR/daemon-lib.sh"; fi
command -v pid_runs >/dev/null 2>&1 || pid_runs() { [ -n "$1" ] && kill -0 "$1" 2>/dev/null; }
if [ -f "$ENODIA_DIR/label-lib.sh" ]; then . "$ENODIA_DIR/label-lib.sh"; fi   # lbl_commit_out: a file replaced whole or not at all
command -v lbl_commit_out_as >/dev/null 2>&1 || { lbl_commit_out_as() { _lct=$1; _lcf=$2; shift 2; "$@" > "$_lct" && mv -f "$_lct" "$_lcf" && return 0; rm -f "$_lct"; return 1; }; lbl_commit_out() { _lcf=$1; shift; lbl_commit_out_as "$_lcf.$$.new" "$_lcf" "$@"; }; lbl_grep() { grep "$@" || [ "$?" -le 1 ]; }; lbl_without() { if [ -f "$1" ]; then lbl_grep -v -- "$2" "$1" || return 1; fi; [ -z "${3:-}" ] || printf '%s\n' "$3"; }; lbl_lock_take() { mkdir "$1" 2>/dev/null && echo "$$" > "$1/pid"; }; lbl_lock_drop() { rm -rf "$1" 2>/dev/null; }; }   # write-blind: the shim of a missing library is the old line
if [ -f "$ENODIA_DIR/ct-lib.sh" ]; then . "$ENODIA_DIR/ct-lib.sh"; fi
command -v ct_flush >/dev/null 2>&1 || ct_flush()      { conntrack -F >/dev/null 2>&1 || true; }
command -v ct_flush_src >/dev/null 2>&1 || ct_flush_src() { conntrack -D --src "$1" >/dev/null 2>&1 || true; }
G="$ENODIA_STATE/groups"
REG="$G/groups.tsv"
SET_VPN=grp_vpn
SET_OUT=grp_out
DNSCONF=/tmp/dnsmasq.d/10-groups.conf
TAB='	'

[ -d "$G" ] || mkdir -p "$G" 2>/dev/null
[ -f "$REG" ] || : > "$REG"

# Проверка ДОМЕНА (dns-lib.sh::dom_ok, там же замер): члены группы едут в `ipset=`-строки, а
# dnsmasq отвергает ВЕСЬ конфиг из-за одной метки длиннее 63 символов — то есть один член группы
# оставлял без DNS всю сеть (и не сразу, а на ближайшем ребуте). Шим повторяет ПРАВИЛО, а не
# прежнее поведение: прежнее поведение и есть баг.
if [ -f "$ENODIA_DIR/dns-lib.sh" ]; then . "$ENODIA_DIR/dns-lib.sh"; fi
if ! command -v dom_ok >/dev/null 2>&1; then
	dom_ok() { [ -n "$1" ] && [ "${#1}" -le 253 ] || return 1
	           line_fits "$1" '^[A-Za-z0-9_-]{1,63}(\.[A-Za-z0-9_-]{1,63})*$'; }
fi

# --- реестр (TSV на /data): id<TAB>enabled<TAB>dir<TAB>slot<TAB>name[<TAB>src] -----
# Имя может содержать пробелы (TAB/CR/LF из него вырезаем — иначе поедет разбор строки; кавычки/
# бэкслеши тоже: JSON отдаём без эскейпа, как emit_wifi).
# slot — доп-ВЫХОД группы (мульти-транспорт, Ф1): 0 = основной (grp_vpn как раньше), 2..13 =
# доп-слот (grp_vpn_s<N>, метит mark-core / врайрит zapret-слот). Только для dir=vpn.
# src  — IPv4 УСТРОЙСТВА, для которого действует группа (нет поля = для всей сети, как было).
#        Непустой src уводит членов в СВОЙ сет grp_dev_<id> (см. шапку) и разрешает dir=block.
#
# ПОЧЕМУ src ДОПИСАН В КОНЕЦ, А НЕ ВСТАВЛЕН ПОСЛЕ slot (грабля, пойманная на первом же прогоне):
# TAB — это IFS-*whitespace*, и `read` с IFS=TAB схлопывает идущие подряд разделители, то есть
# ПУСТОЕ ПОЛЕ В СЕРЕДИНЕ строки просто исчезает и все следующие поля съезжают на одно влево
# (глобальные группы читались как группы устройства). Необязательное поле поэтому может быть
# только ПОСЛЕДНИМ: его отсутствие и его пустота — одно и то же. Заодно не нужна миграция —
# старые 5-колоночные строки читаются как «src нет».
# `cut -c` в busybox режет БАЙТАМИ (локалей нет), а кириллица — 2 байта на символ ⇒ имя ровно на
# границе обрубалось ПОСРЕДИ символа, и в JSON панели уезжал битый UTF-8. Поэтому после реза
# срезаем хвостовую НЕПОЛНУЮ последовательность: ведущий байт, которому не хватило продолжений,
# может стоять только в самом конце строки. Класс байтов собираем printf'ом — писать диапазоны
# прямо в sed-скрипт нельзя (busybox sed не обещает \NNN внутри скобок). Форма октали ровно `\300`
# (1–3 цифры, POSIX): `\0300` шелл читает как `\030` плюс символ «0», и класс разъезжается
# («Invalid range end» — проверено на стенде). Фигурных повторителей избегаем по той же причине:
# `\{` у printf не определён. LC_ALL=C — чтобы sed судил по БАЙТАМ и в UTF-8-локали тоже.
UTF8_TAIL=''
utf8_tail() { UTF8_TAIL=$(printf 's/[\300-\337]$//;s/[\340-\357]$//;s/[\340-\357][\200-\277]$//;s/[\360-\367]$//;s/[\360-\367][\200-\277]$//;s/[\360-\367][\200-\277][\200-\277]$//'); }   # asked by san(), not at every start: the tick calls `dev-rules`
san() {
	# Управляющие символы — ВСЕ (`\033` из чужого тега): имя печатается в JSON как есть, и один такой байт ломал весь ответ
	# списка групп — панель не могла ни показать, ни снять группу.
	_sn=$(printf '%s' "$1" | tr -d "$TAB\"\\\\\r\n" | tr -d '\001-\037\177' | cut -c1-40)
	[ -n "$UTF8_TAIL" ] || utf8_tail
	_sn2=$(printf '%s' "$_sn" | LC_ALL=C sed "$UTF8_TAIL" 2>/dev/null)
	[ -n "$_sn2" ] || _sn2="$_sn"   # страховка: sed без байтовых классов вернул бы пусто
	printf '%s' "$_sn2"
}
is_cidr() {
	case "$1" in ''|*[!0-9./]*|*..*|.*|*.|/*|*/|*/*/*) return 1 ;; esac
	_ic_a=$1
	case "$_ic_a" in
		*/*) _ic_p=${_ic_a#*/}; _ic_a=${_ic_a%%/*}
		     case "$_ic_p" in [1-9]|[12][0-9]|3[012]) ;; [0-9]|[0-9][0-9]) [ "${2:-}" = legacy ] || return 1 ;; *) return 1 ;; esac ;;
	esac
	_ic_n=0
	while :; do
		case "$_ic_a" in
			*.*) _ic_o=${_ic_a%%.*}; _ic_a=${_ic_a#*.} ;;
			*)   _ic_o=$_ic_a; _ic_a="" ;;
		esac
		case "$_ic_o" in [0-9]|[0-9][0-9]|[0-9][0-9][0-9]) ;; *) return 1 ;; esac
		if [ "${2:-}" != legacy ]; then
			case "$_ic_o" in 0?*) return 1 ;; esac
			[ "$_ic_o" -le 255 ] || return 1
		fi
		_ic_n=$((_ic_n + 1))
		[ -n "$_ic_a" ] || break
	done
	[ "$_ic_n" -eq 4 ]
}
is_ip4()  { case "$1" in */*) return 1 ;; esac; is_cidr "$1"; }
dev_set() { printf 'grp_dev_%s' "$1"; }   # сет группы устройства (префикс grp_ — его знает uninstall)
# Домен ИЛИ зона одним словом: `ru`/`xn--p1ai` — это .ru и .рф целиком. Так пишут правила чужие
# конфиги (xray `domain:ru`), и dnsmasq матчит их так же, как обычный домен: `ipset=/ru/сет`
# ловит зону вместе с поддоменами. Без второй ветки мастер импорта терял ровно те правила, ради
# которых конфиг и брали («весь рунет — напрямую»). Голая цифра отсекается: это не имя.
# Первым делом — dom_ok (dns-lib.sh): он отвечает за СИНТАКСИС строки dnsmasq (метка ≤63 символов),
# и без него член группы с длинной меткой ронял конфиг демона у ВСЕЙ сети. Ниже — политика ИМЕННО
# групп: домен с TLD либо зона одним словом (pure-sh, 0 forks per member).
is_dom() {
	dom_ok "$1" || return 1
	case "$1" in
		*.*)
			_id_t=${1##*.}
			case "$_id_t" in
				[xX][nN]--??*) case "${_id_t#[xX][nN]--}" in *[!A-Za-z0-9-]*) return 1 ;; *) return 0 ;; esac ;;
				?|*[!A-Za-z]*) return 1 ;;
				*) return 0 ;;
			esac ;;
		[A-Za-z0-9]?*)
			case "$1" in
				*[!A-Za-z0-9-]*) return 1 ;;
				*[!0-9]*) return 0 ;;
				*) return 1 ;;
			esac ;;
		*) return 1 ;;
	esac
}
is_slot() { case "$1" in 0|[2-9]|1[0-3]) return 0 ;; *) return 1 ;; esac; }
valid_id() { case "$1" in g[0-9]*) case "${1#g}" in *[!0-9]*) return 1 ;; *) return 0 ;; esac ;; *) return 1 ;; esac; }

# Миграция реестра 4-col → 5-col (добавлено поле slot после dir). Старый формат:
# id⇥enabled⇥dir⇥name. Имя санировано (san) от TAB, поэтому число полей (NF) надёжно
# различает форматы. Идемпотентно, атомарно (tmp+mv). Запускается один раз при непустом реестре
# старого формата — новые установки не задевает.
# Появление src миграции НЕ потребовало: поле дописано В КОНЕЦ (см. шапку реестра), и строка без
# него означает ровно «группа для всей сети» — то же, что пустое значение.
GRP_LOCK=/tmp/.enodia-grp-apply.lock
GRP_DIRTY=/tmp/.enodia-grp-apply.dirty
GRP_PENDING=/tmp/.enodia-grp-apply.pending
GRP_REG_LOCK=/tmp/.enodia-grp-reg.lock
GRP_GEO=/tmp/.enodia-grp-geo.tsv
GRP_WANT="$ENODIA_STATE/geo/want/devices"
grp_reg_locked() (
	lbl_lock_take "$GRP_REG_LOCK" 'groups\.sh' || { echo "группы: роутер занят — повторите через несколько секунд" >&2; exit 1; }
	trap 'lbl_lock_drop "$GRP_REG_LOCK"' EXIT
	trap 'exit 1' INT TERM HUP PIPE
	"$@"
)
grp_pending() { [ -f "$GRP_PENDING" ] || [ -s "$GRP_PENDING.next" ]; }
grp_queue() { printf '%s\n' "$1" >> "$GRP_PENDING.next"; }   # under grp_reg_locked, before publishing edits
grp_take_pending() {   # The holder must see the edit after taking its source from the queue.
	[ -s "$GRP_PENDING.next" ] || return 0
	if [ -s "$GRP_PENDING" ]; then
		lbl_commit_out "$GRP_PENDING" cat "$GRP_PENDING" "$GRP_PENDING.next" || return 1
		rm -f "$GRP_PENDING.next"
	else
		mv -f "$GRP_PENDING.next" "$GRP_PENDING"
	fi
}

# 1.7.0 could append sites to the first matching device row, even a category.
# Leave the list and its id first so a legacy add cannot select the reference.
split_category() {
	[ -s "$G/$1.list" ] || return 0
	_sc=$(next_id)
	while [ -e "$G/$_sc.list" ]; do _sc=g$((${_sc#g} + 1)); done
	lbl_commit_out "$REG" awk -F"$TAB" -v OFS="$TAB" -v id="$1" -v ref="$_sc" '
		$1==id && $6!="" && $5~/^@geo:/ {print $1,$2,$3,$4,$6,$6; $1=ref}
		{print}' "$REG"
}
migrate_reg() {
	[ -s "$REG" ] || return 0
	_mig=$(awk -F"$TAB" 'NF==4{old=1} NF==6 && $5~/^@geo:/ && $1~/^g[0-9]+$/{print $1} END{if(old) print "old"}' "$REG") || return 1
	for _mi in $_mig; do
		if [ "$_mi" = old ]; then
			grp_reg_locked lbl_commit_out "$REG" awk -F"$TAB" -v OFS="$TAB" 'NF==4{print $1,$2,$3,"0",$4; next} NF>0{print}' "$REG" || return 1
		elif [ -s "$G/$_mi.list" ]; then
			grp_reg_locked split_category "$_mi" || return 1
		fi
	done
}
mfile() { printf '%s/%s.list' "$G" "$1"; }

reg_get() { grep "^$1$TAB" "$REG" 2>/dev/null | head -1; }
# Следующий id — max+1 (детерминированно; удалённые id не переиспользуем, чтобы старый
# .list-файл-сирота не «прилип» к новой группе). Идиома взята из reg_next_id lists-lib.sh.
next_id() {
	# the number read in awk (decimal): `g012` from an imported registry was octal 10 in ash arithmetic (the next id g11 could be a
	# live group's) and `g08` an arithmetic error — review s.113, the class of the access schedules' id counter
	_m=$(cut -f1 "$REG" 2>/dev/null | awk '/^g[0-9]+$/ { n = substr($0, 2) + 0; if (n > m) m = n } END { print m + 0 }')
	case "$_m" in ''|*[!0-9]*) _m=0 ;; esac
	printf 'g%s' $((_m + 1))
}
_grp_append_line() { [ ! -f "$1" ] || cat "$1" || return 1; printf '%s\n' "$2"; }
migrate_reg || exit 1
# One request, one registry publication. Install the destination before subtracting
# from any source. A refused write can leave a duplicate, never lose the only copy.
dev_registry() {
	grp_reg_without_ids "$1" || return 1
	[ -z "$2" ] || printf '%s\n' "$2"
}
dev_batch_commit() {   # under grp_reg_locked: ip, direction (empty for delete), slot, RAM prefix
	_db_ip=$1; _db_dir=$2; _db_sl=$3; _db=$4
	_db_ids=; _db_dst=; _db_new=; _db_drop=; _db_trim=; _db_write=
	while IFS="$TAB" read -r _di _de _dd _ds _dn _dip; do
		[ "$_dip" = "$_db_ip" ] && valid_id "$_di" || continue
		case "$_dn" in @geo:*) continue ;; esac
		_db_ids="$_db_ids $_di"
		if [ "$_dd" = "$_db_dir" ] && [ "$_ds" = "$_db_sl" ]; then _db_dst=$_di; fi
	done < "$REG" || return 1
	if [ -n "$_db_dir" ]; then
		if [ -z "$_db_dst" ]; then
			case "$_db_dir" in vpn) _dnm="в VPN" ;; bypass) _dnm="напрямую" ;; *) _dnm="блок" ;; esac
			[ "$_db_sl" = 0 ] || _dnm="выход №$_db_sl"
			_db_dst=$(next_id)
			_db_new="$_db_dst${TAB}1$TAB$_db_dir$TAB$_db_sl$TAB$_db_ip · $_dnm$TAB$_db_ip"
			_db_write="$_db.val"
		else
			_df="$G/$_db_dst.list"
			_db_input=$_df; [ -f "$_df" ] || _db_input=/dev/null
			set_member_keys < "$_db_input" > "$_db.keys" || return 1
			lbl_commit_out "$_db.dst" awk -F"$TAB" '!seen[$1]++{print $2}' "$_db.keys" "$_db.want" || return 1
			if ! _sl_same "$_df" "$_db.dst"; then
				_db_write="$_db.dst"
			fi
		fi
	fi
	: > "$_db.hits" || return 1
	for _di in $_db_ids; do
		[ "$_di" != "$_db_dst" ] || continue
		_df="$G/$_di.list"; [ -f "$_df" ] || continue
		set_member_keys < "$_df" > "$_db.keys" || return 1
		lbl_commit_out "$_db.rest.$_di" awk -F"$TAB" -v hits="$_db.hits" -v dir="$_db_dir" '
			FILENAME==ARGV[1]{take[$1]=1; request[$2]=$1; next}
			$1 in take {found[$1]=1; next}
			{print $2}
			END{if(dir=="") for(v in request) if(request[v] in found) print v >> hits}
		' "$_db.want" "$_db.keys" || return 1
		_sl_same "$_df" "$_db.rest.$_di" && continue
		if [ -s "$_db.rest.$_di" ]; then _db_trim="$_db_trim $_di"; else _db_drop="$_db_drop $_di"; fi
	done
	[ -n "$_db_write$_db_drop$_db_trim" ] || return 3
	grp_queue "$_db_ip" || return 1
	if [ -n "$_db_write" ]; then lbl_commit_out "$G/$_db_dst.list" cat "$_db_write" || return 1; fi
	if [ -n "$_db_new$_db_drop" ]; then
		lbl_commit_out "$REG" dev_registry "$_db_drop" "$_db_new" || return 1
		for _di in $_db_drop; do rm -f "$G/$_di.list"; done
	fi
	for _di in $_db_trim; do lbl_commit_out "$G/$_di.list" cat "$_db.rest.$_di" || return 1; done
}
# A reference lives in the existing device row. No .list, no network-wide action.
# Keep the row id and order on a change of direction. Old readers see no members.
dev_geo_commit() {
	_dgc_name="@geo:$4"
	_dgc_id=$(awk -F"$TAB" -v ip="$1" -v n="$_dgc_name" -v d="$2" -v s="$3" '$6==ip && $5==n{print ($2==1 && $3==d && $4==s ? "=" : $1);exit}' "$REG") || return 1
	[ "$_dgc_id" != = ] || return 3
	if [ -z "$2" ]; then
		valid_id "$_dgc_id" || { echo "такого правила нет"; return 1; }
		grp_queue "$1" || return 1
		grp_del_commit "$_dgc_id"
	elif [ -n "$_dgc_id" ]; then
		grp_queue "$1" || return 1
		lbl_commit_out "$REG" awk -F"$TAB" -v OFS="$TAB" -v id="$_dgc_id" -v d="$2" -v s="$3" '$1==id{$2=1;$3=d;$4=s} {print}' "$REG"
	else
		_dgc_id=$(next_id)
		grp_queue "$1" || return 1
		lbl_commit_out "$REG" _grp_append_line "$REG" "$_dgc_id${TAB}1$TAB$2$TAB$3$TAB$_dgc_name$TAB$1"
	fi
}
grp_dev_purge_commit() {   # under grp_reg_locked: <ip>
	_pg=$(awk -F"$TAB" -v ip="$1" '$6==ip{print $1}' "$REG") || return 1
	[ -n "$_pg" ] || return 3
	grp_queue "$1" || return 1
	for _gid in $_pg; do grp_del_commit "$_gid" || return 1; done
}
# Content signature of a group (registry row + sorted members) so rule-import undo detects any later manual edit.
grp_sig() {
	_gsl=$(reg_get "$1"); [ -n "$_gsl" ] || return 1
	_gsf=$(mfile "$1")
	{
		printf '%s\n' "$_gsl"
		if [ -f "$_gsf" ]; then sort "$_gsf" 2>/dev/null; fi
	} | md5sum | awk '{print $1}'
}
grp_reg_without_ids() {   # $1=space-separated group ids to drop
	awk -F"$TAB" -v ids="$1" 'BEGIN{n=split(ids,a," "); for(i=1;i<=n;i++) if(a[i]!="") d[a[i]]=1} !($1 in d)' "$REG"
}
grp_add_commit() {   # under grp_reg_locked: <dir> <slot> <name> [src_file] -> stdout: new id
	_ga_id=$(next_id)
	_ga_mf=$(mfile "$_ga_id")
	if [ -n "${4:-}" ]; then mv "$4" "$_ga_mf" || return 1; else lbl_commit_out "$_ga_mf" true || return 1; fi
	_ga_row=$(printf '%s\t1\t%s\t%s\t%s' "$_ga_id" "$1" "$2" "$3")
	lbl_commit_out "$REG" _grp_append_line "$REG" "$_ga_row" || { rm -f "$_ga_mf" 2>/dev/null; return 1; }
	printf '%s\n' "$_ga_id"
}
grp_del_commit() {   # under grp_reg_locked: <id>
	lbl_commit_out "$REG" lbl_without "$REG" "^$1$TAB" || return 1
	rm -f "$(mfile "$1")" 2>/dev/null
}
grp_rename_commit() {   # under grp_reg_locked: <id> <name>
	reg_get "$1" >/dev/null || { echo "нет такой группы"; return 1; }
	lbl_commit_out "$REG" awk -F"$TAB" -v OFS="$TAB" -v id="$1" -v nm="$2" '$1==id{$5=nm} {print}' "$REG"
}
grp_dir_commit() {   # under grp_reg_locked: <id> <dir>
	_gd_l=$(reg_get "$1"); [ -n "$_gd_l" ] || { echo "нет такой группы"; return 1; }
	[ -z "$(printf '%s' "$_gd_l" | cut -f6)" ] || { echo "это правило устройства — меняется на экране устройства (dev-add/dev-del)"; return 1; }
	lbl_commit_out "$REG" awk -F"$TAB" -v OFS="$TAB" -v id="$1" -v d="$2" '$1==id{$3=d; if(d=="bypass")$4=0} {print}' "$REG"
}
grp_slot_commit() {   # under grp_reg_locked: <id> <slot>
	_gs_l=$(reg_get "$1"); [ -n "$_gs_l" ] || { echo "нет такой группы"; return 1; }
	if [ "$2" != 0 ] && [ "$(printf '%s' "$_gs_l" | cut -f3)" != vpn ]; then
		echo "доп-выход только для групп «в VPN»"; return 1
	fi
	[ -z "$(printf '%s' "$_gs_l" | cut -f6)" ] || { echo "это правило устройства — меняется на экране устройства (dev-add/dev-del)"; return 1; }
	lbl_commit_out "$REG" awk -F"$TAB" -v OFS="$TAB" -v id="$1" -v s="$2" '$1==id{$4=s} {print}' "$REG"
}
grp_toggle_commit() {   # under grp_reg_locked: <id> <0|1>
	_gt_l=$(reg_get "$1"); [ -n "$_gt_l" ] || { echo "нет такой группы"; return 1; }
	[ -z "$(printf '%s' "$_gt_l" | cut -f6)" ] || { echo "это правило устройства — снимается на экране устройства (dev-del)"; return 1; }
	lbl_commit_out "$REG" awk -F"$TAB" -v OFS="$TAB" -v id="$1" -v e="$2" '$1==id{$2=e} {print}' "$REG"
}
grp_set_members_commit() {   # under grp_reg_locked: <id> <tmp_file>
	_gm_l=$(reg_get "$1"); [ -n "$_gm_l" ] || { rm -f "$2" 2>/dev/null; echo "нет такой группы"; return 1; }
	[ -z "$(printf '%s' "$_gm_l" | cut -f6)" ] || { rm -f "$2" 2>/dev/null; echo "это правило устройства — состав меняется на экране устройства (dev-add/dev-del)"; return 1; }
	mv "$2" "$(mfile "$1")" || { rm -f "$2" 2>/dev/null; echo "группы: не удалось сохранить состав"; return 1; }
}
grp_batch_undo_commit() {   # under grp_reg_locked: <plan_file> — sig check + atomic reg commit + unlink in ONE lock
	_bu_del=""; _bu_rem=0; _bu_alr=0; _bu_kept=0; _bu_klist=""
	_bu_nl='
'
	while IFS="$TAB" read -r _bu_id _bu_sig _bu_onm || [ -n "$_bu_id" ]; do
		valid_id "$_bu_id" || continue
		_bu_row=$(reg_get "$_bu_id")
		if [ -z "$_bu_row" ]; then
			_bu_alr=$((_bu_alr + 1))
			continue
		fi
		_bu_cs=$(grp_sig "$_bu_id")
		if [ "$_bu_cs" = "$_bu_sig" ]; then
			_bu_del="$_bu_del $_bu_id"
			_bu_rem=$((_bu_rem + 1))
		else
			_bu_cnm=$(printf '%s' "$_bu_row" | cut -f5)
			_bu_kept=$((_bu_kept + 1))
			_bu_klist="${_bu_klist:+$_bu_klist$_bu_nl}kept_grp$TAB$_bu_id$TAB$_bu_cnm"
		fi
	done < "$1"
	if [ -n "$_bu_del" ]; then
		grp_queue all || return 1
		if ! lbl_commit_out "$REG" grp_reg_without_ids "$_bu_del"; then
			echo "группы: не удалось обновить реестр"; return 1
		fi
		for _bu_did in $_bu_del; do rm -f "$(mfile "$_bu_did")" 2>/dev/null; done
	fi
	printf 'grp_removed=%s\ngrp_already=%s\ngrp_kept=%s\n' "$_bu_rem" "$_bu_alr" "$_bu_kept"
	[ -z "$_bu_klist" ] || printf '%s\n' "$_bu_klist"
}

# norm_member <запись> — нормализовать ОДНУ запись: режем схему/путь/www/порт, домены в нижний
# регистр. Печатает результат; пусто + код 1, если это ни домен, ни IP/CIDR. Вынесено из
# store_members, потому что правило устройства добавляется ПОШТУЧНО (верб dev-add), а вторая
# копия правил нормализации разошлась бы с первой (тогда «youtube.com/» и «youtube.com» стали бы
# разными записями, и снять правило по введённому тексту не удалось бы).
_norm_member_v() {
	_nm=${1%%#*}; _nm_link=0
	case "$_nm" in
		[a-zA-Z]*://*)
			_nm_sc=${_nm%%://*}
			case "$_nm_sc" in *[!a-zA-Z0-9+.-]*) ;; *) _nm=${_nm#*://}; _nm_link=1 ;; esac ;;
	esac
	_nm=${_nm%/}
	_nm=${_nm%%\?*}
	# `*.dom` = `dom` (dnsmasq covers the subdomains itself), as in domain.sh add-many; `*.8.8.8.8` stays and is refused.
	case "$_nm" in '*.'*[!0-9./]*) _nm=${_nm#'*.'} ;; esac
	_nm=${_nm#[Ww][Ww][Ww].}
	if [ "$_nm_link" = 0 ]; then
		if is_cidr "$_nm"; then return 0; fi
		case "$_nm" in */*) is_ip4 "${_nm%%/*}" && return 1 ;; esac
	fi
	_nm=${_nm%%/*}
	case "$_nm" in
		*:*)
			_nm_pt=${_nm##*:}
			case "$_nm_pt" in *[!0-9]*) ;; *) _nm=${_nm%:*} ;; esac ;;
	esac
	if [ "${2:-0}" = 0 ]; then
		case "$_nm" in *[A-Z]*) _nm=$(printf '%s' "$_nm" | tr 'A-Z' 'a-z') ;; esac
	fi
	is_ip4 "$_nm" || is_dom "$_nm"
}
norm_member() { _norm_member_v "$1" && printf '%s' "$_nm"; }

# store_members <файл-членов> < stdin — нормализовать состав группы и записать; ПЕЧАТАЕТ число
# легших записей. Разделители — пробел/запятая/;/перевод строки; дедуп; мусор молча отбрасываем
# (валидный член = домен ИЛИ IP/CIDR).
# ОБЩАЯ для вербов `set-members` и `new` (мастер импорта routing-правил создаёт группу вместе с
# составом одним действием) — иначе появилась бы вторая копия правил нормализации и дедупа.
# A comment starts between addresses. A path, query or fragment consumes
# punctuation until whitespace or another URL: /p;com must never add a zone.
# Tokenize comments/delimiters in awk, normalize through the one _norm_member_v, dedup/lowercase in awk, commit via label-lib.
member_tokens() {
	awk '
		BEGIN { scheme = "^[a-zA-Z][a-zA-Z0-9+.-]*://" }
		{
			nl = split($0, lines, "\r")
			for (li = 1; li <= nl; li++) {
				nt = split(lines[li], tok, /[ \t]+/)
				for (ti = 1; ti <= nt; ti++) {
					n = split(tok[ti], part, /[,;]/); tail = 0
					for (j = 1; j <= n; j++) {
						v = part[j]
						if (tail && v !~ scheme) continue
						if (v ~ /^#/) { ti = nt; break }
						if (v == "") continue
						print v
						link = sub(scheme, "", v)
						tail = v ~ /[?#]/ || (v ~ /\// && (link || v !~ /^[0-9.]+\/[0-9]+$/))
					}
				}
			}
		}'
}
_store_members_emit() {
	member_tokens | {
		while IFS= read -r _sm_t; do
			_norm_member_v "$_sm_t" 1 && printf '%s\n' "$_nm"
		done
	} | awk '{ s = tolower($0); if (!seen[s]++) print s }'
}
# Report every token in input order, including duplicates. Only the distinct
# accepted values enter the critical section. No fork per pasted name.
dev_tokens() {
	while IFS= read -r _dt; do
		# The old grammar stored impossible octets and masks. They still need a delete path.
		if [ -z "$1" ] && is_cidr "$_dt" legacy; then printf 'ok\t%s\n' "$_dt"
		elif _norm_member_v "$_dt" 1; then printf 'ok\t%s\n' "$_nm"
		else printf 'bad\t%s\n' "$_dt"; fi
	done
}
dev_save() {
	"$@" || return $?
	# Record ownership with a changed rule, before replay can spend seconds in DNS.
	if [ -n "$3" ] && [ -f "$ENODIA_DIR/lease-lib.sh" ]; then
		. "$ENODIA_DIR/lease-lib.sh"
		owner_note "$2" >/dev/null 2>&1 || true
	fi
}
dev_edit() {
	_de_rc=0; grp_reg_locked dev_save "$@" || _de_rc=$?
	case "$_de_rc" in
		0) ;;
		3) grp_pending || return 0 ;;
		*) echo "группы: не удалось обновить реестр"; return 1 ;;
	esac
	# A running build has taken note and replays the queued edit itself: saved, not failed.
	(do_apply '' queued) >/dev/null || { echo "правила сохранены, но не применены"; return 1; }
}
dev_batch() (
	_dm=/tmp/.enodia-grp-batch.$$
	trap 'rm -f "$_dm".*' EXIT
	trap 'exit 1' INT TERM HUP PIPE
	if [ "$#" -gt 3 ]; then printf '%s\n' "$4" | member_tokens; else member_tokens; fi > "$_dm.raw" || exit 1
	lbl_commit_out "$_dm.rows" dev_tokens "$2" < "$_dm.raw" || exit 1
	lbl_commit_out "$_dm.val" awk -F"$TAB" '$1=="ok"{v=tolower($2);if(!seen[v]++) print v}' "$_dm.rows" || exit 1
	if [ ! -s "$_dm.val" ]; then cat "$_dm.rows"; exit 0; fi
	set_member_keys < "$_dm.val" > "$_dm.want" || exit 1
	dev_edit dev_batch_commit "$1" "$2" "$3" "$_dm" || exit 1
	awk -F"$TAB" -v OFS="$TAB" -v dir="$2" '
		FILENAME==ARGV[1]{hit[$0]=1;next}
		$1=="ok"{$2=tolower($2); if(dir=="" && !($2 in hit)) $1="missing"}
		{print}' "$_dm.hits" "$_dm.rows"
)
store_members() {
	_sm_f="$1"
	lbl_commit_out "$_sm_f" _store_members_emit || return 1
	_sm_c=0
	while IFS= read -r _sm_x || [ -n "$_sm_x" ]; do _sm_c=$((_sm_c + 1)); done < "$_sm_f"
	printf '%s\n' "$_sm_c"
}

# --- сеты ---------------------------------------------------------------------
# Пересборка наборов живёт в ОБЩЕМ слое set-lib.sh (там же — почему нельзя просто пересобирать
# «с нуля из статики»): у наших наборов ДВА источника, CIDR состава и A-записи от dnsmasq.
# Сорсим ТОЛЬКО под `[ -f ]`: провалившийся `.` в ash — фатальная ошибка спецбилтина, шелл
# выходит НА МЕСТЕ (никакой `|| true` не спасает), а тут это означало бы «нет групп вообще».
if [ -f "$ENODIA_DIR/set-lib.sh" ]; then . "$ENODIA_DIR/set-lib.sh"; fi
command -v _sl_same >/dev/null 2>&1 || _sl_same() { cmp -s "$1" "$2"; }
command -v set_member_keys >/dev/null 2>&1 || set_member_keys() { awk '{print $0 "\t" $0}'; }
# Шим на случай частичного apply-scripts (он льёт ПОФАЙЛОВО): группы продолжают работать, но
# ведут себя как до 03.08.2026 — динамика dnsmasq теряется на каждом apply. Это осознанная
# деградация, а не мёртвый код: без файла библиотека не сорснётся, и функций не будет.
if ! command -v set_sync >/dev/null 2>&1; then
	set_ensure() { ipset list -n 2>/dev/null | grep -qx "$1" || ipset create "$1" hash:net hashsize 1024 maxelem 65536 2>/dev/null; }
	set_fill() {
		_s="$1"; _f="$2"
		set_ensure "$_s"
		ipset destroy "${_s}_new" 2>/dev/null
		ipset create "${_s}_new" hash:net hashsize 1024 maxelem 65536 2>/dev/null || return 1
		if [ -s "$_f" ]; then
			awk -v s="${_s}_new" '/^[0-9]/{print "add " s " " $1}' "$_f" | ipset restore -exist 2>/dev/null
		fi
		ipset swap "${_s}_new" "$_s" 2>/dev/null
		ipset destroy "${_s}_new" 2>/dev/null
	}
	set_sync() { set_fill "$1" "$2"; }
	command -v ipset_count >/dev/null 2>&1 || ipset_count() { printf '0'; }
fi

# Лок/dirty для сборки — ОБЩАЯ пара из lists-lib.sh (ею же сериализованы geo.sh do_build и движок
# списков; второй копии этого механизма не заводим). Сорсим под `[ -f ]` по тому же правилу, что и
# set-lib: провалившийся `.` в ash фатален. Нет файла ⇒ шим «лока нет» = поведение до 04.08.2026
# байт-в-байт, а не мёртвый код.
if [ -f "$ENODIA_DIR/lists-lib.sh" ]; then . "$ENODIA_DIR/lists-lib.sh"; fi
if ! command -v ls_lock_take >/dev/null 2>&1; then
	ls_lock_take() { return 0; }
	ls_lock_drop() { return 0; }
	ls_replay_again() { return 1; }
fi

# grp_sync <сет> <файл CIDR> <файл пар «домен⇥сет»> — обёртка над общим set_sync: вытащить домены
# ИМЕННО ЭТОГО набора из общего файла пар (домен может числиться сразу за несколькими наборами —
# см. emit_dnsconf) и отдать их сигнатурой.
grp_sync() {
	_gs_d="/tmp/.enodia-grp-dom.$$"
	awk -F"$TAB" -v s="$1" '$2==s{print $1}' "$3" 2>/dev/null > "$_gs_d"
	set_sync "$1" "$2" "$_gs_d"; _gs_rc=$?
	rm -f "$_gs_d" 2>/dev/null
	return $_gs_rc   # код от set_sync, а не от `rm` (иначе провал заливки читался бы как успех)
}

set_count() { ipset_count "$1"; }

# --- dnsmasq-conf: ОДНА строка на домен ---------------------------------------
# emit_dnsconf <файл пар «домен⇥сет»> — собрать $DNSCONF из пар, агрегируя сеты домена.
#
# ПОЧЕМУ НЕЛЬЗЯ ПРОСТО ПИСАТЬ ПО СТРОКЕ НА ГРУППУ (грабля, ради которой всё это): dnsmasq выбирает
# для домена РОВНО ОДНУ ipset=-строку — самую длинную по домену, при равенстве первую прочитанную;
# сеты разных строк НЕ складываются. Значит домен, попавший в две группы (или в группу и в правило
# устройства), наполнял бы только один сет, а правило по второму молча не работало бы никогда.
#
# ДВЕ ЧАСТИ АГРЕГАЦИИ:
#  1) сеты ОДНОГО домена — через запятую (`ipset=/дом/a,b`);
#  2) сеты РОДИТЕЛЬСКИХ доменов подмешиваем в строку потомка: своя строка у `m.youtube.com`
#     ОТМЕНЯЕТ действие строки `youtube.com` (то же «выигрывает длинный»), и без подмешивания
#     родительское правило для этого поддомена молча перестало бы работать.
# Порядок перебора сетов задаёт awk-хеш — он стабилен для одного и того же ввода, поэтому conf не
# «дрожит» между пересборками. Ни split(), ни index() (busybox awk их не знает): вместо разбора
# строки-списка держим факты в карте have[домен,сет], а к родителю поднимаемся sub()'ом.
# Черновик (label-lib.sh::lbl_commit_out) — с ПИДом в имени и вне conf-dir: два прохода без лока писали бы в
# один `.new` и выложили бы половину чужой сборки. Маска conf-dir'а — `*.conf`, так что промежуточное имя dnsmasq не
# подхватит, а mv в пределах /tmp атомарен. Целиком либо никак: sort и awk при неудачной записи выходят с кодом 0, и в
# conf-dir ушёл бы обрубок `ipset=`-строки — dnsmasq с ним не стартует.
emit_dnsconf() { lbl_commit_out "$DNSCONF" emit_dnsconf_text "$1"; }
emit_dnsconf_text() {   # $1 — файл пар «домен⇥сет» → строки ipset= (нет пар — пустой текст)
	if [ -s "$1" ]; then
		sort -u "$1" | awk -F"$TAB" '
			{ have[$1 SUBSEP $2] = 1; dom[$1] = 1; st[$2] = 1 }
			END {
				for (d in dom) {
					out = ""
					for (t in st) {
						hit = 0; p = d
						if ((d SUBSEP t) in have) hit = 1
						else while (sub(/^[^.]+\./, "", p)) if ((p SUBSEP t) in have) { hit = 1; break }
						if (hit) out = (out == "" ? t : out "," t)
					}
					if (out != "") print "ipset=/" d "/" out
				}
			}' | sort
	fi
}

# dev_wire "<id групп устройств>" — переиграть правила групп, привязанных к устройству.
# Владелец цепочек mangle PREROUTING — apply-bypass.sh (порядок цепочек держит он один), поэтому
# правила ставит ОН, а мы лишь сообщаем, что состав изменился; сам список он читает вербом
# `dev-rules` (машинный TSV), а не парсит наш реестр.
# Зовём и когда групп НЕ осталось, но цепочка ещё стоит — иначе снятое правило жило бы до ребута.
# У того, кто фичей не пользуется, не происходит ничего (одна проверка -L и выход).
dev_wire() {
	if [ -n "$1" ] || iptables -t mangle -L VPN_DEV -n >/dev/null 2>&1; then
		sh "$ENODIA_DIR/apply-bypass.sh" dev-rebind >/dev/null 2>&1 || return 1
	fi
	# Сеты удалённых групп: сносим ПОСЛЕ переигрыша правил (сет, на который ссылается правило,
	# ipset destroy не отдаст) — иначе они копились бы в ОЗУ до перезагрузки.
	for _os in $(ipset list -n 2>/dev/null | grep '^grp_dev_'); do
		case " $1 " in *" ${_os#grp_dev_} "*) continue ;; esac
		if command -v set_drop >/dev/null; then set_drop "$_os"; else ipset destroy "$_os" 2>/dev/null || true; fi
	done
}

# --- правила ------------------------------------------------------------------
# Маркировку grp_vpn ставит mark-core.sh (там же логика «выше miwifi/NFQUEUE» — дублировать её
# здесь нельзя, это ядро). Сет создаётся ПОЗЖЕ mark-core (первая группа появляется в рантайме),
# а mark-core ставит правило только для СУЩЕСТВУЮЩЕГО сета → после создания сета правила ещё нет.
# Поэтому: правила нет → зовём mark-core (идемпотентен). Есть → не трогаем живой mangle зря.
wire_rules() {
	iptables -t mangle -C PREROUTING -m set --match-set "$SET_VPN" dst -j MARK --set-mark 0x1$PBR_SUFFIX 2>/dev/null \
		|| iptables -t mangle -C PREROUTING -m set --match-set "$SET_VPN" dst -j ACCEPT 2>/dev/null \
		|| sh "$ENODIA_DIR/mark-core.sh" >/dev/null 2>&1 || return 1
	# ACCEPT по grp_out в VPN_EXCLUDE — хозяин цепочки apply-bypass.sh (идемпотентно, он же
	# переигрывает это на boot/repair в apply_all).
	sh "$ENODIA_DIR/apply-bypass.sh" set-dst-ensure "$SET_OUT" >/dev/null 2>&1
}

# Resolve once per distinct key. The catalogue decides whether a cached key
# still exists. Keep an absent reference removable, but never wire stale data.
dev_geo_plan() (
	_geo="$ENODIA_DIR/geo.sh"
	if [ -f "$_geo" ]; then
		sh "$_geo" about "$@" > "$_tp.about" || exit 1
		sh "$_geo" ready "$@" > "$_tp.ready" || exit 1
	else
		: > "$_tp.about"; : > "$_tp.ready"
	fi
	# One join for every key, including those omitted by about or ready.
	awk -F"$TAB" -v OFS="$TAB" -v keys="$*" '
		FILENAME==ARGV[1]{known[$1]=1;next}
		$2=="domain" || $2=="cidr"{kind[$1]=$2;file[$1]=$3}
		END{
			n=split(keys,k," ")
			for(i=1;i<=n;i++){
				v=k[i]
				if(!(v in known)) print v,"gone","-"
				else if(!(v in file)) print v,"waiting","-"
				else print v,kind[v],file[v]
			}
		}' "$_tp.about" "$_tp.ready" > "$_tp.keys" || exit 1
	while IFS="$TAB" read -r _key _state _file; do
		_sig=-
		if [ "$_file" != - ]; then
			if [ -s "$_file" ]; then
				_sig=$(md5sum < "$_file") || exit 1; _sig=${_sig%% *}
			else _state=waiting; fi
		fi
		_hash=$(printf '%s' "$_key" | md5sum) || exit 1
		_hash=${_hash%% *}; _hash=${_hash%????????????????}
		printf '%s\t%s\tgrp_dev_c%s\t%s\t%s\n' "$_key" "$_state" "$_hash" "$_sig" "$_file"
	done < "$_tp.keys"
)
# Join the RAM plan once. Explicit destinations precede categories in both
# the user list and the chain. A missing form is visible only in the former.
dev_routes() {
	_map=$GRP_GEO; [ -s "$_map" ] || _map=/dev/null
	# Wiring needs the candidate plan. The card may only advertise a completed one.
	if [ "$1" = list ] && grp_pending; then _map=/dev/null; fi
	awk -F"$TAB" -v OFS="$TAB" -v mode="$1" -v ip="$2" -v dir="$G" '
		FILENAME==ARGV[1]{k="@geo:" $1;state[k]=$2;sets[k]=$3;next}
		NF==6 && $6!="" && (ip=="" || ip==$6) && $1~/^g[0-9]+$/ {
			if(mode=="list"){
				if($5~/^@geo:/) print $6,substr($5,6),$3,$4,(($5 in state)?state[$5]:"waiting"),(($5 in sets)?sets[$5]:"-")
			} else if($2==1){
				if($5!~/^@geo:/){
					path=dir "/" $1 ".list"
					if((getline member < path)>=0) print $6, "grp_dev_" $1, $3, $4
					close(path)
				}
				else if(state[$5]=="domain" || state[$5]=="cidr") refs[++n]=$6 OFS sets[$5] OFS $3 OFS $4
			}
		}
		END{for(i=1;i<=n;i++) print refs[i]}' "$_map" "$REG"
}
dev_geo_build() {
	_geo="$ENODIA_DIR/geo.sh"
	if [ -f "$_geo" ]; then
		sh "$_geo" want devices "$@" >/dev/null || return 1
	fi
	if [ "$#" = 0 ]; then rm -f "$GRP_GEO"; return 0; fi
	lbl_commit_out "$_tp.plan" dev_geo_plan "$@" || return 1
	# A schedule can request a fetch too. Identical ready forms must not restart DNS.
	if _sl_same "$_tp.plan" "$GRP_GEO"; then
		if [ "$_geo_refresh" = 1 ] && [ ! -f "$GRP_PENDING" ]; then return 2; fi
	else
		# Compare once per key, then join only changed forms to their consumers.
		_old_plan=$GRP_GEO; [ -f "$_old_plan" ] || _old_plan=/dev/null
		awk -F"$TAB" -v fetch="$_tp.fetch" -v refresh="$_geo_refresh" '
			FILENAME==ARGV[1]{old[$1]=$2 FS $4; next}
			FILENAME==ARGV[2]{
				# A warm global RAM cache need not have a consumer snapshot yet.
				if(!refresh && ($2=="domain" || $2=="cidr") && !($1 in old)) print 1 > fetch
				if(old[$1]!=($2 FS $4)) changed["@geo:" $1]=1
				next
			}
			$2==1 && ($5 in changed) && $6!="" {print $6}' "$_old_plan" "$_tp.plan" "$REG" >> "$GRP_PENDING" || return 1
	fi
	while IFS="$TAB" read -r _key _kind _set _sig _path; do
		case "$_kind" in
			domain)
				set_sync "$_set" /dev/null "$_path" || return 1
				awk -v s="$_set" '{print $0 "\t" s}' "$_path" >> "$_pairs" || return 1 ;;
			cidr) ( SET_MAXELEM=1000000; set_sync "$_set" "$_path" ) || return 1 ;;
			waiting) [ "$_geo_refresh" = 1 ] || : > "$_tp.fetch"; continue ;;
			*) continue ;;
		esac
		_dev_ids="$_dev_ids ${_set#grp_dev_}"
	done < "$_tp.plan"
	mv -f "$_tp.plan" "$GRP_GEO" || return 1
	return 0
}

# --- сборка -------------------------------------------------------------------
# ОДИН проход сборки: dnsmasq-conf + оба сета + правила + прогрев. Идемпотентен, безопасно звать
# сколько угодно раз (heal зовёт на каждом буте). Снаружи его дёргает СЕРИАЛИЗОВАННЫЙ do_apply.
# Рабочие файлы — с ПИДом в имени: раньше они звались фиксированно (/tmp/.grp-pairs и т.п. — legacy-name:
# так это выглядело ТОГДА, переписывать историю нельзя), и
# второй одновременный проход писал в них же ⇒ сеты собирались из полу-данных (ревью 04.08.2026).
# Лок ниже это и так закрывает, но у него есть шим-ветка «лока нет» — там имена остаются защитой.
_apply_pass() {
	# Subprocesses can rewire marking here. Only a global edit may reset its flows.
	_grp_global=
	if [ -z "$1" ] && grep -qx all "$GRP_PENDING" 2>/dev/null; then _grp_global=1
	else export CT_SLOT_EDIT=defer; fi
	mkdir -p /tmp/dnsmasq.d 2>/dev/null
	_tp="/tmp/.enodia-grp.$$"
	_cv="$_tp-vpn.cidr"; _co="$_tp-out.cidr"; _pairs="$_tp-pairs"
	: > "$_cv"; : > "$_co"; : > "$_pairs"
	# Доп-выходы (Ф1): члены группы «в VPN», привязанной к слоту N, идут в СВОЙ сет grp_vpn_s<N>
	# (его метит mark-core / врайрит zapret-слот), а не в общий grp_vpn. Свои CIDR-накопители на
	# слот; _any_slot взводится, если хоть одна включённая группа привязана к доп-выходу.
	for _n in 2 3 4 5 6 7 8 9 10 11 12 13; do : > "$_tp-vpn-s$_n.cidr"; : > "$_tp-vpn-s$_n.dom"; done
	_any_slot=0; _dev_ids=""; _dg_keys=
	# Список ВКЛЮЧЁННЫХ доп-выходов (slots.sh). Привязка к выключенному/удалённому слоту → группа
	# едет ОСНОВНЫМ выходом (grp_vpn), а не молча напрямую: слот = АЛЬТЕРНАТИВНЫЙ выход, его отказ
	# не должен ронять приватность «в VPN»-группы (семантика fallback=main).
	_en_slots=" "
	[ -f "$ENODIA_DIR/slots.sh" ] && _en_slots=" $(sh "$ENODIA_DIR/slots.sh" list-admitted 2>/dev/null | cut -f1 | tr '\n' ' ') "
	# Поля реестра разделены TAB (имя — последнее поле, может содержать пробелы) → IFS=TAB на
	# время разбора. Внутренний цикл по членам имеет СВОЙ редирект (< файл), поэтому за stdin
	# с внешним не дерётся; IFS внутри возвращаем в дефолтный — члены разделены переводом строки.
	_old_ifs="$IFS"; IFS="$TAB"
	while read -r _id _en _dir _slot _name _src; do
		[ -n "$_id" ] || continue
		[ "$_en" = 1 ] || continue
		if [ -n "$_src" ] && [ "${_name#@geo:}" != "$_name" ]; then
			_dk=${_name#@geo:}
			case "$_dk" in ''|.*|*[!a-z0-9._!-]*) continue ;; esac
			case " $_dg_keys " in *" $_dk "*) ;; *) _dg_keys="$_dg_keys $_dk" ;; esac
			continue
		fi
		_f=$(mfile "$_id"); [ -f "$_f" ] || continue
		case "$_slot" in [2-9]|1[0-3]) ;; *) _slot=0 ;; esac
		if [ -n "$_src" ]; then
			# Группа УСТРОЙСТВА: свой сет, общие пулы не трогаем. Гейт выключенного/zapret-выхода
			# держит apply-bypass (он же владелец правила) — сюда слот входит СЫРЫМ, иначе панель
			# не смогла бы показать, что человек выбрал, пока выход временно выключен.
			_set=$(dev_set "$_id"); _cf="$_tp-dev-$_id.cidr"; : > "$_cf"
			_dev_ids="$_dev_ids $_id"
		else
			# Слот должен существовать И быть включён — иначе группа падает на основной выход.
			[ "$_slot" != 0 ] && case "$_en_slots" in *" $_slot "*) ;; *) _slot=0 ;; esac
			# Целевой сет: bypass → grp_out (слот неприменим); vpn+slot>0 → grp_vpn_s<N>; иначе grp_vpn.
			if [ "$_dir" = bypass ]; then
				_set="$SET_OUT"; _cf="$_co"
			elif [ "$_slot" != 0 ]; then
				_set="grp_vpn_s$_slot"; _cf="$_tp-vpn-s$_slot.cidr"; _any_slot=1
			else
				_set="$SET_VPN"; _cf="$_cv"
			fi
		fi
		# Член = либо IP/CIDR (в сет напрямую), либо домен (в dnsmasq — пусть кладёт живые A-записи).
		IFS="$_old_ifs"
		while read -r _m; do
			[ -n "$_m" ] || continue
			if is_cidr "$_m" legacy; then
				echo "$_m" >> "$_cf"
			elif is_dom "$_m"; then
				# В conf домен идёт НЕ строкой на группу, а парой «домен⇥сет» — строки собирает
				# emit_dnsconf, агрегируя все сеты домена в ОДНУ (см. шапку: dnsmasq выбирает
				# ровно одну строку на домен, поэтому две строки = один сет наполняется, второй
				# мёртв).
				printf '%s\t%s\n' "$_m" "$_set" >> "$_pairs"
				# Домен слота учитываем ОТДЕЛЬНО: сет слота ниже создаётся, только если у него
				# есть содержимое. dnsmasq сеты НЕ создаёт — он лишь кладёт A-записи в
				# СУЩЕСТВУЮЩИЙ; без этой отметки пул из ОДНИХ доменов на свежем выходе не
				# получал бы сета вовсе (правило ipset= молча впустую, трафик мимо выхода).
				[ -z "$_src" ] && [ "$_slot" != 0 ] && echo "$_m" >> "$_tp-vpn-s$_slot.dom"
			fi
		done < "$_f"
		IFS="$TAB"
	done < "$REG"
	IFS="$_old_ifs"
	_literal_ids=$_dev_ids
	_warm=
	if [ -n "$_dg_keys" ] || [ -s "$GRP_GEO" ] || [ -s "$GRP_WANT" ]; then
		# Never nslookup a whole country or catalogue. Warm only explicit names.
		_warm="$_tp.warm"
		cut -f1 "$_pairs" | sort -u > "$_warm"
		_dgr=0; dev_geo_build $_dg_keys || _dgr=$?
		rm -f "$_tp.about" "$_tp.ready" "$_tp.keys" "$_tp.plan"
		if [ "$_dgr" != 0 ]; then
			rm -f "$_tp"-* "$_tp.warm"
			[ "$_dgr" = 2 ] && return 0
			echo "не удалось собрать категории устройств"; return 1
		fi
	fi
	# A cold CIDR-only pass adds no DNS rules. An old file, even if
	# being cleared now, still needs a reload.
	_grp_no_dns=0
	if [ "$_grp_boot" = boot ] && [ ! -e "$DNSCONF" ] && [ ! -s "$_pairs" ]; then _grp_no_dns=1; fi
	emit_dnsconf "$_pairs" || { echo "не удалось обновить правила DNS"; return 1; }
	# Провалы заливки КОПИМ, а не глотаем: набор остался старым, и об этом обязан узнать человек.
	_fail=""
	grp_sync "$SET_VPN" "$_cv" "$_pairs" || _fail="$_fail $SET_VPN"
	grp_sync "$SET_OUT" "$_co" "$_pairs" || _fail="$_fail $SET_OUT"
	# Сеты групп устройств — по сету на группу (их адреса не смешиваются ни с общими пулами, ни
	# между устройствами). Домены наполнит dnsmasq, важно, что сет СОЗДАН (зеркало слот-сетов ниже).
	for _gid in $_literal_ids; do grp_sync "$(dev_set "$_gid")" "$_tp-dev-$_gid.cidr" "$_pairs" || _fail="$_fail $(dev_set "$_gid")"; done
	# Слот-сеты: заполняем те, что имеют членов ИЛИ уже существуют (иначе IP, потерянные при
	# отвязке группы от слота, залипли бы в старом сете). Пустой файл = пустой сет (воля юзера).
	_gsn=''; _live=" $(ipset list -n 2>/dev/null | tr '\n' ' ') "   # one read of the kernel for all twelve exits
	for _n in 2 3 4 5 6 7 8 9 10 11 12 13; do
		_sf="$_tp-vpn-s$_n.cidr"; _df="$_tp-vpn-s$_n.dom"
		if [ -s "$_sf" ] || [ -s "$_df" ]; then _gsn="$_gsn grp_vpn_s$_n"   # members ⇒ the exit must carry this set (set_slot_need)
		else case "$_live" in *" grp_vpn_s$_n "*) ;; *) continue ;; esac; fi
		grp_sync "grp_vpn_s$_n" "$_sf" "$_pairs" || _fail="$_fail grp_vpn_s$_n"   # домены наполнит dnsmasq — важно, что сет СОЗДАН (зеркало geo.sh)
	done
	! command -v set_slot_need >/dev/null 2>&1 || set_slot_need grp $_gsn
	wire_rules || _fail="$_fail MARK"
	dev_wire "$_dev_ids" || _fail="$_fail VPN_DEV"
	# Доп-выходы: есть привязки к слотам → переиграть слоты через ОРКЕСТРАТОР (zapret-слот ставит
	# ACCEPT+NFQUEUE на свои сеты, non-zapret — марку через mark-core). Идемпотентно. Нет привязок
	# → не зовём (панель без доп-выходов работает БАЙТ-В-БАЙТ как раньше).
	[ "$_grp_global$_any_slot" != 11 ] || [ ! -f "$ENODIA_DIR/transport.sh" ] || sh "$ENODIA_DIR/transport.sh" slots-up >/dev/null 2>&1
	[ "$_grp_no_dns" = 1 ] && command -v dns_local_ok >/dev/null && dns_local_ok 2>/dev/null || dns_reload || _fail="$_fail DNS"
	# ПРОГРЕВ: пересборка сетов стёрла IP, которые dnsmasq успел туда положить. Без прогрева домен
	# группы поедет НЕ ТУДА, пока клиент не перерезолвит (с DoH/кэшем — может и никогда). nslookup
	# бьёт в свой же dnsmasq → он резолвит и СРАЗУ кладёт адреса в сет по ipset=-правилу.
	# Список доменов берём из СОБРАННОГО conf — он уже дедуплицирован агрегацией (домен, лежащий в
	# трёх группах, прогревался бы трижды).
	{ if [ -n "$_warm" ]; then cat "$_warm"; else sed -n 's|^ipset=/\([^/]*\)/.*|\1|p' "$DNSCONF" 2>/dev/null; fi; } | while read -r _d; do
		[ -n "$_d" ] || continue
		nslookup "$_d" >/dev/null 2>&1 || true
	done
	[ -z "$_warm" ] || rm -f "$_warm"
	rm -f "$_cv" "$_co" "$_pairs" 2>/dev/null
	for _gid in $_literal_ids; do rm -f "$_tp-dev-$_gid.cidr" 2>/dev/null; done
	rm -f "$_tp"-vpn-s*.cidr "$_tp"-vpn-s*.dom 2>/dev/null
	# NSS/ECM-offload держит УЖЕ установленные соединения на старом маршруте до таймаута —
	# без сброса conntrack изменение группы «не применяется», пока сайт не отвиснет сам.
	# Провал ЗАЛИВКИ набора (нет памяти, набор занят) — не «успех с нулём адресов»: набор остался
	# СТАРЫМ, и молчать об этом значит показать человеку «применено» там, где ничего не менялось.
	if [ "$_fail" != "" ]; then
		printf 'группы применены ЧАСТИЧНО: ошибка при применении:%s\n' "$_fail"
		return 1
	fi
	printf 'группы применены: в VPN %s, мимо VPN %s (адресов в сетах)\n' "$(set_count "$SET_VPN")" "$(set_count "$SET_OUT")"
}

# do_apply — СЕРИАЛИЗОВАННАЯ обёртка над _apply_pass (калька geo.sh do_build). Раньше лока не было
# вовсе: клик в панели, `dev-add` из CGI и heal на буте могли идти одновременно, писать в одни
# рабочие файлы и в один временный ipset `<набор>_new` — сеты собирались из полу-данных, а счётчики
# в UI врали. Конкурент помечает dirty и выходит; держатель после прохода переигрывает под свежий
# реестр, схлопывая N кликов в ОДИН доп. проход. Печатаем сводку ПОСЛЕДНЕГО прохода — панель кладёт
# stdout в .msg, и вторая строка сбила бы перевод.
do_apply() {
	command -v dns_deactivated >/dev/null && dns_deactivated && return 0
	_rebind="$1"
	if [ -z "$1$2$_geo_refresh" ]; then grp_reg_locked grp_queue all || return 1; fi
	if [ -n "$_rebind" ]; then
		ls_lock_take "$GRP_LOCK" "$GRP_DIRTY.rebind" 1 || return $?
	else
		_rc=0; ls_lock_take "$GRP_LOCK" "$GRP_DIRTY" 1 || _rc=$?
		if [ "$_rc" != 0 ]; then
			[ "$_rc" = 1 ] || { echo 'группы: сборку не удалось поставить в очередь'; return 1; }
			echo 'группы: сборка уже идёт — учту свежий состав в ней'
			# An import undo may drop its journal only after the removal has replayed.
			[ "$2" != retry ] || return 1
			return 0
		fi
	fi
	trap 'ls_lock_drop "$GRP_LOCK"' EXIT
	trap 'exit 1' INT TERM HUP PIPE
	_sum=''; _rc=0
	while :; do
		[ ! -f "$GRP_DIRTY" ] || { _rebind=''; _geo_refresh=; }
		rm -f "$GRP_DIRTY" "$GRP_DIRTY.rebind" 2>/dev/null
		[ ! -s "$GRP_PENDING.next" ] || grp_reg_locked grp_take_pending || return 1
		_sum=$(_apply_pass "$_rebind"); _rc=$?
		_geo_refresh=
		[ "$_rc" = 0 ] || : >> "$GRP_PENDING"
		if [ "$_rc" = 0 ] && [ ! -f "$GRP_DIRTY" ] && [ ! -f "$GRP_DIRTY.rebind" ]; then
			if [ -s "$GRP_PENDING" ]; then
				_sources=$(sort -u "$GRP_PENDING") || return 1
				case "$_sources" in
					*all*) ct_flush ;;
					*) for _src in $_sources; do is_ip4 "$_src" && ct_flush_src "$_src" scoped; done ;;
				esac
			fi
			rm -f "$GRP_PENDING" 2>/dev/null
		fi
		ls_replay_again "$GRP_LOCK" "$GRP_DIRTY" || break
		_rebind=1
	done
	trap - EXIT INT TERM HUP PIPE
	# Start the download after releasing the apply lock. Its callback may be immediate.
	if [ -f "/tmp/.enodia-grp.$$.fetch" ]; then
		rm -f "/tmp/.enodia-grp.$$.fetch"
		if command -v daemon_exec_nofile >/dev/null; then
			daemon_exec_nofile start-stop-daemon -S -b -m -p /tmp/.enodia-grp-wanted.pid -x /bin/sh -- "$ENODIA_DIR/geo.sh" wanted >/dev/null 2>&1 3>&-
		fi
	fi
	[ -z "$_sum" ] || echo "$_sum"
	return $_rc
}
# Перечитать dnsmasq — ЧЕРЕЗ АГРЕГАТОР (dns-merge.sh): он склеивает ipset=-строки одного домена
# из РАЗНЫХ подсистем (гео, пул десинка, одиночные правила) и только потом рестартит демона.
# Без него наша строка проиграла бы чужому файлу, который читается раньше по алфавиту, — правило
# было бы видно в панели и мертво. Never bypass a refused restart.
dns_reload() { sh "$ENODIA_DIR/dns-merge.sh" reload strict 2>/dev/null; }

# --- JSON для панели ----------------------------------------------------------
# Члены отдаём вместе со списком: группы пользовательские (десятки строк), второй round-trip
# ради них не нужен, а редактор в панели открывается мгновенно.
# Pure-sh pass over $REG and each group's .list using the one is_cidr check (0 per-group forks).
emit_json() {
	_sv=$(set_count "$SET_VPN")
	_so=$(set_count "$SET_OUT")
	printf '{"groups":['
	_ej_first=0
	while IFS="$TAB" read -r _ej_id _ej_en _ej_dir _ej_sl _ej_nm _ej_src || [ -n "$_ej_id" ]; do
		[ -n "$_ej_id" ] || continue
		[ "$_ej_en" = 1 ] && _ej_eb=true || _ej_eb=false
		case "$_ej_sl" in [2-9]|1[0-3]) ;; *) _ej_sl=0 ;; esac
		_ej_f="$G/$_ej_id.list"   # mfile without its subshell
		_ej_nc=0; _ej_nl=0; _ej_ms=""; _ej_sep=""
		if [ -r "$_ej_f" ]; then
			while IFS= read -r _ej_l || [ -n "$_ej_l" ]; do
				[ -n "$_ej_l" ] && _ej_nl=$((_ej_nl + 1))
				is_cidr "$_ej_l" legacy && _ej_nc=$((_ej_nc + 1))
				_ej_l=${_ej_l#"${_ej_l%%[! $TAB]*}"}
				_ej_l=${_ej_l%"${_ej_l##*[! $TAB]}"}
				[ -n "$_ej_l" ] || continue
				case "$_ej_l" in *\"*|*\\*) _ej_l=$(printf '%s' "$_ej_l" | tr -d '"\\') ;; esac
				_ej_ms="$_ej_ms$_ej_sep\"$_ej_l\""
				_ej_sep=","
			done < "$_ej_f"
		fi
		_ej_nd=$((_ej_nl - _ej_nc))
		[ "$_ej_nd" -ge 0 ] || _ej_nd=0
		[ "$_ej_first" = 0 ] || printf ','
		_ej_first=1
		printf '{"id":"%s","enabled":%s,"dir":"%s","slot":%s,"src":"%s","name":"%s","domains":%d,"cidrs":%d,"members":[%s]}' \
			"$_ej_id" "$_ej_eb" "$_ej_dir" "$_ej_sl" "$_ej_src" "$_ej_nm" "$_ej_nd" "$_ej_nc" "$_ej_ms"
	done < "$REG"
	printf '],"set_vpn":%s,"set_out":%s}\n' "$_sv" "$_so"
}

case "$1" in
	list) emit_json ;;

	add)  # add <vpn|bypass> <имя…>
		_dir="$2"; shift 2; _name=$(san "$*")
		case "$_dir" in vpn|bypass) ;; *) echo "направление: vpn|bypass"; exit 1 ;; esac
		[ -n "$_name" ] || { echo "нужно имя группы"; exit 1; }
		_id=$(grp_reg_locked grp_add_commit "$_dir" 0 "$_name") || exit 1
		echo "группа «$_name» создана ($_id)"
		;;

	add-bound)  # add-bound <slot> <имя…> — создать «в VPN»-группу, СРАЗУ привязанную к доп-выходу
		# (шорткат «Свой пул…» на десинк-слоте: пул сайтов через этот выход одним действием).
		# dir всегда vpn (слот применим только к «в VPN»); группа пустая — домены юзер добавит в
		# редакторе. do_apply при непустом слоте зовёт slots-up (переиграть врайринг слота).
		_slot="$2"; shift 2; _name=$(san "$*")
		is_slot "$_slot" || { echo "слот: 0|2..13"; exit 1; }
		[ -n "$_name" ] || { echo "нужно имя группы"; exit 1; }
		_id=$(grp_reg_locked grp_add_commit vpn "$_slot" "$_name") || exit 1
		# Сообщение собираем ДО do_apply: у busybox sh нет `local`, а do_apply гоняет
		# `while read … _id _slot _name` до EOF (обнуляет их) и `for _n in 2 3 4 5 6 7 8 9 10 11 12 13` — после него
		# _name/_id/_slot пусты, потому add (echo без промежуточного do_apply) не задет, а мы да.
		_msg="пул «$_name» создан ($_id), выход №$_slot"
		do_apply >/dev/null
		echo "$_msg"
		;;

	del)
		valid_id "$2" || { echo "битый id"; exit 1; }
		grp_reg_locked grp_del_commit "$2" || exit 1
		do_apply >/dev/null
		echo "группа удалена"
		;;

	rename)
		valid_id "$2" || { echo "битый id"; exit 1; }
		_id="$2"; shift 2; _name=$(san "$*")
		[ -n "$_name" ] || { echo "нужно имя группы"; exit 1; }
		grp_reg_locked grp_rename_commit "$_id" "$_name" || exit 1
		echo "переименована в «$_name»"
		;;

	dir)  # dir <id> <vpn|bypass> — сменить направление группы (bypass сбрасывает доп-выход в 0)
		valid_id "$2" || { echo "битый id"; exit 1; }
		case "$3" in vpn|bypass) ;; *) echo "направление: vpn|bypass"; exit 1 ;; esac
		grp_reg_locked grp_dir_commit "$2" "$3" || exit 1
		do_apply >/dev/null
		echo "направление: $([ "$3" = vpn ] && echo 'в VPN' || echo 'мимо VPN')"
		;;

	slot)  # slot <id> <0|2..13> — привязать группу к доп-выходу (0 = основной; только для «в VPN»)
		valid_id "$2" || { echo "битый id"; exit 1; }
		is_slot "$3" || { echo "слот: 0|2..13"; exit 1; }
		grp_reg_locked grp_slot_commit "$2" "$3" || exit 1
		do_apply >/dev/null
		echo "выход: $([ "$3" = 0 ] && echo 'Основной' || echo "слот №$3")"
		;;

	toggle)  # toggle <id> <0|1>
		valid_id "$2" || { echo "битый id"; exit 1; }
		case "$3" in 0|1) ;; *) echo "нужно 0|1"; exit 1 ;; esac
		grp_reg_locked grp_toggle_commit "$2" "$3" || exit 1
		do_apply >/dev/null
		echo "группа $([ "$3" = 1 ] && echo включена || echo выключена)"
		;;

	set-members)  # set-members <id> < stdin (по записи на строку; домены и IP/CIDR вперемешку)
		valid_id "$2" || { echo "битый id"; exit 1; }
		reg_get "$2" >/dev/null || { echo "нет такой группы"; exit 1; }
		[ -n "$(reg_get "$2" | cut -f6)" ] && { echo "это правило устройства — состав меняется на экране устройства (dev-add/dev-del)"; exit 1; }
		_tm="$G/.mem.$$"
		_added=$(store_members "$_tm") || { rm -f "$_tm" 2>/dev/null; echo "группы: не удалось сохранить состав"; exit 1; }
		grp_reg_locked grp_set_members_commit "$2" "$_tm" || exit 1
		do_apply >/dev/null
		echo "в группе записей: $_added"
		;;

	new)  # new <vpn|bypass> <slot> <имя…> < stdin(состав) — создать группу ВМЕСТЕ с составом
		# одним действием (мастер импорта routing-правил из подписки, Ф4: N групп за проход;
		# add + set-members двумя вызовами дали бы два do_apply и лишний пересбор сетов).
		# Печатает МАШИННУЮ строку «<id><TAB><членов>»: вызывающий (cgi grp_new) строит текст
		# сам — человеческое сообщение ещё и переводится в панели, парсить его нельзя.
		_dir="$2"; _slot="$3"; shift 3; _name=$(san "$*")
		case "$_dir" in vpn|bypass) ;; *) echo "направление: vpn|bypass"; exit 1 ;; esac
		is_slot "$_slot" || { echo "слот: 0|2..13"; exit 1; }
		[ "$_dir" = vpn ] || _slot=0    # доп-выход применим только к «в VPN» (зеркало верба dir)
		[ -n "$_name" ] || { echo "нужно имя группы"; exit 1; }
		# СОСТАВ — ДО СТРОКИ РЕЕСТРА: `new` обещает группу ВМЕСТЕ с составом, и ноль легших записей (всё отбросила проверка
		# is_dom/is_cidr, она строже панельной) — это отказ, а не пустая включённая группа. Прежде строка вставала первой,
		# и панель честно писала «группа не создана», а в «Группах правил» появлялась пустая группа с этим именем.
		# Состав пишем во ВРЕМЕННЫЙ файл, а номер берём прямо перед строкой реестра под grp_reg_locked.
		_tm="$G/.new.$$"
		_added=$(store_members "$_tm") || { rm -f "$_tm" 2>/dev/null; echo "группы: не удалось сохранить состав"; exit 1; }
		case "$_added" in ''|*[!0-9]*) _added=0 ;; esac
		if [ "$_added" -eq 0 ]; then
			rm -f "$_tm" 2>/dev/null
			echo "ни одного домена или адреса — группа не создана"; exit 1
		fi
		_id=$(grp_reg_locked grp_add_commit "$_dir" "$_slot" "$_name" "$_tm") || { rm -f "$_tm" 2>/dev/null; exit 1; }
		_out=$(printf '%s\t%s' "$_id" "$_added")   # собрать ДО do_apply: он затирает _id
		do_apply >/dev/null
		printf '%s\n' "$_out"
		;;

	sig)  # sig <id> — content signature + sanitized name from registry (owner of group identity for import undo)
		valid_id "$2" || { echo "битый id"; exit 1; }
		_sl=$(reg_get "$2"); [ -n "$_sl" ] || { echo "нет такой группы"; exit 1; }
		_sg=$(grp_sig "$2") || exit 1
		printf '%s\t%s\n' "$_sg" "$(printf '%s' "$_sl" | cut -f5)"
		;;

	batch-undo)  # batch-undo < stdin(id\tsig\torig_name) — remove untouched imported groups in ONE locked commit + ONE rebuild
		_bu_pf="$G/.bundo.$$"
		lbl_commit_out "$_bu_pf" cat || { rm -f "$_bu_pf" 2>/dev/null; echo "группы: не удалось подготовить отмену"; exit 1; }
		_bu_out=$(grp_reg_locked grp_batch_undo_commit "$_bu_pf"); _bu_rc=$?
		rm -f "$_bu_pf" 2>/dev/null
		[ "$_bu_rc" = 0 ] || { printf '%s\n' "$_bu_out"; exit 1; }
		_bu_rem=$(printf '%s\n' "$_bu_out" | sed -n 's/^grp_removed=//p' | head -1)
		case "$_bu_rem" in ''|*[!0-9]*) _bu_rem=0 ;; esac
		if [ "$_bu_rem" -gt 0 ] || grp_pending; then
			_bu_aout=$(do_apply '' retry); _bu_arc=$?
			if [ "$_bu_arc" -ne 0 ] || grp_pending; then
				[ -n "$_bu_aout" ] || _bu_aout="группы: реестр обновлён, но применить правила не удалось"
				printf '%s\n' "$_bu_aout"
				exit 1
			fi
		fi
		printf '%s\n' "$_bu_out"
		exit 0
		;;

	# --- ПРАВИЛА КОНКРЕТНОГО УСТРОЙСТВА (группы с непустым src) -----------------------------
	# The card submits a whole list or a category. Each rule is visible separately.
	dev-add|dev-add-many|dev-geo)
		is_ip4 "$2" || { echo "нужен IPv4 устройства"; exit 1; }
		if [ -f "$ENODIA_DIR/ip-lib.sh" ]; then
			. "$ENODIA_DIR/ip-lib.sh"
			if command -v ip_is_self >/dev/null && ip_is_self "$2"; then echo "это адрес самого роутера"; exit 1; fi
		fi
		case "$3" in vpn|bypass|block) ;; *) echo "направление: vpn|bypass|block"; exit 1 ;; esac
		is_slot "$4" || { echo "неверный выход"; exit 1; }
		_dip="$2"; _ddir="$3"; _dsl="$4"; [ "$_ddir" = vpn ] || _dsl=0
		if [ "$_dsl" != 0 ] && [ -f "$ENODIA_DIR/slots.sh" ] &&
		   sh "$ENODIA_DIR/slots.sh" list 2>/dev/null | awk -F"$TAB" -v i="$_dsl" '$1==i && $3=="zapret"{f=1} END{exit !f}'; then
			echo "выход №$_dsl — десинк (zapret): он работает по адресам назначения, направить в него правило устройства нельзя"; exit 1
		fi
		if [ "$1" = dev-geo ]; then
			case "$5" in ''|.*|*[!a-z0-9._!-]*) echo "неверная категория"; exit 1 ;; esac
			[ -f "$ENODIA_DIR/geo.sh" ] && _about=$(sh "$ENODIA_DIR/geo.sh" about "$5") && [ -n "$_about" ] || { echo "нет в каталоге"; exit 1; }
			dev_edit dev_geo_commit "$_dip" "$_ddir" "$_dsl" "$5" || exit 1
			echo "сохранено"; exit 0
		fi
		if [ "$1" = dev-add-many ]; then shift 4; dev_batch "$_dip" "$_ddir" "$_dsl" "$@"; exit $?; fi
		_val=$(norm_member "$5") || { echo "нужен домен или IP/CIDR"; exit 1; }
		_res=$(dev_batch "$_dip" "$_ddir" "$_dsl" "$_val") || { echo "$_res"; exit 1; }
		echo "правило устройства $_dip: $_val" ;;
	dev-geo-del)
		is_ip4 "$2" || exit 1
		case "$3" in ''|.*|*[!a-z0-9._!-]*) echo "неверная категория"; exit 1 ;; esac
		dev_edit dev_geo_commit "$2" '' 0 "$3" || exit 1
		echo "правило снято" ;;
	geo-refresh) _geo_refresh=1; do_apply ;;
	dev-del|dev-del-many)
		is_ip4 "$2" || { echo "нужен IPv4 устройства"; exit 1; }
		if [ "$1" = dev-del-many ]; then _dip=$2; shift 2; dev_batch "$_dip" '' 0 "$@"; exit $?; fi
		_val=$(norm_member "$3") || { echo "нужен домен или IP/CIDR"; exit 1; }
		_res=$(dev_batch "$2" '' 0 "$_val") || { echo "$_res"; exit 1; }
		case "$_res" in ok"$TAB"*) echo "правило снято" ;; *) echo "такого правила у устройства нет"; exit 1 ;; esac ;;

	dev-list)  # dev-list [IP] — TSV «ip⇥значение⇥dir⇥slot» для панели (человеческий текст парсить нельзя)
		_want="$2"; _has_geo=
		_old_ifs="$IFS"; IFS="$TAB"
		while read -r _id _en _dir _slot _name _src; do
			[ -n "$_src" ] || continue
			[ -z "$_want" ] || [ "$_src" = "$_want" ] || continue
			case "$_name" in @geo:*) _has_geo=1; continue ;; esac
			valid_id "$_id" || continue
			_f="$G/$_id.list"; [ -f "$_f" ] || continue
			IFS="$_old_ifs"
			while read -r _m; do
				[ -n "$_m" ] || continue
				printf '%s\t%s\t%s\t%s\n' "$_src" "$_m" "$_dir" "$_slot"
			done < "$_f"
			IFS="$TAB"
		done < "$REG"
		IFS="$_old_ifs"
		[ -z "$_has_geo" ] || dev_routes list "$_want" ;;

	dev-rules) dev_routes rules ;;  # raw slot: apply-bypass owns admission and fallback

	dev-purge) # dev-purge <IP> — снять ВСЕ правила устройства разом
		is_ip4 "$2" || { echo "нужен IPv4 устройства"; exit 1; }
		dev_edit grp_dev_purge_commit "$2" || exit 1
		echo "правила устройства сняты"
		;;

	apply|reapply)
		_grp_boot=$2
		if grp_pending; then do_apply '' retry; else do_apply; fi ;;
	rebind) do_apply 1 ;;

	*)
		echo "groups.sh — именованные группы правил «в VPN / мимо VPN»"
		echo "  list | add <vpn|bypass> <имя> | del <id> | rename <id> <имя>"
		echo "  dir <id> <vpn|bypass> | slot <id> <0|2..13> | toggle <id> <0|1> | set-members <id> < stdin | apply"
		echo "  new <vpn|bypass> <slot> <имя> < stdin  (создать группу с составом; печатает «id<TAB>членов»)"
		echo "  dev-add[-many] <IP> <vpn|bypass|block> <slot> [value] | dev-del[-many] <IP> [value]"
		echo "                      dev-geo <IP> <vpn|bypass|block> <slot> <key> | dev-geo-del <IP> <key>"
		echo "                      dev-list [IP] | dev-rules | dev-purge <IP>"
		exit 1
		;;
esac
