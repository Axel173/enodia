#!/bin/sh
# Helpers for subscription registry, provider metadata, and client identity.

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
if [ -f "$ENODIA_DIR/http-fetch-lib.sh" ]; then . "$ENODIA_DIR/http-fetch-lib.sh"; fi

SUBS_TAB=$(printf '\t')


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
