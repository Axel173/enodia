#!/bin/sh
# cfg-names.sh — НАСТОЯЩИЕ ИМЕНА КОНФИГОВ («Frankfurt 🇩🇪 vps» вместо файла Frankfurt-DE-vps).
#
# ЗАЧЕМ (жалоба 03.10.2026). Имя ФАЙЛА конфига роутер держит латиницей ([A-Za-z0-9_.-]: его режут глобы, скрипты, cron, имена
# выходов), и панель транслитерирует то, что человек назвал (cfgSlug): кириллица — транслитом, флаг — кодом страны, прочие
# эмодзи — в дефис. А серверы из VLESS-подписок с самого начала показываются как названы, с эмодзи и флагами: их ремарка
# лежит рядом (`.sub-names`). Конфиг, добавленный руками (vpn://, файл, ссылка) или переименованный, такого не имел — флаг и
# эмодзи терялись. Теперь у него то же самое: файл — латиницей, показ — как назвал человек.
#
# ГДЕ ЖИВЁТ: `$ENODIA_STATE/.cfg-names` — TSV `вид/файл⇥имя` (вид — awg|xray|hy2|trusttunnel: у разных протоколов файл может совпасть по
# имени), единственная истина; переживает ребут и обновление, входит в бэкап. Пишут CGI загрузки, переименования и удаления
# конфига; читает `cgi-bin/list` (поле `cfgnames`, ОДИН запуск на весь список) и `cgi-bin/status` (имя активного в шапке).
# Серверы подписок сюда не пишутся — их показ у `.sub-names` (идентичность файлов подписки — там, subs-update.sh).
# Механика (лок, очистка, разбор, атомарная запись) — общая с dev-names.sh, у одного владельца: label-lib.sh.
#
# Команды:
#   cfg-names.sh set <вид> <файл> <имя>  — задать (пустое имя или совпавшее с именем файла = снять)
#   cfg-names.sh del <вид> <файл>        — снять
#   cfg-names.sh mv  <вид> <старый> <новый> [имя] — переименование файла: показ едет с ним (имя дано — задать новое)
#   cfg-names.sh get <вид> <файл>        — имя или пусто
#   cfg-names.sh display <kind> <file>   — explicit name, subscription remark, or filename
#   cfg-names.sh list                    — все: `вид/файл⇥имя`
#   cfg-names.sh json                    — то же картой JSON {"вид/файл":"имя"} (кавычки и косая вычищены разбором)
#   cfg-names.sh merge <файл>            — влить имена из файла (импорт бэкапа): у своего ключа побеждает файл, прочие остаются
#   cfg-names.sh import <файл> <корень>  — импорт бэкапа: merge + снять локальный показ у конфигов, привезённых архивом без имени
ENODIA_DIR=${ENODIA_DIR:-/data/usr/app/enodia}
ENODIA_STATE=${ENODIA_STATE:-/data/usr/app/enodia-state}
STORE="$ENODIA_STATE/.cfg-names"
# Потолок — БАЙТАМИ и ОТКАЗОМ, как у меток устройств (обрезка `cut -c` режет байты и рвёт UTF-8). Эмодзи — 4 байта: 240 байт —
# это 60 букв даже из одних эмодзи — ровно столько панель и отправляет (dispCap режет показ по буквам ещё до отправки).
NAME_MAX=240
KEY_RE='^(awg|xray|hy2|trusttunnel)/[A-Za-z0-9_.-]+$'
if [ -f "$ENODIA_DIR/daemon-lib.sh" ]; then . "$ENODIA_DIR/daemon-lib.sh"; fi
command -v pid_runs >/dev/null 2>&1 || pid_runs() { [ -n "$1" ] && [ -r "/proc/$1/cmdline" ] && tr '\000' ' ' 2>/dev/null < "/proc/$1/cmdline" | grep -qE "$2"; }
if [ -f "$ENODIA_DIR/label-lib.sh" ]; then . "$ENODIA_DIR/label-lib.sh"; else
    echo "[cfg-names] нет $ENODIA_DIR/label-lib.sh — обновите установку" >&2; exit 1
fi
LOCK=$LBL_CFG_NAMES_LOCK

