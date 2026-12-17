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
G="$ENODIA_STATE/groups"
REG="$G/groups.tsv"
SET_VPN=grp_vpn
SET_OUT=grp_out
DNSCONF=/tmp/dnsmasq.d/10-groups.conf
TAB=$(printf '\t')

mkdir -p "$G" 2>/dev/null
[ -f "$REG" ] || : > "$REG"

# Проверка ДОМЕНА (dns-lib.sh::dom_ok, там же замер): члены группы едут в `ipset=`-строки, а
# dnsmasq отвергает ВЕСЬ конфиг из-за одной метки длиннее 63 символов — то есть один член группы
# оставлял без DNS всю сеть (и не сразу, а на ближайшем ребуте). Шим повторяет ПРАВИЛО, а не
# прежнее поведение: прежнее поведение и есть баг.
if [ -f "$ENODIA_DIR/dns-lib.sh" ]; then . "$ENODIA_DIR/dns-lib.sh"; fi
if ! command -v dom_ok >/dev/null 2>&1; then
	dom_ok() { [ -n "$1" ] && [ "${#1}" -le 253 ] || return 1
	           printf '%s' "$1" | grep -qE '^[A-Za-z0-9_-]{1,63}(\.[A-Za-z0-9_-]{1,63})*$'; }
fi

# --- реестр (TSV на /data): id<TAB>enabled<TAB>dir<TAB>slot<TAB>name[<TAB>src] -----
# Имя может содержать пробелы (TAB/CR/LF из него вырезаем — иначе поедет разбор строки; кавычки/
# бэкслеши тоже: JSON отдаём без эскейпа, как emit_wifi).
# slot — доп-ВЫХОД группы (мульти-транспорт, Ф1): 0 = основной (grp_vpn как раньше), 2..7 =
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
UTF8_TAIL=$(printf 's/[\300-\337]$//;s/[\340-\357]$//;s/[\340-\357][\200-\277]$//;s/[\360-\367]$//;s/[\360-\367][\200-\277]$//;s/[\360-\367][\200-\277][\200-\277]$//')
san() {
	# Управляющие символы — ВСЕ (`\033` из чужого тега): имя печатается в JSON как есть, и один такой байт ломал весь ответ
	# списка групп — панель не могла ни показать, ни снять группу.
	_sn=$(printf '%s' "$1" | tr -d "$TAB\"\\\\\r\n" | tr -d '\001-\037\177' | cut -c1-40)
	_sn2=$(printf '%s' "$_sn" | LC_ALL=C sed "$UTF8_TAIL" 2>/dev/null)
	[ -n "$_sn2" ] || _sn2="$_sn"   # страховка: sed без байтовых классов вернул бы пусто
	printf '%s' "$_sn2"
}
is_cidr() { echo "$1" | grep -qE '^[0-9]{1,3}(\.[0-9]{1,3}){3}(/[0-9]{1,2})?$'; }
is_ip4()  { echo "$1" | grep -qE '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; }
dev_set() { printf 'grp_dev_%s' "$1"; }   # сет группы устройства (префикс grp_ — его знает uninstall)
# Домен ИЛИ зона одним словом: `ru`/`xn--p1ai` — это .ru и .рф целиком. Так пишут правила чужие
# конфиги (xray `domain:ru`), и dnsmasq матчит их так же, как обычный домен: `ipset=/ru/сет`
# ловит зону вместе с поддоменами. Без второй ветки мастер импорта терял ровно те правила, ради
# которых конфиг и брали («весь рунет — напрямую»). Голая цифра отсекается: это не имя.
# Первым делом — dom_ok (dns-lib.sh): он отвечает за СИНТАКСИС строки dnsmasq (метка ≤63 символов),
# и без него член группы с длинной меткой ронял конфиг демона у ВСЕЙ сети. Ниже — политика ИМЕННО
# групп: домен с TLD либо зона одним словом.
is_dom()  { dom_ok "$1" || return 1
            echo "$1" | grep -qE '\.([A-Za-z]{2,}|xn--[A-Za-z0-9-]{2,})$' || \
            { echo "$1" | grep -qE '^[A-Za-z0-9][A-Za-z0-9-]{1,62}$' && ! echo "$1" | grep -qE '^[0-9]+$'; }; }
is_slot() { case "$1" in 0|[2-7]) return 0 ;; *) return 1 ;; esac; }
valid_id() { echo "$1" | grep -qE '^g[0-9]+$'; }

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
grp_reg_locked() (
	lbl_lock_take "$GRP_REG_LOCK" 'groups\.sh' || { echo "группы: роутер занят — повторите через несколько секунд" >&2; exit 1; }
	trap 'lbl_lock_drop "$GRP_REG_LOCK"' EXIT
	trap 'exit 1' INT TERM HUP PIPE
	"$@"
)

