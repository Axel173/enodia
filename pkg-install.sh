#!/bin/sh
# pkg-install.sh — УСТАНОВЩИК ПАКЕТА ОБНОВЛЕНИЯ: ставит набор кода из распакованного пакета (или
# снимка) на место установленного. Едет ВНУТРИ каждого пакета, и запускается КОПИЯ ИЗ ПАКЕТА.
#
# ЗАЧЕМ ОТДЕЛЬНЫЙ ФАЙЛ. Апдейтер (gh-update.sh) — то, что уже стоит на роутере, и завтрашних правил он
# не знает. Раньше он сам раскладывал 94 файла по одному — значит «сегодняшний» роутер был обязан уметь
# всё, что понадобится «завтрашнему» релизу (переименования, удаления, миграции), а удаления не
# приезжали вовсе. Теперь апдейтер только ПРОВЕРЯЕТ пакет (подпись, sha256) и зовёт установщик ИЗ
# ПАКЕТА — вся политика «что и как менять» приезжает вместе с кодом, которому она нужна.
# Контракт вызова (его держит апдейтер любой версии, менять НЕЛЬЗЯ): `sh <корень>/pkg-install.sh
# install <корень>`, окружение ENODIA_DIR/STATE/BIN/BOOT экспортировано, вывод — журнал, код 0 = успех.
# Необязательное PKG_NEED_PRIOR=1 (апдейтер ставит его с 30.09.2026; прежний — нет, и тогда всё как раньше): пустой каталог кода
# у обновления — аномалия, а не свежая установка, ⇒ отказ.
# PKG_SNAP_ACK=1 consents to an update without a rollback point on tight flash.
# Коды НЕ-успеха различают, ЧТО ОСТАЛОСЬ на роутере (их читает установка с ПК — чем убирать за собой; апдейтеру хватает «не 0»):
#   3 — файлы новой версии уже на месте, сбой установки или её завершения (снимать каталоги нельзя: установщик мог завести cron);
#   прочие — ничего не заменено либо прежний набор возвращён (у свежей — снято положенное).
#
# ЧТО ДЕЛАЕТ (install):
#   1. ПРОВЕРКА ДО ПЕРВОЙ ЗАМЕНЫ: манифест пакета, каждый его файл на месте, пути в белом списке,
#      синтаксис всего исполняемого (`sh -n`). Отказ здесь не трогает НИЧЕГО.
#   2. СНИМОК установленного набора (по СТАРОМУ манифесту) — сжатым tar.gz в $ENODIA_STATE/.gh-backup,
#      ДО замены: пропало питание посреди замены — снимок уже на диске, откат доступен после ребута. Прежний
#      снимок снимается после удачной замены. Если новый снимок требует ротации, прежний сохраняется в ОЗУ
#      до проверки места перед заменой. При неизменном наборе (pi_changed) флеш под снимок не пишем.
#      With consent on tight flash, the private self-restore copy stays in RAM and old public points are removed.
#   3. ЗАМЕНА по файлу: копия рядом (`.new`) + `mv` (атомарно для каждого файла), одинаковые не
#      пишем вовсе (/data смонтирован sync — лишняя запись = износ флеша), web/index.html — ПОСЛЕДНИМ
#      (он ссылается на panel.* по `?v=`, и новая страница без новых ассетов — битая панель).
#   4. УДАЛЕНИЕ файлов, которые были в СТАРОМ манифесте и выпали из нового. Файлов вне манифеста не
#      касаемся НИКОГДА: в каталоге кода живут и чужие (zapret.sh пишет туда свои zapret-*.bin).
#   5. Сбой посреди 3–4 ⇒ СРАЗУ возвращаем снимок: смешанного набора после нас не бывает.
#   6. Установщик НОВОЙ версии (`install.sh`, режим «только панель»): cron, бутстрап, переигрыш
#      персиста, миграции. Ему и место для завтрашнего знания.
# rollback — то же самое с источником «распакованный снимок», без нового снимка.
#
# НАС ЗОВУТ ДВОЕ: апдейтер (gh-update.sh, пакет с GitHub) и установка с ПК (enodia.py, тот же пакет из
# архива) — путь установки кода ОДИН. У ПК роутер бывает ПУСТЫМ: прежнего набора нет ⇒ снимать нечего и
# откатываться не к чему (СВЕЖАЯ установка); сбой посреди замены тогда снимает положенное — роутер
# остаётся стоковым, а не с половиной системы.
#
# ГРАБЛИ, за которые уже платили:
#   * в busybox sh НЕТ `local` ⇒ имена переменных — со своим префиксом `_pi`;
#   * `grep -f <ПУСТОЙ файл>` у busybox совпадает со ВСЕМ ⇒ пустые списки разбираем отдельно;
#   * `while read` теряет последнюю строку без `\n` ⇒ `|| [ -n "$x" ]`;
#   * лок смены транспорта — чтобы сторож не читал «health провалился» посреди замены плагинов (тот же
#     приём, что был у пофайлового apply-scripts), но heal.sh replay с чужим локом ОТКАЗЫВАЕТ ⇒ лок
#     снимаем ДО запуска install.sh;
#   * свой лок установки держим ВЕСЬ прогон, обрыв канала (PIPE/HUP) не прерывает работу, рабочий
#     каталог — `mktemp -d` (разборы — у PI_LOCKD, pi_on_signal и T).

ENODIA_DIR=${ENODIA_DIR:-/data/usr/app/enodia}
ENODIA_STATE=${ENODIA_STATE:-/data/usr/app/enodia-state}
ENODIA_BIN=${ENODIA_BIN:-/data/usr/app/enodia-bin}
ENODIA_BOOT=${ENODIA_BOOT:-/data/usr/app/enodia-boot}
export ENODIA_DIR ENODIA_STATE ENODIA_BIN ENODIA_BOOT

MAN=update-manifest.txt
# Суммы УСТАНОВЛЕННЫХ байтов (пакет минифицирован, и суммы репо к нему не подходят): в пакете — pkg-sums.txt
# (кладёт ПК-сборщик), на роутере — $ENODIA_DIR/.pkg-sums; по ним «Целостность» сверяет без сети.
SUMS=.pkg-sums
# Снимки — в НАСТРОЙКАХ, а не в каталоге кода: каталог кода и есть то, что мы заменяем. Имя с
# точкой — как у прежних снимков пофайлового апдейтера (его знают clean.sh и «Место и накопитель»).
SNAP_DIR="$ENODIA_STATE/.gh-backup"
RAM_ONLY=0       # consented tight-flash update: private self-restore only
# Снимок ОДИН: откат умеет только к последнему, а снимок — уже сжатый tar.gz, и флеш (UBIFS) его не дожмёт.
LEGACY_SNAP="$ENODIA_DIR/.gh-backup"      # снимки пофайлового апдейтера: по 3 МБ несжатыми, откат к ним не умеем
INST_LOG="$ENODIA_STATE/.gh-update-install.log"   # вывод install.sh последнего обновления/отката (разбор у pi_run_installer)
SWITCH_LOCK=/tmp/enodia-switching.lock
LOCK_WAIT=${PKG_LOCK_WAIT:-60}
# РАБОЧИЙ КАТАЛОГ — СВОЙ И НЕПРЕДСКАЗУЕМЫЙ (ревью ветки pkg-update, круг 1): `/tmp/…$$` с `mkdir -p` мог заранее создать чужой
# процесс со своими правами, и root писал бы список замен по его симлинкам. `mktemp -d` создаёт каталог сам (0700) — в cmd_install.
T=""
_pprobe=
# ЛОК УСТАНОВКИ — на ВЕСЬ прогон, а не на окно замены (тот же круг): две установки разом (кнопка панели и мастер с ПК) рвали друг
# другу снимок отката, а смена раскладки посреди установки сносила каталог, куда та писала. Путь знают двое — мы и
# daemon-lib.sh::pkg_install_alive (его спрашивает смена раскладки).
PI_LOCKD=${ENODIA_PKG_INST_LOCK:-/tmp/enodia-pkg-install.lock}
PI_OWN=0
PHASE=""

MODE="$1"
SRC="$2"
FRESH=0
SNAP=""         # снимок ЭТОГО прогона (pi_snapshot); пусто — не снимали или снят как лишний
NOSNAP=0        # набор не меняется — снимок не снимали (pi_changed)
ROTATED=0       # прежние снимки сняты ради места под новый — он теперь единственная точка отката
PI_PENDING_SNAP=
PI_SAVED_SNAPS=0
PI_TIGHT_CREATED=0
case "$MODE" in rollback) TAG=rollback ;; *) TAG=apply ;; esac
log()  { printf '%s\n' "[$TAG] $*"; }
stop() { printf '%s\n' "[$TAG] СТОП: $*"; }
# The run's progress by stages for the «Обновление» screen (prog-lib.sh owns the file; its writers are no-ops outside a run the panel
# started). `install`: the library of the PACKAGE — the installed code may be older than this run (the first update to a version
# that has it). `rollback`: the package is the snapshot (older) and this installer is the installed one — so is the library.
case "$MODE" in rollback) PROG_LIB_DIR=$ENODIA_DIR ;; *) PROG_LIB_DIR=$SRC ;; esac
if [ -f "$PROG_LIB_DIR/prog-lib.sh" ]; then . "$PROG_LIB_DIR/prog-lib.sh"; fi
command -v prog_stage >/dev/null 2>&1 || { prog_stage() { :; }; prog_count() { :; }; prog_flag() { :; }; prog_ver() { :; }; }

