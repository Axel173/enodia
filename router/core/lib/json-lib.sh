#!/bin/sh
# json-lib.sh — ЕДИНСТВЕННЫЙ перевод «вывод скрипта → строка внутри JSON» на весь проект.
# СОРСИТСЯ (не исполняется): потребители — CGI панели (action/data/2fa), web-ui.sh, packages.sh и gh-update.sh (журналы для панели).
#
# ЗАЧЕМ ОТДЕЛЬНЫЙ ФАЙЛ. Конвейер «обрезать и заэкранировать» переписывали в каждом месте, где
# сообщение роутера уезжает в панель, и копии РАЗОШЛИСЬ: батч 12 свёл шесть копий внутри
# cgi-bin/action в jesc(), но ровно тот же конвейер жил ещё в четырёх ветках cgi-bin/data, трёх
# ветках cgi-bin/2fa и в web-ui.sh — и там он остался в прежнем, дефектном виде (где-то кавычки
# ВЫРЕЗАЛИСЬ вместо экранирования, где-то обрезка шла ПОСЛЕ экранирования, нигде не снимался
# сырой TAB). Общего файла у этих четверых нет: action/data сорсят store-lib, 2fa — totp.sh,
# web-ui — nf-i18n. Поэтому дом у примитива свой.
#
# ТРИ ЛОВУШКИ, ради которых функция вообще существует (все замерены на железе):
#  - `cut -c` у busybox режет БАЙТАМИ (`printf 'абв' | cut -c1-3` → D0 B0 D0): обрыв приходится
#    на середину кириллической буквы, и хвост сообщения приезжает в панель «ромбиком». Недобитую
#    последовательность снимаем — и ТОЛЬКО её (целый символ на конце не трогаем, иначе каждое
#    короткое сообщение теряло бы последнюю букву);
#  - режем ДО экранирования: после него на границе мог остаться нечётный `\` от пары `\\`, а это
#    уже не «кривой хвост», а сломанный JSON — падает разбор ВСЕГО ответа, не одного поля;
#  - сырой TAB внутри JSON-строки невалиден, а TSV в проекте печатает половина скриптов.
#
# ШИМ У ПОТРЕБИТЕЛЕЙ ОБЯЗАТЕЛЕН: файл может не доехать на старую установку. Сорсить только
# `if [ -f "$lib" ]; then . "$lib"; fi` — провалившийся `.` в busybox ash фатален для шелла.

# Parse the whole document as one object. Parsing a bare root can stop after
# the first value, so wrap it and require exactly one serialized member.
json_object_value() {
	_jo_in=${1#"${1%%[![:space:]]*}"}
	_jo_in=${_jo_in%"${_jo_in##*[![:space:]]}"}
	case "$_jo_in" in '{'*'}') ;; *) return 1 ;; esac
	_jo_out=$(printf '[%s]\n' "$_jo_in" | jsonfilter -e '@[*]' 2>/dev/null) || return 1
	case "$_jo_out" in
		*'
'*) return 1 ;;
		'{'*'}') ;;
		*) return 1 ;;
	esac
	# JSON-C can render non-finite numbers. Quoted labels may contain the same words.
	case "$_jo_out" in *NaN*|*Infinity*)
		_jo_tokens=$(printf '%s\n' "$_jo_out" | sed -E 's/"([^"\\]|\\.)*"//g') || return 1
		case "$_jo_tokens" in *NaN*|*Infinity*) return 1 ;; esac ;;
	esac
	printf '%s\n' "$_jo_out" | jtrim
}