migrate_reg() {
	[ -s "$REG" ] || return 0
	awk -F"$TAB" 'NF>0 && NF!=5 && NF!=6{c=1} END{exit c?0:1}' "$REG" || return 0
	grp_reg_locked lbl_commit_out "$REG" awk -F"$TAB" -v OFS="$TAB" 'NF==4{print $1,$2,$3,"0",$4; next} NF>0{print}' "$REG"
}
migrate_reg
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
grp_dev_add_commit() {   # under grp_reg_locked: <ip> <dir> <slot> <val>
	_dip="$1"; _ddir="$2"; _dsl="$3"; _val="$4"
	_gid=$(awk -F"$TAB" -v ip="$_dip" -v d="$_ddir" -v s="$_dsl" '$6==ip && $3==d && $4==s{print $1; exit}' "$REG" 2>/dev/null)
	if [ -z "$_gid" ]; then
		case "$_ddir" in
			vpn)    _dnm="в VPN" ;;
			bypass) _dnm="напрямую" ;;
			*)      _dnm="блок" ;;
		esac
		[ "$_dsl" = 0 ] || _dnm="выход №$_dsl"
		_gid=$(next_id)
		printf '%s\t1\t%s\t%s\t%s\t%s\n' "$_gid" "$_ddir" "$_dsl" "$(san "$_dip · $_dnm")" "$_dip" >> "$REG"
		: > "$(mfile "$_gid")"
	fi
	for _og in $(awk -F"$TAB" -v ip="$_dip" -v keep="$_gid" '$6==ip && $1!=keep{print $1}' "$REG" 2>/dev/null); do
		_omf=$(mfile "$_og"); [ -f "$_omf" ] || continue
		grep -qxF "$_val" "$_omf" 2>/dev/null || continue
		lbl_commit_out "$_omf" lbl_grep -vxF "$_val" "$_omf" 2>/dev/null
		[ -s "$_omf" ] || { grp_del_commit "$_og"; }
	done
	grep -qxF "$_val" "$(mfile "$_gid")" 2>/dev/null || echo "$_val" >> "$(mfile "$_gid")"
}
grp_dev_del_commit() {   # under grp_reg_locked: <ip> <val>
	_hit=0
	for _gid in $(awk -F"$TAB" -v ip="$1" '$6==ip{print $1}' "$REG" 2>/dev/null); do
		_mf=$(mfile "$_gid"); [ -f "$_mf" ] || continue
		grep -qxF "$2" "$_mf" 2>/dev/null || continue
		lbl_commit_out "$_mf" lbl_grep -vxF "$2" "$_mf" 2>/dev/null
		_hit=1
		[ -s "$_mf" ] || { grp_del_commit "$_gid"; }
	done
	[ "$_hit" = 1 ] || { echo "такого правила у устройства нет"; return 1; }
}
grp_dev_purge_commit() {   # under grp_reg_locked: <ip>
	for _gid in $(awk -F"$TAB" -v ip="$1" '$6==ip{print $1}' "$REG" 2>/dev/null); do
		grp_del_commit "$_gid"
	done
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
	if [ -n "${4:-}" ]; then mv "$4" "$(mfile "$_ga_id")" || return 1; else : > "$(mfile "$_ga_id")"; fi
	printf '%s\t1\t%s\t%s\t%s\n' "$_ga_id" "$1" "$2" "$3" >> "$REG" || return 1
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
	mv "$2" "$(mfile "$1")"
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
		_bu_hp=0; [ -f "$GRP_PENDING" ] && _bu_hp=1
		: > "$GRP_PENDING" 2>/dev/null
		if ! lbl_commit_out "$REG" grp_reg_without_ids "$_bu_del"; then
			[ "$_bu_hp" = 1 ] || rm -f "$GRP_PENDING" 2>/dev/null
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
norm_member() {
	_nm=$(printf '%s' "$1" | sed 's|^[a-zA-Z][a-zA-Z0-9+.-]*://||; s|/$||; s|^www\.||')
	if is_cidr "$_nm"; then printf '%s' "$_nm"; return 0; fi
	_nm=$(printf '%s' "$_nm" | sed 's|/.*$||; s|:[0-9]*$||' | tr 'A-Z' 'a-z')
	is_dom "$_nm" && { printf '%s' "$_nm"; return 0; }
	return 1
}

# store_members <файл-членов> < stdin — нормализовать состав группы и записать; ПЕЧАТАЕТ число
# легших записей. Разделители — пробел/запятая/;/перевод строки; дедуп; мусор молча отбрасываем
# (валидный член = домен ИЛИ IP/CIDR).
# ОБЩАЯ для вербов `set-members` и `new` (мастер импорта routing-правил создаёт группу вместе с
# составом одним действием) — иначе появилась бы вторая копия правил нормализации и дедупа.
# `#…` to the end of the line is a comment and is cut BEFORE the split: split by spaces, `# office vpn` gave the members
# `office` and `vpn` (a one-word zone passes is_dom), `# com` took every .com, and a commented-out `# 10.0.0.0/8` came back
# live (tester 25.10.2026). No member has a `#` in it; a URL's `#fragment` goes with the path anyway.
store_members() {
	_sm_f="$1"; _sm_n=0
	: > "$_sm_f.new"
	for _raw in $(tr '\r' '\n' | sed 's/#.*//' | tr ',;\n' '   '); do
		_v=$(norm_member "$_raw") || continue
		grep -qxF "$_v" "$_sm_f.new" 2>/dev/null && continue
		echo "$_v" >> "$_sm_f.new"
		_sm_n=$((_sm_n + 1))
	done
	mv "$_sm_f.new" "$_sm_f"
	echo "$_sm_n"
}

# --- сеты ---------------------------------------------------------------------
# Пересборка наборов живёт в ОБЩЕМ слое set-lib.sh (там же — почему нельзя просто пересобирать
# «с нуля из статики»): у наших наборов ДВА источника, CIDR состава и A-записи от dnsmasq.
# Сорсим ТОЛЬКО под `[ -f ]`: провалившийся `.` в ash — фатальная ошибка спецбилтина, шелл
# выходит НА МЕСТЕ (никакой `|| true` не спасает), а тут это означало бы «нет групп вообще».
if [ -f "$ENODIA_DIR/set-lib.sh" ]; then . "$ENODIA_DIR/set-lib.sh"; fi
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

set_count() {  # число членов ipset; фолбэк для ядра 4.4 (нет «Number of entries») — канон см. ipset_count в lists-lib.sh
	_n=$(ipset list "$1" 2>/dev/null | sed -n 's/^Number of entries:[[:space:]]*//p' | head -1)
	case "$_n" in ''|*[!0-9]*) _n=$(ipset list "$1" 2>/dev/null | grep -cE '^[0-9]') ;; esac
	case "$_n" in ''|*[!0-9]*) _n=0 ;; esac
	printf '%s' "$_n"
}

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
		sh "$ENODIA_DIR/apply-bypass.sh" dev-rebind >/dev/null 2>&1 || true
	fi
	# Сеты удалённых групп: сносим ПОСЛЕ переигрыша правил (сет, на который ссылается правило,
	# ipset destroy не отдаст) — иначе они копились бы в ОЗУ до перезагрузки.
	for _os in $(ipset list -n 2>/dev/null | grep '^grp_dev_'); do
		case " $1 " in *" ${_os#grp_dev_} "*) continue ;; esac
		ipset destroy "$_os" 2>/dev/null || true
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
		|| sh "$ENODIA_DIR/mark-core.sh" >/dev/null 2>&1 || true
	# ACCEPT по grp_out в VPN_EXCLUDE — хозяин цепочки apply-bypass.sh (идемпотентно, он же
	# переигрывает это на boot/repair в apply_all).
	sh "$ENODIA_DIR/apply-bypass.sh" set-dst-ensure "$SET_OUT" >/dev/null 2>&1 || true
}