# Payload path whitelist (update_ws_safe_rel) and exec rule (update_ws_exec_rel) live in store-lib.sh (sourced below).
# Очищенный список путей манифеста: без CR, пробелов по краям, комментариев и пустых строк.
pi_list() {
    [ -f "$1" ] || return 0
    tr -d '\r' < "$1" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | grep -v '^#' | grep -v '^$' || true
}
pi_code() { sed -n 's/^CODE=//p' "$1" 2>/dev/null | head -n 1 | tr -cd '0-9'; }
pi_name() { sed -n 's/^VERSION=//p' "$1" 2>/dev/null | head -n 1 | tr -d ' \r"\\'; }
# Свободно на томе ПУТИ, КБ. Путь может ещё не существовать (свежая установка) — меряем ближайшего существующего предка: `df` по
# несуществующему отдаёт один заголовок. Поле — от КОНЦА строки: busybox переносит длинное имя устройства на отдельную строку, и
# `NR==2{print $4}` давал 0 — гард места отказывал на пустом месте (ревью ветки, круг 1; тот же разбор, что у store-lib.sh::fs_*).
pi_free_kb() {
    # UBIFS shows freed blocks only after a commit: right after a crash recovery (snapshot extracted, files removed) AX's /data read
    # 0 KB free and the next apply was refused, 2692 KB after `sync` (01.12.2026) — measure after sync.
    sync 2>/dev/null
    _pfa="$1"; while [ -n "$_pfa" ] && [ ! -e "$_pfa" ]; do _pfa="${_pfa%/*}"; done
    df -k "${_pfa:-/}" 2>/dev/null | tail -n 1 | awk 'NF>=5 && $(NF-4)+0>0{print $(NF-2)+0}'
}

LOCK_MINE=0
DL_HOLD_MINE=0
PI_FALLBACK_LOCK=''
PI_REGISTRY_LOCK=''
PI_TT_LOCK=''
PI_KS_DOWNGRADE=0
pi_unlock() {
    [ -z "${KS_HANDOFF_PID:-}" ] || ks_handoff_drop
    if [ -n "$PI_REGISTRY_LOCK" ] && [ "$(cat "$PI_REGISTRY_LOCK/pid" 2>/dev/null)" = "$$" ]; then
        rm -f "$PI_REGISTRY_LOCK/pid"; rmdir "$PI_REGISTRY_LOCK"
    fi
    PI_REGISTRY_LOCK=''
    # A signal can arrive during switch_hold's recheck or just after it unlinks the lock.
    if [ "$LOCK_MINE" = 1 ] ||
        { [ "$DL_HOLD_MINE" = 1 ] && [ "$(cat "$SWITCH_LOCK" 2>/dev/null)" = "$$" ]; }; then
        rm -f "$SWITCH_LOCK" 2>/dev/null
    fi
    LOCK_MINE=0; DL_HOLD_MINE=0
    return 0
}
pi_cleanup() {
    [ -z "$_pprobe" ] || rm -f "$_pprobe" 2>/dev/null
    if ! pi_abort_snapshots; then
        pi_keep_rescue
        stop "не удалось вернуть прежние снимки — рабочий каталог сохранён: $T"
        T=""
    fi
    [ -z "$PI_FALLBACK_LOCK" ] || lbl_lock_drop "$PI_FALLBACK_LOCK"
    [ -z "$PI_TT_LOCK" ] || lbl_lock_drop "$PI_TT_LOCK"
    pi_unlock
    if [ -n "$T" ] && [ "${PI_KEEP:-0}" != 1 ]; then
        if [ -z "${PI_T_ID:-}" ] || [ "$(update_ws_id "$T")" = "$PI_T_ID" ]; then
            rm -rf "$T" 2>/dev/null
        fi
    fi
    if [ "${PI_WS:-0}" = 1 ]; then update_ws_clean; fi
    [ "$PI_OWN" = 1 ] && rm -rf "$PI_LOCKD" 2>/dev/null
    PI_OWN=0
    return 0
}
# СИГНАЛЫ (ревью ветки, круг 1). Установку с ПК несёт канал SSH: закрыли консоль мастера, уснул ноутбук — первая же строка журнала
# давала SIGPIPE, и установщик выходил посреди замены или ДО install.sh (файлы новые, cron и бутстрап прежние; у свежей — сотня
# файлов без cron и панели). Обрыв канала — не повод бросать работу: PIPE и HUP ГЛУШИМ (строки журнала просто не дойдут; глушение
# наследуют и tar/cp/install.sh), а явное прерывание (INT/TERM) посреди замены возвращает снимок — смешанного набора после нас нет.
pi_on_signal() {
    if [ "$PHASE" = swap ]; then stop "прервано посреди замены — возвращаю прежний набор"; pi_restore_swap; fi
    pi_cleanup
    exit 1
}
trap 'pi_cleanup' EXIT
trap '' PIPE HUP
trap 'pi_on_signal' INT TERM