# jtrim — strip any invalid UTF-8 byte sequence (truncated tails from byte `cut -c` as well as
# stray/non-UTF-8 bytes in the middle of raw procfs/USB paths) so strict RFC 8259 parsers never fail.
# Pure-ASCII lines skip the per-byte loop: busybox awk string append is quadratic on long journals.
# Checking [^\001-\177] avoids high-byte bracket bounds (signed-char portable) and sends NUL to the
# slow path on gawk, keeping byte-exact parity with the loop; ord[] is built lazily on first slow line.
jtrim() {
	LC_ALL=C awk '
		!/[^\001-\177]/ { print; next }
		{
			if (!ord_ok) { for (i = 1; i < 256; i++) ord[sprintf("%c", i)] = i; ord_ok = 1 }
			out = ""; n = length($0); i = 1
			while (i <= n) {
				c = substr($0, i, 1); b = ord[c]
				if (b > 0 && b < 128) { out = out c; i++ }
				else if (b >= 194 && b <= 223 && i + 1 <= n) {
					b2 = ord[substr($0, i + 1, 1)]
					if (b2 >= 128 && b2 <= 191) { out = out substr($0, i, 2); i += 2 } else i++
				} else if (b >= 224 && b <= 239 && i + 2 <= n) {
					b2 = ord[substr($0, i + 1, 1)]; b3 = ord[substr($0, i + 2, 1)]
					if (b2 >= 128 && b2 <= 191 && b3 >= 128 && b3 <= 191 && !(b == 224 && b2 < 160) && !(b == 237 && b2 >= 160)) {
						out = out substr($0, i, 3); i += 3
					} else i++
				} else if (b >= 240 && b <= 244 && i + 3 <= n) {
					b2 = ord[substr($0, i + 1, 1)]; b3 = ord[substr($0, i + 2, 1)]; b4 = ord[substr($0, i + 3, 1)]
					if (b2 >= 128 && b2 <= 191 && b3 >= 128 && b3 <= 191 && b4 >= 128 && b4 <= 191 && !(b == 240 && b2 < 144) && !(b == 244 && b2 >= 144)) {
						out = out substr($0, i, 4); i += 4
					} else i++
				} else i++
			}
			print out
		}
	'
}

# Shared awk helpers for jtxt/jesc/jlines: valid UTF-8 byte filter (same rules as jtrim)
# and JSON string escaping via index()+substr() (portable across busybox awk and gawk).
_JL_AWK='
function j_utf8(s,    out, n, i, c, b1, b2, b3, b4) {
	if (s !~ /[^\001-\177]/) return s
	if (!ord_ok) { for (i = 1; i < 256; i++) ord[sprintf("%c", i)] = i; ord_ok = 1 }
	out = ""; n = length(s); i = 1
	while (i <= n) {
		c = substr(s, i, 1); b1 = ord[c]
		if (b1 > 0 && b1 < 128) { out = out c; i++ }
		else if (b1 >= 194 && b1 <= 223 && i + 1 <= n) {
			b2 = ord[substr(s, i + 1, 1)]
			if (b2 >= 128 && b2 <= 191) { out = out substr(s, i, 2); i += 2 } else i++
		} else if (b1 >= 224 && b1 <= 239 && i + 2 <= n) {
			b2 = ord[substr(s, i + 1, 1)]; b3 = ord[substr(s, i + 2, 1)]
			if (b2 >= 128 && b2 <= 191 && b3 >= 128 && b3 <= 191 && !(b1 == 224 && b2 < 160) && !(b1 == 237 && b2 >= 160)) {
				out = out substr(s, i, 3); i += 3
			} else i++
		} else if (b1 >= 240 && b1 <= 244 && i + 3 <= n) {
			b2 = ord[substr(s, i + 1, 1)]; b3 = ord[substr(s, i + 2, 1)]; b4 = ord[substr(s, i + 3, 1)]
			if (b2 >= 128 && b2 <= 191 && b3 >= 128 && b3 <= 191 && b4 >= 128 && b4 <= 191 && !(b1 == 240 && b2 < 144) && !(b1 == 244 && b2 >= 144)) {
				out = out substr(s, i, 4); i += 4
			} else i++
		} else i++
	}
	return out
}
function j_esc(s,    i, r) {
	if (index(s, "\\") > 0) {
		r = ""
		while ((i = index(s, "\\")) > 0) { r = r substr(s, 1, i - 1) "\\\\"; s = substr(s, i + 1) }
		s = r s
	}
	if (index(s, "\"") > 0) {
		r = ""
		while ((i = index(s, "\"")) > 0) { r = r substr(s, 1, i - 1) "\\\""; s = substr(s, i + 1) }
		s = r s
	}
	return s
}
function j_clean(s) {
	gsub(/[\001-\010\013-\037]/, "", s)
	gsub(/[\n\t]/, " ", s)
	return s
}
function j_data(s) { return j_esc(j_utf8(j_clean(s))) }
'

# json_bare <переменная> <текст> [echo] — the text without control bytes, quotes and backslashes (`tr -d '\000-\037"\\'`), ready to stand
# inside a JSON string. A plain name costs no process, everything else goes through tr. The class has NO space and no escaped character
# on purpose: busybox ash takes the backslash of `\ ` inside `[…]` for one more allowed character, and `a\q` went into the JSON raw.
# «echo» — for the callers that always fed tr from `echo`: it eats a text made of its own options (`-n`, `-e`).
json_bare() {
	_jb=$2
	case "$2" in
		'') ;;
		-*|*[!A-Za-z0-9._-]*)
			if [ "${3:-}" = echo ]; then _jb=$(echo "$2" | tr -d '\000-\037"\\'); else _jb=$(printf '%s' "$2" | tr -d '\000-\037"\\'); fi ;;
	esac
	eval "$1=\$_jb"
}

