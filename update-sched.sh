#!/bin/sh
# update-sched.sh — ПЕРИОДИЧНОСТЬ фоновых обновлений: списки источников и VLESS-подписки.
#
# Three jobs share one crontab owner. Ranking is opt-in even on upgrade.
#   lists (деф.) — `iplist-update.sh` (iplist + включённые adblock/ipblock). Раньше расписание
#                  было ЗАХАРДКОЖЕНО в установщике (`0 5 * * *`), теперь выбирается в панели.
#   subs         — `subs-update.sh update` (headless-обновление подписок). До него подписка
#                  обновлялась ТОЛЬКО из открытой панели по кнопке ⟳ ⇒ ротация серверов у
#                  провайдера = «внезапно перестал работать VPN» до следующего захода человека.
# Второй cron-владелец заводить не стали намеренно: тогда сняли/переписали бы чужую строку при
# первой же неаккуратной правке — расписание одно, кода один.
#
# Значения интервала:  off | 6h | 12h | daily | weekly.
#   - у lists суточный/недельный запуск несёт --notify (утренняя сводка), 6h/12h — молча;
#   - все запуски lists несут --lists → обновятся и ВКЛЮЧЁННЫЕ adblock/ipblock;
#   - subs всегда молчит (письмо шлёт только сам subs-update.sh и только на сбой/смену активного).
# Времена суток у задач РАЗНЫЕ (5:00 против 4:40, минуты :00 против :20): одновременный старт
# двух сетевых задач на 20-МБ флеше и слабом CPU — лишняя пиковая нагрузка на ровном месте.
#
# ИСТИНА интервала — маркер на /data (переживает ребут): .update-interval / .subs-interval. Сам
# cron живёт в /etc/crontabs (ubi1:cfg — тоже персист), но при ПЕРЕустановке установщик хардкодит
# daily для списков; поэтому он зовёт `update-sched.sh apply`, который переигрывает ОБЕ строки по
# маркерам → выбранное расписание не теряется.

ENODIA_DIR=${ENODIA_DIR:-/data/usr/app/enodia}
ENODIA_STATE=${ENODIA_STATE:-/data/usr/app/enodia-state}
ENODIA_BOOT=${ENODIA_BOOT:-/data/usr/app/enodia-boot}
CRON_RUN="$ENODIA_BOOT/boot.sh"    # единственная цель cron-строк: код может уехать на накопитель
CRON=/etc/crontabs/root

# --- таблица задач ----------------------------------------------------------
# job → маркер на флеше / что запускать / дефолт (нет маркера).
# Дефолт subs = off СОЗНАТЕЛЬНО: на существующих установках подписки до сих пор обновлялись
# только руками, и молча начать ходить в интернет по чужой ссылке — не наше решение.
job_valid() { case "$1" in lists|subs|ranking) return 0 ;; *) return 1 ;; esac; }
job_mark()  { case "$1" in subs) echo "$ENODIA_STATE/.subs-interval" ;; *) echo "$ENODIA_STATE/.update-interval" ;; esac; }
# ИМЯ скрипта, а не путь: cron зовёт цель ЧЕРЕЗ бутстрап ($CRON_RUN), потому что код может
# лежать на внешнем накопителе, и прямой $ENODIA_DIR/... указывал бы в пустоту (следит C58).
# Имя же служит ключом СНЯТИЯ строки — под него попадает и прежняя форма с полным путём.
job_script() { case "$1" in ranking) echo server-ranking.sh ;; subs) echo "subs-update.sh" ;; *) echo "iplist-update.sh" ;; esac; }
job_def()   { case "$1" in subs) echo off ;; *) echo daily ;; esac; }

# интервал → cron-расписание («мин час дом мес дов»); пусто = off (строки нет).
sched_for() {
	if [ "$1" = ranking ]; then
		printf '%s\n' "$2" | awk '$1==1 { split($3,t,":"); print t[2]+0,t[1]+0,"* *",($2=="daily"?"*":($2=="weekly"?"1":"1-5")) }'
		return
	fi
	if [ "$1" = subs ]; then
		case "$2" in
			off)    echo "" ;;
			6h)     echo "20 */6 * * *" ;;
			12h)    echo "20 */12 * * *" ;;
			weekly) echo "40 4 * * 1" ;;
			*)      echo "40 4 * * *" ;;
		esac
		return 0
	fi
	case "$2" in
		off)    echo "" ;;
		6h)     echo "0 */6 * * *" ;;
		12h)    echo "0 */12 * * *" ;;
		weekly) echo "0 5 * * 1" ;;   # понедельник 05:00
		*)      echo "0 5 * * *" ;;   # daily (дефолт)
	esac
}
# аргументы запуска. У списков письмо-сводка только на суточном/недельном (частый апдейт → спам).
args_for() {
	if [ "$1" = ranking ]; then echo run; return; fi
	if [ "$1" = subs ]; then echo "update"; return 0; fi
	case "$2" in daily|weekly) echo "--notify --lists" ;; *) echo "--lists" ;; esac
}
# нормализация: мусор → дефолт задачи (безопасный).
rank_valid() {
	case "$1" in *[!0-9a-z:\ ]*) return 1 ;; esac
	printf '%s\n' "$1" | grep -Eq '^[01] (daily|weekdays|weekly) ([01][0-9]|2[0-3]):[0-5][0-9] (0|10|30) (rank|active|reserve) [01]$'
}
norm_iv() {
	if [ "$1" = ranking ]; then
		if rank_valid "$2"; then echo "$2"; else echo '0 daily 04:30 10 rank 0'; fi
		return
	fi
	case "$2" in off|6h|12h|daily|weekly) echo "$2" ;; *) job_def "$1" ;; esac
}