# Кто ещё жив — у владельцев ответа (daemon-lib.sh рядом с нами: в пакете при установке, в каталоге кода при откате). Шимы — те же
# строки владельца: старый набор без них не должен лишать нас гарда.
PI_HERE=${0%/*}; [ "$PI_HERE" = "$0" ] && PI_HERE=.
if [ -f "$PI_HERE/daemon-lib.sh" ]; then . "$PI_HERE/daemon-lib.sh"
elif [ -f "$ENODIA_DIR/daemon-lib.sh" ]; then . "$ENODIA_DIR/daemon-lib.sh"; fi
if [ -f "$PI_HERE/store-lib.sh" ]; then . "$PI_HERE/store-lib.sh"
elif [ -f "$ENODIA_DIR/store-lib.sh" ]; then . "$ENODIA_DIR/store-lib.sh"; fi
command -v update_ws_safe_rel >/dev/null 2>&1 || { stop "нет store-lib.sh (белый список путей)"; exit 1; }
if [ -f "$PI_HERE/label-lib.sh" ]; then . "$PI_HERE/label-lib.sh"
elif [ -f "$ENODIA_DIR/label-lib.sh" ]; then . "$ENODIA_DIR/label-lib.sh"; fi
command -v lbl_commit_out >/dev/null 2>&1 || lbl_commit_out() { _lcf=$1; shift; "$@" > "$_lcf.$$.new" && mv -f "$_lcf.$$.new" "$_lcf" && return 0; rm -f "$_lcf.$$.new"; return 1; }   # write-blind: the shim of a missing library is the old line
pi_mark_pending() {   # $1 = rotate|swap
    [ "${PI_WS:-0}" = 1 ] && command -v update_ws_mark_pending >/dev/null 2>&1 || return 0
    _pmp_ps=; _pmp_boot=$(update_ws_boot_id); _pmp_plog=0
    if command -v proc_start_id >/dev/null 2>&1; then _pmp_ps=$(proc_start_id "$$"); fi
    # Record panel-log ownership inside the synced recovery journal so the update log never carries internal markers.
    if [ "$1:$MODE:${PKG_NEED_PRIOR:-0}" = swap:install:1 ] &&
        [ "/proc/$$/fd/1" -ef "$ENODIA_STATE/.gh-update.log" ]; then
        _pmp_plog=1
    fi
    _pmp_body=$(printf 'stage=%s\nboot_id=%s\nwork=%s\nwork_id=%s\nws=%s\nws_id=%s\ndir=%s\ndir_id=%s\nstate=%s\nstate_id=%s\nsnap=%s\nmode=%s\nfresh=%s\nram_only=%s\nrotated=%s\npending_snap=%s\ntight_created=%s\nsaved_snaps=%s\npsn=%s\npid=%s\npid_start=%s\nlockd=%s\nswlock=%s\npanel_log=%s' \
        "$1" "$_pmp_boot" "$T" "$PI_T_ID" "${UPDATE_WS_DIR:-}" "${UPDATE_WS_ID:-}" "$ENODIA_DIR" "$PI_LIVE_ID" \
        "$ENODIA_STATE" "$PI_STATE_ID" "$SNAP" "$MODE" "$FRESH" "$RAM_ONLY" "$ROTATED" \
        "$PI_PENDING_SNAP" "$PI_TIGHT_CREATED" "$PI_SAVED_SNAPS" "${_psn:-}" "$$" "$_pmp_ps" \
        "$PI_LOCKD" "$SWITCH_LOCK" "$_pmp_plog")
    update_ws_mark_pending "$_pmp_body" "$T" "$PI_T_ID"
}
pi_clear_pending() {
    [ "${PI_WS:-0}" = 1 ] && command -v update_ws_clear_pending >/dev/null 2>&1 || return 0
    update_ws_clear_pending "$T" "$PI_T_ID" "$UPDATE_WS_DIR" "$UPDATE_WS_ID"
}
pi_keep_rescue() {
    PI_KEEP=1 UPDATE_WS_KEEP=1
    if [ "${PI_WS:-0}" = 1 ]; then
        update_ws_rescue_markers .keep "$T" "$PI_T_ID" "$UPDATE_WS_DIR" "$UPDATE_WS_ID" || :
    fi
}
command -v pid_runs >/dev/null 2>&1 || pid_runs() { [ -n "$1" ] && [ -r "/proc/$1/cmdline" ] && tr '\000' ' ' 2>/dev/null < "/proc/$1/cmdline" | grep -qE "$2"; }
command -v store_mode_alive >/dev/null 2>&1 || store_mode_alive() {
    _sma=$(cat /tmp/enodia-store-mode.pid 2>/dev/null | tr -cd '0-9'); pid_runs "$_sma" 'usb-offload\.sh.* mode'; }
command -v uninstall_alive >/dev/null 2>&1 || uninstall_alive() {
    _ual=$(cat /tmp/enodia-uninstall.pid 2>/dev/null | tr -cd '0-9'); pid_runs "$_ual" 'uninstall\.sh (deactivate|purge)'; }

# Лок установки + «не идёт ли смена раскладки / снятие системы». Свой лок ставим ДО вопросов, а переезд и снятие пишут свой
# пидфайл ДО вопроса о нас (usb-offload.sh::move_hold, uninstall.sh::un_gate) — из двух стартовавших разом хотя бы один видит
# другого. Мёртвый держатель лок не держит.
# ПЕРЕХВАТ ПРОТУХШЕГО ЛОКА — С ПРОВЕРКОЙ (ревью ветки, круг 2): два запуска над одним трупом оба читали мёртвый pid, и второй `rm -rf`
# сносил уже СВЕЖИЙ лок первого — держали вдвоём. Перехватившие пишут свой pid и через секунду смотрят, чей он: остаётся один.
# PI_OWN — только после этого: уборка на выходе не должна снести лок, который держит другой.
pi_gate() {
    _pgt=0
    if ! mkdir "$PI_LOCKD" 2>/dev/null; then
        _pgp=$(cat "$PI_LOCKD/pid" 2>/dev/null | tr -cd '0-9')
        [ -n "$_pgp" ] || { sleep 1; _pgp=$(cat "$PI_LOCKD/pid" 2>/dev/null | tr -cd '0-9'); }   # держатель только что взял лок
        if pid_runs "$_pgp" 'pkg-install\.sh'; then
            stop "другая установка кода уже идёт (pid $_pgp) — ничего не заменено; дождитесь её конца и повторите"; return 1
        fi
        rm -rf "$PI_LOCKD" 2>/dev/null
        mkdir "$PI_LOCKD" 2>/dev/null || { stop "не взять лок установки ($PI_LOCKD) — ничего не заменено"; return 1; }
        _pgt=1
    fi
    echo $$ > "$PI_LOCKD/pid"
    if [ "$_pgt" = 1 ]; then
        sleep 1
        if [ "$(cat "$PI_LOCKD/pid" 2>/dev/null | tr -cd '0-9')" != "$$" ]; then
            stop "другая установка кода перехватила лок одновременно с нами — ничего не заменено; дождитесь её конца и повторите"; return 1
        fi
    fi
    PI_OWN=1
    if store_mode_alive; then
        stop "идёт смена раскладки (перенос на накопитель или обратно) — ничего не заменено; дождитесь её конца и повторите"; return 1
    fi
    if uninstall_alive; then
        stop "идёт снятие системы (отключение или полное удаление) — ничего не заменено"; return 1
    fi
    # …и ОПЕРАЦИЯ С КОМПОНЕНТАМИ (установка, снятие, перезапуск): замена packages.sh, gh-update.sh и манифеста бинарей под живым движком
    # (его закачки сверяли бы другой манифест) и два пика на 20-МБ /data разом (ревью ветки bins-2026-10, круг 3). Ответ — у движка
    # (`packages.sh busy`, установленная копия); спрашиваем ПОСЛЕ своего лока — движок спрашивает нас после своего.
    if [ -f "$ENODIA_DIR/packages.sh" ] && sh "$ENODIA_DIR/packages.sh" busy >/dev/null 2>&1; then
        stop "идёт операция с компонентами (установка, снятие или перезапуск) — ничего не заменено; дождитесь её конца и повторите"; return 1
    fi
    return 0
}

pi_ws_fail() {
    prog_bound "${UPDATE_WS_BOUND:-workspace}"
    stop "не хватает ОЗУ или места в /tmp либо рабочий том недоступен (${UPDATE_WS_BOUND:-workspace})${DAEMON_RAM_WHY:+: $DAEMON_RAM_WHY}"
    return 1
}
command -v prog_bound >/dev/null 2>&1 || prog_bound() { :; }
PI_WORK_B=262144
pi_ws_open() {
    if ! command -v update_ws_take >/dev/null 2>&1; then
        T=$(mktemp -d /tmp/enodia-pkg-inst.XXXXXX) || return 1
        return 0
    fi
    PI_WS=1
    UPDATE_WS_RAM_RESCUE=0
    if [ "$MODE" = install ] && update_ws_ram_rescue; then UPDATE_WS_RAM_RESCUE=1; fi
    UPDATE_WS_CODE_KB=$(pi_list "$SRC/$MAN" | (
        update_ws_swap_measure "$SRC"
        update_ws_swap_need_kb "$UPDATE_WS_SWAP_BYTES"
    ))
    if [ -n "${UPDATE_WS_TOKEN:-}" ]; then
        update_ws_join && update_ws_valid && [ "$SRC" = "$UPDATE_WS_DIR/root" ] || return 1
    else
        # Older installed updaters and the PC still pass an unpacked directory.
        # Charge that directory if it is on tmpfs; its caller owns its lifetime.
        update_ws_take || return 1
        if fs_same_volume "$SRC" "$UPDATE_WS_RAM"; then
            UPDATE_WS_RAM_BASE=$(update_ws_used "$SRC") && export UPDATE_WS_RAM_BASE || return 1
        fi
        # The unpacked tree is already paid for on its own volume. Budget only
        # our work and rescue on persistent staging before offering tmpfs.
        _pwo_persist=$PI_WORK_B
        if [ "$UPDATE_WS_RAM_RESCUE" != 1 ]; then
            _pwo_persist=$(pi_stage_bytes) || _pwo_persist=$UPDATE_WS_RAM_B
        fi
        update_ws_parent "$PI_WORK_B" 0 0 "$_pwo_persist" &&
            update_ws_open || return 1
    fi
    PI_LIVE=$(fs_anchor "$ENODIA_DIR")
    PI_LIVE_ID=$(update_ws_id "$PI_LIVE") || return 1
    PI_STATE_ANCHOR=$(fs_anchor "$ENODIA_STATE")
    PI_STATE_ID=$(update_ws_id "$PI_STATE_ANCHOR") || return 1
    PI_T_KIND=$UPDATE_WS_KIND
    if [ "$UPDATE_WS_KIND" != RAM ] && { [ "$UPDATE_WS_RAM_RESCUE" = 1 ] ||
        { [ "$UPDATE_WS_KIND" = store ] && ! fs_same_volume "$UPDATE_WS_DIR" "$ENODIA_DIR"; }; }; then
        # Tight-flash rescue stays in RAM. Resident code must also remain
        # recoverable if its separate staging drive leaves.
        PI_T_KIND=RAM
        update_ws_room "$UPDATE_WS_RAM" RAM "$PI_WORK_B" "${UPDATE_WS_RAM_BASE:-0}" || return 1
        T=$(umask 077; mktemp -d "$UPDATE_WS_RAM/enodia-pkg-inst.XXXXXX") || return 1
    else
        update_ws_grow "$PI_WORK_B" || return 1
        T="$UPDATE_WS_DIR/work"
        (umask 077; mkdir "$T") || { T=; return 1; }
    fi
    PI_T_ID=$(update_ws_id "$T") || return 1
    if [ "$T" != "$UPDATE_WS_DIR/work" ]; then
        daemon_admit_write "$UPDATE_WORK_LOCK" "$UPDATE_WS_TOKEN" work "$T" 5 &&
            daemon_admit_write "$UPDATE_WORK_LOCK" "$UPDATE_WS_TOKEN" work_id "$PI_T_ID" 5 || return 1
    fi
}
pi_snap_guard() {
    [ "${PI_WS:-0}" = 1 ] || return 0
    [ "$(update_ws_id "$PI_STATE_ANCHOR")" = "$PI_STATE_ID" ] &&
        [ ! -L "$SNAP_DIR" ] && { [ ! -d "$SNAP_DIR" ] || update_ws_id "$SNAP_DIR" >/dev/null; } ||
        { UPDATE_WS_BOUND=mount; return 1; }
}
pi_ws_guard() {
    [ "${PI_WS:-0}" = 1 ] || return 0
    if [ "$(update_ws_id "$T")" != "$PI_T_ID" ] ||
        [ "$(update_ws_id "$PI_LIVE")" != "$PI_LIVE_ID" ]; then
        UPDATE_WS_BOUND=mount; pi_ws_fail; return 1
    fi
    update_ws_valid || pi_ws_fail
}

# Лок смены транспорта: занят — ждём (смена идёт секунды); не освободился — идём дальше, как ходил
# и пофайловый апдейтер: записи о держателе у лока нет, и мёртвый держатель запер бы обновление до
# ребута. Чужой лок НЕ снимаем.
pi_lock() {
    _pw=0
    while [ -e "$SWITCH_LOCK" ] && [ "$_pw" -lt "$LOCK_WAIT" ]; do sleep 2; _pw=$((_pw + 2)); done
    if [ -e "$SWITCH_LOCK" ]; then
        log "ВНИМАНИЕ: лок смены транспорта занят дольше ${LOCK_WAIT} с — продолжаю без него"
        return 0
    fi
    # Свой ПИД в локе и метка держателя потомкам (daemon-lib.sh::switch_work_alive): пустой лок панель (cgi hold_switch) не ждёт —
    # «держатель без пида, дальше как раньше», — и смена сервера посреди замены шла поверх СМЕШАННОГО набора (новый ipt-lib.sh при
    # прежнем awg_setup.sh: перезагрузку фаервола такой awg_setup поколением не отмечает, правила не переигрываются до тика сторожа;
    # хвост ревью с.96). С пидом панель ждёт конца замены, а лок установщика, убитого посреди неё, сторож снимает по мёртвому пиду
    # сразу, а не через SWITCH_STALE.
    ( set -C; echo $$ > "$SWITCH_LOCK" ) 2>/dev/null && { LOCK_MINE=1; ENODIA_SWITCH_HOLDER=$$; export ENODIA_SWITCH_HOLDER; }
    return 0
}

# --- 1. проверка источника до первой замены --------------------------------------------------------
pi_check_src() {
    [ -n "$SRC" ] && [ -d "$SRC" ] || { stop "нет каталога источника «$SRC»"; return 1; }
    [ -f "$SRC/$MAN" ] || { stop "в источнике нет $MAN"; return 1; }
    [ -f "$SRC/VERSION" ] || { stop "в источнике нет VERSION"; return 1; }
    [ -n "$(pi_code "$SRC/VERSION")" ] || { stop "в VERSION источника нет кода"; return 1; }
    lbl_commit_out "$T/man" pi_list "$SRC/$MAN" || { stop "не удалось записать список манифеста"; return 1; }
    [ -s "$T/man" ] || { stop "манифест источника пуст"; return 1; }
    : > "$T/new" || return 1
    while IFS= read -r _r || [ -n "$_r" ]; do
        update_ws_safe_rel "$_r" || { stop "путь вне белого списка в манифесте: $_r"; return 1; }
        if [ ! -f "$SRC/$_r" ]; then
            # Пакет обязан нести ВЕСЬ свой манифест (его собирал ПК). Снимок — нет: он хранит то, что
            # в тот момент лежало на диске, и пропажа файла тогда — не повод запирать откат.
            [ "$MODE" = rollback ] || { stop "в пакете нет файла из его же манифеста: $_r"; return 1; }
            log "в снимке нет $_r — оставляю текущий"
            continue
        fi
        if update_ws_exec_rel "$_r"; then
            sh -n "$SRC/$_r" 2>/dev/null || { stop "синтаксическая ошибка в $_r — ничего не заменено"; return 1; }
        fi
        printf '%s\n' "$_r" >> "$T/new" || { stop "не удалось записать список файлов"; return 1; }
    done < "$T/man"
    [ -s "$T/new" ] || { stop "в источнике нет ни одного файла набора"; return 1; }
    return 0
}

# --- 2. снимок установленного набора ---------------------------------------------------------------
# Что стоит сейчас: $T/old — СТАРЫЙ манифест (его нет — пути нового), $T/have — те его файлы, что есть на диске.
pi_have() {
    lbl_commit_out "$T/old" pi_list "$ENODIA_DIR/$MAN" || return 1
    [ -s "$T/old" ] || cp "$T/new" "$T/old" || return 1
    pi_have_names < "$T/old" > "$T/have"
}
pi_have_names() {
    while IFS= read -r _r || [ -n "$_r" ]; do
        update_ws_safe_rel "$_r" || continue
        if [ -f "$ENODIA_DIR/$_r" ]; then printf '%s\n' "$_r" || return 1; fi
    done
}
pi_cache_bins() {
    # Read the installed manifest before the swap. The incoming verifier knows
    # per-binary CPU requirements even when the outgoing cache lacks arch tags.
    _pi_gh="$ENODIA_DIR/gh-update.sh"
    [ -f "$_pi_gh" ] || return 0
    if [ "$MODE" = install ] && [ -f "$SRC/gh-update.sh" ]; then _pi_gh="$SRC/gh-update.sh"; fi
    sh "$_pi_gh" bin-status >/dev/null 2>&1 || :
}

pi_archive_names() { ls -1 "$SNAP_DIR" 2>/dev/null | grep '^[0-9]\{8\}-[0-9]\{6\}\.tar\.gz$'; }

pi_stage_bytes() (
    _psb_list=$(pi_list "$ENODIA_DIR/$MAN")
    [ -n "$_psb_list" ] || _psb_list=$(pi_list "$SRC/$MAN")
    _psb_have=$(printf '%s\n' "$_psb_list" | pi_have_names) || return 1
    if [ -z "$_psb_have" ]; then
        printf '%s\n' "$PI_WORK_B"
        return 0
    fi
    # Measure compressed bytes without staging an archive on either volume.
    # The guarded writes still recheck space when the snapshot is made or rotated.
    _psb_snap=$(
        exec 3>&1
        { printf '%s\n' "$_psb_have"; pi_snapshot_sums; } |
            { tar -czf - -C "$ENODIA_DIR" -T /dev/stdin 2>/dev/null || printf 'error\n' >&3; } |
            wc -c
    )
    case "$_psb_snap" in ''|*[!0-9]*) return 1 ;; esac
    _psb_saved=0
    if [ "$MODE" = install ]; then
        [ ! -L "$SNAP_DIR" ] || return 1
        _psb_saved=$(pi_archive_names | pi_saved_snap_kb) || return 1
    fi
    printf '%s\n' "$((PI_WORK_B + _psb_snap + _psb_saved * 1024))"
)

pi_snap_same_volume() (
    if [ -f "$SRC/store-lib.sh" ]; then . "$SRC/store-lib.sh"
    elif [ -f "$ENODIA_DIR/store-lib.sh" ]; then . "$ENODIA_DIR/store-lib.sh"
    else return 0
    fi
    # Budget both writes together when either filesystem identity is unknown.
    fs_same_volume "$SNAP_DIR" "$ENODIA_DIR" ||
        [ -z "$(fs_mount "$SNAP_DIR")" ] || [ -z "$(fs_mount "$ENODIA_DIR")" ]
)

# Credit only allocated blocks that unlinking the archives can release.
pi_archive_kb() (
    pi_archive_names | while IFS= read -r _par; do
        _par="$SNAP_DIR/$_par"
        [ -f "$_par" ] && [ ! -L "$_par" ] && stat -c '%h %b %B' "$_par" 2>/dev/null
    done | awk '$1 == 1 {bytes += $2*$3} END {printf "%.0f", int(bytes/1024)}'
)

# Budget the uncompressed tar plus per-file headers/long names and gzip overhead.
# Check after unpacking the package and leave 16 MiB of physical headroom on 128 MiB routers.
pi_ram_ok() {
    _prneed=$(while IFS= read -r _prfile; do
        stat -c %s "$ENODIA_DIR/$_prfile" || printf 'unknown\n'
    done < "$T/have" | awk '/^[0-9]+$/ { kb += int(($1+1023)/1024) + 12; next }
        { bad=1 } END { if (!bad && NR) printf "%.0f", kb*1.01+64 }')
    pi_ram_room "$_prneed"
}

pi_ram_room() {
    if [ "${PI_WS:-0}" = 1 ]; then
        _prr_used=0
        pi_ws_guard || return 1
        if [ "$T" = "$UPDATE_WS_DIR/work" ]; then
            update_ws_grow "$(($1 * 1024))" || pi_ws_fail
        else
            _prr_used=$(update_ws_used "$T") || return 1
            update_ws_room "$T" "$PI_T_KIND" "$(($1 * 1024))" "$((_prr_used + ${UPDATE_WS_RAM_BASE:-0}))" || pi_ws_fail
        fi
        return $?
    fi
    _prtmp=$(pi_free_kb "$T")
    _prmem=$(awk '/^MemAvailable:/ {avail=$2} /^MemFree:/ {free=$2}
        END {print avail == "" ? free : avail}' /proc/meminfo)
    case "$1:$_prtmp:$_prmem" in *[!0-9:]*|:*|*::*|*:) ;;
        *) [ "$_prtmp" -ge "$1" ] && [ "$_prmem" -ge "$(($1 + 16384))" ] && return 0 ;;
    esac
    stop "не хватает ОЗУ или места в /tmp для временной копии — освободите память и повторите"
    return 1
}

pi_snapshot_sums() { if [ -f "$ENODIA_DIR/$SUMS" ]; then printf '%s\n' "$SUMS"; fi; }

# Кладёт путь снимка в SNAP.
pi_snapshot() {    # $1 = destination file · $2 = ram (check capacity first)
    pi_have
    [ -s "$T/have" ] || { stop "на роутере не нашлось ни одного файла установленного набора — снимать нечего"; return 1; }
    # Суммы установленного пакета едут в снимке: откат обязан вернуть и их, иначе «Целостность» сверяла бы
    # возвращённый набор с суммами того, от которого откатились.
    pi_snapshot_sums >> "$T/have" || return 1
    if [ "${PI_WS:-0}" = 1 ]; then
        _pis_bytes=
        pi_ws_guard || return 1
        # Count the actual compressed stream. A raw-size estimate would reject
        # a package and its compressible rescue on the 8 MiB fallback.
        _pis_bytes=$( (tar -czf - -C "$ENODIA_DIR" -T "$T/have" || : > "$T/snapshot-error") | wc -c )
        [ ! -e "$T/snapshot-error" ] && [ "$_pis_bytes" -gt 0 ] || return 1
        pi_ram_room "$(( (_pis_bytes + 8191) / 1024 ))" || return 1
        (tar -czf - -C "$ENODIA_DIR" -T "$T/have" || : > "$T/snapshot-error") |
            update_ws_capture "$((_pis_bytes + 4096))" "$1.part" || return 1
        [ ! -e "$T/snapshot-error" ] && [ -s "$1.part" ] && pi_ws_guard || return 1
        mv -f "$1.part" "$1" || return 1
        SNAP=$1
        _pisn=$(wc -l < "$T/have"); prog_count "$_pisn" "$_pisn"
        return 0
    fi
    if [ "$2" = ram ]; then pi_ram_ok || return 1; fi
    mkdir -p "$(dirname "$1")" 2>/dev/null
    if ! tar -czf "$1.part" -C "$ENODIA_DIR" -T "$T/have" 2>/dev/null || [ ! -s "$1.part" ]; then
        rm -f "$1.part"
        stop "не удалось снять снимок установленного набора (нет места на $(dirname "$1")?) — ничего не заменено"
        return 1
    fi
    mv -f "$1.part" "$1" || { rm -f "$1.part"; stop "снимок не лёг на место — ничего не заменено"; return 1; }
    SNAP="$1"
    _pisn=$(wc -l < "$T/have" 2>/dev/null | tr -cd '0-9'); prog_count "${_pisn:-0}" "${_pisn:-0}"   # «N файлов — откат вернёт их»
    return 0
}

# Снять все снимки, кроме $1 (пусто — все). Не «N самых свежих по имени»: имя — время снятия, а часы на этих
# роутерах прыгают (RTC нет, на буте они стоят на mtime файла) — только что снятый снимок мог бы получить имя
# «старше» прежнего и уйти под ротацию вместо него.
pi_rotate() {
    pi_ws_guard || return 1
    pi_snap_guard || return 1
    [ -d "$SNAP_DIR" ] || return 0
    # Недописанный снимок (питание пропало или `kill -9` посреди tar) — ~1 МБ на флеше навсегда: регулярка ниже его не видит, а
    # clean.sh в каталог снимков не заглядывает (ревью ветки, круг 2). Лок установки держим мы — чужого `.part` здесь быть не может.
    _prc=0
    rm -f "$SNAP_DIR"/*.tar.gz.part 2>/dev/null || _prc=1
    pi_archive_names > "$T/snaps" || true
    while IFS= read -r _s || [ -n "$_s" ]; do
        [ -n "$_s" ] || continue
        [ "$SNAP_DIR/$_s" = "$1" ] && continue
        if rm -f "$SNAP_DIR/$_s"; then log "снят прежний снимок: ${_s%.tar.gz}"
        else _prc=1; fi
    done < "$T/snaps"
    return "$_prc"
}

pi_saved_snap_kb() {
    while IFS= read -r _psname; do
        [ -f "$SNAP_DIR/$_psname" ] && [ ! -L "$SNAP_DIR/$_psname" ] &&
            stat -c %s "$SNAP_DIR/$_psname" || printf 'unknown\n'
    done | awk '/^[0-9]+$/ { kb += int(($1+1023)/1024) + 4; next }
        { bad=1 } END { if (bad) exit 1; printf "%.0f", kb }'
}

pi_save_snaps() {
    pi_snap_guard || return 1
    [ -d "$SNAP_DIR" ] || return 0
    pi_archive_names > "$T/save-list" || :
    [ -s "$T/save-list" ] || return 0
    _psave_kb=$(pi_saved_snap_kb < "$T/save-list") || return 1
    pi_ram_room "$_psave_kb" || return 1
    mkdir "$T/saved-snaps" || return 1
    while IFS= read -r _psname; do
        pi_ws_guard || return 1
        [ -f "$SNAP_DIR/$_psname" ] && [ ! -L "$SNAP_DIR/$_psname" ] || return 1
        cp -p "$SNAP_DIR/$_psname" "$T/saved-snaps/$_psname" || return 1
    done < "$T/save-list"
    PI_SAVED_SNAPS=1
}

pi_abort_snapshots() {
    [ -n "$T" ] || return 0
    if [ -n "${PI_T_ID:-}" ] && [ "$(update_ws_id "$T")" != "$PI_T_ID" ]; then return 1; fi
    if [ -n "$PI_PENDING_SNAP" ] || [ "$PI_TIGHT_CREATED" = 1 ] || [ "$PI_SAVED_SNAPS" = 1 ]; then
        pi_snap_guard || return 1
    fi
    _pabort_rc=0
    if [ -n "$PI_PENDING_SNAP" ]; then
        rm -f "$PI_PENDING_SNAP.part" "$PI_PENDING_SNAP" || _pabort_rc=1
        [ "$_pabort_rc" != 0 ] || PI_PENDING_SNAP=
    fi
    if [ "$PI_TIGHT_CREATED" = 1 ]; then
        if rm -f "$SNAP_DIR/.tight-flash"; then PI_TIGHT_CREATED=0
        else _pabort_rc=1; fi
    fi
    if [ "$PI_SAVED_SNAPS" = 1 ]; then
        if update_ws_restore_snaps "$SNAP_DIR" "$T"; then PI_SAVED_SNAPS=0
        else _pabort_rc=1; fi
    fi
    if [ "$_pabort_rc" = 0 ] && [ "$PHASE" != swap ] && [ "${PI_KEEP:-0}" != 1 ]; then
        pi_clear_pending
    fi
    return "$_pabort_rc"
}

pi_snapshot_fits() {    # $1 = reclaim credit on the snapshot volume
    [ -z "$_psfree" ] || [ "$((_psfree + $1))" -ge "$_psneed" ] || return 1
    [ "$_pssame" = 0 ] || pi_space_ok 0 "$((_pscopy_kb - $1))"
}

pi_public_snapshot() {
    pi_snap_guard || { pi_ws_fail; return 1; }
    pi_snapshot "$T/snap.tar.gz" ram || return 1
    _pscopy_kb=0
    if ! fs_same_volume "$SNAP" "$SNAP_DIR"; then
        _pscopy_kb=$(stat -c %s "$SNAP") || return 1
        _pscopy_kb=$(((_pscopy_kb + 1023) / 1024))
    fi
    _psneed=$_pscopy_kb
    [ "$_psneed" -ge "$UPDATE_SWAP_MINFREE_KB" ] || _psneed=$UPDATE_SWAP_MINFREE_KB
    _psfree=$(pi_free_kb "$SNAP_DIR")
    case "$_psfree" in *[!0-9]*) _psfree="" ;; esac
    _pssame=0
    pi_snap_same_volume && _pssame=1
    if ! pi_snapshot_fits 0; then
        _pscredit=$(pi_archive_kb)
        if [ "${_pscredit:-0}" -le 0 ] || ! pi_snapshot_fits "$_pscredit"; then
            if [ -n "$_psfree" ] && [ "$((_psfree + ${_pscredit:-0}))" -lt "$_psneed" ]; then
                stop "на томе настроек свободно ${_psfree} КБ — снимок для отката не ляжет; освободите место и повторите"
            else
                stop "не хватает места для снимка и замены файлов — освободите место и повторите"
            fi
            return 1
        fi
        ROTATED=1
    fi
    mkdir -p "$SNAP_DIR" && chmod 700 "$SNAP_DIR" || return 1
    # Clock jumps and same-second retries can collide with an existing rollback point.
    _psn="$SNAP_DIR/$(date +%Y%m%d-%H%M%S).tar.gz"
    _pst=0
    while [ -e "$_psn" ]; do
        [ "$_pst" -ge 5 ] && { stop "не выбрать имя снимка (часы стоят?) — ничего не заменено"; return 1; }
        sleep 1; _pst=$((_pst + 1)); _psn="$SNAP_DIR/$(date +%Y%m%d-%H%M%S).tar.gz"
    done
    if [ "$ROTATED" = 1 ]; then
        pi_save_snaps || { stop "не удалось заменить прежние точки отката"; return 1; }
        pi_mark_pending rotate || { stop "не удалось записать журнал восстановления"; return 1; }
        pi_rotate "" || { stop "не удалось заменить прежние точки отката"; return 1; }
        sync 2>/dev/null
    fi
    PI_PENDING_SNAP="$_psn"
    pi_mark_pending rotate || { stop "не удалось записать журнал восстановления"; return 1; }
    pi_ws_guard && pi_snap_guard || return 1
    # The journal already owns the destination. On the staging volume an
    # atomic rename publishes the rescue without allocating a second copy.
    if [ "$_pscopy_kb" = 0 ]; then
        mv -f "$SNAP" "$_psn"
    else
        cp "$SNAP" "$_psn.part" && mv -f "$_psn.part" "$_psn"
    fi || {
        stop "снимок не лёг на место — ничего не заменено"
        return 1
    }
    SNAP="$_psn"
    log "снимок для отката: ${SNAP##*/}"
    return 0
}