key_ok() { printf '%s' "$1" | grep -qE "$KEY_RE"; }
cmd_list() { lbl_list "$STORE" "$KEY_RE"; }
cmd_get() { key_ok "$1/$2" || return 1; cmd_list | awk -F"$LBL_TAB" -v k="$1/$2" '$1==k { print $2; exit }'; }
cmd_display() {
    _cd_name=$(cmd_get "$1" "$2") || return 1
    [ -n "$_cd_name" ] || _cd_name=$(awk -F"$LBL_TAB" -v k="$2" '$1==k && $2!="" { print $2; exit }' "$ENODIA_STATE/.sub-names" 2>/dev/null)
    printf '%s\n' "${_cd_name:-$2}"
}

# Записать «вид/файл → имя» под локом. Имя, совпавшее с именем файла, — не своё имя: строку снимаем (показ и так тот же).
put() {   # $1 = вид/файл, $2 = имя (пусто = снять)
    lbl_lock_take "$LOCK" "$LBL_CFG_NAMES_HOLDERS" || { echo "[cfg-names] имена сейчас правит другая операция — повторите"; return 1; }
    _cur=$(cmd_list | awk -F"$LBL_TAB" -v k="$1" '($1 "") == (k "") { print $2; exit }')
    if [ "$_cur" = "$2" ] && { [ -n "$2" ] || ! awk -F"$LBL_TAB" -v k="$1" '($1 "") == (k "") { f=1; exit } END { exit !f }' "$STORE" 2>/dev/null; }; then
        lbl_lock_drop "$LOCK"
        return 0
    fi
    lbl_write "$STORE" "$1" "$2" "$KEY_RE"; _pr=$?
    lbl_lock_drop "$LOCK"
    [ "$_pr" = 0 ] || { echo "[cfg-names] не удалось записать имя (место на разделе?)"; return 1; }
    return 0
}
san_checked() {   # $1 = файл, $2 = имя → очищенное имя в $SN; 1 — отказ (сказано словами)
    SN=$(lbl_san "$2")
    # Имя из одних запрещённых знаков («"», «\») — НЕ «снять»: человек что-то написал и ждёт показ (так же у меток устройств,
    # dev-names.sh). Снимает только пустое поле (или одни пробелы).
    if [ -z "$SN" ] && [ -n "$(printf '%s' "$2" | tr -d ' \t\r\n')" ]; then
        echo "[cfg-names] в имени нет ни одного допустимого знака — кавычки и обратная косая не сохраняются"; return 1
    fi
    [ "$SN" = "$1" ] && SN=""
    if [ "$(printf '%s' "$SN" | wc -c)" -gt "$NAME_MAX" ]; then
        echo "[cfg-names] имя слишком длинное — сократите"; return 1
    fi
    return 0
}

cmd_set() {
    key_ok "$1/$2" || { echo "[cfg-names] не тот вид или имя файла: $1/$2"; return 1; }
    san_checked "$2" "$3" || return 1
    put "$1/$2" "$SN" || return 1
    # ЧТО СОХРАНЕНО — последней строкой: очистка могла убрать знаки, и ответ панели обязан назвать то, что роутер записал, а не набранное.
    if [ -n "$SN" ]; then echo "[cfg-names] имя «$SN»"; else echo "[cfg-names] своё имя снято"; fi
}

