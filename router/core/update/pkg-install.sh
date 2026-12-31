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

# The shipped launcher recognizes the start directory's owner by argv.
case "${1:-}" in
    --hold-warp.sh) shift ;;
    install|rollback) exec sh "$0" --hold-warp.sh "$@" ;;
esac
MOD_WARP_LOCK=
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
PI_INSTALL_LOG_KB=32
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
PI_NO_PUBLIC=0
ROTATED=0       # прежние снимки сняты ради места под новый — он теперь единственная точка отката
PI_PENDING_SNAP=
PI_SAVED_SNAPS=0
PI_TIGHT_CREATED=0
PI_MOD=0
PI_MOD_REPAIR=0
PI_FORWARD=0 PI_HANDOVER=0 PI_FORWARD_PRESET= PI_FORWARD_QUIET=
# What a forward repair leaves free. The panel is dead until it succeeds, so an
# update's megabyte would refuse the only way back. Drafts still keep their 256 KiB
# (two 128-KiB UBIFS erase blocks for the journal and its collector). Settled, the
# floor is what the panel needs to remove a component and win more (~410 KiB).
PI_FORWARD_FREE_KB=512
PI_CATALOG=0
PI_SNAPSHOT_KIND=
PI_SNAPSHOT_INLINE=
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
    sync 2>/dev/null || return 1
    fs_line "$1" | awk '{print $2}'
}