# Изменит ли установка ХОТЬ ЧТО-ТО? Та же сверка, что у замены (cmp по файлу) и у удалений (старый манифест против нового), —
# без записи. Не изменит (переустановка той же версии) — снимок не нужен вовсе: прежде его снимали и тут же стирали (~1 МБ записи на
# флеш, смонтированный `sync`), а при нехватке места ротация успевала унести прежнюю точку отката (ревью ветки, круг 2).
pi_changed() {
    while IFS= read -r _r || [ -n "$_r" ]; do
        { [ -f "$ENODIA_DIR/$_r" ] && cmp -s "$SRC/$_r" "$ENODIA_DIR/$_r" 2>/dev/null; } || return 0
    done < "$T/new"
    [ -s "$T/old" ] || return 1
    grep -vxF -f "$T/man" "$T/old" > "$T/gone0" || true
    while IFS= read -r _r || [ -n "$_r" ]; do
        [ -n "$_r" ] || continue
        update_ws_safe_rel "$_r" || continue
        [ -f "$ENODIA_DIR/$_r" ] && return 0
    done < "$T/gone0"
    return 1
}

# --- 5. возврат снимка при сбое посреди замены -------------------------------------------------------
pi_restore() {
    if [ -n "${PI_T_ID:-}" ] && { [ "$(update_ws_id "$T")" != "$PI_T_ID" ] ||
        [ "$(update_ws_id "$PI_LIVE")" != "$PI_LIVE_ID" ]; }; then
        stop "том возврата недоступен"; return 1
    fi
    # Свежая установка: возвращать нечего — снимаем положенное, и роутер остаётся таким, каким был до нас.
    if [ "$FRESH" = 1 ]; then
        update_ws_restore_swap "$ENODIA_DIR" "" "$T" 1
        log "свежая установка не легла — положенное снято, роутер как до установки"
        log "итог: заменено 0, удалено 0"
        return 0
    fi
    log "возвращаю снимок ${SNAP##*/} — набор не должен остаться смешанным"
    if update_ws_restore_swap "$ENODIA_DIR" "$SNAP" "$T" 0; then
        # H5: automatic self-return to a pre-image snapshot converts installed images best-effort, never blocking recovery.
        if [ -f "$PI_HERE/gh-update.sh" ] &&
            { [ ! -f "$ENODIA_DIR/store-lib.sh" ] || ! grep -q '^img_ensure()' "$ENODIA_DIR/store-lib.sh" 2>/dev/null; }; then
            ENODIA_IMG_MOVE_SWHELD="$((LOCK_MINE || DL_HOLD_MINE))" ENODIA_DIR="$PI_HERE" sh "$PI_HERE/gh-update.sh" img-to-upx "$ENODIA_DIR" "$TAG" best-effort || :
        fi
        log "снимок возвращён — работает прежняя версия"
        log "итог: заменено 0, удалено 0"
        return 0
    fi
    stop "снимок вернуть НЕ удалось — набор файлов смешанный; повторите обновление или переустановите с компьютера"
    return 1
}