# Переименование файла: строка старого снимается, у нового — данное имя или прежний показ (файл переименовали, а назвали его
# по-прежнему). Всё — одной записью под одним локом: прочитать «прежний» и записать два ключа без окна для чужой правки.
cmd_mv() {
    key_ok "$1/$2" && key_ok "$1/$3" || { echo "[cfg-names] не тот вид или имя файла: $1/$2 → $1/$3"; return 1; }
    lbl_lock_take "$LOCK" "$LBL_CFG_NAMES_HOLDERS" || { echo "[cfg-names] имена сейчас правит другая операция — повторите"; return 1; }
    if [ "$#" -ge 4 ]; then _mvn="$4"; else _mvn=$(cmd_list | awk -F"$LBL_TAB" -v k="$1/$2" '$1==k { print $2; exit }'); fi
    # Файл уже переименован (зовут ПОСЛЕ mv): строку старого ключа снимаем В ЛЮБОМ случае — иначе её получил бы следующий файл с тем же
    # именем. Отказ очистки — ЕГО словами последней строкой (CGI берёт последнюю; ревью с.96, круг 2: причину закрывало «не удалось»).
    if san_checked "$3" "$_mvn"; then
        lbl_write "$STORE" "$1/$2" "" "$KEY_RE" && lbl_write "$STORE" "$1/$3" "$SN" "$KEY_RE"; _mr=$?
    else
        lbl_write "$STORE" "$1/$2" "" "$KEY_RE"; lbl_lock_drop "$LOCK"; return 1
    fi
    lbl_lock_drop "$LOCK"
    [ "$_mr" = 0 ] || { echo "[cfg-names] не удалось записать имя"; return 1; }
    return 0
}

cmd_json() {
    cmd_list | awk -F"$LBL_TAB" '{ printf "%s\"%s\":\"%s\"", (c++ ? "," : ""), $1, $2 }'
}

# Импорт бэкапа (cgi-bin/backup): $1 — файл имён архива (может не быть), $2 — корень архива. Архивное имя побеждает у своего ключа;
# у конфига, который архив ПРИВЁЗ (его файл заменён архивным), а строки имени в архиве нет, локальный показ СНИМАЕМ — он про прежний
# сервер с тем же файлом (ревью с.96, круг 2: слияние оставляло «🇩🇪 Германия» на заменённом из архива vless). Прочие — как были.
cmd_import() {
    _ik=$(lbl_cfg_keys "$2")
    lbl_lock_take "$LOCK" "$LBL_CFG_NAMES_HOLDERS" || { echo "[cfg-names] имена сейчас правит другая операция — повторите"; return 1; }
    # Архивные имена — ТОЛЬКО у конфигов, которые архив привёз: застрявшая в архиве строка (сбой снятия) иначе легла бы на ЧУЖОЙ
    # локальный конфиг с тем же файлом — класс находки 1 ревью с.95 (ревью с.96, круг 3). Алгоритм — у label-lib (тот же у road.sh).
    lbl_import "$STORE" "$1" "$_ik" "$KEY_RE"; _imr=$?
    lbl_lock_drop "$LOCK"
    [ "$_imr" = 0 ] || { echo "[cfg-names] не удалось записать имена (место на разделе?)"; return 1; }
    return 0
}

cmd_merge() {
    [ -f "$1" ] || { echo "[cfg-names] нет файла $1"; return 1; }
    lbl_lock_take "$LOCK" "$LBL_CFG_NAMES_HOLDERS" || { echo "[cfg-names] имена сейчас правит другая операция — повторите"; return 1; }
    lbl_merge "$STORE" "$1" "$KEY_RE"; _mgr=$?
    lbl_lock_drop "$LOCK"
    [ "$_mgr" = 0 ] || { echo "[cfg-names] не удалось записать имена (место на разделе?)"; return 1; }
    return 0
}