# jtxt <лимит байт> — ДАННЫЕ со stdin (имя сети, имя устройства) → содержимое JSON-строки. То же, что jesc, но без вырезания
# ANSI-цветов: в имени сети «[m» и «[5m» — буквы, а не код терминала, и jesc уносил их (ключ «[mi] Home» уезжал в панель как
# «i] Home», и снять такое правило было уже нельзя — ревью шага 5b, круг 1). Сам ESC и CR снимаем: в JSON-строке им не место.
# И ЛЮБОЙ ДРУГОЙ управляющий байт (кроме TAB и LF — их меняем на пробел ниже): JSON запрещает их в строке сырыми, и один
# BS или BEL из вывода чужой программы ронял разбор ВСЕГО ответа, а не одного поля.
# Single awk process (replaces tr|tr|cut|jtrim|sed): RS="\001" keeps every LF literal so trailing newlines still become spaces.
jtxt() {
	LC_ALL=C awk -v lim="${1:-0}" "$_JL_AWK"'
		BEGIN { RS = "\001"; lim = lim + 0; buf = "" }
		{
			s = j_clean($0)
			if (lim > 0) {
				if (length(buf) < lim) buf = buf substr(s, 1, lim - length(buf))
			} else {
				buf = buf s
			}
		}
		END {
			if (buf == "") exit 0
			print j_esc(j_utf8(buf))
		}
	'
}
# jesc <лимит байт> — ВЫВОД СКРИПТА со stdin → безопасное содержимое JSON-строки (без обрамляющих кавычек).
# ХВОСТОВЫЕ ПРОБЕЛЫ СНИМАЕМ — только здесь, у вывода скрипта (ревью шага 7a, круг 2; поймал стенд panel-access-test.sh): `tail -n 1 |
# jesc` превращал перевод строки в конце в пробел, а правила перевода панели якорятся на конец строки (`…выберите другой$`) —
# под английским отказ роутера оставался русским. У ДАННЫХ (jtxt: имя сети с пробелом на конце — законный ключ) хвост не трогаем.
# A colour code is one only WITH its ESC: «[mod-dns-tools]» is text. RS="\033" drops the ESC, so what a code leaves behind is
# the head of every record but the first.
jesc() {
	LC_ALL=C awk -v lim="${1:-0}" "$_JL_AWK"'
		BEGIN { RS = "\033"; lim = lim + 0; raw = "" }
		{
			s = $0
			gsub(/\r/, "", s)
			if (NR > 1) sub(/^\[[0-9;]*m/, "", s)
			raw = raw s
		}
		END {
			if (raw == "") exit 0
			raw = j_clean(raw)
			if (lim > 0 && length(raw) > lim) raw = substr(raw, 1, lim)
			if (raw == "") exit 0
			res = j_esc(j_utf8(raw))
			sub(/ *$/, "", res)
			print res
		}
	'
}
# jlines <лимит байт на строку> — ЖУРНАЛ со stdin → элементы JSON-массива ("…","…" без скобок), по строке на элемент, пустые
# пропускаем. Тот же конвейер, что у jesc, но переводы строк ОСТАЮТСЯ границами элементов: журнал операции панель показывает
# строками, а jesc склеил бы его в одну. Обрезка и снятие недобитой буквы идут ПО СТРОКЕ, экранирование — после обрезки.
# One awk (was an 8-stage pipeline) behind one tr: busybox awk takes a NUL for the end of a record, and one line became two items —
# it goes BEFORE the records are split. jtxt/jesc join their records back, so there it needs no process of its own.
jlines() {
	tr -d '\000' | LC_ALL=C awk -v lim="${1:-0}" "$_JL_AWK"'
		BEGIN { lim = lim + 0; n = 0 }
		{
			s = $0
			gsub(/\r/, "", s)
			gsub(/\033\[[0-9;]*m/, "", s)
			gsub(/\033/, "", s)
			gsub(/\t/, " ", s)
			gsub(/[\001-\010\013-\037]/, "", s)
			if (lim > 0 && length(s) > lim) s = substr(s, 1, lim)
			s = j_esc(j_utf8(s))
			if (s != "") printf "%s\"%s\"", (n++ ? "," : ""), s
		}
	'
}