# Keep the public recovery point if self-restore failed or if it is the only point after main's rotation retry.
pi_restore_swap() {
    trap '' INT TERM
    PHASE=""
    if ! pi_restore; then
        pi_keep_rescue
        log "сохранён рабочий каталог возврата: $T"
        return 1
    fi
    pi_clear_pending
    [ "$MODE" = install ] && [ "$FRESH" = 0 ] && [ "$RAM_ONLY" = 0 ] || return 0
    if [ "$ROTATED" = 1 ]; then log "прежние снимки сняты ради места — точка отката: этот набор (${SNAP##*/})"
    else rm -f "$_psn" 2>/dev/null; fi
}

# --- 3–4. замена и удаление ---------------------------------------------------------------------------
pi_emit_order() {
    _peo_idx=0
    while IFS= read -r _peo_r || [ -n "$_peo_r" ]; do
        [ -n "$_peo_r" ] || continue
        if [ "$_peo_r" = 'web/index.html' ]; then _peo_idx=1; continue; fi
        printf '%s\n' "$_peo_r" || return 1
    done < "$T/new"
    if [ "$_peo_idx" = 1 ]; then printf '%s\n' 'web/index.html' || return 1; fi
    return 0
}
pi_order_complete() {
    awk 'NR==FNR{a[$0]++;n++;next} {if(--a[$0]<0)exit 1;m++} END{if(n!=m || n==0) exit 1}' "$T/new" "$T/order" 2>/dev/null
}
pi_emit_gone() {
    awk 'NR==FNR{m[$0]=1;next} !($0 in m)' "$T/man" "$T/old"
}
pi_prepare_swap() {
    : > "$T/absent" || { stop "не удалось подготовить журнал новых файлов"; return 1; }
    # Порядок: всё, кроме страницы, потом страница. Checked sink + complete-order check before first rename.
    if ! lbl_commit_out "$T/order" pi_emit_order || ! pi_order_complete; then
        stop "не удалось записать полный список замен — ничего не заменено"
        return 1
    fi
    if [ -s "$T/old" ]; then
        if ! lbl_commit_out "$T/gone" pi_emit_gone; then
            stop "не удалось записать список удаляемых файлов — ничего не заменено"
            return 1
        fi
    else
        : > "$T/gone" || { stop "не удалось подготовить список удаляемых файлов"; return 1; }
    fi
}
pi_swap() {
    NREP=0; NDEL=0
    # «N of M» for the screen: every file the loop passes counts, the unchanged ones too — the screen asks how far the swap went,
    # not how much it wrote. About twenty writes a swap whatever M is: the panel asks every 2 s, and a write per file is a fork more
    # per file on the slowest stage (the swap on a USB drive).
    _pim=$(wc -l < "$T/order" 2>/dev/null | tr -cd '0-9'); _pim=${_pim:-0}; _pin=0; _pik=$((_pim / 20 + 1))
    prog_stage swap; prog_count 0 "$_pim"
    while IFS= read -r _r || [ -n "$_r" ]; do
        pi_ws_guard || return 1
        _pin=$((_pin + 1))
        if [ $((_pin % _pik)) = 0 ]; then prog_count "$_pin" "$_pim"; fi
        # Путь проверен при чтении манифеста, но между проверкой и записью список лежал файлом — перепроверка стоит ноль.
        update_ws_safe_rel "$_r" || { stop "путь вне белого списка в списке замен: $_r"; return 1; }
        _s="$SRC/$_r"; _d="$ENODIA_DIR/$_r"
        _m=644; update_ws_exec_rel "$_r" && _m=755
        if [ -f "$_d" ] && cmp -s "$_s" "$_d" 2>/dev/null; then
            chmod "$_m" "$_d" 2>/dev/null
            continue
        fi
        if [ ! -f "$_d" ]; then
            printf '%s\n' "$_r" >> "$T/absent" || { stop "не записался журнал новых файлов"; return 1; }
        fi
        mkdir -p "$(dirname "$_d")" 2>/dev/null
        if [ "${PI_WS:-0}" = 1 ] &&
            { [ -L "$_d" ] || [ -L "$_d.new" ] || ! update_ws_id "${_d%/*}" >/dev/null; }; then
            UPDATE_WS_BOUND=mount; pi_ws_fail; return 1
        fi
        if cp "$_s" "$_d.new" 2>/dev/null && chmod "$_m" "$_d.new" 2>/dev/null && mv -f "$_d.new" "$_d" 2>/dev/null; then
            NREP=$((NREP + 1))
        else
            rm -f "$_d.new" 2>/dev/null
            stop "не записался $_r (нет места? накопитель пропал?)"
            return 1
        fi
    done < "$T/order"
    # Удаления: было в старом манифесте, нет в новом. Сверяем с манифестом ЦЕЛИКОМ, а не с тем, что
    # нашлось в источнике: файл, которого нет в снимке, остаётся прежним, а не исчезает. Манифест не пуст
    # (проверено выше) — `grep -f` с пустым файлом совпал бы со всем.
    if [ -s "$T/old" ]; then
        while IFS= read -r _r || [ -n "$_r" ]; do
            pi_ws_guard || return 1
            [ -n "$_r" ] || continue
            update_ws_safe_rel "$_r" || continue
            [ -f "$ENODIA_DIR/$_r" ] || continue
            if rm -f "$ENODIA_DIR/$_r" 2>/dev/null; then NDEL=$((NDEL + 1)); log "снят файл прежней версии: $_r"
            else stop "не удалось снять $_r"; return 1; fi
        done < "$T/gone"
    fi
    prog_count "$_pin" "$_pim" "$NDEL"
    return 0
}