# Config deletion is one commit: the unlink. Road and registry locks are
# already held by their owners, in order, before subscription admission.
delete_wire_take() {
	[ -n "$1" ] || return 0
	case "$1" in *[!0-9]*) return 1 ;; esac
	[ -n "${ENODIA_DELETE_WIRE_LOCK:-}" ] && lbl_lock_take "$ENODIA_DELETE_WIRE_LOCK" 'road\.sh' "$1" ||
		{ echo '[road] правила дорог сейчас пересобирает другая операция — повторите'; return 1; }
}
delete_saved_cfg() (   # kind, file, expected digest, wire lock pid, manual|prune
	_da_kind=$1; _da_name=$2; _da_expected=$3
	lbl_cfg_key "$_da_kind/$_da_name" || exit 1
	fam_set "$_da_kind"
	_da_cfg="$FAM_DIR/$_da_name.$FAM_EXT"
	[ -f "$_da_cfg" ] || { echo "нет конфига $_da_name"; exit 1; }
	lbl_cfg_matches "$_da_cfg" "$_da_expected" ||
		{ echo 'Конфиг изменился или его версия неизвестна. Обновите список серверов.'; exit 1; }
	_da_active=$(cat "$FAM_ACT" 2>/dev/null | tr -d ' \r\n"\\')
	_da_reserve=""
	_da_at=$(cat "$ENODIA_STATE/.transport" 2>/dev/null | tr -d ' \r\n')
	if [ "$_da_name" = "$_da_active" ]; then
		[ "$5" != prune ] || exit 2
		if [ "$_da_kind" = awg ]; then
			if [ "${_da_at:-awg}" = awg ] && [ ! -f "$ENODIA_STATE/.vpn-off" ]; then
				echo "нельзя удалить активный конфиг ($_da_name) — сначала переключитесь на другой"; exit 2
			fi
			# Phase two stops the selected reserve. Other live keys still hold the file.
			_da_reserve=stop-selected-reserve
		elif [ "$_da_kind" = "$_da_at" ]; then
			case "$_da_kind" in
				xray) echo 'это активный конфиг при включённом Xray — сначала переключитесь на другой транспорт' ;;
				trusttunnel) echo 'Сначала переключите транспорт с TrustTunnel.' ;;
				hy2) echo 'это активный конфиг при включённой Hysteria2 — сначала переключитесь на другой транспорт' ;;
			esac
			exit 2
		fi
	fi
	if [ "$_da_kind" = awg ]; then
		if [ "$_da_name" != "$_da_active" ] && [ "$_da_name" = "$(cat "$ENODIA_STATE/.failover-home" 2>/dev/null | tr -d ' \r\n')" ]; then
			echo "«$_da_name» — «дом» резерва: сторож вернётся на него; сперва выберите основным другой сервер"; exit 2
		fi
		if [ -f "$ENODIA_DIR/road.sh" ]; then
			_da_road=$(sh "$ENODIA_DIR/road.sh" serves awg "$_da_name" 2>/dev/null | tr -cd '0-9')
			[ -z "$_da_road" ] || { echo "конфиг $_da_name служит дорогой (выход №$_da_road) — сначала переключите дорогу его пассажиров на «напрямую»"; exit 2; }
		fi
		_da_rc=1
		if [ -f "$ENODIA_DIR/slots.sh" ]; then
			_da_holder=$(sh "$ENODIA_DIR/slots.sh" key-holder "$_da_name" main enabled "$_da_reserve" 2>/dev/null); _da_rc=$?
		fi
		case "$_da_rc" in
			0) echo "$_da_holder"; exit 2 ;;
			1) : ;;
			*) echo 'Не удалось проверить ключ работающего AmneziaWG — повторите удаление.'; exit 1 ;;
		esac
	fi
	# Preserve disabled bindings for subscription removals and the non-AWG manual actions.
	if [ "$5" = prune ] || [ "$_da_kind" != awg ]; then
		_da_holder=$(held_by "$_da_kind" "$_da_name") ||
			{ echo 'Не удалось проверить выходы — повторите удаление.'; exit 1; }
		[ -z "$_da_holder" ] || { echo "конфиг $_da_name держит выход №${_da_holder%%,*} — сначала удалите выход или смените его сервер"; exit 2; }
	fi
	_da_names="$ENODIA_STATE/.cfg-names"; _da_favs="$ENODIA_STATE/.server-favs"
	_da_names_stage="$_da_names.$$.delete.new"
	_da_favs_stage="$_da_favs.$$.delete.new"
	_da_sub_stage="$ENODIA_STATE/.sub-names.$$.delete.new"
	_da_names_locked=0; _da_favs_locked=0
	delete_saved_cleanup() {
		rm -f "$_da_names_stage" "$_da_favs_stage" "$_da_sub_stage"
		[ "$_da_favs_locked" = 0 ] || lbl_lock_drop "$LBL_FAV_LOCK"
		[ "$_da_names_locked" = 0 ] || lbl_lock_drop "$LBL_CFG_NAMES_LOCK"
	}
	trap 'delete_saved_cleanup' EXIT
	trap 'exit 1' HUP INT TERM PIPE
	lbl_lock_take "$LBL_CFG_NAMES_LOCK" "$LBL_CFG_NAMES_HOLDERS" ||
		{ echo 'Имена серверов сейчас меняются — повторите удаление.'; exit 1; }
	_da_names_locked=1
	lbl_lock_take "$LBL_FAV_LOCK" "$LBL_FAV_HOLDERS" ||
		{ echo 'Избранное сейчас меняется — повторите удаление.'; exit 1; }
	_da_favs_locked=1
	lbl_stage_drop "$_da_names" "$_da_kind/$_da_name" "$_da_names_stage" &&
		lbl_stage_drop "$_da_favs" "$_da_kind/$_da_name" "$_da_favs_stage" ||
		{ echo 'Не удалось подготовить обновление имён и избранного.'; exit 1; }
	if ! name_elsewhere "$_da_name"; then
		lbl_stage_drop "$ENODIA_STATE/.sub-names" "$_da_name" "$_da_sub_stage" ||
			{ echo 'Не удалось подготовить удаление имени сервера подписки.'; exit 1; }
	fi
	delete_wire_take "${4:-}" || exit 1
	lbl_cfg_matches "$_da_cfg" "$_da_expected" ||
		{ echo 'Конфиг изменился или его версия неизвестна. Обновите список серверов.'; exit 1; }

	_da_rel=${_da_cfg#"$ENODIA_STATE/"}
	if [ "$_da_name" = "$_da_active" ]; then
		if [ "$_da_kind" = awg ]; then
			sh "$ENODIA_DIR/switch-vpn.sh" clear-selection "$_da_name" "$_da_rel" >/dev/null
		else
			sh "$ENODIA_DIR/transport.sh" select-edit "$_da_rel" - "${FAM_ACT##*/}" -
		fi
	else
		sh "$ENODIA_DIR/transport.sh" select-edit "$_da_rel" -
	fi || { echo "не удалось удалить $_da_name"; exit 1; }
	_da_warn=0
	if [ -f "$ENODIA_DIR/server-checks-lib.sh" ]; then
		( . "$ENODIA_DIR/server-checks-lib.sh"; sc_drop "$_da_kind" "$_da_cfg" ) >/dev/null 2>&1
	fi
	lbl_publish_drop "$ENODIA_STATE/.sub-names" "$_da_sub_stage" || _da_warn=1
	lbl_publish_drop "$_da_names" "$_da_names_stage" || _da_warn=1
	lbl_publish_drop "$_da_favs" "$_da_favs_stage" || _da_warn=1
	if [ "$_da_kind" = awg ] && [ -f "$ENODIA_DIR/warp.sh" ]; then
		sh "$ENODIA_DIR/warp.sh" prune give >/dev/null 2>&1 || _da_warn=1
	fi
	[ "$_da_warn" = 0 ] || echo 'Конфиг удалён. Не удалось полностью обновить список серверов.'
	exit 0
)