LOCK_MINE=0
DL_HOLD_MINE=0
PI_FALLBACK_LOCK=''
PI_REGISTRY_LOCK=''
PI_TT_LOCK=''
PI_DOWNGRADE=0
PI_KS_DOWNGRADE=0
pi_cron_unlock() {
    if [ "${PI_MOD_CRON:-0}" = 1 ]; then cron_drop; PI_MOD_CRON=0; fi
}
pi_registry_unlock() {
    if [ -n "$PI_REGISTRY_LOCK" ] && [ "$(cat "$PI_REGISTRY_LOCK/pid" 2>/dev/null)" = "$$" ]; then
        rm -f "$PI_REGISTRY_LOCK/pid"; rmdir "$PI_REGISTRY_LOCK"
    fi
    PI_REGISTRY_LOCK=''
}
pi_unlock() {
    [ -z "${KS_HANDOFF_PID:-}" ] || ks_handoff_drop
    pi_registry_unlock
    # A signal can arrive during switch_hold's recheck or just after it unlinks the lock.
    if { [ "$LOCK_MINE" = 1 ] || [ "$DL_HOLD_MINE" = 1 ]; } &&
        [ "$(cat "$SWITCH_LOCK" 2>/dev/null)" = "$$" ]; then
        rm -f "$SWITCH_LOCK" 2>/dev/null
    fi
    LOCK_MINE=0; DL_HOLD_MINE=0
    return 0
}
pi_cleanup() {
    case "$PHASE" in
        mod_web_pack|mod_swap|mod_post)
            if [ ! -f "$MOD_TX_MARK" ]; then
                PI_PENDING_SNAP= PHASE=""
            elif pi_mod_abort; then PHASE=""; else PI_KEEP=1; fi ;;
    esac
    if [ "$PI_HANDOVER" = 1 ] && [ -f "$ENODIA_BOOT/.mod-recovery" ]; then
        sh "$PI_HERE/web-ui.sh" stop >/dev/null 2>&1 || :
        sh "$PI_HERE/boot.sh" stub-up || :
    fi
    [ -z "${PI_RECOVERY_LOCK:-}" ] || lbl_lock_drop_owned "$PI_RECOVERY_LOCK"
    [ -z "${PI_MOD_LOCK:-}" ] || lbl_lock_drop_owned "$PI_MOD_LOCK"
    if [ "$PI_FORWARD" = 0 ] && [ -n "${MOD_TX_DIR:-}" ] && [ -d "$MOD_TX_DIR" ] && [ "${PI_KEEP:-0}" != 1 ] &&
        [ "$(mod_tx_dir_id "$MOD_TX_DIR")" = "${_mr_tid:-}" ] && update_ws_no_submounts "$MOD_TX_DIR"; then
        rm -f "$MOD_TX_MARK" && sync && mod_tx_discard
    fi
    [ -z "$_pprobe" ] || rm -f "$_pprobe" 2>/dev/null
    if ! pi_abort_snapshots; then
        pi_keep_rescue
        stop "не удалось вернуть прежние снимки — рабочий каталог сохранён: $T"
        T=""
    fi
    [ -z "$PI_FALLBACK_LOCK" ] || lbl_lock_drop "$PI_FALLBACK_LOCK"
    [ -z "$PI_TT_LOCK" ] || lbl_lock_drop "$PI_TT_LOCK"
    if [ -n "${_pmc_leaf_drop:-}" ]; then mod_leaf_release; fi
    [ -z "$MOD_WARP_LOCK" ] || lbl_lock_drop_owned "$MOD_WARP_LOCK"
    pi_unlock
    pi_cron_unlock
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
    if [ "$1" = rotate ] && [ -f "$ENODIA_BOOT/.full-store" ]; then
        _pmp_store=${ENODIA_STATE%/*}
        _pmp_uuid=$(sed -n '2p' "$ENODIA_BOOT/.full-store")
        [ -n "$_pmp_uuid" ] && [ "$ENODIA_STATE" = "$_pmp_store/enodia-state" ] &&
            [ "$ENODIA_DIR" = "$_pmp_store/enodia" ] && (
                . "$PI_HERE/mount-lib.sh"
                store_device "$_pmp_store" rw >/dev/null &&
                    store_matches_layout "$_pmp_store" full "$_pmp_uuid"
            ) || return 1
        _pmp_body="$_pmp_body
rotate_store=$_pmp_store
rotate_uuid=$_pmp_uuid"
    fi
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
    if [ -f "$ENODIA_BOOT/.mod-recovery" ] && [ "$MODE" = install ] && [ "$PKG_INSTALL_VERBOSE" = 1 ] &&
        [ "$PKG_NEED_PRIOR" != 1 ] && [ "$PI_HERE" = "$SRC" ] && [ -f "$PI_HERE/mod-recover.sh" ]; then
        . "$PI_HERE/mod-recover.sh"
        mod_pc_gate || return 1
    elif command -v mod_recovery_guard >/dev/null 2>&1; then
        mod_recovery_guard || { stop "не завершено восстановление прежней установки — повторите с компьютера"; return 1; }
    fi
    if [ -f "$PI_HERE/mod-recover.sh" ]; then
        . "$PI_HERE/mod-recover.sh"
        [ "$PI_FORWARD" = 1 ] || mod_tx_reap_preparations || return 1
    fi
    if store_mode_alive; then
        stop "идёт смена раскладки (перенос на накопитель или обратно) — ничего не заменено; дождитесь её конца и повторите"; return 1
    fi
    if uninstall_alive; then
        stop "идёт снятие системы (отключение или полное удаление) — ничего не заменено"; return 1
    fi
    # …и ОПЕРАЦИЯ С КОМПОНЕНТАМИ (установка, снятие, перезапуск): замена packages.sh, gh-update.sh и манифеста бинарей под живым движком
    # (его закачки сверяли бы другой манифест) и два пика на 20-МБ /data разом (ревью ветки bins-2026-10, круг 3). Ответ — у движка
    # (`packages.sh busy`, установленная копия); спрашиваем ПОСЛЕ своего лока — движок спрашивает нас после своего.
    if [ "$PI_FORWARD" = 0 ] && [ -f "$ENODIA_DIR/packages.sh" ] && sh "$ENODIA_DIR/packages.sh" busy >/dev/null 2>&1; then
        stop "идёт операция с компонентами (установка, снятие или перезапуск) — ничего не заменено; дождитесь её конца и повторите"; return 1
    fi
    return 0
}

pi_ws_fail() {
    if [ "$UPDATE_WS_BOUND" = busy ]; then stop "идёт другая установка — повторите позже"; return 1; fi
    prog_bound "${UPDATE_WS_BOUND:-workspace}"
    stop "не хватает ОЗУ или места в /tmp либо рабочий том недоступен (${UPDATE_WS_BOUND:-workspace})${DAEMON_RAM_WHY:+: $DAEMON_RAM_WHY}"
    return 1
}
command -v prog_bound >/dev/null 2>&1 || prog_bound() { :; }
PI_WORK_B=262144
# At most 24 pairs from the manifest, which update_ws_safe_rel restricts to
# ASCII paths. Only digests are buffered. Stock BusyBox lacks sha256sum,
# so use the same OpenSSL digest as update_sha256 on those routers.
update_ws_same_files() (
    _uwsf_src=$1 _uwsf_dst=$2; shift 2
    case "$_uwsf_src" in /*) ;; *) exit 1 ;; esac
    case "$_uwsf_dst" in /*) ;; *) exit 1 ;; esac
    case "$_uwsf_src:$_uwsf_dst" in *\\*|*[[:cntrl:]]*) exit 1 ;; esac
    for _uwsf_path do
        shift
        [ -f "$_uwsf_src/$_uwsf_path" ] && [ -f "$_uwsf_dst/$_uwsf_path" ] || continue
        set -- "$@" "$_uwsf_src/$_uwsf_path" "$_uwsf_dst/$_uwsf_path"
    done
    [ "$#" -gt 0 ] || exit 0
    _uwsf_sums=$(openssl dgst -sha256 "$@" 2>/dev/null) || exit 1
    LC_ALL=C awk -v src="$_uwsf_src/" -v dst="$_uwsf_dst/" -v rows="$#" '
        {
            n=length($0); left=index($0,"(")
            if (!left || n<=left+67 || substr($0,n-66,3)!=")= ") {bad=1; next}
            path=substr($0,left+1,n-left-67)
            digest=substr($0,n-63)
            if (digest ~ /[^0-9a-f]/) bad=1
            if (NR%2) {
                if (index(path,src)!=1) bad=1
                rel=substr(path,length(src)+1); sum=digest
            } else {
                if (path!=dst rel) bad=1
                if ("x" digest=="x" sum) print rel
            }
        }
        END {if (bad || NR!=rows) exit 1}
    ' <<EOF
$_uwsf_sums
EOF
)

update_ws_swap_candidates() (
    _uwsc_src=$1 _uwsc_dst=$2
    _uwsc_nl='
'
    while :; do
        set --
        while [ "$#" -lt 24 ] && { IFS= read -r _uwsc_path || [ -n "$_uwsc_path" ]; }; do
            update_ws_safe_rel "$_uwsc_path" && set -- "$@" "$_uwsc_path"
        done
        [ "$#" -gt 0 ] || exit 0
        _uwsc_same=$(update_ws_same_files "$_uwsc_src" "$_uwsc_dst" "$@") || _uwsc_same=
        for _uwsc_path do
            case "$_uwsc_nl$_uwsc_same$_uwsc_nl" in *"$_uwsc_nl$_uwsc_path$_uwsc_nl"*) continue ;; esac
            printf '%s\n' "$_uwsc_path" || exit 1
        done
    done
)

# The swap checks these directories on every pass. Only the expected IDs
# are retained. The kernel's mount table and all three inodes are read anew.
update_ws_swap_ids_match() {
    for _uwsi_path in "$1" "$3" "$5"; do
        case "$_uwsi_path/" in *//*|*/./*|*/../*|*\\*|*' '*|*[[:cntrl:]]*) return 1 ;; /*) ;; *) return 1 ;; esac
        [ -d "$_uwsi_path" ] && [ -x "$_uwsi_path" ] || return 1
        while [ -n "$_uwsi_path" ]; do
            [ ! -L "$_uwsi_path" ] || return 1
            _uwsi_path=${_uwsi_path%/*}
        done
    done
    _uwsi_a= _uwsi_b= _uwsi_c= _uwsi_al=0 _uwsi_bl=0 _uwsi_cl=0
    while IFS=' 	' read -r _uwsi_id _uwsi_up _uwsi_dev _uwsi_root _uwsi_p _uwsi_rest ||
          [ -n "$_uwsi_p" ]; do
        case "$_uwsi_p" in ''|*\\*) continue ;; /) _uwsi_p= ;; esac
        _uwsi_len=${#_uwsi_p}
        case "$1/" in "$_uwsi_p/"*) if [ "$_uwsi_len" -ge "$_uwsi_al" ]; then
            _uwsi_a=$_uwsi_id:$_uwsi_dev _uwsi_al=$_uwsi_len; fi ;; esac
        case "$3/" in "$_uwsi_p/"*) if [ "$_uwsi_len" -ge "$_uwsi_bl" ]; then
            _uwsi_b=$_uwsi_id:$_uwsi_dev _uwsi_bl=$_uwsi_len; fi ;; esac
        case "$5/" in "$_uwsi_p/"*) if [ "$_uwsi_len" -ge "$_uwsi_cl" ]; then
            _uwsi_c=$_uwsi_id:$_uwsi_dev _uwsi_cl=$_uwsi_len; fi ;; esac
    done < "${ENODIA_MOUNTINFO:-/proc/self/mountinfo}" 2>/dev/null || return 1
    [ -n "$_uwsi_a" ] && [ -n "$_uwsi_b" ] && [ -n "$_uwsi_c" ] || return 1
    _uwsi_stats=$(stat -c '%d:%i:%u:%a' "$1" "$3" "$5") || return 1
    [ "$_uwsi_stats" = "${2#"$_uwsi_a:"}
${4#"$_uwsi_b:"}
${6#"$_uwsi_c:"}" ]
}

update_ws_swap_lease_ok() {
    [ -n "${UPDATE_WS_TOKEN:-}" ] && [ ! -L "$UPDATE_WORK_LOCK" ] &&
        [ -f "$UPDATE_WORK_LOCK/tok" ] && [ ! -L "$UPDATE_WORK_LOCK/tok" ] || return 1
    {
        IFS= read -r _uwsl_token && [ "$_uwsl_token" = "$UPDATE_WS_TOKEN" ] || return 1
        # cat in the general guard discards trailing newlines, but rejects
        # any other bytes after the token.
        while IFS= read -r _uwsl_line || [ -n "$_uwsl_line" ]; do
            [ -z "$_uwsl_line" ] || return 1
        done
    } < "$UPDATE_WORK_LOCK/tok" 2>/dev/null || return 1
    _uwsl_pid=${_uwsl_token%%.*} _uwsl_start=${_uwsl_token#*.}
    [ "$_uwsl_pid" = "$$" ] && [ -n "$_uwsl_start" ] && [ "$_uwsl_token" = "$1" ] && return 0
    proc_ref_alive "$_uwsl_pid" "$_uwsl_start"
}

pi_ws_open() {
    if ! command -v update_ws_take >/dev/null 2>&1; then
        T=$(mktemp -d /tmp/enodia-pkg-inst.XXXXXX) || return 1
        return 0
    fi
    PI_WS=1 PI_OWN_WS_TOKEN=
    UPDATE_WS_RAM_RESCUE=0
    if [ "$MODE" = install ] && update_ws_ram_rescue; then UPDATE_WS_RAM_RESCUE=1; fi
    UPDATE_WS_CODE_KB=$(pi_list "$SRC/$MAN" | update_ws_swap_candidates "$SRC" "$ENODIA_DIR" | (
        update_ws_swap_measure "$SRC"
        update_ws_swap_need_kb "$UPDATE_WS_SWAP_BYTES"
    ))
    if [ -n "${UPDATE_WS_TOKEN:-}" ]; then
        update_ws_join && update_ws_valid && [ "$SRC" = "$UPDATE_WS_DIR/root" ] || return 1
    else
        # Older installed updaters and the PC still pass an unpacked directory.
        # Charge that directory if it is on tmpfs; its caller owns its lifetime.
        update_ws_take code "$SRC" || return 1
        # This process cannot change its own PID or start time while it runs.
        PI_OWN_WS_TOKEN=$UPDATE_WS_TOKEN
        if fs_same_volume "$SRC" "$UPDATE_WS_RAM"; then
            UPDATE_WS_RAM_BASE=$(update_ws_used "$SRC") && export UPDATE_WS_RAM_BASE || return 1
        fi
        # The unpacked tree is already paid for on its own volume. Budget only
        # our work and rescue on persistent staging before offering tmpfs.
        _pwo_persist=$PI_WORK_B
        if [ "$UPDATE_WS_RAM_RESCUE" != 1 ]; then
            _pwo_persist=$(pi_stage_bytes) || _pwo_persist=$UPDATE_WS_RAM_B
        fi
        if [ "${PKG_SPACE_PLANNED:-0}" = 1 ]; then
            # The fresh PC plan ran in RAM. A flash workspace would consume
            # space between that plan and admission under the install lock.
            update_ws_room "$UPDATE_WS_RAM" RAM "$PI_WORK_B" "${UPDATE_WS_RAM_BASE:-0}" || return 1
            UPDATE_WS_PARENT=$UPDATE_WS_RAM UPDATE_WS_KIND=RAM
        else
            update_ws_parent "$PI_WORK_B" 0 0 "$_pwo_persist" || return 1
        fi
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
pi_swap_guard() {
    [ "${PI_WS:-0}" = 1 ] || return 0
    if update_ws_swap_ids_match "$T" "$PI_T_ID" "$PI_LIVE" "$PI_LIVE_ID" "$UPDATE_WS_DIR" "$UPDATE_WS_ID" &&
        update_ws_swap_lease_ok "$PI_OWN_WS_TOKEN"; then
        return 0
    fi
    # Keep the ordinary diagnosis for a changed mount/lease or paths that
    # need the general mount parser (for example a mountpoint with spaces).
    pi_ws_guard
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

pi_mod_selection_stamp() {
    if [ -f "$ENODIA_STATE/.code-modules" ]; then
        update_sha256 "$ENODIA_STATE/.code-modules"
    else
        printf 'missing\n'
    fi
}

pi_mod_hold() {
    [ -z "${PI_MOD_LOCK:-}" ] || return 0
    switch_hold "$SWITCH_LOCK" "$LOCK_WAIT" || { stop "занята смена транспорта — повторите позже"; return 1; }
    LOCK_MINE=1
    [ -d "$ENODIA_STATE" ] || return 0
    [ "$PI_FORWARD" = 1 ] || mod_tx_boot "$PI_HERE" || return 1
    _pmh_lock="$ENODIA_STATE/.mod-selection.lock"
    # This first acquisition can inherit our own PID after a reboot.
    lbl_lock_take "$_pmh_lock" "$MOD_SELECTION_HOLDERS" "" first || { stop "занята смена компонентов — повторите позже"; return 1; }
    PI_MOD_LOCK=$_pmh_lock
    [ "$(pi_mod_selection_stamp)" = "$PI_MOD_SELECTION_STAMP" ] || {
        stop "состав компонентов изменился — повторите обновление"
        return 1
    }
}

pi_mod_receipt_valid() (
    [ -f "$1" ] && [ ! -L "$1" ] || exit 1
    awk -v known=" $2 " '
        { sub(/\r$/, "") }
        NF==0 { bad=1; next }
        {
            i = index($0, "=")
            if (i <= 1) { bad=1; next }
            k = substr($0, 1, i - 1)
            v = substr($0, i + 1)
            if (seen[k]++) { bad=1; next }
            val[k] = v
        }
        END {
            if (bad) exit 1
            if (!seen["code"] || val["code"] !~ /^[0-9]+$/) exit 1
            if (!seen["full_sums_sha"] || length(val["full_sums_sha"]) != 64 || val["full_sums_sha"] ~ /[^0-9a-f]/) exit 1
            if (!seen["preset"] || (val["preset"] != "full" && val["preset"] != "lite" && val["preset"] != "custom")) exit 1
            if (!seen["mods_gen"] || val["mods_gen"] !~ /^(0|[1-9][0-9]*)$/) exit 1
            if (!seen["lang_en"] || (val["lang_en"] != "0" && val["lang_en"] != "1")) exit 1
            if (seen["migrated"] && val["migrated"] !~ /^1$/) exit 1
            if (!seen["modules"]) exit 1
            n = split(val["modules"], arr, /[[:space:]]+/)
            has_en = 0
            for (j = 1; j <= n; j++) {
                if (arr[j] == "") continue
                if (index(known, " " arr[j] " ") == 0) exit 1
                if (arr[j] == "lang-en") has_en = 1
            }
            if ((val["lang_en"] == "1") != has_en) exit 1
        }' "$1"
)

# An update keeps the saved modules by name: neither today's activity nor the
# preset label may drop one or bring back what its owner removed.
pi_mod_saved() {   # receipt, full checksums it describes
    PI_MIGRATED=$(mod_field "$1" migrated)
    PI_PRESET=$(mod_field "$1" preset)
    PI_LANG_EN=$(mod_field "$1" lang_en)
    PI_MODULES=$(mod_field "$1" modules) PI_RULE=custom
    _pms_catalog=/dev/null
    if [ "$(update_sha256 "$2")" = "$(mod_field "$1" full_sums_sha)" ] &&
        grep -qxF "$(update_sha256 "$ENODIA_DIR/modules-lib.sh")  modules-lib.sh" "$2"; then
        _pms_catalog="$ENODIA_DIR/modules-lib.sh"
    fi
    PI_MODULES="$PI_MODULES $(mod_new_ids "$PI_PRESET" "$_pms_catalog" "$PI_MODULES")"
}

# The tree is unusable here, but its receipt or the undo copy still tells what
# was installed. The receipt may already describe a removal that never committed,
# so the programs that are back in place always keep their modules.
pi_mod_forward() {
    if [ "$PI_FORWARD_PRESET" = lite ]; then
        PI_PRESET=lite PI_LANG_EN=0 PI_MODULES=$(mod_closure lite "" 0 "$SRC") PI_RULE=custom
    else
        PI_FORWARD_PRESET=full
        for _pmw_state in "$MOD_TX_DIR/state" "$ENODIA_STATE"; do
            [ "$_pmw_state" = "$ENODIA_STATE" ] || mod_tx_dir_matches "$MOD_TX_DIR" undo_id || continue
            pi_mod_receipt_valid "$_pmw_state/.code-modules" "$MOD_IDS" || continue
            pi_mod_saved "$_pmw_state/.code-modules" "$_pmw_state/.pkg-sums.full"
            PI_FORWARD_PRESET=saved
            break
        done
        [ "$PI_FORWARD_PRESET" = saved ] || { PI_PRESET=full PI_LANG_EN=1 PI_MODULES=; }
    fi
    PI_MODULES="$PI_MODULES $(mod_program_owners)"
}

pi_mod_prepare() {
    PI_MIGRATED=0 PI_RULE=
    if update_mod_live; then PI_MOD=1; fi
    if [ "$MODE" = rollback ] && { [ "$PI_MOD" = 1 ] || [ -e "$PKG_SNAPSHOT_META" ]; }; then
        [ -f "$PKG_SNAPSHOT_META" ] && [ ! -L "$PKG_SNAPSHOT_META" ] || return 1
        PI_MOD=1
        if printf 'legacy=1\n' | cmp -s "$PKG_SNAPSHOT_META" -; then
            [ ! -e "$SRC/modules-lib.sh" ] || return 1
            PI_SNAPSHOT_KIND=legacy
        else
            [ -s "$SRC/modules-lib.sh" ] || return 1
            PI_SNAPSHOT_KIND=modular
        fi
    fi
    if [ -f "$SRC/modules-lib.sh" ]; then
        . "$SRC/modules-lib.sh"
        if [ -n "$MOD_CODE" ]; then PI_MOD=1; PI_CATALOG=1; fi
    fi
    [ "$PI_MOD" = 1 ] || return 0
    PI_MOD_SELECTION_STAMP=$(pi_mod_selection_stamp) || return 1
    [ -f "$PI_HERE/mod-recover.sh" ] || return 1
    . "$PI_HERE/mod-recover.sh"
    if [ "$PI_SNAPSHOT_KIND" = legacy ]; then
        [ ! -f "$SRC/$SUMS" ] || update_verify_sums "$SRC" "$SUMS" || return 1
        PI_SNAPSHOT_INLINE=legacy
    fi
    [ "$PI_CATALOG" = 1 ] || { [ "$PI_SNAPSHOT_KIND" != modular ]; return $?; }
    [ "$MOD_CODE" = "$(pi_code "$SRC/VERSION")" ] &&
        [ "$MOD_TAG" = "$(mod_field "$SRC/VERSION" TAG)" ] || return 1
    _pmod_saved="$ENODIA_STATE/.code-modules"
    PI_MOD_GEN=$(mod_next_generation) || return 1
    if [ "$MODE" = rollback ]; then
        [ -f "$PKG_SNAPSHOT_META" ] && [ ! -L "$PKG_SNAPSHOT_META" ] || return 1
        mkdir "$T/mod-meta" || return 1
        _pmod_want=$(printf '%s\n' $mod_tx_state_files)
        [ "$(tar -tzf "$PKG_SNAPSHOT_META")" = "$_pmod_want" ] &&
            tar -tvzf "$PKG_SNAPSHOT_META" | awk 'substr($0,1,1)!="-" {bad=1} END {exit bad || !NR}' &&
            tar -xzf "$PKG_SNAPSHOT_META" -C "$T/mod-meta" || return 1
        _pmod_saved="$T/mod-meta/.code-modules"
        PI_FULL_SUMS="$T/mod-meta/.pkg-sums.full"
        PI_RECEIPT="$T/mod-meta/.pkg-release"
        PI_RECEIPT_REPO=$(cat "$T/mod-meta/.pkg-release.repo") || return 1
        pi_mod_receipt_valid "$_pmod_saved" "$MOD_IDS" || return 1
        _pmod_saved_code=$(mod_field "$_pmod_saved" code)
        _pmod_saved_sum=$(mod_field "$_pmod_saved" full_sums_sha)
        [ "$_pmod_saved_code" = "$MOD_CODE" ] && [ -n "$_pmod_saved_sum" ] &&
            [ "$(update_sha256 "$PI_FULL_SUMS")" = "$_pmod_saved_sum" ] || return 1
        [ -s "$PI_FULL_SUMS" ] && [ -s "$PI_RECEIPT" ] &&
            [ "$PI_RECEIPT_REPO" = "$(sh "$ENODIA_DIR/gh-update.sh" receipt-repo)" ] &&
            sh "$ENODIA_DIR/gh-update.sh" receipt "$MOD_CODE" "$MOD_TAG" "$PI_RECEIPT" >/dev/null || return 1
        # The full receipt includes omitted files. Match its exact inventory
        # and verify omitted module hashes against the catalog in the snapshot.
        mod_project_paths "$MOD_IDS" | LC_ALL=C sort -u > "$T/mod-full-paths" || return 1
        [ "$(awk '{print $2}' "$PI_FULL_SUMS" | LC_ALL=C sort)" = "$(cat "$T/mod-full-paths")" ] || return 1
        printf '%s\n' "$MOD_FILES" | while IFS='|' read -r _pmod_id _pmod_path _pmod_size _pmod_sum; do
            [ -n "$_pmod_sum" ] && grep -qxF "$_pmod_sum  $_pmod_path" "$PI_FULL_SUMS" || exit 1
        done || return 1
        PI_PRESET=$(mod_field "$_pmod_saved" preset)
        PI_LANG_EN=$(mod_field "$_pmod_saved" lang_en)
        PI_MODULES=$(mod_field "$_pmod_saved" modules)
    else
        PI_FULL_SUMS="$SRC/pkg-sums.txt"
        PI_RECEIPT="$T/mod-receipt"
        PI_RECEIPT_REPO=$(ENODIA_DIR="$SRC" sh "$SRC/gh-update.sh" receipt-repo) || return 1
        # Old ash keeps assignments made before a function in the caller.
        (export ENODIA_DIR="$SRC"
            lbl_commit_out "$PI_RECEIPT" sh "$SRC/gh-update.sh" receipt "$MOD_CODE" "$MOD_TAG" "$SRC/release.txt"
        ) || return 1
        [ "$(LC_ALL=C sort "$T/man")" = "$(awk '{print $2}' "$PI_FULL_SUMS" | LC_ALL=C sort)" ] &&
            update_verify_sums "$SRC" pkg-sums.txt || return 1
        PI_MOD_REPAIR=0
        _pmod_base_ok=0
        if [ "$PI_FORWARD" = 0 ] && [ -f "$_pmod_saved" ] && mod_state_matches; then
            if mod_verify_baseline; then
                _pmod_base_ok=1
            elif [ -f "$ENODIA_DIR/modules-lib.sh" ] &&
                ( . "$ENODIA_DIR/modules-lib.sh" && command -v mod_verify_baseline >/dev/null 2>&1 && mod_verify_baseline ); then
                _pmod_base_ok=1
            fi
        fi
        if [ "$PI_FORWARD" = 1 ]; then
            pi_mod_forward
        elif [ "$_pmod_base_ok" = 1 ]; then
            pi_mod_saved "$_pmod_saved" "$ENODIA_STATE/.pkg-sums.full"
        elif update_mod_live; then
            # Signed reinstall repairs a damaged or missing modular receipt/sums from
            # trusted matching inventory (or explicit preset) while keeping active owners.
            PI_MOD_REPAIR=1
            if [ -n "${INSTALL_PRESET:-}" ]; then
                PI_PRESET=$INSTALL_PRESET PI_MODULES=
                case "$PI_PRESET" in full) PI_LANG_EN=1 ;; lite) PI_LANG_EN=0 ;; *) return 1 ;; esac
                PI_LANG_EN=${INSTALL_LANG_EN:-$PI_LANG_EN}
            else
                _pmod_live_code=$(pi_code "$ENODIA_DIR/VERSION")
                if [ "$_pmod_live_code" = "$MOD_CODE" ]; then
                    PI_PRESET=custom PI_LANG_EN=0 PI_MODULES=
                    for _pmod_id in $MOD_IDS; do
                        _pmod_match=1
                        for _pmod_p in $(mod_paths "$_pmod_id"); do
                            if [ ! -f "$ENODIA_DIR/$_pmod_p" ] || [ -L "$ENODIA_DIR/$_pmod_p" ]; then
                                _pmod_match=0; break
                            fi
                            _pmod_h=$(update_sha256 "$ENODIA_DIR/$_pmod_p") || { _pmod_match=0; break; }
                            grep -qxF "$_pmod_h  $_pmod_p" "$PI_FULL_SUMS" || { _pmod_match=0; break; }
                        done
                        if [ "$_pmod_match" = 1 ]; then
                            PI_MODULES="${PI_MODULES:+$PI_MODULES }$_pmod_id"
                            [ "$_pmod_id" != lang-en ] || PI_LANG_EN=1
                        fi
                    done
                elif [ -s "$ENODIA_DIR/$SUMS" ] && update_verify_sums "$ENODIA_DIR" "$SUMS"; then
                    PI_PRESET=custom PI_LANG_EN=0 PI_MODULES=
                    for _pmod_id in $MOD_IDS; do
                        _pmod_match=1
                        for _pmod_p in $(mod_paths "$_pmod_id"); do
                            case "$_pmod_id:$_pmod_p" in
                                # The live release may keep this screen inside panel.js, or its chunk carries another CODE.
                                *:web/assets/ui-*.js|*:web/assets/ui-*.js.gz) ;;
                                lang-en:web/assets/lang-en-*.js.gz)
                                    awk '$2 ~ /^web\/assets\/lang-en(-[0-9]+\.js\.gz|\.js)$/ {ok=1} END {exit !ok}' "$ENODIA_DIR/$SUMS" || { _pmod_match=0; break; } ;;
                                *)
                                    awk -v p="$_pmod_p" '$2==p {ok=1} END {exit !ok}' "$ENODIA_DIR/$SUMS" || { _pmod_match=0; break; } ;;
                            esac
                        done
                        if [ "$_pmod_match" = 1 ]; then
                            PI_MODULES="${PI_MODULES:+$PI_MODULES }$_pmod_id"
                            [ "$_pmod_id" != lang-en ] || PI_LANG_EN=1
                        fi
                    done
                else
                    PI_PRESET=full PI_LANG_EN=1 PI_MODULES=
                fi
                if [ "$PI_PRESET" = custom ]; then
                    _pmod_live_cat=/dev/null
                    if grep -qsxF "$(update_sha256 "$ENODIA_DIR/modules-lib.sh")  modules-lib.sh" "$ENODIA_DIR/$SUMS"; then
                        _pmod_live_cat="$ENODIA_DIR/modules-lib.sh"
                    fi
                    PI_MODULES="$PI_MODULES $(mod_new_ids custom "$_pmod_live_cat" "$PI_MODULES")"
                fi
            fi
            log "восстанавливаю описание компонентов из проверенного набора"
        elif [ -f "$ENODIA_DIR/VERSION" ]; then
            PI_PRESET=full PI_LANG_EN=1 PI_MODULES=
            if [ "$MODE:$FRESH:$PI_CATALOG" = install:0:1 ]; then PI_MIGRATED=1; fi
        else
            PI_PRESET=${INSTALL_PRESET:-full} PI_MODULES=
            case "$PI_PRESET" in full) PI_LANG_EN=1 ;; lite) PI_LANG_EN=0 ;; *) return 1 ;; esac
            PI_LANG_EN=${INSTALL_LANG_EN:-$PI_LANG_EN}
        fi
    fi
    case "$PI_PRESET:$PI_LANG_EN" in full:[01]|lite:[01]|custom:[01]) ;; *) return 1 ;; esac
    if [ "$MODE" != rollback ]; then
        PI_MODULES=$(mod_closure "${PI_RULE:-$PI_PRESET}" "$PI_MODULES" "$PI_LANG_EN" "$SRC") || return 1
        case " $PI_MODULES " in *" lang-en "*) PI_LANG_EN=1 ;; *) PI_LANG_EN=0 ;; esac
    fi
    lbl_commit_out "$T/man" mod_project_paths "$PI_MODULES" || return 1
    if [ "$MODE" = rollback ]; then
        [ "$(LC_ALL=C sort "$T/man")" = "$(pi_list "$SRC/$MAN" | LC_ALL=C sort)" ] || return 1
    fi
    # Keep manifest comments and ordering when the full manifest already is P.
    if [ "$(LC_ALL=C sort "$T/man")" = "$(pi_list "$SRC/$MAN" | LC_ALL=C sort)" ]; then
        PI_PROJECT_MAN="$SRC/$MAN"
    else
        PI_PROJECT_MAN="$T/man"
    fi
    lbl_commit_out "$T/new" cat "$T/man" &&
        lbl_commit_out "$T/mod-sums" mod_project_sums "$T/man" "$PI_FULL_SUMS" "$PI_PROJECT_MAN" || return 1
    if [ "$MODE" = rollback ]; then
        [ -s "$SRC/$SUMS" ] && [ "$(LC_ALL=C sort "$T/mod-sums")" = "$(LC_ALL=C sort "$SRC/$SUMS")" ] &&
            update_verify_sums "$SRC" "$SUMS" || return 1
    fi
}

pi_mod_snapshot_meta() (
    [ "$PI_MOD" = 1 ] || exit 0
    # The archive has already consumed .part. Even a frozen rotate
    # handler knows how to retire this draft after a second cut.
    if update_mod_live; then
        cd "$ENODIA_STATE" && lbl_durable_as "$1.part" "$1.meta" 600 tar -czf - $mod_tx_state_files
    else
        lbl_durable_as "$1.part" "$1.meta" 600 text "legacy=1"
    fi
)

pi_cron_hold() {
    [ "${PI_MOD_CRON:-0}" = 0 ] || return 0
    . "$PI_HERE/cron-lib.sh" || return 1
    PI_CRON_TABLE=${ENODIA_CRONTAB:-/etc/crontabs/root}
    PI_MOD_CRON=1
    cron_tx_hold "$PI_CRON_TABLE"
}

pi_mod_begin() {
    pi_mod_budget || return 1
    if [ "$MODE" = install ] && [ -n "$SNAP" ]; then
        pi_mod_admit || return 1
    else
        pi_mod_admit 0 0 retry || return 1
    fi
    mkdir -p "$ENODIA_STATE" "$ENODIA_DIR" || return 1
    PI_MOD_CRON_DROP=
    while IFS= read -r _pmc_script; do
        case "$_pmc_script" in traffic-acct.sh|access-sched.sh|tasks.sh|server-ranking.sh|subs-update.sh)
            PI_MOD_CRON_DROP="${PI_MOD_CRON_DROP:+$PI_MOD_CRON_DROP }$_pmc_script" ;;
        esac
    done < "$T/gone"
    if [ -f "$ENODIA_DIR/proton.sh" ] && [ -f "$ENODIA_DIR/modules-lib.sh" ] &&
        { [ "$MODE" = rollback ] || grep -qxF proton.sh "$T/gone"; }; then
        ( . "$ENODIA_DIR/modules-lib.sh" && { ! mod_known mod-proton || sh "$ENODIA_DIR/proton.sh" retire; } ) || {
            # Code 5 here belongs to Proton; the transaction uses it for the old bootstrap.
            [ "$?" != 5 ] || return 6
            return 1
        }
    fi
    pi_cron_hold || return 1
    _pmc_leaf_drop=
    if grep -qxF server-checks-lib.sh "$T/gone"; then _pmc_leaf_drop=mod-checks; fi
    if grep -qxF dns-scan.sh "$T/gone"; then _pmc_leaf_drop="$_pmc_leaf_drop mod-dns-tools"; fi
    if grep -qxF geo.sh "$T/gone"; then _pmc_leaf_drop="$_pmc_leaf_drop mod-routing-ext"; fi
    if grep -qxF subs-import.sh "$T/gone"; then _pmc_leaf_drop="$_pmc_leaf_drop mod-subs"; fi
    if grep -qxF doh-lib.sh "$T/gone"; then _pmc_leaf_drop="$_pmc_leaf_drop mod-doh"; fi
    if grep -qxF slots.sh "$T/gone"; then _pmc_leaf_drop="$_pmc_leaf_drop mod-exits"; fi
    if grep -qxF slot-tun-lib.sh "$T/gone"; then _pmc_leaf_drop="$_pmc_leaf_drop shared-socks-tun"; fi
    for _pmc_proto in $MOD_IDS; do
        case "$_pmc_proto" in proto-*) ;; *) continue ;; esac
        for _pmc_path in $(mod_paths "$_pmc_proto"); do
            if grep -qxF "$_pmc_path" "$T/gone"; then
                _pmc_leaf_drop="${_pmc_leaf_drop:+$_pmc_leaf_drop }$_pmc_proto"
                break
            fi
        done
    done
    # Keep the projected IDs for receipt verification. The running installer
    # owns admission and release even if the snapshot defines older helpers.
    PI_PROJECT_IDS=$MOD_IDS
    if [ -n "$_pmc_leaf_drop" ]; then
        if [ "$MODE" = rollback ]; then
            [ -f "$PI_HERE/modules-lib.sh" ] || return 1
            . "$PI_HERE/modules-lib.sh"
        fi
        mod_leaf_admit "$_pmc_leaf_drop" || return 1
        case "$MODE:$PI_DOWNGRADE: $_pmc_leaf_drop " in install:0:*" proto-masque "*)
            mod_masque_remove_ready || return 1
            ;;
        esac
        for _pmc_leaf in $_pmc_leaf_drop; do mod_active "$_pmc_leaf" && return 1; done
    fi
    mod_tx_prepare "$T/mod-touched" update "$PI_HERE" "$T" "" 1 plan || return $?
    if [ -s "$T/mod-web" ]; then
        mod_tx_stage mod_web_pack || return 1
        PHASE=mod_web_pack
        mod_tx_web_unlink || return 1
        pi_mod_room code "$ENODIA_DIR" "$((PI_MOD_UNDO_KB + PI_MOD_SWAP_DRAFT))" || return 1
        mod_tx_web_swap || return 1
    fi
    if [ "$PI_MOD_DRAFT" = 1 ]; then
        PI_MOD_SWAP_NEED=$PI_MOD_SWAP_DRAFT PI_MOD_TAIL_NEED=$PI_MOD_TAIL_DRAFT
    fi
    pi_mod_room code "$ENODIA_DIR" "$PI_MOD_SWAP_NEED" || return 1
    PI_CRON_DRAFT=
    if grep -qs "^INSTALL_CRON=\${ENODIA_CRONTAB:" "$SRC/install.sh"; then
        PI_CRON_DRAFT="$T/installer-crontab"
        _pmc_source=$PI_CRON_TABLE
        [ -f "$_pmc_source" ] || _pmc_source=/dev/null
        lbl_commit_out "$PI_CRON_DRAFT" cat "$_pmc_source" || return 1
    fi
    mod_tx_stage mod_swap || return 1
    PHASE=mod_swap
    # A legacy DoH owner can keep a running proxy but cannot retire its exit mark.
    if [ "$PI_DOWNGRADE" = 1 ] && [ -f "$ENODIA_DIR/doh-lib.sh" ] &&
        ! grep -qsF ENODIA_DNS_EXIT "$SRC/doh-lib.sh"; then
        _pmc_mangle=$(iptables -t mangle -S 2>/dev/null) || return 1
        if [ -s "$ENODIA_STATE/.doh-exit" ] ||
            printf '%s\n' "$_pmc_mangle" | grep -qxF -- '-N ENODIA_DNS_EXIT'; then
            PI_EXIT_STOPPED=1
            ( . "$ENODIA_DIR/doh-lib.sh"; doh_exit_clear force ) || return 1
        fi
    fi
    # A legacy snapshot can keep dns-scan but lose the site proxy owner.
    # Use the installed owner before the swap replaces its libraries.
    if [ "$PI_DOWNGRADE" = 1 ] && grep -qxF dns-fwd.sh "$T/gone"; then
        if [ -e /tmp/.enodia-dns-fwd.active ] || [ -e /tmp/.enodia-dns-fwd.pending ]; then PI_FWD_STOPPED=1; fi
        if command -v flock >/dev/null 2>&1; then
            sh "$ENODIA_DIR/dns-fwd.sh" stop rollback || return 1
        else
            # The old stop verb requires flock even when nothing was started.
            # Never retire its owner over a live or interrupted forwarding plan.
            [ "$PI_FWD_STOPPED" != 1 ] || return 1
            for _pmc_live in /tmp/dnsmasq.d/enodia-dns-fwd.conf /tmp/.enodia-dns-fwd.ports \
                /tmp/.enodia-dns-fwd.rules /tmp/enodia-dnsfwd-505[456].pid; do
                [ ! -e "$_pmc_live" ] || return 1
            done
        fi
    elif [ "$PI_DOWNGRADE" = 1 ] && [ "$_nc" -le 100211 ] && [ -s /tmp/.enodia-dns-fwd.ports ]; then
        # Older readers take the listener path as the custom anchor. Publish
        # their six fields while the switch lock still excludes replay.
        lbl_commit_out /tmp/.enodia-dns-fwd.ports cut -f1-6 /tmp/.enodia-dns-fwd.ports || return 1
    fi
}

pi_mod_abort() {
    ! mod_tx_child_alive && pi_ws_guard &&
        mod_tx_restore "$(mod_tx_value "$MOD_TX_MARK" stage)" && mod_tx_retire || return 1
    if [ "$PI_EXIT_STOPPED" = 1 ] && [ -f "$ENODIA_DIR/doh-lib.sh" ]; then
        ( . "$ENODIA_DIR/doh-lib.sh"; doh_exit_tick ) || return 1
    fi
    if [ "$PI_FWD_STOPPED" = 1 ]; then : >> /tmp/.enodia-dns-fwd.pending; fi
}

pi_mod_cron_project() {
    [ -n "${PI_MOD_CRON_DROP:-}" ] || return 0
    if [ -n "$PI_CRON_DRAFT" ]; then
        ( ENODIA_CRON_DRAFT=$PI_CRON_DRAFT; cron_module_project "$PI_MOD_CRON_DROP" "$T" 0 "$PI_CRON_DRAFT" "$PI_HERE" )
    else
        cron_module_project "$PI_MOD_CRON_DROP" "$T" 1 "$PI_CRON_TABLE" "$PI_HERE"
    fi
}

pi_mod_publish() {
    if [ "$PI_CATALOG" = 1 ]; then
        (umask 077
            lbl_durable "$ENODIA_STATE/.pkg-sums.full" 600 cat "$PI_FULL_SUMS" &&
                lbl_durable "$ENODIA_STATE/.pkg-release" 600 cat "$PI_RECEIPT" &&
                lbl_durable "$ENODIA_STATE/.pkg-release.repo" 600 text "$PI_RECEIPT_REPO" &&
                mod_state_write "$PI_PRESET" "$PI_MOD_GEN" "$PI_MODULES" "$PI_LANG_EN" "$PI_MIGRATED"
        ) && { cmp -s "$ENODIA_DIR/$SUMS" "$T/mod-sums" ||
            lbl_durable "$ENODIA_DIR/$SUMS" 644 cat "$T/mod-sums"; }
    else
        for _pmod_f in $mod_tx_state_files; do rm -f "$ENODIA_STATE/$_pmod_f" || return 1; done
    fi
}

pi_mod_probe() {
    [ "$FRESH" = 0 ] && [ -s "$ENODIA_STATE/.panel-pass" ] || return 0
    sh "$ENODIA_BOOT/mod-recover.sh" run-listener "$ENODIA_DIR"
}

# 100189 cannot borrow the package lock and skips both steps. Take a
# fresh carrier lease after commit, honoring the watchdog's direct mode.
pi_legacy_replay() {
    _plr_op=repair _plr_direct=0
    if switch_hold "$SWITCH_LOCK" 0 0; then
        LOCK_MINE=1
        if [ "$(cat /tmp/enodia-watchdog.state 2>/dev/null)" = FAILOPEN ]; then _plr_op=rules _plr_direct=1; fi
        _plr_retry=0
        sh "$ENODIA_DIR/vpn-toggle.sh" "$_plr_op" || _plr_retry=1
        ENODIA_NO_CARRIER=$_plr_direct sh "$ENODIA_DIR/heal.sh" replay held || _plr_retry=1
        pi_unlock
        if [ "$_plr_retry" = 0 ]; then
            # The frozen installer reported both steps blocked by our old lease.
            if command -v prog_sub >/dev/null 2>&1; then
                prog_sub rules ok
                prog_sub replay ok
            fi
            return 0
        fi
    fi
    log "После отката правила и настройки проверит следующий запуск heal"
    echo rollback > /tmp/enodia-heal.reason
    case "$(cat /tmp/enodia-heal.lock 2>/dev/null)" in done*) rm -f /tmp/enodia-heal.lock ;; esac
}

pi_mod_finish() {
    if [ "$PI_CATALOG" = 0 ] && [ -f "$SRC/boot.sh" ]; then
        mod_tx_copy "$SRC/boot.sh" "$ENODIA_DIR/boot.sh" 755 || return 1
    fi
    pi_mod_probe || { stop "панель не ответила на порту 8088"; return 1; }
    if [ "$PI_CATALOG" = 1 ]; then
        cmp -s "$ENODIA_STATE/.pkg-sums.full" "$PI_FULL_SUMS" &&
            pi_mod_receipt_valid "$ENODIA_STATE/.code-modules" "$PI_PROJECT_IDS" &&
            mod_verify_tree "$ENODIA_DIR" "$T/man" "$T/mod-sums" || return 1
    elif [ -s "$ENODIA_DIR/$SUMS" ]; then
        update_verify_sums "$ENODIA_DIR" "$SUMS" || return 1
    fi
    if [ -f "$T/install-log" ]; then
        lbl_durable "$MOD_TX_DIR/install-log" 600 cat "$T/install-log" || return 1
    fi
    pi_ws_guard && mod_tx_workspace_release && sync || return 1
    # A previous sweep can contain assets absent from both manifests.
    if [ -f "$MOD_TX_DIR/prior-gone" ]; then
        lbl_commit_out "$T/mod-gone" pi_emit_gone "$T/mod-gone" "$MOD_TX_DIR/prior-gone" || return 1
    fi
    if [ "$MODE:$RAM_ONLY:$PKG_SNAP_ACK" = install:1:1 ]; then
        printf '%s\n' @tight-flash >> "$T/mod-gone" || return 1
    fi
    if [ "$MODE" = rollback ]; then printf '%s\n' @proton >> "$T/mod-gone" || return 1; fi
    mod_tx_check_sweep "$T/mod-gone" && mod_tx_lock || return 1
    PI_RECOVERY_LOCK="$ENODIA_BOOT/.mod-recovery.lock"
    lbl_durable "$ENODIA_BOOT/.mod-gone" 600 cat "$T/mod-gone" || return 1
    # The resident marker still describes a full undo. Retire the copy
    # before commit so even the frozen 1.7 parent releases its staging.
    mod_tx_drop_records || return 1
    rm -f "$MOD_TX_MARK" || return 1
    PHASE="" MOD_TX_OWNER=
    PI_PENDING_SNAP= PI_SAVED_SNAPS=0 PI_TIGHT_CREATED=0
    sync || { PI_KEEP=1; return 3; }
    if [ -f "$MOD_TX_DIR/install-log" ]; then
        mv -f "$MOD_TX_DIR/install-log" "$ENODIA_STATE/.gh-update-install.log" && sync || :
    fi
    mod_tx_discard || :
    _pmf_swept=1
    mod_tx_cleanup || _pmf_swept=0
    [ -z "$PI_MOD_LOCK" ] || lbl_lock_drop_owned "$PI_MOD_LOCK"
    PI_MOD_LOCK=
    lbl_lock_drop_owned "$PI_RECOVERY_LOCK"
    PI_RECOVERY_LOCK=
    while IFS= read -r _pmf_gone; do
        case "$_pmf_gone" in @tight-flash|@proton) continue ;; esac
        NDEL=$((NDEL + 1))
        log "снят файл прежней версии: $_pmf_gone"
    done < "$T/mod-gone"
    if [ -n "${_pmc_leaf_drop:-}" ]; then mod_leaf_release; fi
    pi_unlock
    if [ "$PI_SNAPSHOT_KIND" = legacy ]; then
        pi_cron_unlock
        pi_legacy_replay
    fi
    if [ "$_pmf_swept" = 0 ]; then
        stop "обновление установлено; не удалось удалить прежние файлы"
        return 3
    fi
    if command -v mod_batch_cleanup >/dev/null 2>&1; then
        mod_batch_cleanup "$_pmc_leaf_drop" || log "Не удалось очистить кэш компонентов"
    fi
    if [ -n "$SNAP" ] && [ "$MODE" = install ] && [ "$RAM_ONLY" = 0 ]; then
        pi_rotate "$SNAP" || return 1
        [ ! -e "$SNAP_DIR/.tight-flash" ] || rm -f "$SNAP_DIR/.tight-flash" || return 1
    fi
    if [ -f "$ENODIA_DIR/gh-update.sh" ]; then sh "$ENODIA_DIR/gh-update.sh" bin-purge "after-$MODE" || :; fi
    if [ "$PI_MOD_DRAFT" = 1 ]; then
        _pmf_free=$(pi_free_kb "$ENODIA_DIR") || _pmf_free=
        case "$_pmf_free" in ''|*[!0-9]*) ;; *)
            if [ "$_pmf_free" -lt "$UPDATE_SWAP_MINFREE_KB" ]; then
                log "после обновления на томе кода свободно ${_pmf_free} КБ, резерв ${UPDATE_SWAP_MINFREE_KB} КБ"
            fi ;;
        esac
    fi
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
        if [ "${2:-}" = post-swap ] && [ "${PI_MOD_DRAFT:-0}:$PI_T_KIND" = 1:data ] &&
            fs_same_volume "$T" "$ENODIA_DIR"; then
            # The undo is still on flash. Admission budgeted this log and the draft floor.
            pi_mod_room code "$ENODIA_DIR" "$(($1 + 256))"
            return $?
        fi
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
        if rm -f "$SNAP_DIR/$_s" "$SNAP_DIR/$_s.meta"; then log "снят прежний снимок: ${_s%.tar.gz}"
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
        if [ -f "$SNAP_DIR/$_psname.meta" ]; then
            cp -p "$SNAP_DIR/$_psname.meta" "$T/saved-snaps/$_psname.meta" || return 1
        fi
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
        rm -f "$PI_PENDING_SNAP.part" "$PI_PENDING_SNAP" "$PI_PENDING_SNAP.meta" || _pabort_rc=1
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

pi_snapshot_eligible() (
    [ -s "$ENODIA_DIR/$MAN" ] && cmp -s "$T/old" "$T/have" &&
        grep -qxF "$MAN" "$T/have" && grep -qxF VERSION "$T/have" || exit 1
    while IFS= read -r _pse_path; do
        [ ! -L "$ENODIA_DIR/$_pse_path" ] || exit 1
    done < "$T/have"
    [ ! -L "$ENODIA_DIR/$SUMS" ] || exit 1
    if [ -e "$ENODIA_DIR/$SUMS" ]; then update_verify_sums "$ENODIA_DIR" "$SUMS" || exit 1; fi
    update_mod_live || exit 0
    for _pse_file in $mod_tx_state_files; do
        [ -f "$ENODIA_STATE/$_pse_file" ] && [ -s "$ENODIA_STATE/$_pse_file" ] &&
            [ ! -L "$ENODIA_STATE/$_pse_file" ] || exit 1
    done
    [ -s "$ENODIA_DIR/$SUMS" ] && . "$ENODIA_DIR/modules-lib.sh" && mod_verify_baseline || exit 1
    _pse_projected=$(mod_project_sums "$T/old" "$ENODIA_STATE/.pkg-sums.full" "$ENODIA_DIR/$MAN") || exit 1
    [ "$(printf '%s\n' "$_pse_projected" | LC_ALL=C sort)" = "$(LC_ALL=C sort "$ENODIA_DIR/$SUMS")" ] &&
        [ "$(cat "$ENODIA_STATE/.pkg-release.repo")" = "$(sh "$ENODIA_DIR/gh-update.sh" receipt-repo)" ] &&
        sh "$ENODIA_DIR/gh-update.sh" receipt "$(pi_code "$ENODIA_DIR/VERSION")" \
            "$(mod_field "$ENODIA_DIR/VERSION" TAG)" "$ENODIA_STATE/.pkg-release" >/dev/null
)

pi_public_snapshot() {
    pi_snap_guard || { pi_ws_fail; return 1; }
    if ! pi_snapshot_eligible; then
        PI_NO_PUBLIC=1
        log "Прежний набор файлов неполон или не прошёл проверку. Новая точка отката не создана. При сбое повторите установку с компьютера."
        if [ "$PI_MOD" = 1 ]; then RAM_ONLY=0; return 0; fi
        [ "$RAM_ONLY" = 1 ] || { pi_snapshot "$T/cur.tar.gz" ram; return $?; }
    fi
    [ "$RAM_ONLY" = 0 ] || return 0
    pi_snapshot "$T/snap.tar.gz" ram || return 1
    _psarchive_kb=$(stat -c %s "$SNAP") || return 1
    _psarchive_kb=$(((_psarchive_kb + 1023) / 1024))
    _pscopy_kb=0
    if ! fs_same_volume "$SNAP" "$SNAP_DIR"; then
        _pscopy_kb=$_psarchive_kb
    fi
    _psneed=$_pscopy_kb
    [ "$_psneed" -ge "$UPDATE_SWAP_MINFREE_KB" ] || _psneed=$UPDATE_SWAP_MINFREE_KB
    _psfree=$(pi_free_kb "$SNAP_DIR")
    case "$_psfree" in *[!0-9]*) _psfree="" ;; esac
    if [ "$PI_MOD" = 1 ]; then
        [ -n "$_psfree" ] || return 1
        _psneed=$((_pscopy_kb + UPDATE_SWAP_MINFREE_KB + 32))
    fi
    _pssame=0
    pi_snap_same_volume && _pssame=1
    if [ "$PI_MOD" = 1 ] && [ -s "$T/mod-have" ] &&
        fs_same_volume "$SNAP_DIR" "$ENODIA_STATE" &&
        mod_tx_archive_covers "$SNAP" "$T/mod-have" "$T/snapshot-members"; then
        PI_MOD_REF_SHA=$(update_sha256 "$SNAP") || return 1
    fi
    if [ "$PI_MOD" = 1 ]; then
        _psref=0
        [ -z "$PI_MOD_REF_SHA" ] || _psref=1
        _pscost=$((_pscopy_kb + 4))
        _psquiet=
        [ "$PKG_SNAP_ACK" != 1 ] || _psquiet=quiet
        _psfits=0
        if pi_mod_admit "$_pscost" "$_psref" "$_psquiet"; then
            pi_mod_hold && pi_mod_budget || return 1
            if pi_mod_admit "$_pscost" "$_psref" "$_psquiet"; then _psfits=1; fi
        fi
        if [ "$_psfits" = 0 ]; then
            [ "$PKG_SNAP_ACK" = 1 ] || return 1
            SNAP="" RAM_ONLY=1 PI_MOD_REF_SHA=
            return 0
        fi
    elif ! pi_snapshot_fits 0; then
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
    pi_mod_snapshot_meta "$SNAP" || return 1
    if [ -n "${PI_MOD_REF_SHA:-}" ]; then
        [ "$(update_sha256 "$SNAP")" = "$PI_MOD_REF_SHA" ] || return 1
        # A frozen updater still owns every pending snapshot named by rotate.
        pi_clear_pending && [ ! -e "$UPDATE_RECOVERY_FILE" ] && sync || return 1
        PI_MOD_UNDO_REF=$SNAP PI_PENDING_SNAP=
    fi
    if [ "$PI_MOD" = 1 ]; then
        PI_MOD_DRAFT=0 UPDATE_WS_CODE_KB=$PI_MOD_SWAP_NEED
        : > "$T/mod-web" || return 1
    fi
    log "снимок для отката: ${SNAP##*/}"
    return 0
}