pi_reap_probes() {   # freed blocks become visible to the next measure: pi_free_kb syncs first
    for _pp_file in "$ENODIA_DIR"/.enodia-space-probe.*; do
        [ -f "$_pp_file" ] || continue
        _pp_pid=${_pp_file##*.}
        case "$_pp_pid" in
            ''|*[!0-9]*|"$$") ;;  # The current installer has yet to create its probe.
            *) pid_runs "$_pp_pid" '(^|[ /])pkg-install\.sh( |$)' && continue ;;
        esac
        rm -f "$_pp_file" 2>/dev/null
    done
    return 0
}

pi_space_ok() {    # $1 = allow RAM-only reclaim; $2 = projected snapshot cost on the code volume, if any
    pi_ws_guard || return 1
    pi_reap_probes
    _pf=$(pi_free_kb "$ENODIA_DIR"); case "$_pf" in ''|*[!0-9]*) return 0 ;; esac
    update_ws_swap_measure "$SRC" < "$T/new"
    _pbig=$UPDATE_WS_SWAP_FILE
    _pneed=$(update_ws_swap_need_kb "$UPDATE_WS_SWAP_BYTES")
    UPDATE_WS_CODE_KB=$_pneed
    _pnet=$((_pf - ${2:-0}))
    [ "$_pnet" -ge "$_pneed" ] && return 0
    _pcredit=0
    if [ "$1" = 1 ] && pi_snap_same_volume; then _pcredit=$(pi_archive_kb); fi
    _pcredit=${_pcredit:-0}
    _pnet=$((_pnet + _pcredit))
    [ "$_pnet" -ge "$_pneed" ] && return 0
    # UBIFS can store a compressible replacement in less space than its raw size.
    # Require a measured allocation and keep the full reserve after net growth.
    _pother=$(((UPDATE_WS_SWAP_GROWTH - UPDATE_WS_SWAP_PROBE_GROWTH + 1023) / 1024))
    _pgrowth=$(((UPDATE_WS_SWAP_GROWTH + 1023) / 1024))
    _pother_overlap=$(((UPDATE_WS_SWAP_OTHER + 1023) / 1024))
    if [ "$_pnet" -ge "$UPDATE_SWAP_MINFREE_KB" ] && [ -n "$_pbig" ]; then
        if [ "$_pcredit" -gt 0 ]; then
            # The RAM-only path measures after rotation, when these blocks are available.
            [ "$((_pnet - _pgrowth))" -ge "$UPDATE_SWAP_MINFREE_KB" ] && return 0
        else
            _pprobe="$ENODIA_DIR/.enodia-space-probe.$$"
            _pf2=
            if cp "$SRC/$_pbig" "$_pprobe" 2>/dev/null && sync 2>/dev/null; then
                _pf2=$(pi_free_kb "$ENODIA_DIR")
            fi
            rm -f "$_pprobe" 2>/dev/null || { stop 'не удалось снять пробную копию'; return 1; }
            _pprobe=
            # The next projection or swap must see these blocks as free on UBIFS.
            sync 2>/dev/null
            case "$_pf2" in
                ''|*[!0-9]*) ;;
                *)
                    _pdelta=$((_pf - _pf2))
                    if [ "$_pdelta" -gt 0 ] && [ "$((_pnet - _pdelta - _pother))" -ge 256 ]; then
                        # Scale the measured allocation by the compressed-size change.
                        _old_gz=$(gzip -c "$ENODIA_DIR/$_pbig" 2>/dev/null | wc -c)
                        _new_gz=$(gzip -c "$SRC/$_pbig" 2>/dev/null | wc -c)
                        _gz_growth_kb=0
                        if [ "$_old_gz" -eq 0 ] || [ "$_new_gz" -eq 0 ]; then
                            _gz_growth_kb=$_pdelta
                        elif [ "$_new_gz" -gt "$_old_gz" ]; then
                            _gz_growth_kb=$(( (_pdelta * (_new_gz - _old_gz) + _new_gz - 1) / _new_gz ))
                        fi
                        _gz_growth_kb=$((_gz_growth_kb + _pother))
                        [ "$_pgrowth" -ge "$_gz_growth_kb" ] || _pgrowth=$_gz_growth_kb
                        [ "$((_pnet - _pgrowth))" -ge "$UPDATE_SWAP_MINFREE_KB" ] &&
                            [ "$((_pnet - _pgrowth - _pother_overlap))" -ge 256 ] && return 0
                    fi
                    ;;
            esac
        fi
    fi
    [ -n "$2" ] || stop "на томе кода свободно ${_pf} КБ, нужно ≥ ${_pneed} — освободите место («Роутер» → «Место и накопитель») и повторите"
    return 1
}