restart_cron() {
	/etc/init.d/cron restart >/dev/null 2>&1 || /etc/init.d/crond restart >/dev/null 2>&1 \
		|| killall -HUP crond 2>/dev/null || true
}

# One lock around the crontab with its other writers (cron-lib.sh: six of them read-modify-write the file, and the later write
# dropped the earlier one's line); no library (a partial update) — no lock, as before.
if [ -f "$ENODIA_DIR/cron-lib.sh" ]; then . "$ENODIA_DIR/cron-lib.sh"; fi
if [ -f "$ENODIA_DIR/label-lib.sh" ]; then . "$ENODIA_DIR/label-lib.sh"; fi
command -v cron_hold >/dev/null 2>&1 || { cron_hold() { :; }; cron_drop() { :; }; }
# write_cron <job> <interval> — снять ЛЮБУЮ прежнюю строку задачи и записать новую по интервалу.
write_cron() {
	_j="$1"; _iv=$(norm_iv "$_j" "$2"); _bin=$(job_script "$_j")
	mkdir -p /etc/crontabs 2>/dev/null; touch "$CRON" 2>/dev/null
	cron_hold "$CRON"
	# чистая переустановка строки: удаляем любую (любой график/набор флагов), затем добавляем нужную.
	if [ "$_j" = ranking ]; then
		# Match a complete bootstrap command, never text inside a user's task.
		command -v lbl_commit_out >/dev/null 2>&1 || { cron_drop; return 1; }
		_mark="$ENODIA_STATE/.ranking-sched"
		_prev="$_mark.$$.prev"
		if [ "$3" = save ]; then
			# Keep the old bytes on the same filesystem. Rollback must
			# work even if there is no room to write another marker.
			if [ -f "$_mark" ]; then
				lbl_commit_out "$_prev" cat "$_mark" || { cron_drop; return 1; }
			else _prev=; fi
			lbl_commit_out "$_mark" printf '%s\n' "$_iv" || { rm -f "$_prev"; cron_drop; return 1; }
		else _iv=$(read_iv ranking); fi
		_s=$(sched_for ranking "$_iv")
		_line=
		[ -z "$_s" ] || _line="$_s $CRON_RUN $_bin run >/dev/null 2>&1"
		lbl_commit_out_as "$CRON.enodia-new" "$CRON" awk -v add="$_line" -v boot="$CRON_RUN" '
			$6==boot && $7=="server-ranking.sh" {next}
			{print} END {if(add!="") print add}' "$CRON" || {
				[ "$3" != save ] || lbl_restore_file "$_prev" "$_mark"
				cron_drop; return 1
			}
		[ "$3" != save ] || [ -z "$_prev" ] || rm -f "$_prev"
		cron_drop
		restart_cron
		return
	fi
	sed -i "\|$_bin|d" "$CRON" 2>/dev/null
	_s=$(sched_for "$_j" "$_iv")
	if [ -n "$_s" ]; then
		echo "$_s $CRON_RUN $_bin $(args_for "$_j" "$_iv") >/dev/null 2>&1" >> "$CRON"
	fi
	cron_drop
	restart_cron
}

# прочитать текущий интервал задачи: маркер (истина) → иначе вывести из cron-строки → иначе дефолт.
read_iv() {
	if [ "$1" = ranking ]; then
		norm_iv ranking "$(cat "$ENODIA_STATE/.ranking-sched" 2>/dev/null)"
		return
	fi
	_j="$1"; _m=$(job_mark "$_j")
	if [ -f "$_m" ]; then
		norm_iv "$_j" "$(tr -cd 'a-z0-9' < "$_m" 2>/dev/null)"
		return 0
	fi
	_l=$(grep "$(job_script "$_j")" "$CRON" 2>/dev/null | head -1)
	case "$_l" in
		'')                        job_def "$_j" ;;   # строки нет вовсе → дефолт задачи
		"0 */6 "*|"20 */6 "*)      echo 6h ;;
		"0 */12 "*|"20 */12 "*)    echo 12h ;;
		"0 5 * * 1 "*|"40 4 * * 1 "*) echo weekly ;;
		*)                         echo daily ;;
	esac
}

# CLI обратно совместим: без имени задачи — «lists» (так его зовут установщик, heal и CGI
# set_update_interval, которые про подписки ничего не знают).
cmd="$1"; shift 2>/dev/null
job=lists; job_explicit=0
if job_valid "$1"; then job="$1"; job_explicit=1; shift 2>/dev/null; fi

case "$cmd" in
	set)
		if [ "$job" = ranking ]; then
			[ "$#" = 6 ] && rank_valid "$*" && write_cron ranking "$*" save || exit 1
			echo "$*"; exit 0
		fi
		iv=$(norm_iv "$job" "$1")
		printf '%s\n' "$iv" > "$(job_mark "$job")"
		write_cron "$job" "$iv"
		echo "$iv" ;;
	get)
		read_iv "$job" ;;
	apply)   # установщик/heal: применить cron по маркерам. Без имени задачи — ОБЕ (иначе после
		 # переустановки подписки молча остались бы без расписания, хотя маркер выбран).
		if [ "$job_explicit" = 1 ]; then
			write_cron "$job" "$(read_iv "$job")"
		else
			write_cron lists "$(read_iv lists)"
			write_cron subs  "$(read_iv subs)"
			if [ -f "$ENODIA_STATE/.ranking-sched" ] || grep -q 'server-ranking\.sh' "$CRON"; then
				write_cron ranking "$(read_iv ranking)" || exit 1
			fi
		fi ;;
	*)
		echo "usage: update-sched.sh set [lists|subs] <off|6h|12h|daily|weekly> | get [job] | apply [job]" >&2
		exit 1 ;;
esac