# Изменит ли установка ХОТЬ ЧТО-ТО? Та же сверка, что у замены (cmp по файлу) и у удалений (старый манифест против нового), —
# без записи. Не изменит (переустановка той же версии) — снимок не нужен вовсе: прежде его снимали и тут же стирали (~1 МБ записи на
# флеш, смонтированный `sync`), а при нехватке места ротация успевала унести прежнюю точку отката (ревью ветки, круг 2).
pi_changed() {
    while IFS= read -r _r || [ -n "$_r" ]; do
        pi_swap_source "$_r"
        { [ -f "$ENODIA_DIR/$_r" ] && cmp -s "$_pis_source" "$ENODIA_DIR/$_r" 2>/dev/null; } || return 0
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
pi_panel_recover() {
    if [ "${PI_PANEL_MIGRATION:-0}" = 1 ] && ! sh "$ENODIA_DIR/web-ui.sh" running &&
        ! (unset GATEWAY_INTERFACE; sh "$ENODIA_DIR/web-ui.sh" start); then
        log "панель не запустилась после повторной попытки"
    fi
}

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
        pi_panel_recover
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
    LC_ALL=C awk -v snapshot="$SNAP" 'NR==FNR{m[tolower($0)]=$0;next}
        $0=="@tight-flash" && snapshot!="" {next}
        !(tolower($0) in m) {if (!seen[$0]++) print;next}
        m[tolower($0)]!=$0 {exit 1}' "$T/man" "$@"
}
pi_swap_source() {
    _pis_source="$SRC/$1"
    case "$PI_MOD:$PI_CATALOG:$1" in
        1:1:update-manifest.txt) _pis_source="$PI_PROJECT_MAN" ;;
        1:0:boot.sh) _pis_source="$PI_HERE/boot.sh" ;;
    esac
}