# --- 6. установщик новой версии ------------------------------------------------------------------------
pi_run_installer() {
    [ -f "$ENODIA_DIR/install.sh" ] || { log "ВНИМАНИЕ: в наборе нет install.sh — cron и бутстрап не пересобраны"; return 1; }
    log "запускаю установщик версии $(pi_name "$ENODIA_DIR/VERSION") (режим «только панель»: транспорт и его правила не трогает)…"
    if [ "${PI_WS:-0}" = 1 ]; then
        ( cd "$ENODIA_DIR" && INSTALL_PROTO=none INSTALL_FROM_PKG=1 sh ./install.sh
          echo $? > "$T/installer-exit" ) 2>&1 |
            ( head -c 131072 > "$T/inst"; cat >/dev/null )
        _pir=$(cat "$T/installer-exit" 2>/dev/null) || _pir=1
    else
        ( cd "$ENODIA_DIR" && INSTALL_PROTO=none INSTALL_FROM_PKG=1 sh ./install.sh ) > "$T/inst" 2>&1
        _pir=$?
    fi
    # Вывод установщика — СВОИМ файлом, а не в журнал обновления: его ~40 строк вытеснили бы из журнала экрана (последние 60
    # строк) то, что человеку важно, — подпись, замены, итог. В журнал — одна строка, а при сбое — хвост с причиной. Цвета
    # старого установщика (он не знает INSTALL_FROM_PKG) — мусор, снимаем.
    tr -d '\033' < "$T/inst" | sed 's/\[[0-9;]*m//g' > "$INST_LOG" 2>/dev/null
    # Установка с ПК (PKG_INSTALL_VERBOSE) показывает его ЦЕЛИКОМ: там это не журнал экрана, а консоль человека, и его
    # строки (нет интернета, прежняя версия рядом) — ответ, а не шум.
    if [ -n "$PKG_INSTALL_VERBOSE" ]; then sed 's/^/  | /' "$INST_LOG" 2>/dev/null; fi
    if [ "$_pir" = 0 ]; then
        log "установщик отработал (его журнал: $INST_LOG)"
    elif [ -n "$PKG_INSTALL_VERBOSE" ]; then
        log "установщик кончился ошибкой (его журнал: $INST_LOG)"
    else
        log "последние строки установщика ($INST_LOG):"
        tail -n 8 "$INST_LOG" 2>/dev/null | sed 's/^/  | /'
    fi
    return "$_pir"
}