case "$1" in
    delete-config|prune-sub)
        if [ "$1" = delete-config ]; then
            cfg_row_edit_lock "$$" || { echo 'Идёт обновление подписок — повторите удаление.'; exit 1; }
            _cn_mode=manual
        else
            cfg_row_lock "$$" || exit 1
            _cn_mode=prune
        fi
        trap 'cfg_row_unlock "$$"' EXIT
        trap 'exit 1' HUP INT TERM PIPE
        delete_saved_cfg "$2" "$3" "$4" "${5:-}" "$_cn_mode" ;;
    set)  cmd_set "$2" "$3" "$4" ;;
    merge) cmd_merge "$2" ;;
    import) cmd_import "$2" "$3" ;;
    del)  key_ok "$2/$3" || exit 1; put "$2/$3" "" ;;
    mv)   shift; cmd_mv "$@" ;;
    get)  cmd_get "$2" "$3" ;;
    display) cmd_display "$2" "$3" ;;
    list) cmd_list; exit 0 ;;
    json) cmd_json; exit 0 ;;
    *) echo "usage: $0 set <вид> <файл> <имя> | del <вид> <файл> | mv <вид> <старый> <новый> [имя] | get <вид> <файл> | display <вид> <файл> | list | json | merge <файл> | import <файл> <корень архива>"; exit 2 ;;
esac