pi_mod_stat_lookup() {
    [ -n "${_pmo_stats:-}" ] || return 1
    _pms_key="$_pmo_nl$1$_pmo_tab"
    _pms_rows="$_pmo_nl$_pmo_stats"
    case "$_pms_rows" in
        *"$_pms_key"*)
            _pms_row=${_pms_rows#*"$_pms_key"}
            _pms_row=${_pms_row%%"$_pmo_nl"*} ;;
        *) return 1 ;;
    esac
    set -- $_pms_row
    [ "$#" = 4 ] || return 1
    case "$1$2$3$4" in *[!0-9]*) return 1 ;; esac
}

pi_mod_file_bytes() (
    if pi_mod_stat_lookup "$1"; then _pmfb_raw=${_pms_row%% *}
    else _pmfb_raw=$(stat -c %s "$1") || exit 1; fi
    if [ "$PI_MOD_UBIFS" = 1 ]; then
        case "$1" in
            *.gz) ;;
            *)
                # UBIFS reports logical blocks in stat. Approximate its
                # smaller compression windows from the gzip stream size.
                _pmfb_gz=$(gzip -c < "$1" 2>/dev/null | wc -c)
                _pmfb_est=$((_pmfb_gz * 19 / 10))
                if [ "$_pmfb_gz" -gt 0 ] && [ "$_pmfb_est" -lt "$_pmfb_raw" ]; then _pmfb_raw=$_pmfb_est; fi
                ;;
        esac
    fi
    printf '%s\n' "$(((_pmfb_raw + PI_MOD_BLOCK - 1) / PI_MOD_BLOCK * PI_MOD_BLOCK))"
)

pi_mod_old_bytes() {
    if pi_mod_stat_lookup "$1"; then _pmob_stat=${_pms_row#* }
    else _pmob_stat=$(stat -c '%h %b %B' "$1") || return 1; fi
    _pmob_bytes=0 _pmob_linked=0
    _pmob_kind=$2
    set -- "$1" $_pmob_stat
    if [ "$2" != 1 ]; then _pmob_linked=1
    elif [ "$_pmob_kind" = removal ]; then return 0
    elif [ "$PI_MOD_UBIFS" = 1 ]; then _pmob_bytes=$(pi_mod_file_bytes "$1") || return 1
    else _pmob_bytes=$(($3 * $4))
    fi
}

# Record the allocated size of each replacement and its adjacent draft.
pi_mod_plan_file() {
    _pmp_src=$2 _pmp_dst="$ENODIA_DIR/$1"
    mod_tx_check_path "$ENODIA_DIR" "$1" || return 1
    if [ -e "$_pmp_dst" ]; then
        [ -f "$_pmp_dst" ] || return 1
        if [ -n "$_pmp_src" ] && { [ "${3:-}" = same ] || cmp -s "$_pmp_src" "$_pmp_dst"; }; then
            if [ "$PI_CATALOG:$1" != 0:boot.sh ] || cmp -s "$SRC/$1" "$_pmp_dst"; then
                printf '%s 0 0 0\n' "$1" >> "$T/mod-writes"
                return $?
            fi
        fi
        printf '%s\n' "$1" >> "$T/mod-have" || return 1
    fi
    printf '%s\n' "$1" >> "$T/mod-touched" || return 1
    _pmp_old=0
    if [ -f "$_pmp_dst" ]; then
        _pmp_kind=replace
        if [ -z "$_pmp_src" ]; then _pmp_kind=removal; fi
        pi_mod_old_bytes "$_pmp_dst" "$_pmp_kind" || return 1
        _pmp_old=$_pmob_bytes
        if [ "$_pmob_linked" = 1 ]; then PI_MOD_LINKED=1; fi
    fi
    [ -n "$_pmp_src" ] || return 0
    _pmp_new=$(pi_mod_file_bytes "$_pmp_src") || return 1
    _pmp_draft=$_pmp_new
    if [ "$PI_CATALOG:$1" = 0:boot.sh ]; then
        # Legacy boot is first swapped to the current dispatcher, then finalized.
        _pmp_final=$(pi_mod_file_bytes "$SRC/$1") || return 1
        _pmp_draft=$((_pmp_new + _pmp_final))
    fi
    printf '%s %s %s %s\n' "$1" "$_pmp_new" "$_pmp_old" "$_pmp_draft" >> "$T/mod-writes"
}

pi_mod_plan_stats() (
    for _pmsc_path do
        shift
        pi_swap_source "$_pmsc_path"
        if [ "$_pis_source" = "$SRC/$_pmsc_path" ]; then
            case "$_pmo_nl$_pmo_same$_pmo_nl" in *"$_pmo_nl$_pmsc_path$_pmo_nl"*) continue ;; esac
        fi
        set -- "$@" "$_pis_source"
        if [ -f "$ENODIA_DIR/$_pmsc_path" ]; then set -- "$@" "$ENODIA_DIR/$_pmsc_path"; fi
    done
    for _pmsc_path in $_pmp_early; do
        if [ -f "$ENODIA_DIR/$_pmsc_path" ]; then set -- "$@" "$ENODIA_DIR/$_pmsc_path"; fi
    done
    [ "$#" -gt 0 ] || exit 0
    stat -c "%n${_pmo_tab}%s %h %b %B" -- "$@" 2>/dev/null
)