# --- сборка -------------------------------------------------------------------
# ОДИН проход сборки: dnsmasq-conf + оба сета + правила + прогрев. Идемпотентен, безопасно звать
# сколько угодно раз (heal зовёт на каждом буте). Снаружи его дёргает СЕРИАЛИЗОВАННЫЙ do_apply.
# Рабочие файлы — с ПИДом в имени: раньше они звались фиксированно (/tmp/.grp-pairs и т.п. — legacy-name:
# так это выглядело ТОГДА, переписывать историю нельзя), и
# второй одновременный проход писал в них же ⇒ сеты собирались из полу-данных (ревью 04.08.2026).
# Лок ниже это и так закрывает, но у него есть шим-ветка «лока нет» — там имена остаются защитой.
_apply_pass() {
	[ -z "$1" ] || export CT_SLOT_EDIT=defer
	mkdir -p /tmp/dnsmasq.d 2>/dev/null
	_tp="/tmp/.enodia-grp.$$"
	_cv="$_tp-vpn.cidr"; _co="$_tp-out.cidr"; _pairs="$_tp-pairs"
	: > "$_cv"; : > "$_co"; : > "$_pairs"
	# Доп-выходы (Ф1): члены группы «в VPN», привязанной к слоту N, идут в СВОЙ сет grp_vpn_s<N>
	# (его метит mark-core / врайрит zapret-слот), а не в общий grp_vpn. Свои CIDR-накопители на
	# слот; _any_slot взводится, если хоть одна включённая группа привязана к доп-выходу.
	for _n in 2 3 4 5 6 7; do : > "$_tp-vpn-s$_n.cidr"; : > "$_tp-vpn-s$_n.dom"; done
	_any_slot=0; _dev_ids=""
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
		_f=$(mfile "$_id"); [ -f "$_f" ] || continue
		case "$_slot" in [2-7]) ;; *) _slot=0 ;; esac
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
			if is_cidr "$_m"; then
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
	emit_dnsconf "$_pairs"
	# Провалы заливки КОПИМ, а не глотаем: набор остался старым, и об этом обязан узнать человек.
	_fail=""
	grp_sync "$SET_VPN" "$_cv" "$_pairs" || _fail="$_fail $SET_VPN"
	grp_sync "$SET_OUT" "$_co" "$_pairs" || _fail="$_fail $SET_OUT"
	# Сеты групп устройств — по сету на группу (их адреса не смешиваются ни с общими пулами, ни
	# между устройствами). Домены наполнит dnsmasq, важно, что сет СОЗДАН (зеркало слот-сетов ниже).
	for _gid in $_dev_ids; do grp_sync "$(dev_set "$_gid")" "$_tp-dev-$_gid.cidr" "$_pairs" || _fail="$_fail $(dev_set "$_gid")"; done
	# Слот-сеты: заполняем те, что имеют членов ИЛИ уже существуют (иначе IP, потерянные при
	# отвязке группы от слота, залипли бы в старом сете). Пустой файл = пустой сет (воля юзера).
	_gsn=''
	for _n in 2 3 4 5 6 7; do
		_sf="$_tp-vpn-s$_n.cidr"; _df="$_tp-vpn-s$_n.dom"
		if [ -s "$_sf" ] || [ -s "$_df" ]; then _gsn="$_gsn grp_vpn_s$_n"; fi   # members ⇒ the exit must carry this set (set_slot_need)
		if [ -s "$_sf" ] || [ -s "$_df" ] || ipset list -n 2>/dev/null | grep -qx "grp_vpn_s$_n"; then
			grp_sync "grp_vpn_s$_n" "$_sf" "$_pairs" || _fail="$_fail grp_vpn_s$_n"   # домены наполнит dnsmasq — важно, что сет СОЗДАН (зеркало geo.sh)
		fi
	done
	! command -v set_slot_need >/dev/null 2>&1 || set_slot_need grp $_gsn
	wire_rules
	dev_wire "$_dev_ids"
	# Доп-выходы: есть привязки к слотам → переиграть слоты через ОРКЕСТРАТОР (zapret-слот ставит
	# ACCEPT+NFQUEUE на свои сеты, non-zapret — марку через mark-core). Идемпотентно. Нет привязок
	# → не зовём (панель без доп-выходов работает БАЙТ-В-БАЙТ как раньше).
	[ -n "$1" ] || { [ "$_any_slot" != 1 ] || [ ! -f "$ENODIA_DIR/transport.sh" ] || sh "$ENODIA_DIR/transport.sh" slots-up >/dev/null 2>&1; }
	dns_reload
	# ПРОГРЕВ: пересборка сетов стёрла IP, которые dnsmasq успел туда положить. Без прогрева домен
	# группы поедет НЕ ТУДА, пока клиент не перерезолвит (с DoH/кэшем — может и никогда). nslookup
	# бьёт в свой же dnsmasq → он резолвит и СРАЗУ кладёт адреса в сет по ipset=-правилу.
	# Список доменов берём из СОБРАННОГО conf — он уже дедуплицирован агрегацией (домен, лежащий в
	# трёх группах, прогревался бы трижды).
	sed -n 's|^ipset=/\([^/]*\)/.*|\1|p' "$DNSCONF" 2>/dev/null | while read -r _d; do
		[ -n "$_d" ] || continue
		nslookup "$_d" >/dev/null 2>&1 || true
	done
	rm -f "$_cv" "$_co" "$_pairs" 2>/dev/null
	for _gid in $_dev_ids; do rm -f "$_tp-dev-$_gid.cidr" 2>/dev/null; done
	for _n in 2 3 4 5 6 7; do rm -f "$_tp-vpn-s$_n.cidr" "$_tp-vpn-s$_n.dom" 2>/dev/null; done
	# NSS/ECM-offload держит УЖЕ установленные соединения на старом маршруте до таймаута —
	# без сброса conntrack изменение группы «не применяется», пока сайт не отвиснет сам.
	[ -n "$1" ] || ct_flush
	# Провал ЗАЛИВКИ набора (нет памяти, набор занят) — не «успех с нулём адресов»: набор остался
	# СТАРЫМ, и молчать об этом значит показать человеку «применено» там, где ничего не менялось.
	if [ "$_fail" != "" ]; then
		printf 'группы применены ЧАСТИЧНО: не удалось залить наборы:%s (маршрут для них остался прежним)\n' "$_fail"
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
	_rebind="$1"
	if [ -n "$_rebind" ]; then
		ls_lock_take "$GRP_LOCK" "$GRP_DIRTY.rebind" 1 || return $?
	elif ! ls_lock_take "$GRP_LOCK" "$GRP_DIRTY" 1; then
		echo 'группы: сборка уже идёт — учту свежий состав в ней'
		return 0
	fi
	trap 'ls_lock_drop "$GRP_LOCK"' EXIT
	trap 'exit 1' INT TERM HUP PIPE
	_sum=''; _rc=0
	while :; do
		[ ! -f "$GRP_DIRTY" ] || _rebind=''
		rm -f "$GRP_DIRTY" "$GRP_DIRTY.rebind" 2>/dev/null
		_sum=$(_apply_pass "$_rebind"); _rc=$?
		if [ "$_rc" = 0 ] && [ ! -f "$GRP_DIRTY" ] && [ ! -f "$GRP_DIRTY.rebind" ]; then
			rm -f "$GRP_PENDING" 2>/dev/null
		fi
		ls_replay_again "$GRP_LOCK" "$GRP_DIRTY" || break
		_rebind=1
	done
	trap - EXIT INT TERM HUP PIPE
	[ -z "$_sum" ] || echo "$_sum"
	return $_rc
}
# Перечитать dnsmasq — ЧЕРЕЗ АГРЕГАТОР (dns-merge.sh): он склеивает ipset=-строки одного домена
# из РАЗНЫХ подсистем (гео, пул десинка, одиночные правила) и только потом рестартит демона.
# Без него наша строка проиграла бы чужому файлу, который читается раньше по алфавиту, — правило
# было бы видно в панели и мертво. Агрегатора нет/упал → старый путь байт-в-байт: рестарт (не
# SIGHUP — ipset=-строки по HUP не перечитываются, та же грабля, что с address=).
dns_reload() { sh "$ENODIA_DIR/dns-merge.sh" reload 2>/dev/null \
	|| /etc/init.d/dnsmasq restart >/dev/null 2>&1 || killall -HUP dnsmasq 2>/dev/null; }