cmd_install() {
    pi_ws_open || { pi_ws_fail; return 1; }
    pi_gate || return 1
    if [ "${PI_WS:-0}" = 1 ] && [ -f "${UPDATE_RECOVERY_FILE:-}" ] && command -v update_ws_recover >/dev/null 2>&1; then
        update_ws_recover || { stop "не удалось завершить восстановление прежней установки"; return 1; }
    fi
    prog_stage chk        # the updater's checks go on here (manifest, paths, syntax) — the same stage, its time counts on
    pi_check_src || return 1
    _nn=$(pi_name "$SRC/VERSION"); _nc=$(pi_code "$SRC/VERSION")
    if [ "$MODE" = rollback ] && [ -f "$ENODIA_DIR/ks-lib.sh" ]; then
        . "$ENODIA_DIR/ks-lib.sh"
        ks_downgrade_gate "$_nn" '' check "$SRC" || return 1
        PI_KS_DOWNGRADE=1
    fi
    _on=$(pi_name "$ENODIA_DIR/VERSION"); _oc=$(pi_code "$ENODIA_DIR/VERSION")
    # The installed version could have changed while the updater was staging the package.
    if [ -n "$PKG_RETRY_CODE" ] && [ "$PKG_RETRY_CODE" != "$_oc" ]; then
        stop "версия для повторной установки изменилась — проверьте обновления снова"; return 1
    fi
    prog_ver "${_on:-?}" "${_oc:-0}" "${_nn:-?}" "${_nc:-0}"
    if [ -n "$_oc" ]; then
        log "ставлю ${_nn:-?} (код ${_nc:-?}) поверх ${_on:-?} (код ${_oc:-?})"
    else
        log "ставлю ${_nn:-?} (код ${_nc:-?}) — прежней версии на роутере нет"
    fi
    if [ "$MODE" = install ]; then
        pi_have
        if [ -s "$T/have" ]; then
            if ! pi_changed; then NOSNAP=1
            elif [ "$UPDATE_WS_RAM_RESCUE" = 1 ]; then RAM_ONLY=1
            fi
        fi
    fi
    # Equal files skip the adjacent copies that the swap-space gate budgets for.
    [ "$NOSNAP" = 1 ] || pi_space_ok "$RAM_ONLY" || return 1
    prog_stage snap
    if [ "$MODE" = rollback ]; then
        if [ -f "$ENODIA_DIR/gh-update.sh" ] && [ "$(sh "$ENODIA_DIR/gh-update.sh" bin-arch)" = armv7sf ]; then
            pi_cache_bins
        fi
        # Снимок текущего — только для самовозврата, в ОЗУ: сохранять его незачем, а ротация унесла
        # бы тот самый снимок, к которому откатываемся.
        pi_snapshot "$T/cur.tar.gz" || return 1
    else
        # Снимки пофайлового апдейтера — несжатые копии по ~3 МБ в каталоге кода, откатывать к ним
        # новый путь не умеет. Убираем ДО снимка: на 20-МБ флеше это и есть место под него.
        pi_ws_guard || return 1
        if [ -d "$LEGACY_SNAP" ]; then rm -rf "$LEGACY_SNAP" && log "сняты снимки прежнего апдейтера ($LEGACY_SNAP)"; fi
        if [ ! -s "$T/have" ]; then
            # ОБНОВЛЕНИЕ, НЕ НАШЕДШЕЕ НАБОРА, — АНОМАЛИЯ, а не свежая установка (ревью ветки, круг 1): каталог кода мог уехать
            # на накопитель, пока апдейтер качал пакет, — и мы поставили бы вторую, пустую систему на флеш. Свежую установку
            # делает только ПК; апдейтер (и откат) зовёт нас с PKG_NEED_PRIOR=1.
            if [ "$PKG_NEED_PRIOR" = 1 ]; then
                stop "в $ENODIA_DIR нет установленного набора — обновление не ставит систему с нуля; ничего не заменено"
                return 1
            fi
            # СВЕЖАЯ — ТОЛЬКО ЕСЛИ СИСТЕМА НЕ ЖИВЁТ В ДРУГОМ МЕСТЕ (ревью ветки, круг 2). Каталоги ПК называет ДО заливки, и смена
            # раскладки в это окно (панель во второй вкладке) оставляла прежний каталог кода пустым: мы ставили вторую, пустую систему,
            # install.sh переводил на неё cron и бутстрап, а настройки на накопителе сиротели. Где система — знает бутстрап.
            if [ -f "$ENODIA_BOOT/boot.sh" ]; then
                _pbd=$(sh "$ENODIA_BOOT/boot.sh" paths 2>/dev/null | sed -n 's/^dir=//p' | head -n 1)
                if [ -n "$_pbd" ] && [ "$_pbd" != "$ENODIA_DIR" ]; then
                    stop "система живёт в $_pbd, а ставят в $ENODIA_DIR — ничего не заменено; проверьте снова и повторите"
                    return 1
                fi
            fi
            # Прежние снимки (от удалённой системы) не трогаем: не наш набор — не наше решение.
            FRESH=1
            log "свежая установка: прежнего набора нет — снимать нечего, отката у неё не будет"
        elif [ "$NOSNAP" = 1 ]; then
            prog_flag same
            log "набор не изменился — снимок не нужен, точка отката прежняя"
        elif [ "$RAM_ONLY" = 1 ]; then
            pi_cache_bins
            prog_flag ram
            pi_snapshot "$T/cur.tar.gz" ram || return 1
        else
            pi_cache_bins
            pi_public_snapshot || return 1
        fi
    fi
    if [ "$RAM_ONLY" = 1 ]; then
        # The carrier owner checks for a live watchdog or heal before and after taking the swap lock.
        if ! { command -v switch_hold >/dev/null 2>&1 && switch_hold "$SWITCH_LOCK" "$LOCK_WAIT"; }; then
            stop "не удалось взять лок смены транспорта — повторите обновление позже"
            return 1
        fi
        pi_snap_guard || { pi_ws_fail; return 1; }
        mkdir -p "$SNAP_DIR" 2>/dev/null; chmod 700 "$SNAP_DIR" 2>/dev/null
        pi_save_snaps || { stop "не удалось сохранить прежние точки отката"; return 1; }
        # Record the reason before unlinking. Status only uses it when no archive exists.
        if [ ! -e "$SNAP_DIR/.tight-flash" ]; then
            PI_TIGHT_CREATED=1
        fi
        pi_mark_pending rotate || { stop "не удалось записать журнал восстановления"; return 1; }
        if [ "$PI_TIGHT_CREATED" = 1 ]; then
            touch "$SNAP_DIR/.tight-flash" || return 1
        fi
        if ! pi_rotate ""; then
            stop "не удалось снять прежние точки отката — обновление отменено"
            return 1
        fi
        sync 2>/dev/null
        pi_space_ok || return 1
    else
        pi_lock
        if [ "$MODE" = install ] && [ -n "$SNAP" ]; then
            # The newly written snapshot can consume space on the code volume.
            sync 2>/dev/null
            if ! pi_space_ok; then return 1; fi
        fi
    fi
    if [ "$MODE" = rollback ]; then
        [ "$LOCK_MINE" = 1 ] || { stop "не удалось взять лок смены транспорта"; return 1; }
        if [ -f "$ENODIA_DIR/slots.sh" ]; then
            PI_REGISTRY_LOCK=$(sh "$ENODIA_DIR/slots.sh" hold-registry "$$") &&
                [ -n "$PI_REGISTRY_LOCK" ] && [ "$(cat "$PI_REGISTRY_LOCK/pid")" = "$$" ] ||
                { stop "реестр выходов занят — повторите откат"; return 1; }
        fi
        if [ -s "$ENODIA_STATE/.transport" ] || [ -s "$ENODIA_STATE/.slots" ]; then
            sh "$ENODIA_DIR/transport.sh" rollback-guard "$T/man" || return 1
        fi
        [ "$PI_KS_DOWNGRADE" = 0 ] || ks_downgrade_gate "$_nn" '' handoff "$SRC" || return 1
        # H5: manual rollback to a pre-image snapshot must convert installed images to verified UPX first.
        if [ -f "$ENODIA_DIR/gh-update.sh" ]; then
            sh "$ENODIA_DIR/gh-update.sh" img-to-upx "$SRC" rollback strict || return 1
        fi
        # A SOCKS-era plugin cannot retire a native interface or its staging journal.
        if grep -q '^    owned)' "$ENODIA_DIR/transport-trusttunnel.sh" 2>/dev/null &&
           ! grep -q '^    owned)' "$SRC/transport-trusttunnel.sh" 2>/dev/null; then
            [ -n "$PI_REGISTRY_LOCK" ] || { stop 'не удалось взять лок реестра выходов'; return 1; }
            . "$ENODIA_DIR/label-lib.sh" || return 1
            lbl_lock_take /tmp/enodia-tt-downgrade.lock '(gh-update|pkg-install)\.sh' || return 1
            PI_TT_LOCK=/tmp/enodia-tt-downgrade.lock
            tt_retire_native || { stop 'не удалось снять интерфейсы TrustTunnel — откат отменён'; return 1; }
        fi
    fi
    if [ "$MODE" = rollback ] && grep -q '^    downgrade-fallbacks)' "$ENODIA_DIR/slots.sh" 2>/dev/null &&
       ! grep -q '^    slot-plan)' "$SRC/slots.sh" 2>/dev/null; then
        [ "$LOCK_MINE" = 1 ] || [ "$DL_HOLD_MINE" = 1 ] || { stop 'не удалось взять лок смены транспорта'; return 1; }
        . "$ENODIA_DIR/label-lib.sh"
        lbl_lock_take /tmp/enodia-fallback-handover.lock '(gh-update|pkg-install)\.sh' || return 1
        PI_FALLBACK_LOCK=/tmp/enodia-fallback-handover.lock
        sh "$ENODIA_DIR/slots.sh" downgrade-fallbacks || { stop 'не удалось убрать цепочки запасных выходов'; return 1; }
    fi
    # Admit install-log RAM growth BEFORE replacing any live file.
    if [ "${PI_WS:-0}" = 1 ]; then
        pi_ram_room 128 || return 1
    fi
    pi_prepare_swap || return 1
    # Без снимка (набор не менялся) возвращать нечем — и незачем: замена свелась бы к правам. Сбой в такой замене — гонка с чужой
    # записью, и честнее сказать о ней, чем «вернуть» несуществующий снимок.
    if [ "$NOSNAP" != 1 ]; then
        PHASE=swap PI_PENDING_SNAP= PI_SAVED_SNAPS=0 PI_TIGHT_CREATED=0
        pi_mark_pending swap || { PHASE=""; stop "не удалось записать журнал восстановления"; return 1; }
    fi
    if ! pi_swap; then
        [ "$NOSNAP" = 1 ] || pi_restore_swap
        PHASE=""
        # On an incompatible abort, EXIT drops the fallback lock before reopening killswitch admission.
        [ -n "${KS_HANDOFF_PID:-}" ] || pi_unlock
        return 1
    fi
    # Free space now reflects the installed tree. Keep the code-workspace RAM ceiling for the log.
    UPDATE_WS_CODE_KB=0
    # Sweep the resident stores under the switch lock with the new manifest.
    # Replay must run even after a read error. install.sh guards staging itself.
    if [ -f "$ENODIA_DIR/gh-update.sh" ]; then
        sh "$ENODIA_DIR/gh-update.sh" bin-purge || :
    fi
    # Re-check install-log RAM before committing sums/rotating snapshots; on refusal recover while rescue is intact.
    if [ "${PI_WS:-0}" = 1 ] && ! pi_ram_room 128; then
        [ "$NOSNAP" = 1 ] || pi_restore_swap
        PHASE=""
        return 1
    fi
    if [ "$MODE" != rollback ] && [ "$FRESH" = 0 ] && [ "$NOSNAP" = 0 ] && [ "$RAM_ONLY" = 0 ]; then
        if [ "$NREP" = 0 ] && [ "$NDEL" = 0 ] && [ "$ROTATED" = 0 ]; then
            # Сухая сверка сказала «изменится», а замена не тронула ничего — кто-то успел положить те же файлы: снимок лишний.
            rm -f "$_psn" 2>/dev/null; SNAP=""
            PHASE=""        # возвращать нечего — и нечем: снимок снят
            log "набор не изменился — точка отката прежняя"
        else
            pi_rotate "$_psn"
            [ ! -e "$SNAP_DIR/.tight-flash" ] || rm -f "$SNAP_DIR/.tight-flash"
        fi
    fi
    # Суммы нового набора — из пакета (pkg-sums.txt) или из снимка (.pkg-sums); источник без них (установка с ПК в
    # снимке) — прежние снимаем: сверять новый набор со старыми суммами = «всё расходится» на ровном месте.
    if [ -f "$SRC/pkg-sums.txt" ]; then _ps="$SRC/pkg-sums.txt"; elif [ -f "$SRC/$SUMS" ]; then _ps="$SRC/$SUMS"; else _ps=""; fi
    if [ -n "$_ps" ]; then
        cp "$_ps" "$ENODIA_DIR/$SUMS.new" 2>/dev/null && mv -f "$ENODIA_DIR/$SUMS.new" "$ENODIA_DIR/$SUMS" 2>/dev/null \
            || { rm -f "$ENODIA_DIR/$SUMS.new"; log "ВНИМАНИЕ: суммы пакета не легли — «Целостность» будет сверять с GitHub"; }
    else
        rm -f "$ENODIA_DIR/$SUMS"
    fi
    if [ "$MODE" = rollback ]; then
        log "возвращено файлов: $NREP; снято: $NDEL (версия ${_nn:-?}, код ${_nc:-?})"
    fi
    log "итог: заменено $NREP, удалено $NDEL"
    PHASE=""
    pi_clear_pending
    pi_unlock
    prog_stage apply      # the new version's installer: the rules with the new code, then the replay of the settings
    if ! pi_run_installer; then
        if [ "$FRESH" = 1 ] || [ "$RAM_ONLY" = 1 ]; then
            stop "установщик версии ${_nn:-?} кончился ошибкой — файлы уже на месте; повторите установку"
        else
            stop "установщик версии ${_nn:-?} кончился ошибкой — файлы уже этой версии; повторите или откатитесь к снимку"
        fi
        return 3        # файлы новой версии уже на месте (контракт кодов — в шапке)
    fi
    if [ "$MODE" = install ] && [ "$FRESH" = 0 ] && [ "$PKG_NEED_PRIOR" = 1 ] && [ -f "$ENODIA_DIR/packages.sh" ]; then
        if [ -n "$T" ] && [ "${PI_KEEP:-0}" != 1 ]; then
            if [ -z "${PI_T_ID:-}" ] || [ "$(update_ws_id "$T")" = "$PI_T_ID" ]; then
                rm -rf "$T" 2>/dev/null; T=""
            fi
        fi
        UPDATE_WS_CODE_KB= sh "$ENODIA_DIR/packages.sh" img-upgrade 2>/dev/null | while IFS= read -r _piu_l || [ -n "$_piu_l" ]; do
            [ -n "$_piu_l" ] && log "$_piu_l"
        done
        # An old parent drops a joined lease without reaping our worker.
        # Finish retries here, while its claim is still available.
        if [ "${PI_WS:-0}" = 1 ] && ! update_ws_reap_work; then
            update_ws_reap_work || update_ws_reap_work || {
                stop "файлы новой версии на месте, но не удалось снять блокировку компонентов после обновления"
                return 3
            }
        fi
    fi
    if [ "$MODE" = rollback ]; then
        log "готово: работает ${_nn:-?} (код ${_nc:-?}). Правила примените: «Починить правила» или перезагрузка"
    elif [ "$FRESH" = 1 ]; then
        log "готово: ${_nn:-?} (код ${_nc:-?}) поставлен с нуля, файлов $NREP"
    elif [ "$RAM_ONLY" = 1 ]; then
        log "готово: ${_nn:-?} (код ${_nc:-?}), заменено $NREP, удалено $NDEL; откат недоступен — мало места на флеше"
    elif [ -z "$SNAP" ]; then
        log "готово: ${_nn:-?} (код ${_nc:-?}): набор не изменился, точка отката прежняя"
    else
        # No «примените правила» advice any more: this package's install.sh puts the rules in with the new code itself (step 5b), and
        # says so — or why not — on its own. A rollback keeps the advice: there the installer is the snapshot's, maybe older than that.
        log "готово: ${_nn:-?} (код ${_nc:-?}), заменено $NREP, удалено $NDEL, снимок ${SNAP##*/}"
    fi
    return 0
}

case "$MODE" in
    install)
        # A panel updater can still own the workspace after this installer exits. Pass only its
        # identity, and let the detached component job acquire its own lease after that one drains.
        _pi_parent_ws=${UPDATE_WS_TOKEN:-}
        cmd_install || exit $?
        [ -f "$ENODIA_DIR/packages.sh" ] || exit 0
        pi_cleanup
        trap - EXIT
        (
            unset UPDATE_WS_TOKEN UPDATE_WS_DIR UPDATE_WS_ID UPDATE_WS_KIND UPDATE_WS_RAM_BASE ENODIA_UPD_PROG
            cd / || exit 1
            exec sh "$ENODIA_DIR/packages.sh" complete-shared "$_nc" "$_pi_parent_ws"
        ) </dev/null >/dev/null 2>&1 3>&- &
        exit 0 ;;
    rollback) cmd_install ;;
    *) echo "usage: $0 install <распакованный пакет> | rollback <распакованный снимок>" >&2; exit 2 ;;
esac