pi_mod_plan_order() {
    _pmo_nl='
'
    _pmo_tab=$(printf '\t')
    while :; do
        set --
        while [ "$#" -lt 24 ] && IFS= read -r _pmo_rel; do
            mod_tx_check_path "$ENODIA_DIR" "$_pmo_rel" || return 1
            set -- "$@" "$_pmo_rel"
        done
        [ "$#" -gt 0 ] || return 0
        _pmo_same=$(update_ws_same_files "$SRC" "$ENODIA_DIR" "$@") || _pmo_same=
        # The planner changes neither tree. Keep metadata only for this
        # batch and keep the live checks when the files are actually swapped.
        _pmo_stats=$(pi_mod_plan_stats "$@") || _pmo_stats=
        for _pmo_rel do
            pi_swap_source "$_pmo_rel"
            _pmo_state=
            if [ "$_pis_source" = "$SRC/$_pmo_rel" ]; then
                case "$_pmo_nl$_pmo_same$_pmo_nl" in *"$_pmo_nl$_pmo_rel$_pmo_nl"*) _pmo_state=same ;; esac
            fi
            pi_mod_plan_file "$_pmo_rel" "$_pis_source" "$_pmo_state" || return 1
        done
        for _pmo_rel in $_pmp_early; do pi_mod_plan_file "$_pmo_rel" "" || return 1; done
        _pmp_early=
        _pmo_stats=
    done
}

# There is no panel to send the person to. Name one file of ours on that volume
# whose loss is repairable and which covers the shortage, or the largest one: an
# old snapshot, or a program that nobody uses and «Components» can download.
# REPAIR_NO_SPACE is a contract with the PC side: it shows the line as it is.
pi_forward_space_stop() {   # free, needed, volume role
    _pfs_vol=$PI_MOD_CODE_VOL
    case "$3" in state) _pfs_vol=$PI_MOD_STATE_VOL ;; boot) _pfs_vol=$PI_MOD_BOOT_VOL ;; cron) _pfs_vol=$PI_MOD_CRON_VOL ;; esac
    _pfs_pick=$(MOD_LIB_DIR=$SRC; for _pfs_file in "$SNAP_DIR"/*.tar.gz "$ENODIA_BIN"/*; do
        [ -f "$_pfs_file" ] && [ "$(fs_mount "$_pfs_file")" = "$_pfs_vol" ] || continue
        case "$_pfs_file" in "$SNAP_DIR"/*) ;; *)
            _pfs_name=${_pfs_file##*/} _pfs_name=${_pfs_name%.sqfs}
            mod_program_idle "$_pfs_name" && grep -q "^$_pfs_name[[:space:]]" "$SRC/bin-manifest.txt" || continue ;;
        esac
        printf '%s %s\n' "$(($(stat -c %s "$_pfs_file") / 1024))" "$_pfs_file"
    done | awk -v need="$(($2 - $1))" '
        {ok=($1>=need); if (!seen++ || (ok && (!best || $1<size)) || (!ok && !best && $1>size)) {line=$0; size=$1; best=ok}}
        END {print line}')
    _pfs_note=
    if [ -n "$_pfs_pick" ]; then
        _pfs_how="Освободите место по SSH командой: rm -f '${_pfs_pick#* }' (это ${_pfs_pick%% *} КБ; программу потом вернёт раздел «Компоненты», у работающей место освободится после перезагрузки)"
        case "$_pfs_pick" in *.tar.gz) _pfs_how="Освободите место по SSH командой: rm -f '${_pfs_pick#* }' (это ${_pfs_pick%% *} КБ, прежняя точка отката)" ;; esac
    else
        _pfs_how="Освободите место на этом томе по SSH"
        _pfs_note=". Программы VPN на нём не удаляйте: они могут работать или быть в резерве, без них связь через VPN пропадёт"
    fi
    stop "REPAIR_NO_SPACE: на томе $_pms_name свободно $1 КБ, для восстановления нужно $2 КБ (не хватает $(($2 - $1)) КБ). Панель сейчас не работает. $_pfs_how и повторите установку с компьютера$_pfs_note"
}

pi_is_fresh() {
    [ "$FRESH" = 1 ] || { [ "$MODE" = install ] && [ ! -s "$T/have" ] && [ "${PKG_NEED_PRIOR:-0}" != 1 ]; }
}

pi_mod_space_stop() {
    PI_MOD_SPACE_STOP=1
    case "$3" in
        code) _pms_name=кода ;;
        state) _pms_name=настроек ;;
        boot) _pms_name=загрузки ;;
        cron) _pms_name=расписаний ;;
        *) _pms_name=снимков ;;
    esac
    if [ "$PI_FORWARD" = 1 ]; then pi_forward_space_stop "$1" "$2" "$3"; return; fi
    if pi_is_fresh; then
        stop "на томе $_pms_name свободно $1 КБ, нужно ≥ $2 КБ (не хватает $(($2 - $1)) КБ) — освободите место на роутере и повторите установку"
    else
        stop "на томе $_pms_name свободно $1 КБ, нужно ≥ $2 КБ (не хватает $(($2 - $1)) КБ) — освободите место («Роутер» → «Компоненты» или «Место и накопитель») и повторите"
    fi
}

pi_mod_room() {
    _pmr_free=$(pi_free_kb "$2") || return 1
    case "$_pmr_free" in ''|*[!0-9]*) return 1 ;; esac
    [ "$_pmr_free" -ge "$3" ] && return 0
    pi_mod_space_stop "$_pmr_free" "$3" "$1"
    return 1
}