# --- JSON для панели ----------------------------------------------------------
# Члены отдаём вместе со списком: группы пользовательские (десятки строк), второй round-trip
# ради них не нужен, а редактор в панели открывается мгновенно.
emit_json() {
	printf '{"groups":['
	_first=1
	_old_ifs="$IFS"; IFS="$TAB"
	while read -r _id _en _dir _slot _name _src; do
		[ -n "$_id" ] || continue
		[ "$_first" -eq 1 ] || printf ','
		_first=0
		case "$_slot" in [2-7]) ;; *) _slot=0 ;; esac
		_f=$(mfile "$_id"); _nd=0; _nc=0
		IFS="$_old_ifs"
		if [ -f "$_f" ]; then
			_nc=$(grep -cE '^[0-9]{1,3}(\.[0-9]{1,3}){3}(/[0-9]{1,2})?$' "$_f" 2>/dev/null)
			case "$_nc" in ''|*[!0-9]*) _nc=0 ;; esac
			# Доменов = строк − адресов: состав — только домены и адреса (его пишет `store_members`). Своя регулярка «домен» здесь
			# была второй копией политики `is_dom` и отстала от неё: зона одним словом (`ru`) и punycode-зона (.рф) считались
			# нулём — группа из одного .рф-домена показывала «0 доменов».
			_nl=$(grep -c . "$_f" 2>/dev/null)
			case "$_nl" in ''|*[!0-9]*) _nl=0 ;; esac
			_nd=$((_nl - _nc)); [ "$_nd" -ge 0 ] || _nd=0
		fi
		# src отдаём и панели: группу устройства она показывает НЕ в общем списке групп, а на
		# экране самого устройства (иначе у человека с тремя устройствами карточка групп
		# превратилась бы в список служебных пачек, которые он не заводил руками).
		printf '{"id":"%s","enabled":%s,"dir":"%s","slot":%s,"src":"%s","name":"%s","domains":%s,"cidrs":%s,"members":[' \
			"$_id" "$([ "$_en" = 1 ] && echo true || echo false)" "$_dir" "$_slot" "$_src" "$_name" "$_nd" "$_nc"
		_mf=1
		if [ -f "$_f" ]; then
			while read -r _m; do
				[ -n "$_m" ] || continue
				_m=$(printf '%s' "$_m" | tr -d '"\\')
				[ "$_mf" -eq 1 ] || printf ','
				_mf=0
				printf '"%s"' "$_m"
			done < "$_f"
		fi
		printf ']}'
		IFS="$TAB"
	done < "$REG"
	IFS="$_old_ifs"
	printf '],"set_vpn":%s,"set_out":%s}\n' "$(set_count "$SET_VPN")" "$(set_count "$SET_OUT")"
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
		is_slot "$_slot" || { echo "слот: 0|2..7"; exit 1; }
		[ -n "$_name" ] || { echo "нужно имя группы"; exit 1; }
		_id=$(grp_reg_locked grp_add_commit vpn "$_slot" "$_name") || exit 1
		# Сообщение собираем ДО do_apply: у busybox sh нет `local`, а do_apply гоняет
		# `while read … _id _slot _name` до EOF (обнуляет их) и `for _n in 2 3 4 5 6 7` — после него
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

	slot)  # slot <id> <0|2..7> — привязать группу к доп-выходу (0 = основной; только для «в VPN»)
		valid_id "$2" || { echo "битый id"; exit 1; }
		is_slot "$3" || { echo "слот: 0|2..7"; exit 1; }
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
		_added=$(store_members "$_tm")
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
		is_slot "$_slot" || { echo "слот: 0|2..7"; exit 1; }
		[ "$_dir" = vpn ] || _slot=0    # доп-выход применим только к «в VPN» (зеркало верба dir)
		[ -n "$_name" ] || { echo "нужно имя группы"; exit 1; }
		# СОСТАВ — ДО СТРОКИ РЕЕСТРА: `new` обещает группу ВМЕСТЕ с составом, и ноль легших записей (всё отбросила проверка
		# is_dom/is_cidr, она строже панельной) — это отказ, а не пустая включённая группа. Прежде строка вставала первой,
		# и панель честно писала «группа не создана», а в «Группах правил» появлялась пустая группа с этим именем.
		# Состав пишем во ВРЕМЕННЫЙ файл, а номер берём прямо перед строкой реестра под grp_reg_locked.
		_tm="$G/.new.$$"
		_added=$(store_members "$_tm")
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
		if [ "$_bu_rem" -gt 0 ] || [ -f "$GRP_PENDING" ]; then
			_bu_aout=$(do_apply); _bu_arc=$?
			if [ "$_bu_arc" -ne 0 ]; then
				[ -n "$_bu_aout" ] || _bu_aout="группы: реестр обновлён, но применить правила не удалось"
				printf '%s\n' "$_bu_aout"
				exit "$_bu_arc"
			fi
		fi
		printf '%s\n' "$_bu_out"
		exit 0
		;;

	# --- ПРАВИЛА КОНКРЕТНОГО УСТРОЙСТВА (группы с непустым src) -----------------------------
	# Наружу (панель, CGI, человек) фича выглядит ПОШТУЧНО: «этот домен у этого устройства — в
	# выход №3». Группами это только ХРАНИТСЯ: под каждое сочетание (устройство, направление,
	# выход) заводится по группе, имя служебное. Заставлять человека сперва «создать группу», а
	# потом «привязать её к устройству» значило бы показать ему нашу внутреннюю кухню — для
	# устройства осмысленно ровно одно: список адресов и куда они идут.
	dev-add)   # dev-add <IP> <vpn|bypass|block> <0|2..7> <домен|CIDR>
		is_ip4 "$2" || { echo "нужен IPv4 устройства"; exit 1; }
		case "$3" in vpn|bypass|block) ;; *) echo "направление: vpn|bypass|block"; exit 1 ;; esac
		is_slot "$4" || { echo "выход: 0|2..7"; exit 1; }
		_dip="$2"; _ddir="$3"; _dsl="$4"; [ "$_ddir" = vpn ] || _dsl=0
		_val=$(norm_member "$5") || { echo "нужен домен или IP/CIDR"; exit 1; }
		if [ "$_dsl" != 0 ] && [ -f "$ENODIA_DIR/slots.sh" ] &&
		   sh "$ENODIA_DIR/slots.sh" list 2>/dev/null | awk -F"$TAB" -v i="$_dsl" '$1==i && $3=="zapret"{f=1} END{exit !f}'; then
			echo "выход №$_dsl — десинк (zapret): он работает по адресам назначения, направить в него правило устройства нельзя"; exit 1
		fi
		grp_reg_locked grp_dev_add_commit "$_dip" "$_ddir" "$_dsl" "$_val" || exit 1
		_msg="правило устройства $_dip: $_val"
		do_apply >/dev/null
		echo "$_msg"
		;;

	dev-del)   # dev-del <IP> <домен|CIDR> — снять правило (опустевшая группа удаляется целиком)
		is_ip4 "$2" || { echo "нужен IPv4 устройства"; exit 1; }
		_val=$(norm_member "$3") || { echo "нужен домен или IP/CIDR"; exit 1; }
		grp_reg_locked grp_dev_del_commit "$2" "$_val" || exit 1
		do_apply >/dev/null
		echo "правило снято"
		;;

	dev-list)  # dev-list [IP] — TSV «ip⇥значение⇥dir⇥slot» для панели (человеческий текст парсить нельзя)
		_want="$2"
		_old_ifs="$IFS"; IFS="$TAB"
		while read -r _id _en _dir _slot _name _src; do
			[ -n "$_src" ] || continue
			[ -z "$_want" ] || [ "$_src" = "$_want" ] || continue
			_f=$(mfile "$_id"); [ -f "$_f" ] || continue
			IFS="$_old_ifs"
			while read -r _m; do
				[ -n "$_m" ] || continue
				printf '%s\t%s\t%s\t%s\n' "$_src" "$_m" "$_dir" "$_slot"
			done < "$_f"
			IFS="$TAB"
		done < "$REG"
		IFS="$_old_ifs"
		;;

	dev-rules) # машинный TSV для apply-bypass.sh: src⇥сет⇥dir⇥slot (по строке на ВКЛЮЧЁННУЮ группу).
		# Слот отдаём СЫРЫМ: гейт «выход выключен / выход — zapret» держит apply-bypass одним
		# местом (он же владелец правила), а панель показывает выбор человека как есть.
		awk -F"$TAB" -v OFS="$TAB" 'NF>=6 && $6!="" && $2==1 {print $6, "grp_dev_" $1, $3, $4}' "$REG" 2>/dev/null
		;;

	dev-purge) # dev-purge <IP> — снять ВСЕ правила устройства разом
		is_ip4 "$2" || { echo "нужен IPv4 устройства"; exit 1; }
		grp_reg_locked grp_dev_purge_commit "$2" || exit 1
		do_apply >/dev/null
		echo "правила устройства сняты"
		;;

	apply|reapply) do_apply ;;
	rebind) do_apply 1 ;;

	*)
		echo "groups.sh — именованные группы правил «в VPN / мимо VPN»"
		echo "  list | add <vpn|bypass> <имя> | del <id> | rename <id> <имя>"
		echo "  dir <id> <vpn|bypass> | slot <id> <0|2..7> | toggle <id> <0|1> | set-members <id> < stdin | apply"
		echo "  new <vpn|bypass> <slot> <имя> < stdin  (создать группу с составом; печатает «id<TAB>членов»)"
		echo "  правила устройства: dev-add <IP> <vpn|bypass|block> <0|2..7> <домен|CIDR> | dev-del <IP> <значение>"
		echo "                      dev-list [IP] | dev-rules | dev-purge <IP>"
		exit 1
		;;
esac