pi_mod_budget() {
    # Saved state, journal drafts, child markers and two adjacent cron writes.
    # Four plan files, preparation, two journal generations, selection and
    # repo drafts, snapshot metadata, lock, and the bounded installer tail.
    PI_MOD_STATE_KB=$((12 * 4 + PI_INSTALL_LOG_KB)) PI_MOD_BOOT_KB=16 PI_MOD_CRON_KB=8
    PI_MOD_STATE_PUBLISH_KB=0
    # The compressed shared volume charges a KiB per small file. Allow a
    # second KiB for paths and owner records. Other volumes use full blocks.
    if [ "$PI_MOD_STATE_VOL" = "$PI_MOD_CODE_VOL" ] && [ "$PI_MOD_UBIFS" = 1 ]; then
        PI_MOD_STATE_KB=$((12 * 2 + PI_INSTALL_LOG_KB))
    fi
    _pmb_cron=${ENODIA_CRONTAB:-/etc/crontabs/root}
    for _pmb_f in "$_pmb_cron" "$ENODIA_STATE/.code-modules" "$ENODIA_STATE/.pkg-sums.full" \
        "$ENODIA_STATE/.pkg-release" "$ENODIA_STATE/.pkg-release.repo"; do
        [ -f "$_pmb_f" ] || continue
        _pmb_size=$(stat -c %s "$_pmb_f") || return 1
        PI_MOD_STATE_KB=$((PI_MOD_STATE_KB + (_pmb_size + 4095) / 4096 * 4))
        if [ "$_pmb_f" = "$_pmb_cron" ]; then
            PI_MOD_CRON_KB=$((PI_MOD_CRON_KB + (_pmb_size + 4095) / 4096 * 8))
        fi
    done
    if [ "$PI_CATALOG" = 1 ]; then
        for _pmb_f in "$PI_FULL_SUMS" "$PI_RECEIPT"; do
            _pmb_size=$(stat -c %s "$_pmb_f") || return 1
            PI_MOD_STATE_PUBLISH_KB=$((PI_MOD_STATE_PUBLISH_KB + (_pmb_size + 4095) / 4096 * 4))
        done
        PI_MOD_STATE_KB=$((PI_MOD_STATE_KB + PI_MOD_STATE_PUBLISH_KB))
    fi
    _pmb_peak=0
    for _pmb_dest in $mod_tx_helpers $mod_tx_boot_files; do
        _pmb_src="$PI_HERE/${_pmb_dest#mod-tx-}" _pmb_mode=755
        case "$_pmb_dest" in
            stub/*) _pmb_src="$PI_HERE/web/$_pmb_dest"; _pmb_mode=644 ;;
            VERSION) _pmb_mode=644 ;;
        esac
        [ -f "$_pmb_src" ] || continue
        if lbl_boot_same "$_pmb_src" "$ENODIA_BOOT/$_pmb_dest" "$_pmb_mode"; then continue; fi
        _pmb_size=$(pi_mod_file_bytes "$_pmb_src") || return 1
        if [ "$PI_MOD_BOOT_VOL" != "$PI_MOD_CODE_VOL" ]; then
            _pmb_size=$(stat -c %s "$_pmb_src") || return 1
            _pmb_size=$(((_pmb_size + 4095) / 4096 * 4096))
        fi
        _pmb_kb=$(((_pmb_size + 1023) / 1024))
        PI_MOD_BOOT_KB=$((PI_MOD_BOOT_KB + _pmb_kb))
        if [ "$_pmb_kb" -gt "$_pmb_peak" ]; then _pmb_peak=$_pmb_kb; fi
    done
    # Same-volume drafts use the adjacent-copy floor, separate boot needs its own.
    if [ "$PI_MOD_BOOT_VOL" != "$PI_MOD_CODE_VOL" ]; then
        PI_MOD_BOOT_KB=$((PI_MOD_BOOT_KB + _pmb_peak))
    fi
}

pi_mod_retry_need() {
    _pmv_draft_need=
    [ "$PI_MOD_LINKED" = 0 ] || return 0
    if [ "$PI_MOD_PACK_WEB" = 1 ]; then
        if [ ! -s "$T/mod-web" ]; then
            sed -n '/^web\/assets\/panel\.\(js\|css\)$/p' "$T/mod-gone" > "$T/mod-web" || return 1
            PI_MOD_WEB_KB=$(mod_tx_archive_kb "$T/mod-web") || return 1
            while IFS= read -r _pmrt_rel; do
                pi_mod_old_bytes "$ENODIA_DIR/$_pmrt_rel" replace || return 1
                if [ "$_pmob_linked" = 1 ]; then
                    PI_MOD_LINKED=1
                    : > "$T/mod-web"
                    return $?
                fi
                PI_MOD_WEB_CREDIT=$((PI_MOD_WEB_CREDIT + _pmob_bytes / 1024))
            done < "$T/mod-web"
        fi
    elif pi_is_fresh || [ "$PI_MOD_CODE_VOL" != "$PI_MOD_STATE_VOL" ] ||
        [ "$PI_MOD_CODE_VOL" != "$PI_MOD_BOOT_VOL" ]; then
        return 0
    fi
    # Recovery unlinks the touched files and syncs before restoring their preimages.
    _pmv_margin=$((_pmv_need - PI_MOD_SWAP_NEED - _pmv_undo))
    if [ "${PI_T_KIND:-}" = data ] && fs_same_volume "$T" "$ENODIA_DIR"; then
        _pmv_margin=$((_pmv_margin + 128))
    fi
    _pmv_swap_undo=$((_pmv_margin + _pmv_undo + PI_MOD_WEB_KB - PI_MOD_WEB_CREDIT))
    _pmv_late_state=0 _pmv_publish=0
    if [ -s "$T/mod-web" ]; then
        # Full sums, the receipt and the installer log land after the code
        # draft has settled. Publication still budgets both undo archives.
        _pmv_late_state=$((PI_MOD_STATE_PUBLISH_KB + PI_INSTALL_LOG_KB))
        _pmv_publish=$((PI_MOD_SETTLED_GROWTH + 256 + _pmv_swap_undo))
    fi
    _pmv_pack=$((PI_MOD_WEB_KB + UPDATE_SWAP_MINFREE_KB + _pmv_margin - _pmv_late_state))
    _pmv_final=$((PI_MOD_FINAL_NEED + _pmv_margin - PI_MOD_WEB_CREDIT))
    _pmv_reverse=$((PI_MOD_WEB_KB + _pmv_margin + 256))
    _pmv_reverse_code=$((_pmv_reverse + _pmv_undo - PI_MOD_WEB_CREDIT))
    _pmv_draft_need=$((PI_MOD_SWAP_DRAFT + _pmv_swap_undo - _pmv_late_state))
    if [ "$_pmv_draft_need" -lt "$_pmv_pack" ]; then _pmv_draft_need=$_pmv_pack; fi
    if [ "$_pmv_draft_need" -lt "$_pmv_publish" ]; then _pmv_draft_need=$_pmv_publish; fi
    if [ "$_pmv_draft_need" -lt "$_pmv_final" ]; then _pmv_draft_need=$_pmv_final; fi
    if [ "$_pmv_draft_need" -lt "$_pmv_reverse" ]; then _pmv_draft_need=$_pmv_reverse; fi
    if [ "$_pmv_draft_need" -lt "$_pmv_reverse_code" ]; then _pmv_draft_need=$_pmv_reverse_code; fi
}

pi_mod_admit() {
    _pmv_undo=$(((PI_MOD_UNDO_KB + 3) / 4 * 4))
    [ -z "${PI_MOD_UNDO_REF:-}" ] && [ "${2:-0}" = 0 ] || _pmv_undo=0
    _pmv_limit=0 _pmv_draft=0
    _pmv_seen='|'
    _pmv_rows= _pmv_reason=code
    for _pmv_role in code state boot cron snapshot; do
        case "$_pmv_role" in
            code) _pmv_path=$ENODIA_DIR; _pmv_vol=$PI_MOD_CODE_VOL ;;
            state) _pmv_path=$ENODIA_STATE; _pmv_vol=$PI_MOD_STATE_VOL ;;
            boot) _pmv_path=$ENODIA_BOOT; _pmv_vol=$PI_MOD_BOOT_VOL ;;
            cron) _pmv_path=${ENODIA_CRONTAB:-/etc/crontabs/root}; _pmv_vol=$PI_MOD_CRON_VOL ;;
            snapshot) [ "${1:-0}" -gt 0 ] || continue
                _pmv_path=$SNAP_DIR; _pmv_vol=$PI_MOD_SNAPSHOT_VOL ;;
        esac
        case "$_pmv_seen" in *"|$_pmv_vol|"*) continue ;; esac
        _pmv_seen="$_pmv_seen$_pmv_vol|"
        _pmv_need=256
        if [ "$_pmv_vol" = "$PI_MOD_CODE_VOL" ]; then _pmv_need=$PI_MOD_SWAP_NEED; fi
        if [ "$_pmv_vol" = "$PI_MOD_STATE_VOL" ]; then _pmv_need=$((_pmv_need + _pmv_undo + PI_MOD_STATE_KB)); fi
        if [ "$_pmv_vol" = "$PI_MOD_BOOT_VOL" ]; then _pmv_need=$((_pmv_need + PI_MOD_BOOT_KB)); fi
        if [ "$_pmv_vol" = "$PI_MOD_CRON_VOL" ]; then _pmv_need=$((_pmv_need + PI_MOD_CRON_KB)); fi
        if [ "${1:-0}" -gt 0 ] && [ "$_pmv_vol" = "$PI_MOD_SNAPSHOT_VOL" ]; then
            _pmv_need=$((_pmv_need + $1))
            _pmv_snap_floor=$(($1 + 32 + UPDATE_SWAP_MINFREE_KB))
            if [ "$_pmv_need" -lt "$_pmv_snap_floor" ]; then _pmv_need=$_pmv_snap_floor; fi
        fi
        if [ "$MODE" = space-plan ] && [ "$_pmv_role" = code ]; then
            for _pmv_bin in $PI_BOOTSTRAP_BYTES; do
                _pmv_need=$((_pmv_need + (_pmv_bin + PI_MOD_BLOCK - 1) / PI_MOD_BLOCK * PI_MOD_BLOCK / 1024))
            done
        fi
        _pmv_free=$(pi_free_kb "$_pmv_path") || return 1
        case "$_pmv_free" in ''|*[!0-9]*) return 1 ;; esac
        # Keep an admitted draft under the lock if it still fits. In particular,
        # a shared data workspace needs its draft log check while undo exists.
        if [ "${1:-0}:${3:-}:$_pmv_role" = 0:retry:code ] &&
            { [ "$PI_MOD_DRAFT" = 1 ] || [ "$_pmv_free" -lt "$_pmv_need" ]; }; then
            pi_mod_retry_need || return 1
            if [ -n "$_pmv_draft_need" ] && {
                [ "$_pmv_draft_need" -lt "$_pmv_need" ] ||
                { [ "$PI_MOD_DRAFT" = 1 ] && [ "$_pmv_free" -ge "$_pmv_draft_need" ]; }
            }; then
                _pmv_need=$_pmv_draft_need _pmv_draft=1
            fi
        fi
        _pmv_deficit=$((_pmv_need - _pmv_free))
        if [ "$MODE" = space-plan ]; then
            _pmv_rows="$_pmv_rows$(printf '\nneed_%s=%s\nfree_%s=%s\nvolume_%s=%s' \
                "$_pmv_role" "$_pmv_need" "$_pmv_role" "$_pmv_free" "$_pmv_role" "$_pmv_vol")"
        fi
        if [ "$_pmv_role" = code ] || [ "$_pmv_deficit" -gt "$_pmv_limit" ]; then
            _pmv_have=$_pmv_free _pmv_want=$_pmv_need _pmv_mount=$_pmv_vol
        fi
        if [ "$_pmv_deficit" -gt "$_pmv_limit" ]; then
            _pmv_limit=$_pmv_deficit _pmv_reason=$_pmv_role
        fi
    done
    if [ "$MODE" = space-plan ]; then
        _pmv_verdict=ok; [ "$_pmv_limit" -eq 0 ] || _pmv_verdict=none
        printf 'verdict=%s\nneed=%s\nfree=%s\nvolume=%s%s\n' \
            "$_pmv_verdict" "$_pmv_want" "$_pmv_have" "$_pmv_mount" "$_pmv_rows"
        return
    fi
    if [ "$_pmv_limit" -eq 0 ]; then
        if [ "${3:-}" = retry ]; then
            PI_MOD_DRAFT=$_pmv_draft UPDATE_WS_CODE_KB=$PI_MOD_SWAP_NEED
            if [ "$PI_MOD_DRAFT" = 1 ]; then UPDATE_WS_CODE_KB=$PI_MOD_SWAP_DRAFT
            elif [ -s "$T/mod-web" ]; then : > "$T/mod-web" || return 1; fi
        fi
        return 0
    fi
    if [ "${3:-}" != quiet ]; then pi_mod_space_stop "$_pmv_have" "$_pmv_want" "$_pmv_reason"; fi
    return 1
}

pi_mod_plan() {
    PI_MOD_UNDO_REF= PI_MOD_REF_SHA= PI_MOD_UBIFS=0 PI_MOD_BLOCK=4096
    PI_MOD_DRAFT=0 PI_MOD_LINKED=0 PI_MOD_WEB_KB=0 PI_MOD_WEB_CREDIT=0
    _pmp_mount=$( . "$PI_HERE/mount-lib.sh" && mount_path_entry "$(fs_anchor "$ENODIA_DIR")" &&
        printf '%s %s\n' "$MOUNT_PATH_FS" "$MOUNT_PATH_OPTS" )
    case "$_pmp_mount" in ubifs\ *)
        PI_MOD_BLOCK=1024
        case ",${_pmp_mount#* }," in *,compr=none,*) ;; *) PI_MOD_UBIFS=1 ;; esac
        ;;
    esac
    : > "$T/mod-have" && : > "$T/mod-touched" && : > "$T/mod-gone" &&
        : > "$T/mod-web" && : > "$T/mod-writes" || return 1
    _pmp_sums=
    if [ "$PI_CATALOG" = 1 ]; then _pmp_sums="$T/mod-sums"
    elif [ -f "$SRC/pkg-sums.txt" ]; then _pmp_sums="$SRC/pkg-sums.txt"
    elif [ -f "$SRC/$SUMS" ]; then _pmp_sums="$SRC/$SUMS"
    fi
    # Read the link counts for removal-only preimages in the first stat batch.
    _pmp_early=
    if [ -z "$_pmp_sums" ]; then _pmp_early=$SUMS; fi
    while IFS= read -r _pmp_rel; do
        mod_tx_check_path "$ENODIA_DIR" "$_pmp_rel" || return 1
        [ -e "$ENODIA_DIR/$_pmp_rel" ] || continue
        [ -f "$ENODIA_DIR/$_pmp_rel" ] || return 1
        case "$_pmp_rel" in
            access-sched.sh|dns-intercept.sh|tasks.sh)
                # Legacy installers can still wire or run these by filename.
                _pmp_early="$_pmp_early $_pmp_rel" ;;
            *) printf '%s\n' "$_pmp_rel" >> "$T/mod-gone" || return 1 ;;
        esac
    done < "$T/gone"
    pi_mod_plan_order < "$T/order" || return 1
    [ -z "$_pmp_sums" ] || pi_mod_plan_file "$SUMS" "$_pmp_sums" || return 1
    # Keep index publication last and account for sums written after the swap.
    # Only the early replacements contribute reclaim before the growing writes.
    # Keep both the planner and the swap on the same dependency order.
    # A file that calls a function which is NEW in a library of this release must not land before it, or a tick in between runs
    # the new caller over the old library. Those files wait for the growth phase, and there the libraries go first: the ones
    # that wait for nothing, then the waiting ones. dev/pkg-order-test.sh derives the list from the code.
    # Keep this order for a 1.7 rollback too: an unreadable count preserves the live set and aborts the pass, and DNS setters have their own lock.
    _pmp_wait="awg_setup.sh wifi-lib.sh wifi-stats.sh web/cgi-bin/sysinfo udp-check.sh vpn-toggle.sh apply-bypass.sh ct-lib.sh ipt-lib.sh ks-lib.sh devwatch.sh web/cgi-bin/ping access-sched.sh boot.sh cfg-names.sh cron-lib.sh dns-probe-lib.sh dns-scan.sh doh-lib.sh domain.sh dump.sh events.sh geo.sh gh-update.sh
        heal.sh install.sh iplist-update.sh lists-lib.sh lists-update.sh mark-core.sh modules-lib.sh packages.sh pkg-install.sh premium.sh
        proto-install.sh ram-usage.sh road.sh selection-journal.sh server-checks-lib.sh server-favs.sh server-ranking.sh slot-tun-lib.sh slots.sh speed-cap.sh status.sh
        stock-svc.sh subs-import.sh subs-lib.sh switch-vpn.sh tasks.sh traffic-acct.sh traffic-dev.sh transport-awg.sh transport-byedpi.sh transport-hy2.sh
        masque.sh transport-masque.sh transport-trusttunnel.sh transport.sh uninstall.sh update-sched.sh warp.sh watchdog.sh web/cgi-bin/action
        web/cgi-bin/backup web/cgi-bin/binup web/cgi-bin/data web/cgi-bin/list web/cgi-bin/status web/cgi-bin/traffic xray-batch.sh xray-profile-lib.sh xray-test.sh
        dev-names.sh dhcp-static.sh dns-hosts.sh dns-lib.sh groups.sh lease-lib.sh port-lib.sh rt-import.sh web/cgi-bin/2fa web/cgi-bin/login
        usb-offload.sh xray-transport.sh zapret.sh"
    for _pmp_phase in shrinks growth; do
        lbl_commit_out "$T/mod-$_pmp_phase" awk -v phase="$_pmp_phase" -v wait="$_pmp_wait" '
            BEGIN {split(wait,w); for(i in w) held[w[i]]=1}
            $1=="web/index.html" || $1==".pkg-sums" {last[$1]=$0; next}
            ($2<$3 && !($1 in held)) == (phase=="shrinks") {
                if ($1 !~ /-lib[.]sh$/) { if ($2<$3) down[++d]=$0; else rest[++m]=$0 }
                else if ($1 in held) late[++k]=$0
                else lib[++n]=$0
            }
            END {
                for(i=1;i<=n;i++) print lib[i]
                for(i=1;i<=k;i++) print late[i]
                # a waiting file that got smaller goes before those that grow: its blocks pay for theirs
                for(i=1;i<=d;i++) print down[i]
                for(i=1;i<=m;i++) print rest[i]
                if (phase=="growth") {
                    if ("web/index.html" in last) print last["web/index.html"]
                    if (".pkg-sums" in last) print last[".pkg-sums"]
                }
            }' "$T/mod-writes" || return 1
    done
    lbl_commit_out "$T/order" awk '$1 != ".pkg-sums" {print $1}' "$T/mod-shrinks" "$T/mod-growth" &&
        pi_order_complete || return 1
    PI_MOD_CODE_VOL=$(fs_mount "$ENODIA_DIR")
    PI_MOD_STATE_VOL=$(fs_mount "$ENODIA_STATE")
    PI_MOD_STATE_VOL=${PI_MOD_STATE_VOL:-$PI_MOD_CODE_VOL}
    PI_MOD_PACK_WEB=0
    if [ "$PI_MOD_CODE_VOL" = "$PI_MOD_STATE_VOL" ] && grep -qxF web/assets/panel.js "$T/mod-gone"; then
        PI_MOD_PACK_WEB=1
    fi
    : > "$T/mod-sync" || return 1
    _pmp_reserve=$UPDATE_SWAP_MINFREE_KB
    [ "$PI_FORWARD" = 0 ] || _pmp_reserve=$PI_FORWARD_FREE_KB
    _pmp_peaks=$(awk -v reserve="$_pmp_reserve" -v barriers="$T/mod-sync" -v packed="$PI_MOD_PACK_WEB" '
        BEGIN {peak=reserve; tail=reserve; swap_draft=256; tail_draft=256}
        phase=="measure" {
            if (packed) {
                # Growth plus the adjacent draft with all prior reclaims synced.
                adjacent=growth+measured+$4
                if (adjacent>clean_peak) clean_peak=adjacent
                measured+=$2-$3
            }
            next
        }
        {
            if (phase=="growth") {
                if (!growing++) boundary=growth
                # In a packed upgrade, only bring the barrier forward if
                # pending reclaims would raise the unavoidable draft peak.
                if ($1==".pkg-sums" || reclaim>=131072 || (packed && reclaim && growth+reclaim+$4>clean_peak)) {
                    if ($1!=".pkg-sums") {
                        print $1 > barriers
                        barrier_bytes+=length($1)+1
                    }
                    reclaim=0
                }
                adjacent=growth+reclaim+$4
                reclaim+=$3
            } else {
                # All early drafts are charged until the reclaim barrier.
                pending+=$4
                adjacent=pending
            }
            growth+=$2-$3
            settled=int((growth+1023)/1024)+reserve
            draft=int((adjacent+1023)/1024)+256
            if (draft>swap_draft) swap_draft=draft
            need=(settled>draft ? settled : draft)
            if (need>peak) peak=need
            if (growing) {
                settled=int((growth-boundary+1023)/1024)+reserve
                draft=int((adjacent-boundary+1023)/1024)+256
                if (draft>tail_draft) tail_draft=draft
                need=(settled>draft ? settled : draft)
                if (need>tail) tail=need
            }
        }
        END {print peak, tail, swap_draft, tail_draft, int((growth+1023)/1024), barrier_bytes+0}
    ' "$T/mod-shrinks" phase=measure "$T/mod-growth" phase=growth "$T/mod-growth") || return 1
    read -r PI_MOD_SWAP_NEED PI_MOD_TAIL_NEED PI_MOD_SWAP_DRAFT PI_MOD_TAIL_DRAFT PI_MOD_SETTLED_GROWTH _pmp_barrier_bytes <<EOF
$_pmp_peaks
EOF
    PI_MOD_FINAL_NEED=$((PI_MOD_SETTLED_GROWTH + _pmp_reserve))
    # BusyBox awk can succeed after losing writes to a full workspace.
    if ! _pmp_sync_bytes=$(wc -c < "$T/mod-sync") || [ "$_pmp_sync_bytes" -ne "$_pmp_barrier_bytes" ]; then
        stop "не удалось записать полный список замен — ничего не заменено"
        return 1
    fi
    PI_MOD_UNDO_KB=0
    [ "$PI_FORWARD" = 1 ] || PI_MOD_UNDO_KB=$(mod_tx_archive_kb "$T/mod-have") || return 1
    PI_MOD_BOOT_VOL=$(fs_mount "$ENODIA_BOOT")
    PI_MOD_CRON_VOL=$(fs_mount "${ENODIA_CRONTAB:-/etc/crontabs/root}")
    PI_MOD_SNAPSHOT_VOL=$(fs_mount "$SNAP_DIR")
    PI_MOD_BOOT_VOL=${PI_MOD_BOOT_VOL:-$PI_MOD_CODE_VOL}
    PI_MOD_CRON_VOL=${PI_MOD_CRON_VOL:-$PI_MOD_BOOT_VOL}
    PI_MOD_SNAPSHOT_VOL=${PI_MOD_SNAPSHOT_VOL:-$PI_MOD_STATE_VOL}
    pi_mod_budget || return 1
    UPDATE_WS_CODE_KB=$PI_MOD_SWAP_NEED
    if [ "$MODE" = space-plan ]; then pi_mod_admit; return; fi
    if [ "$PI_FORWARD" = 1 ]; then pi_mod_admit 0 0 quiet || mod_pc_room; return; fi
    pi_mod_admit 0 0 retry
}
pi_prepare_swap() {
    : > "$T/absent" || { stop "не удалось подготовить журнал новых файлов"; return 1; }
    # Порядок: всё, кроме страницы, потом страница. Checked sink + complete-order check before first rename.
    if ! lbl_commit_out "$T/order" pi_emit_order || ! pi_order_complete; then
        stop "не удалось записать полный список замен — ничего не заменено"
        return 1
    fi
    if [ "$PI_MOD" = 1 ]; then
        for _pps_raw in "$SRC/$MAN" "$ENODIA_DIR/$MAN"; do
            [ "$PI_FORWARD" = 0 ] || [ "$_pps_raw" = "$SRC/$MAN" ] || continue
            [ -f "$_pps_raw" ] || continue
            LC_ALL=C awk '/^[[:space:]]*#/ || !NF {next}
                /[^A-Za-z0-9._\/-]/ || /[.](\/|$)/ || seen[tolower($0)]++ {exit 1}' "$_pps_raw" || return 1
        done
        for _pps_list in old man; do
            while IFS= read -r _pps_path || [ -n "$_pps_path" ]; do
                mod_tx_check_path "$ENODIA_DIR" "$_pps_path" || {
                    stop "небезопасный путь в манифесте: $_pps_path"
                    return 1
                }
            done < "$T/$_pps_list"
        done
    fi
    if [ -s "$T/old" ]; then
        if ! lbl_commit_out "$T/gone" pi_emit_gone "$T/old"; then
            stop "не удалось записать список удаляемых файлов — ничего не заменено"
            return 1
        fi
    else
        : > "$T/gone" || { stop "не удалось подготовить список удаляемых файлов"; return 1; }
    fi
    if [ "$PI_MOD" = 1 ] && ! update_mod_live && ! grep -qxF pkg-sums.txt "$T/gone"; then
        printf '%s\n' pkg-sums.txt >> "$T/gone" || return 1
    fi
}
pi_panel_before_index() {
    [ "$PI_FORWARD" = 0 ] || return 0
    [ -f "$SRC/web/gzwrap" ] || return 0
    [ -f "$ENODIA_DIR/web-ui.sh" ] || return 1
    sh "$ENODIA_DIR/web-ui.sh" running || return 0
    PI_PANEL_MIGRATION=1
    if [ "$PI_MOD" = 1 ]; then
        MOD_TX_LISTENER_RESTART=1
        mod_tx_stage mod_swap || return 1
        sh "$ENODIA_BOOT/mod-recover.sh" run-gzip-listener "$ENODIA_DIR"
        return $?
    fi
    (unset GATEWAY_INTERFACE; sh "$ENODIA_DIR/web-ui.sh" start --require-gzip)
}
pi_swap() {
    NREP=0; NDEL=0
    _pis_barrier= _pis_sync_list=
    _pis_draft=${PI_MOD_DRAFT:-0} _pis_next=16
    _pis_nl='
'
    if [ "$PI_MOD" = 1 ]; then
        _pis_sync_list=$(cat "$T/mod-sync") || return 1
        if [ -s "$T/mod-shrinks" ] || [ "$_pis_draft" = 1 ]; then
            _pis_barrier=$(awk '$1 != ".pkg-sums" {print $1; exit}' "$T/mod-growth")
            _pis_floor=256
            if [ -s "$T/mod-shrinks" ]; then _pis_floor=$PI_MOD_TAIL_NEED; fi
        fi
    fi
    # «N of M» for the screen: every file the loop passes counts, the unchanged ones too — the screen asks how far the swap went,
    # not how much it wrote. About twenty writes a swap whatever M is: the panel asks every 2 s, and a write per file is a fork more
    # per file on the slowest stage (the swap on a USB drive).
    _pim=$(awk 'END {print NR}' "$T/order" 2>/dev/null); _pim=${_pim:-0}; _pin=0; _pik=$((_pim / 20 + 1))
    prog_stage swap "$_pim"
    while IFS= read -r _r || [ -n "$_r" ]; do
        if [ "$_r" = "$_pis_barrier" ]; then
            # pi_mod_room syncs before checking the budget after early shrinks.
            pi_mod_room code "$ENODIA_DIR" "$_pis_floor" || return 1
        fi
        case "$_pis_nl$_pis_sync_list$_pis_nl" in *"$_pis_nl$_r$_pis_nl"*) sync || return 1 ;; esac
        pi_swap_guard || return 1
        _pin=$((_pin + 1))
        if [ $((_pin % _pik)) = 0 ]; then prog_count "$_pin" "$_pim"; fi
        # Путь проверен при чтении манифеста, но между проверкой и записью список лежал файлом — перепроверка стоит ноль.
        update_ws_safe_rel "$_r" || { stop "путь вне белого списка в списке замен: $_r"; return 1; }
        if [ "$_r" = web/index.html ] && ! pi_panel_before_index; then
            stop "не удалось подключить сжатые файлы панели — новая страница не опубликована"
            return 1
        fi
        pi_swap_source "$_r"
        _s=$_pis_source; _d="$ENODIA_DIR/$_r"
        if [ "$PI_MOD:$PI_CATALOG:$_r" = 1:0:boot.sh ]; then _s="$ENODIA_BOOT/boot.sh"; fi
        _m=644; update_ws_exec_rel "$_r" && _m=755
        if [ -f "$_d" ] && cmp -s "$_s" "$_d" 2>/dev/null; then
            if [ "$PI_MOD" != 1 ] || { [ "$_m" = 755 ] && [ ! -x "$_d" ]; }; then
                chmod "$_m" "$_d" 2>/dev/null || :
            fi
            continue
        fi
        if [ ! -f "$_d" ]; then
            printf '%s\n' "$_r" >> "$T/absent" || { stop "не записался журнал новых файлов"; return 1; }
        fi
        [ -d "${_d%/*}" ] || mkdir -p "${_d%/*}" 2>/dev/null
        if [ "${PI_WS:-0}" = 1 ] &&
            { [ -L "$_d" ] || [ -L "$_d.new" ] || ! update_ws_id "${_d%/*}" >/dev/null; }; then
            UPDATE_WS_BOUND=mount; pi_ws_fail; return 1
        fi
        if cp "$_s" "$_d.new" 2>/dev/null && { chmod "$_m" "$_d.new" 2>/dev/null || [ "$PI_MOD" = 1 ]; } &&
            cmp -s "$_s" "$_d.new" && { [ "$PI_MOD" = 0 ] || [ "$_m" != 755 ] || [ -x "$_d.new" ]; } &&
            mv -f "$_d.new" "$_d" 2>/dev/null; then
            NREP=$((NREP + 1))
            if [ "$_pis_draft" = 1 ] && [ "$NREP" -eq "$_pis_next" ]; then
                pi_mod_room code "$ENODIA_DIR" 256 || return 1
                _pis_next=$((_pis_next + 16))
            fi
        else
            rm -f "$_d.new" 2>/dev/null
            stop "не записался $_r (нет места? накопитель пропал?)"
            return 1
        fi
    done < "$T/order"
    if [ "$_pis_draft" = 1 ]; then
        _pis_floor=256
        if [ -s "$T/mod-web" ]; then _pis_floor=$((_pis_floor + PI_MOD_STATE_PUBLISH_KB + PI_INSTALL_LOG_KB)); fi
        pi_mod_room code "$ENODIA_DIR" "$_pis_floor" || return 1
    elif [ "$PI_MOD" = 1 ]; then
        sync || return 1
    fi
    # Удаления: было в старом манифесте, нет в новом. Сверяем с манифестом ЦЕЛИКОМ, а не с тем, что
    # нашлось в источнике: файл, которого нет в снимке, остаётся прежним, а не исчезает. Манифест не пуст
    # (проверено выше) — `grep -f` с пустым файлом совпал бы со всем.
    if [ "$PI_MOD:$PI_CATALOG:$FRESH" = 1:0:0 ] && [ -s "$ENODIA_STATE/.panel-pass" ] &&
        [ -f "$ENODIA_DIR/web/gzwrap" ] && [ -f "$ENODIA_DIR/web-ui.sh" ]; then
        mod_tx_stage mod_post || return 1
        PHASE=mod_post
        pi_mod_probe || return 1
    fi
    if [ -s "$T/old" ]; then
        while IFS= read -r _r || [ -n "$_r" ]; do
            pi_swap_guard || return 1
            [ -n "$_r" ] || continue
            update_ws_safe_rel "$_r" || continue
            [ -f "$ENODIA_DIR/$_r" ] || continue
            if [ "$PI_MOD" = 1 ]; then
                case "$_r" in access-sched.sh|dns-intercept.sh|tasks.sh) ;; *) continue ;; esac
            fi
            if [ "$PI_MOD" = 1 ] && [ "$_r" = access-sched.sh ]; then
                _pi_as="$ENODIA_DIR/$_r"
                if ! grep -qsF 'cmd_unwire "${1:-}"' "$_pi_as" && [ -f "$PI_HERE/access-sched.sh" ]; then
                    _pi_as="$PI_HERE/access-sched.sh"
                fi
                if grep -qsE "^[[:space:]]*unwire\)" "$_pi_as"; then
                    ENODIA_DIR="${_pi_as%/*}" ENODIA_STATE="$ENODIA_STATE" ENODIA_BOOT="$ENODIA_BOOT" \
                        sh "$_pi_as" unwire strict || return 1
                fi
            fi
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

pi_probe_copy() {    # relative path, current free KiB; result in _pdelta, zero if unmeasurable
    _pprobe="$ENODIA_DIR/.enodia-space-probe.$$"
    _pf2= _pdelta=0
    if cp "$SRC/$1" "$_pprobe" 2>/dev/null && sync 2>/dev/null; then
        _pf2=$(pi_free_kb "$ENODIA_DIR")
    fi
    rm -f "$_pprobe" 2>/dev/null || { stop 'не удалось снять пробную копию'; return 1; }
    _pprobe=
    # The next projection or swap must see these blocks as free on UBIFS.
    sync 2>/dev/null
    case "$_pf2" in
        ''|*[!0-9]*) ;;
        *) _pdelta=$(($2 - _pf2)) ;;
    esac
}

pi_space_ok() {    # $1 = allow RAM-only reclaim; $2 = projected snapshot cost on the code volume, if any
    pi_ws_guard || return 1
    pi_reap_probes
    _pf=$(pi_free_kb "$ENODIA_DIR"); case "$_pf" in ''|*[!0-9]*) return 1 ;; esac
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
    # UBIFS can store a compressible file in less space than its raw size.
    # Require a measured allocation and keep the full reserve after net growth.
    _pbytes=$UPDATE_WS_SWAP_GROWTH
    if [ "$_pnet" -ge "$UPDATE_SWAP_MINFREE_KB" ] && [ -n "$UPDATE_WS_SWAP_NEW" ]; then
        while read -r _praw _pnew; do
            pi_probe_copy "$_pnew" "$_pf" || return 1
            if [ "$_pdelta" -gt 0 ]; then
                _pbytes=$((_pbytes - _praw + _pdelta * 1024))
            fi
        done <<EOF
$UPDATE_WS_SWAP_NEW
EOF
        # Obsolete files still exist throughout the swap. Each new copy adds its full allocation.
        _pnewneed=$(update_ws_swap_need_kb "$((_pbytes + UPDATE_WS_SWAP_BYTES - UPDATE_WS_SWAP_GROWTH))")
        if [ "$_pnet" -ge "$_pnewneed" ]; then
            UPDATE_WS_CODE_KB=$_pnewneed
            return 0
        fi
    fi
    _pother=$(((_pbytes - UPDATE_WS_SWAP_PROBE_GROWTH + 1023) / 1024))
    _pgrowth=$(((_pbytes + 1023) / 1024))
    _pother_overlap=$(((UPDATE_WS_SWAP_OTHER + 1023) / 1024))
    if [ "$_pnet" -ge "$UPDATE_SWAP_MINFREE_KB" ] && [ -n "$_pbig" ]; then
        if [ "$_pcredit" -gt 0 ]; then
            # The RAM-only path measures after rotation, when these blocks are available.
            [ "$((_pnet - _pgrowth))" -ge "$UPDATE_SWAP_MINFREE_KB" ] && return 0
        else
            pi_probe_copy "$_pbig" "$_pf" || return 1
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
        fi
    fi
    if [ -z "$2" ]; then
        if pi_is_fresh; then
            stop "на томе кода свободно ${_pf} КБ, нужно ≥ ${_pneed} — освободите место на роутере и повторите установку"
        else
            stop "на томе кода свободно ${_pf} КБ, нужно ≥ ${_pneed} — освободите место («Роутер» → «Место и накопитель») и повторите"
        fi
    fi
    return 1
}

# --- 6. установщик новой версии ------------------------------------------------------------------------
pi_exec_installer() {
    if [ "$PI_MOD" = 1 ]; then
        if [ -n "$PI_CRON_DRAFT" ]; then
            ENODIA_CRON_DRAFT=$PI_CRON_DRAFT ENODIA_CRON_LIVE=$PI_CRON_TABLE ENODIA_CRONTAB=$PI_CRON_DRAFT
            export ENODIA_CRON_DRAFT ENODIA_CRON_LIVE ENODIA_CRONTAB
        fi
        [ -f "$ENODIA_BOOT/mod-recover.sh" ] &&
            INSTALL_PROTO=none INSTALL_FROM_PKG=1 sh "$ENODIA_BOOT/mod-recover.sh" run-installer "$ENODIA_DIR" 6>&- 7>&-
    else
        INSTALL_PROTO=none INSTALL_FROM_PKG=1 sh ./install.sh
    fi
}

pi_run_installer() {
    if [ "$PKG_INSTALL_VERBOSE" = 1 ] && [ "$PI_CATALOG" = 1 ]; then
        PI_HANDOVER=1
        sh "$PI_HERE/boot.sh" stub-down || { stop "не удалось освободить порт 8088"; return 1; }
    fi
    [ -f "$ENODIA_DIR/install.sh" ] || { log "ВНИМАНИЕ: в наборе нет install.sh — cron и бутстрап не пересобраны"; return 1; }
    log "запускаю установщик версии $(pi_name "$ENODIA_DIR/VERSION") (режим «только панель»: транспорт и его правила не трогает)…"
    if [ "$PI_CATALOG" = 1 ] && [ "$FRESH" = 1 ]; then
        case " $PI_MODULES " in *" lang-en "*) ;; *) INSTALL_LANG=ru; export INSTALL_LANG ;; esac
    fi
    ( cd "$ENODIA_DIR" && pi_exec_installer
      echo $? > "$T/installer-exit" ) 2>&1 | tail -c "$((PI_INSTALL_LOG_KB * 1024))" > "$T/inst"
    _pir=$(cat "$T/installer-exit" 2>/dev/null) || _pir=1
    # Вывод установщика — СВОИМ файлом, а не в журнал обновления: его ~40 строк вытеснили бы из журнала экрана (последние 60
    # строк) то, что человеку важно, — подпись, замены, итог. В журнал — одна строка, а при сбое — хвост с причиной. Цвета
    # старого установщика (он не знает INSTALL_FROM_PKG) — мусор, снимаем.
    _pil_log=$INST_LOG
    if [ "$PI_MOD" = 1 ]; then _pil_log="$T/install-log"; fi
    sed "s/$(printf '\033')\[[0-9;]*m//g" "$T/inst" | tr -d '\033' > "$_pil_log" 2>/dev/null
    # Установка с ПК (PKG_INSTALL_VERBOSE) показывает его ЦЕЛИКОМ: там это не журнал экрана, а консоль человека, и его
    # строки (нет интернета, прежняя версия рядом) — ответ, а не шум.
    if [ -n "$PKG_INSTALL_VERBOSE" ]; then sed 's/^/  | /' "$_pil_log" 2>/dev/null; fi
    if [ "$_pir" = 0 ]; then
        if [ -z "$PKG_INSTALL_VERBOSE" ]; then
            sed -n 's/^tasks\.sh: \(ВНИМАНИЕ: \)/\1/p' "$_pil_log" |
                while IFS= read -r _pil_warn; do log "$_pil_warn"; done
        fi
        log "установщик отработал (его журнал: $INST_LOG)"
    elif [ -n "$PKG_INSTALL_VERBOSE" ]; then
        log "установщик кончился ошибкой (его журнал: $INST_LOG)"
    else
        log "последние строки установщика ($INST_LOG):"
        tail -n 8 "$_pil_log" 2>/dev/null | sed 's/^/  | /'
    fi
    return "$_pir"
}

# The incoming reader may not understand a dead worker's journal. Only
# the installed transport may settle it, before taking the exits registry.
pi_settle_selection() (
    [ -e "$ENODIA_STATE/.selection" ] || [ -L "$ENODIA_STATE/.selection" ] || return 0
    _pss_lib="${1:-$PI_HERE}/selection-journal.sh"
    [ -f "$_pss_lib" ] || return 1
    . "$_pss_lib"
    sel_pending || return 0
    [ "$PI_FORWARD" = 0 ] && [ "$(cat "$SWITCH_LOCK" 2>/dev/null)" = "$$" ] &&
        [ -f "$ENODIA_DIR/transport.sh" ] && sh "$ENODIA_DIR/transport.sh" select-recover &&
        ! sel_pending
)

pi_lock_strict() {
    [ "$LOCK_MINE" = 0 ] || return 0
    if ! { command -v switch_hold >/dev/null 2>&1 && switch_hold "$SWITCH_LOCK" "$LOCK_WAIT"; }; then
        stop "не удалось взять лок смены транспорта — повторите обновление позже"
        return 1
    fi
}

pi_downgrade_guard() {
    [ "$LOCK_MINE" = 1 ] || { stop "не удалось взять лок смены транспорта"; return 1; }
    pi_settle_selection "$ENODIA_DIR" || { stop "не удалось завершить изменение сервера — возврат к прежней версии отменён"; return 1; }
    if [ -f "$ENODIA_DIR/slots.sh" ]; then
        PI_REGISTRY_LOCK=$(sh "$ENODIA_DIR/slots.sh" hold-registry "$$") &&
            [ -n "$PI_REGISTRY_LOCK" ] && [ "$(cat "$PI_REGISTRY_LOCK/pid")" = "$$" ] ||
            { stop "реестр выходов занят — повторите откат"; return 1; }
    fi
    if [ -f "$PI_HERE/modules-lib.sh" ] &&
        { ! grep -qxF transport-masque.sh "$T/man" || ! grep -qxF masque.sh "$T/man"; }; then
        _pi_missing=$( . "$PI_HERE/modules-lib.sh"; mod_masque_remove_ready ) ||
            { stop "$_pi_missing"; return 1; }
    fi
    if [ -s "$ENODIA_STATE/.transport" ] || [ -s "$ENODIA_STATE/.slots" ]; then
        sh "$ENODIA_DIR/transport.sh" rollback-guard "$T/man" || return 1
    fi
    if [ "$PI_MOD" = 1 ] && [ -f "$ENODIA_DIR/modules-lib.sh" ]; then
        pi_cron_hold || return 1
        _pi_missing=$( . "$ENODIA_DIR/modules-lib.sh"; mod_guard_rollback "$T/man" "$PI_SNAPSHOT_INLINE" "$SRC" ) ||
            { stop "${_pi_missing:-в снимке нет файлов включённого компонента}"; return 1; }
    fi
}

cmd_install() {
    pi_ws_open || { pi_ws_fail; return 1; }
    pi_gate || return 1
    # Keep the installer's catalog out of the incoming snapshot's module plan.
    if [ -f "$PI_HERE/modules-lib.sh" ]; then
        MOD_WARP_LOCK=$(
            . "$PI_HERE/modules-lib.sh"
            mod_warp_admit || exit 1
            printf '%s\n' "$MOD_WARP_LOCK"
        ) || { stop "Идёт работа с WARP — дождитесь её окончания"; return 1; }
    fi
    if [ "$PI_FORWARD" = 1 ]; then
        pi_settle_selection || { stop "не завершена смена сервера"; return 1; }
        mod_pc_repair || { stop "$MOD_TX_WHY — повторите установку с компьютера"; return 1; }
        return 0
    fi
    if [ "${PI_WS:-0}" = 1 ] && [ -f "${UPDATE_RECOVERY_FILE:-}" ] && command -v update_ws_recover >/dev/null 2>&1; then
        update_ws_recover || { stop "не удалось завершить восстановление прежней установки"; return 1; }
    fi
    store_update_guard "$TAG" || return 1
    prog_stage chk        # the updater's checks go on here (manifest, paths, syntax) — the same stage, its time counts on
    pi_check_src || return 1
    _nn=$(pi_name "$SRC/VERSION"); _nc=$(pi_code "$SRC/VERSION")
    _on=$(pi_name "$ENODIA_DIR/VERSION"); _oc=$(pi_code "$ENODIA_DIR/VERSION")
    if [ "$MODE" = rollback ] || { [ "$PKG_INSTALL_VERBOSE" = 1 ] && [ "$PKG_NEED_PRIOR" != 1 ] &&
        [ -n "$_oc" ] && [ "$_nc" -lt "$_oc" ]; }; then
        PI_DOWNGRADE=1
    fi
    if [ "$PI_DOWNGRADE" = 1 ] && [ -f "$ENODIA_DIR/ks-lib.sh" ]; then
        . "$ENODIA_DIR/ks-lib.sh"
        ks_downgrade_gate "$_nn" '' check "$SRC" || return 1
        PI_KS_DOWNGRADE=1
    fi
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
        pi_mod_prepare || { stop "не удалось проверить модульный пакет"; return 1; }
        if [ "$PI_DOWNGRADE:$PI_CATALOG" = 1:0 ]; then
            PI_SNAPSHOT_KIND=legacy PI_SNAPSHOT_INLINE=legacy
        fi
        pi_have || return 1
        if [ -s "$T/have" ]; then
            if [ "$PI_MOD_REPAIR" = 1 ] || ! pi_changed; then NOSNAP=1
            elif [ "$UPDATE_WS_RAM_RESCUE" = 1 ]; then RAM_ONLY=1
            fi
        fi
    else
        pi_mod_prepare || { stop "не удалось проверить состав снимка"; return 1; }
        pi_have || return 1
    fi
    if [ "$PI_MOD" = 1 ]; then
        pi_prepare_swap && pi_mod_plan || return 1
    else
        # Equal files skip the adjacent copies that the swap-space gate budgets for.
        [ "$NOSNAP" = 1 ] || pi_space_ok "$RAM_ONLY" || return 1
    fi
    # A refused install must leave the previous public rollback target in place.
    if [ "$MODE:$PI_DOWNGRADE" = install:1 ]; then
        if [ "$PI_MOD" = 1 ]; then pi_mod_hold || return 1
        else pi_lock_strict || return 1; LOCK_MINE=1; fi
        pi_downgrade_guard || return 1
    fi
    prog_stage snap
    if [ "$MODE" = rollback ]; then
        if [ -f "$ENODIA_DIR/gh-update.sh" ] && [ "$(sh "$ENODIA_DIR/gh-update.sh" bin-arch)" = armv7sf ]; then
            pi_cache_bins
        fi
        # Снимок текущего — только для самовозврата, в ОЗУ: сохранять его незачем, а ротация унесла
        # бы тот самый снимок, к которому откатываемся.
        [ "$PI_MOD" = 1 ] || pi_snapshot "$T/cur.tar.gz" || return 1
    else
        # Снимки пофайлового апдейтера — несжатые копии по ~3 МБ в каталоге кода, откатывать к ним
        # новый путь не умеет. Убираем ДО снимка: на 20-МБ флеше это и есть место под него.
        pi_ws_guard || return 1
        if [ "$PI_MOD" = 0 ] && [ -d "$LEGACY_SNAP" ]; then rm -rf "$LEGACY_SNAP" && log "сняты снимки прежнего апдейтера ($LEGACY_SNAP)"; fi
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
        elif [ "$RAM_ONLY" = 1 ] && [ "$PI_MOD" = 0 ]; then
            pi_cache_bins
            prog_flag ram
            pi_snapshot "$T/cur.tar.gz" ram || return 1
        else
            [ "$RAM_ONLY" = 1 ] || pi_cache_bins
            pi_public_snapshot || return 1
        fi
    fi
    [ "$PI_MOD" = 0 ] || pi_mod_hold || return 1
    if [ "$RAM_ONLY" = 1 ] && [ "$PI_MOD" = 0 ]; then
        # The carrier owner checks for a live watchdog or heal before and after taking the swap lock.
        pi_lock_strict || return 1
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
    elif [ "$PI_MOD" = 0 ]; then
        [ "$LOCK_MINE" = 1 ] || pi_lock
        if [ "$MODE" = install ] && [ -n "$SNAP" ]; then
            # The newly written snapshot can consume space on the code volume.
            sync 2>/dev/null
            if ! pi_space_ok; then return 1; fi
        fi
    fi
    if [ "$MODE" = rollback ]; then pi_downgrade_guard || return 1
    elif [ "$PI_DOWNGRADE" = 0 ]; then pi_settle_selection || { stop "не завершена смена сервера"; return 1; }
    fi
    if [ "$PI_DOWNGRADE" = 1 ]; then
        [ "$PI_KS_DOWNGRADE" = 0 ] || ks_downgrade_gate "$_nn" '' handoff "$SRC" || return 1
        # H5: manual rollback to a pre-image snapshot must convert installed images to verified UPX first.
        if [ -f "$ENODIA_DIR/gh-update.sh" ]; then
            sh "$ENODIA_DIR/gh-update.sh" img-to-upx "$SRC" rollback strict || return 1
        fi
        # A SOCKS-era plugin cannot retire a native interface or its staging journal.
        if grep -qE '^[[:space:]]*owned\)' "$ENODIA_DIR/transport-trusttunnel.sh" 2>/dev/null &&
           ! grep -qE '^[[:space:]]*owned\)' "$SRC/transport-trusttunnel.sh" 2>/dev/null; then
            [ ! -f "$ENODIA_DIR/slots.sh" ] || [ -n "$PI_REGISTRY_LOCK" ] || { stop 'не удалось взять лок реестра выходов'; return 1; }
            . "$ENODIA_DIR/label-lib.sh" || return 1
            lbl_lock_take /tmp/enodia-tt-downgrade.lock '(gh-update|pkg-install)\.sh' || return 1
            PI_TT_LOCK=/tmp/enodia-tt-downgrade.lock
            tt_retire_native || { stop 'не удалось снять интерфейсы TrustTunnel — откат отменён'; return 1; }
        fi
    fi
    # Only an installed older exits owner needs its fallback rows converted.
    if [ "$PI_DOWNGRADE" = 1 ] && [ -f "$SRC/slots.sh" ] &&
       grep -qE '^[[:space:]]*downgrade-fallbacks\)' "$ENODIA_DIR/slots.sh" 2>/dev/null &&
       ! grep -qE '^[[:space:]]*slot-plan\)' "$SRC/slots.sh" 2>/dev/null; then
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
    [ "$PI_MOD" = 1 ] || pi_prepare_swap || return 1
    # Без снимка (набор не менялся) возвращать нечем — и незачем: замена свелась бы к правам. Сбой в такой замене — гонка с чужой
    # записью, и честнее сказать о ней, чем «вернуть» несуществующий снимок.
    if [ "$PI_MOD" = 1 ]; then
        [ "$LOCK_MINE" = 1 ] || return 1
        pi_mod_begin || {
            case "$?:${INSTALL_LANG:-ru}" in
                5:en) log 'STOP: A previous boot launcher is still running. Wait for it to finish and retry. Installed files were not replaced.' ;;
                5:*) stop 'прежний загрузчик ещё работает — дождитесь его завершения и повторите. Установленные файлы не заменены.' ;;
                6:en) log 'STOP: Proton VPN is busy. Wait for the operation to finish and retry. Installed files were not replaced.' ;;
                6:*) stop 'Proton VPN занят — дождитесь завершения операции и повторите. Установленные файлы не заменены.' ;;
                *) [ "${PI_MOD_SPACE_STOP:-0}" = 1 ] || stop "не удалось сохранить точку восстановления на постоянном томе" ;;
            esac
            return 1
        }
    elif [ "$NOSNAP" != 1 ]; then
        PHASE=swap PI_PENDING_SNAP= PI_SAVED_SNAPS=0 PI_TIGHT_CREATED=0
        pi_mark_pending swap || { PHASE=""; stop "не удалось записать журнал восстановления"; return 1; }
    fi
    if ! pi_swap; then
        [ "$PI_MOD" = 0 ] || return 1
        if [ "$NOSNAP" = 1 ]; then
            pi_panel_recover
        else
            pi_restore_swap
        fi
        PHASE=""
        # On an incompatible abort, EXIT drops the fallback lock before reopening killswitch admission.
        [ -n "${KS_HANDOFF_PID:-}" ] || pi_unlock
        return 1
    fi
    # Free space now reflects the installed tree. Keep the code-workspace RAM ceiling for the log.
    UPDATE_WS_CODE_KB=0
    # Sweep the resident stores under the switch lock with the new manifest.
    # Replay must run even after a read error. install.sh guards staging itself.
    if [ "$PI_MOD" = 0 ] && [ -f "$ENODIA_DIR/gh-update.sh" ]; then
        sh "$ENODIA_DIR/gh-update.sh" bin-purge || :
    fi
    # Re-check install-log RAM before committing sums/rotating snapshots; on refusal recover while rescue is intact.
    if [ "${PI_WS:-0}" = 1 ] && ! pi_ram_room 128 post-swap; then
        [ "$PI_MOD" = 0 ] || return 1
        [ "$NOSNAP" = 1 ] || pi_restore_swap
        PHASE=""
        return 1
    fi
    if [ "$PI_MOD" = 0 ] && [ -n "${_psn:-}" ] && [ "$MODE" != rollback ] && [ "$FRESH" = 0 ] && [ "$NOSNAP" = 0 ] && [ "$RAM_ONLY" = 0 ]; then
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
        if [ "$PI_MOD" = 0 ]; then
            cp "$_ps" "$ENODIA_DIR/$SUMS.new" 2>/dev/null && cmp -s "$_ps" "$ENODIA_DIR/$SUMS.new" &&
                mv -f "$ENODIA_DIR/$SUMS.new" "$ENODIA_DIR/$SUMS" 2>/dev/null \
                || { rm -f "$ENODIA_DIR/$SUMS.new"; log "ВНИМАНИЕ: суммы пакета не легли — «Целостность» будет сверять с GitHub"; }
        elif [ "$PI_CATALOG" = 0 ]; then
            cmp -s "$ENODIA_DIR/$SUMS" "$_ps" || mod_tx_copy "$_ps" "$ENODIA_DIR/$SUMS" 644 || return 1
        fi
    elif [ "$PI_CATALOG" = 0 ]; then
        rm -f "$ENODIA_DIR/$SUMS" || return 1
    fi
    if [ "$PI_MOD" = 1 ]; then
        pi_mod_publish && mod_tx_stage mod_post || return 1
        PHASE=mod_post
    fi
    if [ "$PI_MOD" = 0 ]; then
        if [ "$MODE" = rollback ]; then
            log "возвращено файлов: $NREP; снято: $NDEL (версия ${_nn:-?}, код ${_nc:-?})"
        fi
        log "итог: заменено $NREP, удалено $NDEL"
        PHASE=""
        pi_clear_pending
    fi
    # Installer replay takes the slot registry itself under the switching fence.
    if [ "$PI_MOD" = 0 ]; then pi_unlock; else pi_registry_unlock; fi
    prog_stage apply      # the new version's installer: the rules with the new code, then the replay of the settings
    if ! pi_run_installer; then
        [ "$PI_MOD" = 0 ] || return 1
        if [ "$FRESH" = 1 ] || [ "$RAM_ONLY" = 1 ] || [ "$PI_NO_PUBLIC" = 1 ]; then
            stop "установщик версии ${_nn:-?} кончился ошибкой — файлы уже на месте; повторите установку"
        else
            stop "установщик версии ${_nn:-?} кончился ошибкой — файлы уже этой версии; повторите или откатитесь к снимку"
        fi
        return 3        # файлы новой версии уже на месте (контракт кодов — в шапке)
    fi
    if [ "$PI_MOD" = 1 ]; then
        # An installer can add cron entries for old files still on disk.
        pi_mod_cron_project || return 1
        # The frozen writer removes jobs by basename. Restore only missing
        # foreign lines, using the same two path exclusions as cron_ours.
        if [ "$PI_SNAPSHOT_KIND" = legacy ] && [ -f "$MOD_TX_DIR/crontab" ]; then
            PI_CRON_DRAFT="$T/installer-crontab"
            lbl_commit_out "$PI_CRON_DRAFT" awk -v boot="$ENODIA_BOOT/boot.sh" -v code="$ENODIA_DIR/" '
                FILENAME==ARGV[1] {seen[$0]++; print; next}
                !index($0,boot) && !index($0,code) && seen[$0]--<=0 {print}
            ' "$PI_CRON_TABLE" "$MOD_TX_DIR/crontab" || return 1
        fi
        if [ -n "$PI_CRON_DRAFT" ] && ! lbl_boot_same "$PI_CRON_DRAFT" "$PI_CRON_TABLE" 600; then
            lbl_durable "$PI_CRON_TABLE" 600 cat "$PI_CRON_DRAFT" && cron_module_reload || return 1
        fi
        pi_mod_finish || return "$?"
        prog_count "$_pin" "$_pim" "$NDEL" swap
        log "итог: заменено $NREP, удалено $NDEL"
        pi_cron_unlock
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
    elif [ "$PI_NO_PUBLIC" = 1 ]; then
        log "готово: ${_nn:-?} (код ${_nc:-?}), заменено $NREP, удалено $NDEL"
    elif [ -z "$SNAP" ]; then
        log "готово: ${_nn:-?} (код ${_nc:-?}): набор не изменился, точка отката прежняя"
    else
        # No «примените правила» advice any more: this package's install.sh puts the rules in with the new code itself (step 5b), and
        # says so — or why not — on its own. A rollback keeps the advice: there the installer is the snapshot's, maybe older than that.
        log "готово: ${_nn:-?} (код ${_nc:-?}), заменено $NREP, удалено $NDEL, снимок ${SNAP##*/}"
    fi
    return 0
}

# The PC already verified the package and staged it in RAM. This entry point
# has its own RAM scratch space and never opens an install workspace or lease.
cmd_space_plan() {
    PI_BOOTSTRAP_BYTES="$*"
    for _psp_bytes do
        case "$_psp_bytes" in 0) ;; 0*|''|*[!0-9]*) return 1 ;; esac
        [ "$_psp_bytes" -le 10485760 ] 2>/dev/null || return 1
    done
    [ -s "$SRC/release.txt" ] || return 1
    T=$(mktemp -d /tmp/enodia-space-plan.XXXXXX) || return 1
    GH_RECEIPT_TMP=$T; export GH_RECEIPT_TMP
    trap 'rm -rf "$T"' EXIT
    trap 'exit 1' INT TERM HUP PIPE
    pi_check_src && pi_mod_prepare && pi_have || return 1
    [ "$PI_CATALOG" = 1 ] || return 1
    # A removal cut half-way leaves payload files a fresh install cannot plan around: say so and name the directory, or the
    # PC can only ask to check again, for ever.
    if [ -s "$T/have" ]; then printf 'verdict=leftovers\ndir=%s\n' "$ENODIA_DIR"; return 1; fi
    pi_prepare_swap && pi_mod_plan
}

case "$MODE" in
    install)
        # A panel updater can still own the workspace after this installer exits. Pass only its
        # identity, and let the detached component job acquire its own lease after that one drains.
        _pi_parent_ws=${UPDATE_WS_TOKEN:-}
        cmd_install || exit $?
        [ "$PI_FORWARD" = 0 ] || exit 0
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
    space-plan) shift 2; cmd_space_plan "$@" ;;
    *) echo "usage: $0 install <package> | rollback <snapshot> | space-plan <package> [bootstrap-file-bytes ...]" >&2; exit 2 ;;
esac
