#!/bin/sh
# packages.sh — ДВИЖОК КОМПОНЕНТОВ («связок»): что установлено, сколько займёт/освободит,
# можно ли снять и почему нет, и собственно установка/удаление по ПЛАНУ.
#
# ЗАЧЕМ отдельный движок, когда есть proto-install.sh: тот знает только ФИКСИРОВАННЫЕ наборы
# (awg-xray, awg-hy2, …) и потому врёт про реальный роутер — на живом BE7000 автора одновременно
# стоят xray (основная несущая) и byedpi (несёт доп-выход №2), а панель рисует «AmneziaWG + Xray»,
# потому что комбо такого не предусматривает. Модульность = привести UI к тому, что уже есть.
#
# ЕДИНИЦА — НЕ бинарь, а СВЯЗКА на протокол: «Xray» = xray + hev, «AmneziaWG» = amneziawg-go + awg
# (CLI), «ByeDPI» = byedpi + hev. Человек мыслит протоколами, а не файлами; связка «awg без CLI»
# уже ловилась как «готов, но awg0 не встаёт» ([[awg-ready-needs-both-binaries]]).
#
# УСТАНОВЛЕН ≠ АКТИВЕН. Рядом могут лежать несколько альтов (если влезли); трафик несёт один —
# это стережёт transport.sh, а доп-выходы (слоты) имеют свой socks 10830+id. Поэтому движок НИЧЕГО
# не переключает: он только кладёт и снимает файлы. Активация — transport.sh switch из панели.
#
# ПОРЯДОК ОПЕРАЦИИ (грабли флеша): удаления ВСЕГДА первыми → sync (UBIFS пишет лениво, иначе df
# завышает «занято» и гард ложно блокирует) → закачки. Отсюда и форма верба: ОДИН план
# «поставить X, снять Y», а не два независимых действия — замена Xray→Hysteria2 при неснижаемом
# резерве иначе распадается на два прогона, между которыми роутер остаётся без транспорта.
#
# РЕЗЕРВ /data — ЖЁСТКИЙ (величина задана в store-lib.sh). /data всего 20.6 МБ, и «в
# ноль» его выбирать нельзя: там же логи, снимки
# гео, бэкапы обновлений, а UBIFS без свободных блоков начинает отдавать ENOSPC на ровном месте.
# Не хватило — план возвращает ok=false и СПИСОК того, что можно снять (панель предлагает выбор).
#
# Прогресс — ТОТ ЖЕ протокол и ТЕ ЖЕ файлы, что у proto-install.sh (.proto-install.{state,log} +
# лок /tmp/enodia-proto-install.lock): панель уже умеет их опрашивать, а «две установки разом» на 20-МБ
# флеше — ровно тот случай, который лок и придуман не пускать.
#
# rm живёт ЗДЕСЬ (PS-guard на литерал rm). set -e НЕ используем — шаги best-effort.

ENODIA_DIR=${ENODIA_DIR:-/data/usr/app/enodia}
ENODIA_STATE=${ENODIA_STATE:-/data/usr/app/enodia-state}
ENODIA_BIN=${ENODIA_BIN:-/data/usr/app/enodia-bin}
# Бутстрап — ЕДИНСТВЕННЫЙ каталог, про который известно, что он на флеше РОУТЕРА в любой
# раскладке. Нужен не для запуска, а чтобы ответить «а тот ли это носитель» (disk_on_store).
ENODIA_BOOT=${ENODIA_BOOT:-/data/usr/app/enodia-boot}
# Где лежит бинарь (store-lib.sh). Движку это нужно, чтобы «установлен ли» и «сколько
# освободит» отвечали про ФАКТИЧЕСКИЙ файл, а не про ожидаемое место: связка, уехавшая на
# внешний накопитель, обязана оставаться «установленной». Без накопителя — прежний путь.
if [ -f "$ENODIA_DIR/store-lib.sh" ]; then . "$ENODIA_DIR/store-lib.sh"; fi
# Журнал операции → элементы JSON-массива (op-json). Библиотеки нет (смешанное обновление) — журнал пустой, а не битый ответ.
if [ -f "$ENODIA_DIR/json-lib.sh" ]; then . "$ENODIA_DIR/json-lib.sh"; fi
if [ -f "$ENODIA_DIR/daemon-lib.sh" ]; then . "$ENODIA_DIR/daemon-lib.sh"; fi
if [ -f "$ENODIA_DIR/clock-lib.sh" ]; then . "$ENODIA_DIR/clock-lib.sh"; fi
command -v uptime_s >/dev/null 2>&1 || uptime_s() { _cl_u=$(awk '{print int($1)}' /proc/uptime 2>/dev/null); case "$_cl_u" in ''|*[!0-9]*) _cl_u=999999999 ;; esac; echo "$_cl_u"; }
command -v pid_runs >/dev/null 2>&1 || pid_runs() { [ -n "$1" ] && [ -d "/proc/$1" ]; }
# Old library: the restart takes the lock only when it is free — no waiting for the watchdog (the behaviour before switch_hold).
command -v switch_hold >/dev/null 2>&1 || switch_hold() { ( set -C; echo $$ > "$1" ) 2>/dev/null && { ENODIA_SWITCH_HOLDER=$$; export ENODIA_SWITCH_HOLDER; }; }
# Does the main carrier carry right now (cmd_restart) — the owner's answer, ip-lib.sh::carrier_iface (C81).
if [ -f "$ENODIA_DIR/ip-lib.sh" ]; then . "$ENODIA_DIR/ip-lib.sh"; fi
command -v carrier_iface >/dev/null 2>&1 || carrier_iface() { ip route show table "100${1:-0}" 2>/dev/null | awk '/^default/{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}'; }
command -v carrier_barred >/dev/null 2>&1 || carrier_barred() { [ -f "$ENODIA_STATE/.vpn-off" ] || [ -f "$ENODIA_STATE/.vpn-deactivated" ]; }
command -v jlines >/dev/null 2>&1 || jlines() { cat >/dev/null; }
command -v bin_path   >/dev/null 2>&1 || bin_path()   { printf '%s' "$ENODIA_BIN/$1"; }
command -v bin_file   >/dev/null 2>&1 || bin_file()   { bin_path "$1"; }
command -v bin_form   >/dev/null 2>&1 || bin_form()   { [ -x "$(bin_path "$1")" ] && printf 'upx'; }
command -v bin_dest   >/dev/null 2>&1 || bin_dest()   { printf '%s' "$ENODIA_BIN/$1"; }
command -v bin_prune  >/dev/null 2>&1 || bin_prune()  { return 0; }
command -v img_capable      >/dev/null 2>&1 || img_capable()      { return 1; }
command -v img_present      >/dev/null 2>&1 || img_present()     { return 1; }
command -v img_host_capable >/dev/null 2>&1 || img_host_capable() { return 1; }
command -v img_mounted      >/dev/null 2>&1 || img_mounted()      { return 1; }
command -v img_ensure       >/dev/null 2>&1 || img_ensure()       { return 1; }
command -v img_unmount      >/dev/null 2>&1 || img_unmount()      { return 0; }
command -v img_probe        >/dev/null 2>&1 || img_probe()        { return 1; }
command -v img_version_ok   >/dev/null 2>&1 || img_version_ok()   { return 1; }
command -v img_lock_take    >/dev/null 2>&1 || img_lock_take()    { return 0; }
command -v img_lock_drop    >/dev/null 2>&1 || img_lock_drop()    { return 0; }
command -v store_ready >/dev/null 2>&1 || store_ready() { return 1; }
command -v store_ro >/dev/null 2>&1 || store_ro() { return 1; }
command -v store_root  >/dev/null 2>&1 || store_root()  { printf ''; }
# fs_* — «сколько места на томе, которому принадлежит путь». Шим повторяет библиотечную форму
# ОДИН В ОДИН, включая гард на пустой ответ df (нет пути, чужой формат): без него `%s` в
# list-json дал бы `"free_b":,` — синтаксически битый JSON, то есть «карточка Компонентов не
# открылась». Ровно этот гард ради того же и стоит в usb-offload.sh (num()).
command -v fs_anchor  >/dev/null 2>&1 || fs_anchor()  { _fan="${1:-$ENODIA_DIR}"; while [ -n "$_fan" ] && [ ! -e "$_fan" ]; do _fan="${_fan%/*}"; done; printf '%s' "${_fan:-/}"; }
command -v fs_line    >/dev/null 2>&1 || fs_line()    { df -k "$(fs_anchor "$1")" 2>/dev/null | tail -1 | awk '{for(i=NF;i>1;i--) if($i ~ /%$/) break; if(i>=4 && $(i-3) ~ /^[0-9]+$/ && $(i-1) ~ /^[0-9]+$/ && $(i-3)+0>0){m=""; for(j=i+1;j<=NF;j++){ if(j>i+1) m=m " "; m=m $j }; print $(i-3), $(i-1), m}}'; }
command -v fs_free_b  >/dev/null 2>&1 || fs_free_b()  { _fsb=$(fs_line "$1" | awk '{printf "%.0f", $2*1024}'); case "$_fsb" in ''|*[!0-9]*) _fsb=0 ;; esac; printf '%s' "$_fsb"; }
command -v fs_total_b >/dev/null 2>&1 || fs_total_b() { _fst=$(fs_line "$1" | awk '{printf "%.0f", $1*1024}'); case "$_fst" in ''|*[!0-9]*) _fst=0 ;; esac; printf '%s' "$_fst"; }
command -v fs_mount   >/dev/null 2>&1 || fs_mount()   { _fsm=$(fs_line "$1"); printf '%s' "${_fsm#* * }"; }
# БЕЗ store-lib.sh переменная пуста, а do_remove сравнивает её с $ENODIA_DIR и делает rm по
# "$BIN_DIR/$b" — то есть по «/имя» в корне. Дефолт закрывает весь этот класс разом.
: "${BIN_DIR:=$ENODIA_BIN}"
# Keep the 1 MiB reserve from store-lib.sh when the library is unavailable during installation.
: "${DATA_RESERVE_B:=1048576}"
GH="$ENODIA_DIR/gh-update.sh"
STATE="$ENODIA_STATE/.proto-install.state"
LOG="$ENODIA_STATE/.proto-install.log"
# ЧТО ставит/снимает текущая (или последняя) операция — «<ставим>\t<снимаем>», как их передали. «Идёт ли установка» не
# отвечает на «чья»: экран «Шифрованного DNS» выдавал установку Xray из «Компонентов» за свою (ревью шага 5a, круг 2).
# Живёт рядом с .state/.log (та же маска исключения бэкапа) и переживает конец операции: по нему понятно, ЧЬЯ последняя
# строка лога. Пишет cmd_apply первым делом; фоновый запуск из панели (pkg_bg) обнуляет его вместе с логом.
PLANF="$ENODIA_STATE/.proto-install.plan"
IMG_RESULTS=/tmp/enodia-img-upgrade.results
REIMAGE_BIN=
REIMAGE_PENDING="$ENODIA_STATE/.proto-install.reimage"
REIMAGE_JOURNALED=0
REIMAGE_BOOT_PARENT=
LOCK=/tmp/enodia-proto-install.lock
# PID фонового запуска из панели (его пишет spawn_bg в cgi-bin/action). Нужен ВЕРБУ busy: лок
# несёт pid САМОГО движка, но в окне между стартом обёртки и `mkdir` лока его ещё нет, а человек
# уже нажал кнопку. Два источника отвечают на один вопрос — поэтому оба читает ОДИН верб.
BGPID=/tmp/enodia-proto-install.pid
RESERVE_B="$DATA_RESERVE_B"

# Реестр связок. Новый компонент = ОДНО слово в PKGS + по строке в трёх case ниже.
PKGS="awg xray hy2 trusttunnel byedpi zapret doh quic tls filter"

log() { printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*" >> "$LOG"; }
# СОСТОЯНИЕ ПИШЕМ АТОМАРНО (запись рядом + `mv`): `>` сперва ОБРЕЗАЕТ файл, и читатель, попавший между обрезкой и записью,
# видит ПУСТОЙ файл = «IDLE». Опрос панели стартует сразу после ответа на «Применить» — ровно когда движок переписывает
# RUNNING поверх RUNNING из CGI, — и в эту долю секунды решал «установка кончилась, не удалось» (замер BE7000 23.09.2026:
# `pkg_op` отдал `state:IDLE` через секунду после запуска, панель перерисовала экран до начала операции). `.new` — под маской
# мусора clean.sh: оборванная запись не копится.
set_state() { echo "$1" > "$STATE.new" && mv -f "$STATE.new" "$STATE"; }

pkg_known()  { case " $PKGS " in *" $1 "*) return 0 ;; esac; return 1; }
pkg_label()  { case "$1" in
        awg) echo "AmneziaWG" ;; xray) echo "Xray" ;; hy2) echo "Hysteria2" ;; trusttunnel) echo "TrustTunnel" ;;
        byedpi) echo "ByeDPI" ;; zapret) echo "Zapret" ;;
        doh) echo "Шифрованный DNS" ;; quic) echo "DoQ и DoH3" ;; tls) echo "HTTPS панели" ;; filter) echo "Фильтр по категориям" ;;
    esac; }
# Свои бинари связки (их и удаляем).
pkg_own()    { case "$1" in
        awg) echo "amneziawg-go awg" ;; xray) echo "xray" ;; hy2) echo "hysteria" ;; trusttunnel) echo "trusttunnel-client" ;;
        byedpi) echo "byedpi" ;; zapret) echo "nfqws" ;;
        doh) echo "https-dns-proxy dot-proxy dnsq" ;; quic) echo "quic-dns-proxy" ;; tls) echo "panel-tls" ;; filter) echo "dns-filter" ;;
    esac; }
# ОБЩИЕ бинари: нужны связке, но принадлежат не ей (ref-count при удалении).
pkg_shared() { case "$1" in xray|hy2) echo "hev stun-probe" ;; byedpi) echo hev ;; awg|trusttunnel) echo stun-probe ;; esac; }
# Всё, что должно лежать, чтобы связка РАБОТАЛА (наличие + размер установки).
pkg_files()  { echo "$(pkg_own "$1") $(pkg_shared "$1")"; }

# A component is eligible only when every one of its own files is already usable.
pkg_missing_shared() (
    _pms_files=$(pkg_shared "$1")
    [ -n "$_pms_files" ] || exit 0
    for b in $(pkg_own "$1"); do have_bin "$b" || exit 0; done
    for b in $_pms_files; do have_bin "$b" || printf '%s ' "$b"; done
)

pkg_shared_candidates() {
    _pcs_ins=
    for _pcs_pkg in $PKGS; do
        [ -n "$(pkg_missing_shared "$_pcs_pkg")" ] || continue
        _pcs_ins="$_pcs_ins${_pcs_ins:+,}$_pcs_pkg"
    done
    printf '%s' "$_pcs_ins"
}

have_bin() { [ -x "$(bin_path "$1")" ]; }
bin_img_broken() { img_capable "$1" && [ "$(bin_form "$1")" = image ] && [ -f "$(bin_file "$1")" ] && ! have_bin "$1"; }
in_list()  { case " $2 " in *" $1 "*) return 0 ;; esac; return 1; }

# D3/D9: decide by kernel & manifest FACTS (never model list) whether to try the squashfs-xz
# image form for binary $1. Sets PKG_IMG_WHY on refusal.
# Note (D9): evictable code can thrash under extreme memory pressure (dev notes "be3600-ram-recon" §11)
# — handling pressure is the watcher's job, not a reason to refuse images.
PKG_IMG_WHY=""
pkg_want_img() {   # $1 = bin name, [$2 = space-separated bin-staged list]
    PKG_IMG_WHY=""
    img_capable "$1" || return 1
    if [ -n "$2" ] && in_list "$1" "$2" && ! in_list "$1.sqfs" "$2"; then
        PKG_IMG_WHY="загружен UPX-файл с компьютера"
        return 1
    fi
    if ! img_host_capable; then
        PKG_IMG_WHY=${IMG_WHY:-"ядро не поддерживает squashfs/loop"}
        return 1
    fi
    _pwi_sz=$(sh "$GH" bin-size "$1.sqfs" 2>/dev/null | tr -d ' \r')
    case "$_pwi_sz" in ''|0|*[!0-9]*) PKG_IMG_WHY="в манифесте нет образа $1.sqfs"; return 1 ;; esac
    return 0
}

reimage_stamp() {
    _rs_path=$(bin_file "$1")
    _rs_file=$(img_id "$_rs_path") && [ -n "$_rs_file" ] || return 1
    _rs_manifest=$(sh "$GH" bin-hash "$ENODIA_DIR/bin-manifest.txt")
    [ -n "$_rs_manifest" ] || return 1
    printf '%s|%s|%s\n' "$_rs_path" "$_rs_file" "$_rs_manifest"
}

# One gate serves the row, CGI preflight and the locked worker.
reimage_gate() {   # component, its image-capable binary, [already computed removal hold]
    REIMAGE_WHY=; IMG_NOTE=; IMG_RESULT=; PKG_IMG_WHY=
    img_capable "$2" || { REIMAGE_WHY="программа не поддерживает переустановку образом"; return 1; }
    if [ -f "$IMG_RESULTS" ] && _rg_stamp=$(reimage_stamp "$2"); then
        IFS="$(printf '\t')" read -r IMG_RESULT IMG_NOTE <<EOF
$(awk -F '\t' -v b="$2" -v stamp="$_rg_stamp" '$1==b && $4==stamp { print $2 "\t" $3; exit }' "$IMG_RESULTS")
EOF
    fi
    [ "$(bin_form "$2")" = upx ] || { REIMAGE_WHY="программа не в форме UPX"; return 1; }
    if ! pkg_want_img "$2"; then
        REIMAGE_WHY="образы squashfs-xz недоступны (${PKG_IMG_WHY:-ошибка})"
        return 1
    fi
    [ "$IMG_RESULT" = room ] || { REIMAGE_WHY="при обновлении не было отказа из-за места для образа"; return 1; }
    [ "$(bin_file "$2")" = "$(bin_dest "$2")" ] || {
        REIMAGE_WHY="программа не на своём месте (перенос — отдельно)"; return 1
    }
    [ ! -f "$REIMAGE_PENDING" ] || { REIMAGE_WHY="сначала дождитесь восстановления компонента"; return 1; }
    # bin_path inside pkg_hold may mount an image. Stale POSTs must stay cheap.
    _rg_hold=${3-$(pkg_hold "$1")}
    if [ -n "$_rg_hold" ]; then
        if pkg_main_uses "$1"; then REIMAGE_WHY="Выключите VPN на минуту, чтобы переставить."
        else REIMAGE_WHY=$_rg_hold; fi
        return 1
    fi
    store_ro && { REIMAGE_WHY="Накопитель доступен только для чтения"; return 1; }
    return 0
}

# --- СВЕЖЕСТЬ СТОЯЩЕГО ------------------------------------------------------------------
# ОБНОВЛЕНИЕ СВЯЗКИ = УСТАНОВКА УСТАРЕВШИХ ЕЁ ФАЙЛОВ, а не третий вид операции: «должна стоять» у человека значит «стоит
# рабочая и нынешняя», и устаревший бинарь в плане — то же «недостающее», что и отсутствующий (та же закачка в `.dl` + `mv`,
# тот же гард места: новая сборка ложится РЯДОМ со старой, пик — её полный размер). Без этого исправленная сборка (dot-proxy 1.2)
# доезжала только через «снять и поставить заново», о чём человеку не говорил никто.
# Ответ «устарел ли» — у апдейтера (`gh-update.sh bin-status`: sha стоящего против манифеста, БЕЗ сети) и ОДИН раз на процесс:
# его спрашивают list-json и план на каждую связку, а сам ответ читает бинари. Грузить — вызовом НЕ из `$(…)` (bst_load в начале
# верба): присваивание из подоболочки наружу не возвращается, и срез пересчитывался бы на каждой связке.
BST=""; BST_DONE=0
bst_load() { [ "$BST_DONE" = 1 ] && return 0; BST_DONE=1; [ -f "$GH" ] && BST=$(sh "$GH" bin-status 2>/dev/null); return 0; }
bst_field() { bst_load; printf '%s\n' "$BST" | awk -F'\t' -v n="$1" -v c="$2" '$1 == n { print $c; exit }'; }
bin_outdated() { [ "$(bst_field "$1" 2)" = outdated ]; }
# Файл только что заменён свежей сборкой — срез процесса об этом ОБЯЗАН знать: он прочитан один раз ДО закачек, и следующая
# связка того же плана (общий hev у Xray и ByeDPI) качала бы тот же файл второй раз — лишний шанс поймать 429 и «часть
# компонентов не установилась» при уже заменённом файле (ревью ветки, круг 1). Зовётся в основном шелле движка, не в `$(…)`.
bst_mark_fresh() { BST=$(printf '%s\n' "$BST" | awk -F'\t' -v OFS='\t' -v n="$1" '$1 == n && $2 == "outdated" { $2 = "current" } { print }'); }
# Нужен ли файл плану: его нет ИЛИ он устарел ($1 — pkg_state связки ДО операции). Единственный ответ для веса и «доставим/
# обновим» (закачка везёт то, что решил план, — P_FILES). ЧАСТИЧНОЙ связке — ТОЛЬКО недостающее: доставка hev к Xray с
# устаревшим xray тянула бы и 8 МБ новой сборки, и на тесном флеше починка неподнимающегося транспорта превращалась в «снимите
# что-нибудь ещё» (ревью ветки fix/dot-tails, круг 2); обновить её можно, когда она станет целой, — строка скажет. Ставящейся с
# нуля — и устаревший ОБЩИЙ файл (hev): иначе свежепоставленный Xray сразу показывал бы «есть обновление» (круг 3).
bin_needs() { ! have_bin "$2" || { [ "$1" != partial ] && [ "$1" != broken ] && bin_outdated "$2"; }; }
# Связка стоит ЦЕЛИКОМ и хоть один её файл устарел (общий hev — тоже: обновляет его любая связка, что на нём живёт).
pkg_upd() {
    [ "$(pkg_state "$1")" = installed ] || return 1
    for b in $(pkg_files "$1"); do have_bin "$b" && bin_outdated "$b" && return 0; done
    return 1
}
# Живой процесс связки исполняет прежнюю сборку (файл заменили под ним) — новая заработает после перезапуска.
pkg_run_old() { for b in $(pkg_files "$1"); do [ "$(bst_field "$b" 5)" = old ] && return 0; done; return 1; }

# --- ПЕРЕЗАПУСК НА УСТАНОВЛЕННУЮ СБОРКУ («Перезапустить» у строки «работает прежняя сборка») ----------------------------------
# An update replaces the FILE; a live daemon keeps executing the replaced build until it restarts, and all the screen could offer
# was "reboot the router" — a couple of minutes offline for what takes seconds per process (and no hint that the panel's own
# switches would do it: «Отключить VPN» → «Включить» restarts the tunnel and exits but NOT home access).
# The unit of a restart is not a binary but the OWNER of a process: amneziawg-go alone runs as the main carrier, an extra exit, a
# warm reserve and the home server, and each comes back only through its owner's verb. Killing a pid and letting someone notice
# would be the watchdog's ladder: failover, emails, a switch to a reserve.
# Whose process: amneziawg-go by its interface (no pidfile — the same match as awg_kill_daemon / srv_kill_daemon); the rest by
# THEIR pidfile, names as the owners declare them: XRAY_PID/slot_xray_pid (xray-transport.sh), HY2_PID/slot_hy2_pid
# (transport-hy2.sh), CIADPI_PID/slot_ciadpi_pid (transport-byedpi.sh), HEV_PID/slot_hev_pid (plugins, slot-tun-lib.sh), NFQ_PID
# (zapret.sh), DOH_PID (doh-lib.sh), TLS_PID (web-ui.sh). Three kinds of stale pid, told apart because only the first can be acted on:
#   · a UNIT — its owner is live, and its verb brings the process back on the installed file;
#   · an ORPHAN — ours (our pidfile, our interface naming), but its owner is gone: a daemon of a transport that is no longer active,
#     of an exit since disabled or moved to another transport. No owner verb reaches it (`slot-down` of a disabled exit refuses,
#     `down` of an inactive transport would tear the ACTIVE one's routing), so it is named, not restarted — a reboot clears it;
#   · NOT OURS — in no pidfile at all (a throwaway xray-test.sh instance): it ends by itself.
RST_ORDER="doh quic zapret filter slot2 slot3 slot4 slot5 slot6 slot7 server warm-awg main tls"   # short cuts first; the main tunnel late, the panel's own HTTPS last
# What the scan reads — top-level, so the sandbox stand points them at its own world (dev/pkg-restart-test.sh), as with LOCK/BGPID.
RST_PROC=/proc
RST_PIDDIR=/tmp
RST_HEALTH_TRIES=6
RST_HOLD_WAIT=120   # с: столько ждём, пока несущую ведёт сторож, heal или чужая смена (фон — ждать можно; перебор резервов дольше)
RST_HOLD_GAP=1      # с: пауза перед переспросом тика, уже взяв лок (щель между его гейтом и записью пида — разбор у switch_hold)
# The owners' own output (plugins, mark-core, awg_setup…) goes HERE, not into the operation log: the screen shows that log's last
# line as progress and as the reason of a failure, and the owners speak their own untranslated words — a toast «несущая снята…
# трафик напрямую» in the middle of a restart reads as an accident. RAM, rewritten per restart; the diagnostic dump takes it.
RST_OWNER_LOG=/tmp/enodia-pkg-restart.log
# An exit's daemon is the exit's only while the exit is ON and run by the transport of that daemon (`slots.sh show`: ⇥-fields,
# 3 = transport, 6 = on|off) — otherwise `slot-down`/`slot-up` refuse or call the new transport's plugin, and the old process stays.
rst_slot_of() {   # $1 = id, $2… = транспорты, чей это демон → slot<id> | orphan
    _rsy=$(sh "$ENODIA_DIR/slots.sh" show "$1" 2>/dev/null); _rsyi=$1; shift
    if [ "$(printf '%s\n' "$_rsy" | cut -f6)" = on ]; then
        case " $* " in *" $(printf '%s\n' "$_rsy" | cut -f3) "*) echo "slot$_rsyi"; return 0 ;; esac
    fi
    echo orphan
}
rst_unit() {   # $1 = pid, $2 = бинарь, $3 = активный транспорт → main | warm-awg | slot<N> | server | zapret | doh | tls | orphan | (пусто)
    case "$2" in
        amneziawg-go)
            _rui=$(tr '\000' ' ' 2>/dev/null < "$RST_PROC/$1/cmdline" | awk '{ print $2 }')
            case "$_rui" in
                # awg0 is a warm reserve only while ANOTHER transport is active. No `.transport` at all is the layout from before
                # multi-transport, where AmneziaWG is implied (transport.sh::implied): there awg0 IS the tunnel, and `cold` on it
                # would take the home off the VPN while reporting «warm reserve restarted».
                awg0)     case "$3" in ""|awg) echo main ;; *) echo warm-awg ;; esac ;;
                awg[2-7]) rst_slot_of "${_rui#awg}" awg ;;
                # The home server's daemon only while the server is ON (its owner answers): a leftover awgs0 without the intent is
                # an orphan — `vpn-server.sh restart` would do nothing, and the rescan would call it «still on the previous build».
                awgs0)    if sh "$ENODIA_DIR/vpn-server.sh" enabled >/dev/null 2>&1; then echo server; else echo orphan; fi ;;
            esac
            return 0 ;;
    esac
    for _ruf in "$RST_PIDDIR"/enodia-*.pid; do
        [ "$(tr -cd '0-9' < "$_ruf" 2>/dev/null)" = "$1" ] || continue
        _run=${_ruf#"$RST_PIDDIR"/enodia-}; _run=${_run%.pid}
        case "$_run" in
            # The main carrier's daemons only while THAT transport is active: restarting the active transport would not touch an
            # earlier one's leftover.
            xray|hysteria|trusttunnel|byedpi|hev)
                case "$3:$_run" in xray:xray|xray:hev|hy2:hysteria|hy2:hev|trusttunnel:trusttunnel|byedpi:byedpi|byedpi:hev) echo main ;; *) echo orphan ;; esac ;;
            xray-s[2-7])     rst_slot_of "${_run##*-s}" xray ;;
            trusttunnel-s[2-7]) rst_slot_of "${_run##*-s}" trusttunnel ;;
            hysteria-s[2-7]) rst_slot_of "${_run##*-s}" hy2 ;;
            byedpi-s[2-7])   rst_slot_of "${_run##*-s}" byedpi ;;
            hev-s[2-7])      rst_slot_of "${_run##*-s}" xray hy2 byedpi ;;
            zapret-nfqws)    echo zapret ;;
            # One pidfile for the encrypted-DNS proxy, whichever program runs it: the QUIC program belongs to its OWN component — a stale
            # quic-dns-proxy filed under `doh` was on neither row, and nothing offered its restart (review s.150, round 1).
            doh)             if [ "$2" = quic-dns-proxy ]; then echo quic; else echo doh; fi ;;
            panel-tls)       echo tls ;;
            dns-filter)      echo filter ;;
        esac
        return 0
    done
    return 0
}
# Stale processes are read ONCE per scan (`bin-stale` hashes what it hasn't cached); a rescan after a restart resets RSS_DONE.
# Load by a plain call, never inside `$(…)`: the assignment would die with the subshell (same as bst_load).
# Each pid's unit and component are worked out ONCE here too (RSU: pid⇥бинарь⇥unit⇥component, «-» for orphans and strangers):
# list-json asks rst_scan for every component, and per-component classification started `slots.sh` and a `tr` per pidfile for
# every stale pid again and again — 45 `sh` and 390 `tr` for one screen right after an update (review of bins-2026-10, round 3).
RSS=""; RSU=""; RSS_T=""; RSS_DONE=0
rss_load() {
    [ "$RSS_DONE" = 1 ] && return 0; RSS_DONE=1
    RSS=""; [ -f "$GH" ] && RSS=$(sh "$GH" bin-stale 2>/dev/null)
    RSS_T=$(sh "$ENODIA_DIR/transport.sh" active 2>/dev/null)
    RSU=$(printf '%s\n' "$RSS" | while IFS="$(printf '\t')" read -r _rlq _rln; do
        [ -n "$_rlq" ] || continue
        _rlx=$(rst_unit "$_rlq" "$_rln" "$RSS_T"); _rlx=${_rlx:-other}
        case "$_rlx" in orphan|other) _rlk=- ;; *) _rlk=$(rst_comp "$_rlx" "$RSS_T"); _rlk=${_rlk:--} ;; esac
        printf '%s\t%s\t%s\t%s\n' "$_rlq" "$_rln" "$_rlx" "$_rlk"
    done)
    return 0
}
# THE COMPONENT A UNIT BELONGS TO — the one whose transport RUNS it, not every component listing the binary. hev is a file of Xray,
# Hysteria2 and ByeDPI alike, and judged by files a stale hev of the Xray tunnel put «Перезапустить» on all three rows: «Restart
# Hysteria2?» then restarted the Xray tunnel, titled «Перезапуск Hysteria2» (review of bins-2026-10, round 2). Main — the active
# transport (no flag: the implied AmneziaWG); an exit — the transport of that exit; the reserve and home access — AmneziaWG.
rst_comp() {   # $1 = unit, $2 = активный транспорт → id связки
    case "$1" in
        main)              echo "${2:-awg}" ;;
        warm-awg|server)   echo awg ;;
        slot[2-7])         sh "$ENODIA_DIR/slots.sh" show "${1#slot}" 2>/dev/null | cut -f3 ;;
        *)                 echo "$1" ;;
    esac
}
rst_scan() {   # $@ = связки → RST_UNITS (в порядке RST_ORDER), RST_ORPHAN (pid'ов без живого хозяина), RST_OTHER (не наших)
    RST_UNITS=""; RST_ORPHAN=0; RST_OTHER=0
    rss_load
    [ -n "$RSS" ] || return 0
    _rsc=" $* "
    _rsf=""; for _rsp in "$@"; do _rsf="$_rsf $(pkg_files "$_rsp")"; done
    # A unit — by the component that runs it (rst_comp); orphans and strangers have no such component, so they are counted for every
    # requested component whose files they execute.
    _rsu=$(printf '%s\n' "$RSU" | while IFS="$(printf '\t')" read -r _rsq _rsn _rsx _rsk; do
        [ -n "$_rsq" ] || continue
        case "$_rsx" in
            orphan|other) case " $_rsf " in *" $_rsn "*) echo "$_rsx" ;; esac ;;
            *)            case "$_rsc" in *" $_rsk "*) echo "$_rsx" ;; esac ;;
        esac
    done)
    for _rso in $RST_ORDER; do
        printf '%s\n' "$_rsu" | grep -qxF "$_rso" && RST_UNITS="$RST_UNITS${RST_UNITS:+ }$_rso"
    done
    RST_ORPHAN=$(printf '%s\n' "$_rsu" | grep -cxF orphan || true)
    RST_OTHER=$(printf '%s\n' "$_rsu" | grep -cxF other || true)
    return 0
}
rst_label() { case "$1" in
        main) echo "основной канал" ;; warm-awg) echo "тёплый резерв AmneziaWG" ;; server) echo "«доступ домой»" ;;
        slot[2-7]) echo "дополнительный выход №${1#slot}" ;; zapret) echo "Zapret (nfqws)" ;;
        doh) echo "шифрованный DNS" ;; quic) echo "шифрованный DNS (DoQ и DoH3)" ;; tls) echo "HTTPS панели" ;; filter) echo "фильтр по категориям" ;; *) echo "$1" ;;
    esac; }
# CAN A UNIT BE RESTARTED NOW — one answer for the offer (list-json `rst_units`) and the run (cmd_restart): the main carrier only while
# it CARRIES. No default route in table 1000 means the watchdog holds traffic direct (FAILOPEN — a network state, not the string in
# its state file) or is bringing the tunnel up; a restart would put the route back into the server the watchdog has just given up on,
# behind its back — and a confirmation that promised «5–10 s» for a channel the engine then refuses read as a broken tunnel.
rst_can() { [ "$1" != main ] || [ -n "$(carrier_iface)" ]; }
# The carrier of exit N exists — its name asked of the owner (`transport.sh slot-iface`: awgN at AmneziaWG, xtunN at the alts).
rst_slot_iface() { _rsi=$(sh "$ENODIA_DIR/transport.sh" slot-iface "$1" 2>/dev/null); [ -n "$_rsi" ] && ip link show "$_rsi" >/dev/null 2>&1; }
# WORKS after the restart — by the RESULT («демон жив» never meant «сервис работает»). The owners of DoH, zapret, home access and the
# panel's HTTPS answer it themselves: their restart verbs wait for the service and return non-zero when it did not come back (doh-lib.sh
# restart, zapret.sh reload, vpn-server.sh restart, web-ui.sh tls-reload), so their code IS the verdict (cmd_restart). The tunnels are
# judged here, by health; a fresh one needs a moment for its first handshake, hence the retry.
# An exit is judged by its plugin's `slot-health` CONTRACT (transport.sh): 0 alive · 1 sagging · 2 «can't judge». 2 is the AmneziaWG
# plugin, which has no exit health at all — an idle exit has no handshake until traffic or its 25-s keepalive reaches it (BE7000
# 2026-10-05: an idle awg3 restarted fine, first handshake 30 s later, and was reported «не отвечает»); then the fact we CAN check is
# the exit's carrier interface. HEV_CHECK=0: the hev path check belongs to the watchdog's sweep — it would restart the hev we have
# just started, and under our own switching lock it answers 4 «not judged» on every try (slot-tun-lib.sh::slot_hev_path_check).
# HEALTH_OWN_LOCK=1: a plugin that refuses to judge under the switching lock (ByeDPI: «a switch is in progress, hands off») must judge
# for its holder — otherwise «0 under any lock» made every ByeDPI restart «Готово», forwarding or not (review, round 2).
rst_works() {   # $1 = unit
    case "$1" in
        main|slot[2-7])
            _rwn=0
            while [ "$_rwn" -lt "$RST_HEALTH_TRIES" ]; do
                if [ "$1" = main ]; then HEALTH_OWN_LOCK=1 sh "$ENODIA_DIR/transport.sh" health >/dev/null 2>&1; _rwc=$?
                else HEV_CHECK=0 sh "$ENODIA_DIR/transport.sh" slot-health "${1#slot}" >/dev/null 2>&1; _rwc=$?
                     [ "$_rwc" = 2 ] && rst_slot_iface "${1#slot}" && _rwc=0; fi
                [ "$_rwc" = 0 ] && return 0
                sleep 2; _rwn=$((_rwn + 1))
            done
            return 1 ;;
    esac
    return 0
}
rst_one() {   # $1 = unit → код владельца (0 — перезапустил и своё проверил)
    log "Перезапускаю: $(rst_label "$1")…"
    echo "=== $(date '+%H:%M:%S') $1" >> "$RST_OWNER_LOG" 2>/dev/null
    case "$1" in
        doh|quic)  sh "$ENODIA_DIR/doh-lib.sh" restart >> "$RST_OWNER_LOG" 2>&1 ;;   # one owner of the proxy, whichever program
        zapret)    sh "$ENODIA_DIR/zapret.sh" reload >> "$RST_OWNER_LOG" 2>&1 ;;                   # nfqws only: rules and set stay
        slot[2-7]) sh "$ENODIA_DIR/transport.sh" slot-down "${1#slot}" >> "$RST_OWNER_LOG" 2>&1
                   sh "$ENODIA_DIR/transport.sh" slot-up "${1#slot}" >> "$RST_OWNER_LOG" 2>&1 ;;
        server)    sh "$ENODIA_DIR/vpn-server.sh" restart >> "$RST_OWNER_LOG" 2>&1 ;;
        # The warm reserve comes back AS a reserve (the watchdog notices the home server by its handshake): not `cold` alone.
        warm-awg)  sh "$ENODIA_DIR/transport.sh" rewarm awg >> "$RST_OWNER_LOG" 2>&1 ;;
        main)      sh "$ENODIA_DIR/transport.sh" restart >> "$RST_OWNER_LOG" 2>&1 ;;
        tls)       sh "$ENODIA_DIR/web-ui.sh" tls-reload >> "$RST_OWNER_LOG" 2>&1 ;;
        filter)    sh "$ENODIA_DIR/access-sched.sh" filter-restart >> "$RST_OWNER_LOG" 2>&1 ;;
        *)         return 1 ;;
    esac
}
# CONSENT: the panel asked the human about the units its screen listed and sends them back (`$2`); a unit found now that was not on that
# list — a failover made awg0 the main carrier after the screen was drawn, an exit was switched on — is not touched: the confirmation
# said «warm reserve, put out», not «the tunnel drops for 10 s». The CLI sends nothing: whoever types the command chose everything.
rst_agreed() { [ -z "$RST_OK" ] && return 0; case " $RST_OK " in *" $1 "*) return 0 ;; esac; return 1; }
cmd_restart() {   # $1 = связки через запятую («-» = все), [$2 = владельцы, на чей перерыв согласились, через запятую; пусто — все]
    : > "$LOG"; set_state RUNNING; : > "$RST_OWNER_LOG" 2>/dev/null
    _rp=$(printf '%s' "${1:--}" | tr ',' ' ')
    [ "$_rp" = - ] && _rp=$PKGS
    for p in $_rp; do pkg_known "$p" || { set_state FAIL; log "Отказ: неизвестный компонент: $p"; return 1; }; done
    RST_OK=$(printf '%s' "$2" | tr ',' ' ')
    # The plan names what is restarted (4th field: the screen titles the operation by it) — the components that HAVE something to
    # restart; `-` from the CLI would otherwise title it with every component, absent ones included.
    _rpa=""; for p in $_rp; do rst_scan "$p"; [ -n "$RST_UNITS" ] && _rpa="$_rpa${_rpa:+,}$p"; done
    printf -- '-\t-\t-\t%s\n' "${_rpa:-$(printf '%s' "$_rp" | tr ' ' ',')}" > "$PLANF" 2>/dev/null
    rst_scan $_rp
    if [ -n "$RST_UNITS" ]; then
        # The carrier is ours alone for the restart: no watchdog tick, no heal run, no other switch — and our pid in the lock, so a
        # manual switch waits for us instead of running alongside (daemon-lib.sh::switch_hold, reasons there).
        SWITCH_LOCK=$SWLOCK
        # Waiting is not silence: the screen shows the last line as progress, and an empty one for up to two minutes reads as a hang.
        if [ -e "$SWLOCK" ] || { command -v carrier_busy >/dev/null 2>&1 && carrier_busy; }; then
            log "Жду, пока роутер закончит свою работу с туннелем (проверка сторожа, восстановление или другая смена), — до $((RST_HOLD_WAIT / 60)) мин"
        fi
        if ! switch_hold "$SWLOCK" "$RST_HOLD_WAIT" "$RST_HOLD_GAP"; then
            set_state FAIL
            log "Роутер сейчас сам ведёт туннель (проверка сторожа, восстановление или другая смена) — ничего не перезапускал, повторите через пару минут"
            return 1
        fi
        SWMINE=1; SWHELD=1
        RSS_DONE=0; rst_scan $_rp   # the world may have changed while we waited
    fi
    if [ -z "$RST_UNITS" ]; then
        set_state OK
        if [ "$RST_ORPHAN" -gt 0 ]; then
            log "Без хозяина, на прежней сборке: $RST_ORPHAN (демон выключенного выхода или прежнего транспорта) — уйдёт с перезагрузкой роутера"
        else
            log "Перезапускать нечего: все процессы уже работают на установленных сборках."
        fi
        return 0
    fi
    # «Can't now» comes BEFORE consent: the screen never offers such a unit (list-json, rst_can), so it is not «not agreed» — and
    # «нажмите «Перезапустить» ещё раз» for a channel that carries nothing would only repeat itself (review, round 3).
    _rgo=""; _rskip=""; _rhold=""
    for u in $RST_UNITS; do
        if ! rst_can "$u"; then _rhold="$_rhold${_rhold:+, }$(rst_label "$u")"
        elif rst_agreed "$u"; then _rgo="$_rgo${_rgo:+ }$u"
        else _rskip="$_rskip${_rskip:+, }$(rst_label "$u")"; fi
    done
    _rl=""; for u in $_rgo; do _rl="$_rl${_rl:+, }$(rst_label "$u")"; done
    [ -n "$_rl" ] && log "Перезапуск на установленной сборке: $_rl"
    [ "$RST_ORPHAN" -gt 0 ] && log "Без хозяина, на прежней сборке: $RST_ORPHAN (демон выключенного выхода или прежнего транспорта) — уйдёт с перезагрузкой роутера"
    [ "$RST_OTHER" -gt 0 ] && log "Ещё процессов на прежней сборке, не наших: $RST_OTHER (разовая проверка сервера) — закончатся сами"
    # FAILED and NOT TOUCHED are two lists: the last line is what the screen shows as the reason, and «Перезапуск не удался: основной
    # канал» for a channel nobody touched read as a broken tunnel (review of bins-2026-10, round 2).
    _rrc=0; _rbad=""; _rnot=""
    # The watchdog restores the carrier itself when the server answers (rst_can — reasons there).
    if [ -n "$_rhold" ]; then
        log "Основной канал не трогаю: сейчас он не везёт трафик (прямой режим сторожа или подъём туннеля). Перезапустите, когда туннель вернётся."
        _rrc=1; _rnot=$_rhold
    fi
    if [ -n "$_rskip" ]; then
        log "Не трогаю без вашего согласия: $_rskip — экран о нём не спрашивал; нажмите «Перезапустить» ещё раз"
        _rrc=1; _rnot="$_rnot${_rnot:+, }$_rskip"
    fi
    _rskipwarm=0
    for u in $_rgo; do
        rst_one "$u"; _rorc=$?
        if [ "$u:$_rorc" = warm-awg:3 ]; then
            _rskipwarm=1
            continue
        fi
        # Judged by FACT: the unit's processes must no longer run a replaced build, its owner must say it came back, and it must work.
        RSS_DONE=0; rst_scan $_rp
        case " $RST_UNITS " in
            *" $u "*) log "Не вышло: $(rst_label "$u") — всё ещё на прежней сборке"; _rrc=1; _rbad="$_rbad${_rbad:+, }$(rst_label "$u")" ;;
            *) if [ "$_rorc" != 0 ]; then
                   log "Не вышло: $(rst_label "$u") — после перезапуска не работает (подробности — в диагностике роутера)"; _rrc=1; _rbad="$_rbad${_rbad:+, }$(rst_label "$u")"
               elif rst_works "$u"; then log "Готово: $(rst_label "$u") — на установленной сборке"
               else log "Перезапущено, но не отвечает: $(rst_label "$u") — сторож проверит и починит на своём тике"; _rrc=1; _rbad="$_rbad${_rbad:+, }$(rst_label "$u")"; fi ;;
        esac
    done
    _rtail=""; [ -n "$_rnot" ] && _rtail="; не трогал: $_rnot"
    if [ "$_rrc" = 0 ]; then
        set_state OK
        if [ "$_rskipwarm" = 1 ]; then log "Готово. Тёплый резерв AmneziaWG пропущен: возврат на него сейчас не настроен."
        else log "Готово: всё перезапущено на установленных сборках."; fi
    elif [ -n "$_rbad" ]; then set_state FAIL; log "Перезапуск не удался: $_rbad$_rtail"
    else set_state FAIL; log "Перезапущено не всё — не трогал: $_rnot"; fi
    return $_rrc
}

# absent (ничего нет) | partial (часть файлов) | installed (всё на месте).
# «partial» — не педантизм: половинная установка awg («демон есть, CLI нет») ВРАЛА «готов»,
# и переключение на неё роняло рабочий xray.
# «Есть ли связка вообще» судим по СВОИМ бинарям, а общие (hev) — только на «полноту»:
# иначе hev, лежащий ради byedpi, делал НЕустановленную Hysteria2 «частично установленной»
# (панель предвыбирала её галочкой как стоящую). Поймано на железе 31.07.
pkg_state() {
    _n=0; _h=0; _brk=0
    for b in $(pkg_own "$1"); do
        _n=$((_n+1))
        if have_bin "$b"; then _h=$((_h+1))
        elif bin_img_broken "$b"; then _brk=1; fi
    done
    [ "$_brk" = 1 ] && { echo broken; return 0; }
    [ "$_h" = 0 ] && { echo absent; return 0; }
    if [ "$1" = zapret ] && [ -f "$ENODIA_DIR/zapret.sh" ]; then
        sh "$ENODIA_DIR/zapret.sh" installed >/dev/null 2>&1 || {
            [ "$?" = 2 ] || { echo partial; return 0; }
        }
    fi
    for b in $(pkg_shared "$1"); do _n=$((_n+1)); have_bin "$b" && _h=$((_h+1)); done
    if [ "$_h" = "$_n" ]; then echo installed; else echo partial; fi
}

# Транспорты, несущие доп-выходы — спрашиваем РЕЕСТР слотов (единственный владелец ответа).
# Гард `-f`, а не `-x` (класс Б5-9): снятый бит выполнения ⇒ ответ «выходов нет» ⇒ гард удаления
# молча разрешает снять транспорт, несущий доп-выход, и утащить hev из-под живых слотов. Ref-count
# обязан замолкать только когда реестра НЕТ, а не когда ему забыли поставить +x.
slot_carriers() { [ -f "$ENODIA_DIR/slots.sh" ] && sh "$ENODIA_DIR/slots.sh" carriers 2>/dev/null; }
slot_uses() { slot_carriers | grep -qx "$1"; }

# Use the transport's selection and the routing owner's live route. Selection
# survives VPN-off and fail-open; admitted exits can still run with VPN off.
pkg_main_uses() {
    carrier_barred && return 1
    _pmu=$(sh "$ENODIA_DIR/transport.sh" active 2>/dev/null)
    [ -n "$_pmu" ] || { [ -f "$ENODIA_STATE/awg.conf" ] && _pmu=awg; }
    [ "$_pmu" = "$1" ] || return 1
    if [ "$1" = zapret ]; then sh "$ENODIA_DIR/zapret.sh" t-wired >/dev/null 2>&1
    else [ -n "$(carrier_iface)" ]; fi
}

# --- ГАРДЫ УДАЛЕНИЯ -----------------------------------------------------------------
# Печатает ПРИЧИНУ, по которой связку снимать нельзя (пусто = можно). Причины намеренно
# человеческие: их показывает панель прямо на серой кнопке, а не «ошибка 1».
# Гард по «доступу домой» — НОВЫЙ и закрывает живой баг: awgs0 (роутер как VPN-сервер) — ЭТОТ ЖЕ
# демон amneziawg-go, и снятие awg молча уносило его вместе с правилами. Панель при этом
# продолжала показывать «включено», а телефон домой не заходил до ребута.
pkg_hold() {
    # СНЯТЬ МОЖНО ТОЛЬКО ТО, ЧТО СТОИТ. Гард судил по одному НАМЕРЕНИЮ (`.transport`, реестр слотов,
    # `.doh-on`, `.panel-tls`) и не спрашивал, установлена ли связка вообще, — поэтому на свежей
    # установке с ИМПОРТИРОВАННЫМ бэкапом панель показывала «AmneziaWG · НЕ УСТАНОВЛЕН · снять
    # нельзя: несёт трафик прямо сейчас» и «Шифрованный DNS · НЕ УСТАНОВЛЕН · снять нельзя:
    # включён». Замерено на AX3600 16.08.2026: импорт вернул `.transport=awg` и `.doh-on`, а
    # бинарей нет вовсе — намерение с чужого роутера приехало, файлы остались там.
    # Для плана это безопасно: снятие отсутствующего и так пустая операция.
    if [ "$(pkg_state "$1")" = absent ]; then return 0; fi
    case "$1" in
        awg|xray|hy2|trusttunnel|byedpi|zapret)
            pkg_main_uses "$1" && { echo "несёт трафик прямо сейчас — сперва переключите транспорт"; return 0; }
            if command -v slot_admitted >/dev/null 2>&1; then slot_admitted "" "$1"; else slot_uses "$1"; fi &&
                { echo "несёт дополнительный выход — сперва выключите его в «Дополнительных выходах»"; return 0; }
            ;;
    esac
    case "$1" in
        awg) [ -f "$ENODIA_STATE/server/.on" ] && { echo "нужен для «доступа домой» (сервер awgs0 — тот же демон)"; return 0; } ;;
        # Третий потребитель nfqws — устройства «целиком в десинк» (правила по источнику). Их не
        # видно ни в .transport, ни в списке выходов, поэтому без этой строки удаление проходило
        # бы «успешно», а у телевизора десинк тихо исчезал.
        zapret) [ -s "$ENODIA_STATE/.desync-ips" ] && { echo "его держат устройства «целиком в десинк» ($(grep -c . "$ENODIA_STATE/.desync-ips" 2>/dev/null)) — сперва верните им обычный режим"; return 0; } ;;
        doh) [ "$(cat "$ENODIA_STATE/.doh-on" 2>/dev/null)" = on ] && { echo "включён шифрованный DNS — сперва выключите"; return 0; }
             # АВТО-РЕЖИМ ТОЖЕ ДЕРЖИТ DNS (прямой режим: десинк, упавший туннель, выключенный VPN): тумблер выключен, а
             # dnsmasq смотрит в прокси. Снятие гасило прокси и удаляло бинарь — DNS не возвращал никто, и сеть сидела
             # без имён до отката по промахам (10–20 минут; ревью шага 5a, круг 1). Ответ — у владельца слоя
             # (doh-lib.sh::doh_auto_active), в подоболочке: библиотека тащит свои пути и шимы.
             [ -f "$ENODIA_DIR/doh-lib.sh" ] && ( . "$ENODIA_DIR/doh-lib.sh"; doh_auto_active ) 2>/dev/null && \
                 { echo "шифрованный DNS сейчас держит DNS сети сам (прямой режим) — сперва выключите «Включать само в прямых режимах»"; return 0; } ;;
        # The QUIC program is the chosen protocol's own: while DoQ/DoH3 is picked and the layer holds DNS (the switch or the auto
        # mode — the doh row above, the same owner), removing it would leave the proxy with nothing to start on its next restart.
        quic) case "$(cat "$ENODIA_STATE/.doh-proto" 2>/dev/null)" in doq|doh3)
                  if [ "$(cat "$ENODIA_STATE/.doh-on" 2>/dev/null)" = on ] || \
                     { [ -f "$ENODIA_DIR/doh-lib.sh" ] && ( . "$ENODIA_DIR/doh-lib.sh"; doh_auto_active ) 2>/dev/null; }; then
                      echo "шифрованный DNS работает по DoQ или DoH3 — сперва выберите в «Шифрованном DNS» другой протокол"; return 0
                  fi ;;
              esac ;;
        tls) [ -f "$ENODIA_STATE/.panel-tls" ] && { echo "включён HTTPS панели — снимете и потеряете вход"; return 0; } ;;
        # a schedule with «limited» in its week would go fully OPEN without the filter (fail-open) — the owner answers who
        filter) if [ -f "$ENODIA_DIR/access-sched.sh" ] && sh "$ENODIA_DIR/access-sched.sh" uses-filter >/dev/null 2>&1; then
                    echo "его держат расписания с «ограничено» — сперва уберите из них «ограничено»"; return 0
                fi ;;
    esac
    return 0
}

# ПОЧЕМУ СТОЯЩАЯ СВЯЗКА ЗДЕСЬ НЕ ЗАРАБОТАЕТ. Отдельный вопрос от pkg_hold («почему нельзя снять»)
# и от state («стоит ли»): бинарь бывает на месте, а сделать им нечего — zapret на ядре 4.4
# (AX3600/BE3600) без libxt_NFQUEUE. Экран «Компоненты» показывал такую связку просто «установлен»,
# и человек видел занятые 122 КБ без единого слова о том, что включить их тут невозможно; причину
# называла только карточка Zapret. Спрашиваем ВЛАДЕЛЬЦА ответа (verb nfq-ok, проба кэширована) —
# второй копии пробы в проекте нет; rc=2 (старая копия плагина) = НЕ судим, как в transport_ready.
# Печатает строку-причину или ничего.
pkg_warn() {
    [ "$(pkg_state "$1")" = absent ] && return 0
    case "$1" in
        zapret) [ -f "$ENODIA_DIR/zapret.sh" ] || return 0
                sh "$ENODIA_DIR/zapret.sh" nfq-ok >/dev/null 2>&1 || [ "$?" = 2 ] || \
                    echo "на этом роутере не заработает: ядро без NFQUEUE (десинк без VPS здесь даёт ByeDPI)" ;;
    esac
    return 0
}

# --- РАЗМЕРЫ -------------------------------------------------------------------------
# ДВЕ СТОРОНЫ ОДНОГО ПЛАНА. С внешним накопителем «сколько займёт» перестаёт быть одним числом:
# xray уедет на флешку, hev останется на /data — и резерв стережёт ТОЛЬКО /data. Поэтому у
# обеих размерных функций есть scope: пусто = «весь вес связки» (человеку — сколько она весит),
# data = «сколько из этого ляжет/лежит на /data» (арифметика резерва). Без накопителя оба ответа
# совпадают байт-в-байт, то есть на стоковом роутере ничего не изменилось.
# Куда ЛЯЖЕТ новый файл, знает bin_dest; где ЛЕЖИТ существующий — bin_path. Спрашивать надо
# разное: снимаем мы то, что лежит, а ставим — туда, где место.
#
# «Сколько ЗАЙМЁТ» — из bin-manifest.txt (gh-update.sh bin-size), только недостающие файлы:
# доустановка hev к уже стоящему byedpi стоит 0.15 МБ, а не размер всей связки.
pkg_add_b() {       # $1 = связка, $2 = scope (пусто | data)
    _s=0; _pas=$(pkg_state "$1")
    for b in $(pkg_files "$1"); do
        bin_needs "$_pas" "$b" || continue
        if [ "$2" = data ] && [ "$(bin_dest "$b")" != "$ENODIA_BIN/$b" ]; then continue; fi
        _pab_m=$b
        if pkg_want_img "$b"; then _pab_m="$b.sqfs"; fi
        _n=$(sh "$GH" bin-size "$_pab_m" 2>/dev/null | tr -d ' \r'); case "$_n" in ''|*[!0-9]*) _n=0 ;; esac
        _s=$((_s+_n))
    done
    if [ "$1" = zapret ] && [ -f "$ENODIA_DIR/nfq-platform.sh" ]; then
        _nk=$(sh "$ENODIA_DIR/nfq-platform.sh" bytes-needed); _s=$((_s+${_nk:-0}))
    fi
    echo "$_s"
}
# «Сколько ОСВОБОДИТ» — ФАКТИЧЕСКИЕ байты файлов на диске (манифест мог отстать от того, что
# реально лежит). hev считаем только если после ЭТОГО плана он никому не нужен.
pkg_del_b() {       # package, all removals, scope, shared files already counted
    _s=0
    for b in $(pkg_own "$1"); do
        _p=$(bin_file "$b"); [ -f "$_p" ] || continue
        if [ "$3" = data ]; then
            case "$_p" in "$ENODIA_BIN/$b"|"$ENODIA_BIN/$b.sqfs") ;; *) continue ;; esac
        fi
        _n=$(stat -c%s "$_p" 2>/dev/null); case "$_n" in ''|*[!0-9]*) _n=0 ;; esac
        _s=$((_s+_n))
    done
    for b in $(pkg_shared "$1"); do
        in_list "$b" "$4" && continue
        _hp=$(bin_path "$b")
        if [ -f "$_hp" ] && ! shared_needed_after "$b" "$2"; then
            if [ "$3" != data ] || [ "$_hp" = "$ENODIA_BIN/$b" ]; then
                _n=$(stat -c%s "$_hp" 2>/dev/null); case "$_n" in ''|*[!0-9]*) _n=0 ;; esac
                _s=$((_s+_n))
            fi
        fi
    done
    if [ "$1" = zapret ] && [ -f "$ENODIA_DIR/nfq-platform.sh" ]; then
        _nk=$(sh "$ENODIA_DIR/nfq-platform.sh" bytes-installed); _s=$((_s+${_nk:-0}))
    fi
    echo "$_s"
}
# A replacement in this plan already budgeted for the existing file.
shared_needed_after() (
    for p in $P_INS; do in_list "$1" "$(pkg_shared "$p")" && exit 0; done
    for p in $PKGS; do
        in_list "$p" "$2" && continue
        in_list "$1" "$(pkg_shared "$p")" || continue
        for b in $(pkg_own "$p"); do have_bin "$b" && exit 0; done
    done
    for p in $(slot_carriers); do in_list "$1" "$(pkg_shared "$p")" && exit 0; done
    exit 1
)

# ГДЕ мерить — вопрос store-lib.sh (fs_*), своей копии знания тут нет: на BE10000 `/data` —
# ЧУЖОЙ том со стоковыми конфигами, а наш код и бинари живут на `/data/usr`. Спрашиваем по
# каталогу КОДА: он существует всегда (в нём лежит этот файл), тогда как `$ENODIA_BIN` на
# свежем роутере может ещё не быть создан, а df по несуществующему пути молчит — и гард
# прочитал бы «свободно 0», запретив установку ровно там, где она нужна.
disk_free_b()  { fs_free_b  "$ENODIA_DIR"; }
# Сколько ОЗУ можно занять под закачку заранее (cmd_apply): меньшее из «свободно в /tmp» (tmpfs режет запись своим потолком) и
# «доступно ядру» (MemAvailable; у старого ядра его нет — MemFree): tmpfs пишет в ту же память, что нужна демонам. MEMINFO —
# подмена для стендов (то же соглашение, что у dump.sh).
ram_room_b() {
    _rrt=$(fs_free_b /tmp)
    _rra=$(awk '/^MemAvailable:/{a=$2}/^MemFree:/{f=$2}END{printf "%.0f", (a==""?f:a)*1024}' "${MEMINFO:-/proc/meminfo}" 2>/dev/null)
    case "$_rra" in ''|*[!0-9]*) _rra=0 ;; esac
    [ "$_rra" -lt "$_rrt" ] && _rrt=$_rra
    printf '%s' "$_rrt"
}
PF_MARGIN_B=33554432   # 32 МБ сверх скачиваемого остаются демонам (xray, dnsmasq) и самой установке
disk_total_b() { fs_total_b "$ENODIA_DIR"; }
# Точка монтирования НАШЕГО тома — панель подписывает ею полосу флеша: «Флеш /data» на
# роутере, где мы живём на /data/usr, — это ровно та подпись, из-за которой BE10000 полгода
# показывал чужие 4.7 МБ и никто не усомнился.
disk_mount()   { fs_mount "$ENODIA_DIR"; }
# НА ЧЁМ мы меряем место. Мерить надо ТУДА, КУДА ЛЯЖЕТ файл (это $ENODIA_DIR — верно во всех
# раскладках), но НАЗВАТЬ носитель обязан роутер: в режиме `full` это накопитель, и панель
# подписывала полосу «Флеш /mnt/usb-…» — то есть называла флешку флешем роутера. Судим по
# ФАКТУ (разные тома у кода и у бутстрапа), а не по флагу режима: флаг — ещё один источник
# правды, а томов ровно два и их видно. Точку монтирования кода спрашиваем У disk_mount — своё
# второе выражение для того же вопроса разъехалось бы с ним при первой же правке.
disk_on_store() { [ "$(disk_mount)" != "$(fs_mount "$ENODIA_BOOT")" ] && echo true || echo false; }
# Свободно на внешнем накопителе (0, когда его нет). Флешка на порядки больше флеша, но
# «на порядки» ≠ «бесконечно»: там же файлы пользователя, поэтому свой скромный запас есть и тут.
store_free_b() {
    if store_ready; then fs_free_b "$(store_root)"
    else echo 0; fi
}
: "${STORE_RESERVE_B:=16777216}"
# «xray,hy2» → «xray hy2»; «-» и пусто → пусто (панель шлёт «-» для пустой стороны плана).
norm_list()    { printf '%s' "$1" | tr ',' ' ' | tr -s ' ' | sed 's/^ *//; s/ *$//; s/^-$//'; }
# Байты → «X.Y МБ» для ЛОГА (человек читает мегабайты, а busybox не умеет float). Знак вручную:
# остаток от деления отрицательного даёт «-1.-2», а «останется» бывает и отрицательным.
mb() { _v=${1:-0}; _sg=""; [ "$_v" -lt 0 ] && { _sg="-"; _v=$((0-_v)); }; echo "$_sg$((_v/1048576)).$(( (_v%1048576)*10/1048576 ))"; }

# --- СОСТОЯНИЕ ДЛЯ ПАНЕЛИ ------------------------------------------------------------
# Один срез: диск + все связки. Второй копии «что установлено» в CGI быть не должно —
# ровно так разъезжались прежние curCombo()/cur_alt().
cmd_list_json() {
    bst_load
    _pkg_ram=
    if [ -f "$ENODIA_DIR/ram-usage.sh" ] && command -v daemon_bin_memory >/dev/null 2>&1; then
        _pkg_ram=$(sh "$ENODIA_DIR/ram-usage.sh" program-ram 2>/dev/null)
    fi
    _pkg_pending=
    if [ -f "$REIMAGE_PENDING" ]; then read -r _pkg_pending < "$REIMAGE_PENDING"; fi
    # now — часы роутера (возраст панель считает по ним, как у журнала операции).
    # arch/staged/need — для двери «Загрузить файл с компьютера» (установка без GitHub): какая арка у роутера (имя файла в архиве
    # проекта — `bin/<арка>/<имя>.user`), что уже принято и ждёт установки, какие файлы нужны связке. Спрашиваем у владельца.
    _arch=$(sh "$GH" bin-arch 2>/dev/null | tr -cd 'a-z0-9')
    _tta=$(sh "$GH" bin-arch trusttunnel-client 2>/dev/null); _tt_rc=$?
    _arch_files=
    if [ "$_tt_rc" = 0 ] && [ -n "$_tta" ] && [ "$_tta" != "$_arch" ]; then
        _arch_files="\"trusttunnel-client\":\"$_tta\""
    fi
    _stgj=$(sh "$GH" bin-staged 2>/dev/null | awk '/^[a-z0-9-]+(\.sqfs)?$/ { printf "%s\"%s\"", s, $0; s="," }')
    printf '{"engine":true,"reserve_b":%s,"free_b":%s,"total_b":%s,"mount":"%s","on_store":%s,"now":%s,"arch":"%s","arch_files":{%s},"staged":[%s],"pkgs":[' "$RESERVE_B" "$(disk_free_b)" "$(disk_total_b)" "$(disk_mount)" "$(disk_on_store)" "$(date +%s)" "$_arch" "$_arch_files" "$_stgj"
    _first=1
    for p in $PKGS; do
        _st=$(pkg_state "$p"); _hold=$(pkg_hold "$p"); _warn=$(pkg_warn "$p")
        _available=true
        if [ "$p" = trusttunnel ] && [ "$_tt_rc" != 0 ]; then _available=false; _warn="Для TrustTunnel требуется ARM64 или ARMv7 с VFPv3."; fi
        _ver=$(sh "$GH" bin-ver "$(pkg_own "$p" | cut -d' ' -f1)" 2>/dev/null | tr -d ' \r')
        # cur — версия СТОЯЩЕГО (первый свой бинарь; пусто — не знаем), upd — стоит и хоть один файл устарел, run_old — работает
        # прежняя сборка до перезапуска. Строки версий — из манифеста, но экранируем всё равно: кэш лежит на флеше.
        _cur=$(bst_field "$(pkg_own "$p" | cut -d' ' -f1)" 3 | tr -d '"\\\r')
        # ub/ucur/uver — КАКОЙ файл устарел и его версии: у связки из нескольких файлов устаревает не обязательно первый (у DoH
        # — dot-proxy при свежем https-dns-proxy, у Xray — общий hev), и строка «есть обновление A → B» по версиям первого
        # писала «A → A» (ревью ветки, круг 1). cur/ver остаются про главный файл — их показывает имя строки.
        # Partial rows list every outdated member already installed. Complete rows offer the first one's update.
        _upd=false; _ub=""; _uc=""; _uv=""; _old=""; _oldj=""
        if [ "$_st" != absent ]; then
            for b in $(pkg_files "$p"); do
                have_bin "$b" && bin_outdated "$b" || continue
                if [ "$_st" = installed ]; then
                    _upd=true; _ub=$b
                    _uc=$(bst_field "$_ub" 3 | tr -d '"\\\r')
                    _uv=$(bst_field "$_ub" 4 | tr -d '"\\\r')
                    break
                fi
                _old="$_old${_old:+,}\"$b\""
            done
        fi
        if [ "$_st" = partial ]; then _oldj=",\"old\":[$_old]"; fi
        # run_old — a process of THIS component runs a replaced build: the Xray tunnel's stale hev is a file of Hysteria2 too, but not
        # its process (rst_comp). rst_units — WHAT a restart of this component would touch (units in restart order, only what can be
        # restarted now — rst_can): the panel names exactly that before asking and sends it back as the consent (cmd_restart).
        # Orphans are not units: nothing but a reboot reaches them, so they keep «работает прежняя» with the reboot advice.
        _ro=false; _rsj=""
        if [ "$_st" != absent ] && pkg_run_old "$p"; then
            rst_scan "$p"
            if [ -n "$RST_UNITS" ] || [ "$RST_ORPHAN" -gt 0 ] || [ "$RST_OTHER" -gt 0 ]; then _ro=true; fi
            for _rsu1 in $RST_UNITS; do rst_can "$_rsu1" && _rsj="$_rsj${_rsj:+,}\"$_rsu1\""; done
        fi
        _need=""; for b in $(pkg_files "$p"); do bin_needs "$_st" "$b" && _need="$_need${_need:+,}\"$b\""; done
        _pb1=$(pkg_own "$p" | cut -d' ' -f1)
        _form=""; _imgj=
        if [ "$p" = "$_pkg_pending" ]; then
            _form=$(bin_form "$_pb1")
            _imgj=',"reimage_pending":true'
        elif [ "$_st" != absent ] && img_capable "$_pb1"; then
            _form=$(bin_form "$_pb1")
            _ri=false; _rg=
            if reimage_gate "$p" "$_pb1" "$_hold"; then _ri=true
            elif [ "$_form" = upx ] && { [ "$IMG_RESULT" = room ] ||
                [ -n "$PKG_IMG_WHY" ]; }; then _rg=$REIMAGE_WHY
            fi
            [ "$IMG_NOTE" != "осталась UPX: $_rg" ] || _rg=
            if command -v jesc >/dev/null 2>&1; then
                _imgj=$(printf ',"reimage":%s,"img_gate":"%s","img_note":"%s"' "$_ri" "$(printf '%s' "$_rg" | jesc 600)" "$(printf '%s' "$IMG_NOTE" | jesc 600)")
            fi
            # Compare like with like. Ignore processes still running a different
            # form, and keep a missing counter distinct from a measured zero.
            if [ -n "$_form" ] && command -v daemon_bin_memory >/dev/null 2>&1; then
                _imgj="$_imgj$(printf '%s\n' "$_pkg_ram" | awk -v b="$_pb1" -v f="$_form" '
                    $1==b && $2==f && $3~/^[0-9]+$/ {s+=$3; n++}
                    END {if(n) printf ",\"anon_kb\":%d,\"instances\":%d", s, n}')"
                daemon_bin_memory "$_pb1" "$_form"
                if [ "$_form" = image ] && [ -n "$_dbm_upx" ]; then _imgj="$_imgj,\"upx_mb\":$_dbm_upx"; fi
            fi
        fi
        [ "$_first" = 1 ] || printf ','
        _first=0
        # Вес связки — ДВА числа, ровно как в плане: полный и та его часть, что лежит (ляжет) на
        # /data. Без накопителя они совпадают байт-в-байт. С накопителем разница — единственное,
        # из чего панель может узнать место жительства связки: иначе карточка «Xray» обещала бы
        # освободить 7.9 МБ ФЛЕША, а освободила бы флешку, и полоса не шевельнулась бы.
        # add_b у стоящей связки с обновлением — вес НОВЫХ сборок её устаревших файлов (тот же pkg_add_b, что у плана).
        printf '{"available":%s,"id":"%s","label":"%s","state":"%s","form":"%s","ver":"%s","cur":"%s","upd":%s,"ub":"%s","ucur":"%s","uver":"%s"%s,"run_old":%s,"rst_units":[%s],"need":[%s],"add_b":%s,"add_data_b":%s,"del_b":%s,"del_data_b":%s,"hold":"%s","warn":"%s"%s}' \
            "$_available" "$p" "$(pkg_label "$p")" "$_st" "$_form" "$_ver" "$_cur" "$_upd" "$_ub" "$_uc" "$_uv" "$_oldj" "$_ro" "$_rsj" "$_need" \
            "$(pkg_add_b "$p")" "$(pkg_add_b "$p" data)" \
            "$(pkg_del_b "$p" "$p")" "$(pkg_del_b "$p" "$p" data)" "$_hold" "$_warn" "$_imgj"
    done
    printf ']}\n'
}

# --- ЗАМЕНА НА МЕСТЕ (тесный флеш; plan_calc → P_INPLACE) ----------------------------------------------------------------
# WHO RUNS THIS FILE — set, not printed (a `$(…)` would lose the counts in its subshell): INPL_U — the units the swap stops and brings
# back (the main carrier, AmneziaWG's warm reserve, the exits; rst_unit's names); INPL_HOLD — other owners' labels (home access,
# encrypted DNS, Zapret, the panel's HTTPS…: the swap does not stop them — plan_calc refuses before «Применить»); INPL_ODD — throwaway
# or ownerless processes (a server test's xray ends by itself; a switched-off exit's daemon — with a reboot). INPL_WAIT — not now: the
# main carrier runs it but carries nothing (rst_can — FAILOPEN or a tunnel coming up): brought back by `up` it would put the route
# into the server the watchdog has just given up on, behind its back (review s.166 r2 — cmd_restart refuses the same). INPL_PIDS —
# the stopped units' processes, waited for after the stop.
# The exe link is read by `ls -l` (daemon-lib.sh::exe_deleted reads it the same way; no `readlink` on every busybox).
inpl_units() {   # $1 = bin name, [$2 = exact expected exe path for post-restart live check]
    INPL_U=""; INPL_HOLD=""; INPL_ODD=0; INPL_WAIT=""; INPL_PIDS=""
    _ipath=$ENODIA_BIN/$1; _ifile=$(bin_file "$1"); _iimg="${IMG_ROOT:-/tmp/enodia-img}/$1/$1"
    _it=$(sh "$ENODIA_DIR/transport.sh" active 2>/dev/null)
    _ils=$(ls -l "$RST_PROC"/[0-9]*/exe 2>/dev/null)
    _ipids=$(printf '%s\n' "$_ils" | awk -v w="${2:-}" -v p="$_ipath" -v f="$_ifile" -v g="$_iimg" -v d="$BIN_DIR/$1" '{
        k = index($0, " -> "); if (!k) next; l = substr($0, 1, k - 1); r = substr($0, k + 4)
        if (w != "" ? r == w : (r == p || r == f || r == g || r == d)) { sub(/\/exe$/, "", l); sub(/^.*\//, "", l); if (l ~ /^[0-9]+$/) print l }
    }')
    if [ -z "${2:-}" ] && img_capable "$1" && command -v img_procs_from_ls >/dev/null 2>&1; then
        _ipids="$_ipids
$(printf '%s\n' "$_ils" | img_procs_from_ls "$RST_PROC" | awk -v n="$1" '$2 == n { print $1 }')"
    fi
    _ipids=$(printf '%s\n' "$_ipids" | awk 'NF && !s[$0]++')
    for _ipid in $_ipids; do
        _iun=$(rst_unit "$_ipid" "$1" "$_it")
        if [ -z "${2:-}" ] && [ "$_iun" = main ] && ! rst_can main; then
            INPL_WAIT="основной канал сейчас не везёт трафик (прямой режим сторожа или подъём туннеля) — обновите, когда туннель вернётся"; continue
        fi
        case "$_iun" in
            main|warm-awg|slot[2-7]) INPL_PIDS="$INPL_PIDS $_ipid"; case " $INPL_U " in *" $_iun "*) ;; *) INPL_U="$INPL_U${INPL_U:+ }$_iun" ;; esac ;;
            orphan|'') INPL_ODD=$((INPL_ODD + 1)) ;;
            *) _iul=$(rst_label "$_iun"); case ", $INPL_HOLD, " in *", $_iul, "*) ;; *) INPL_HOLD="$INPL_HOLD${INPL_HOLD:+, }$_iul" ;; esac ;;
        esac
    done
    return 0
}
# STOP — so that NOTHING keeps the file open: AmneziaWG's `down` only takes the route away and leaves awg0 running as a warm reserve
# (transport-awg.sh::cmd_down), so the main AmneziaWG also goes `cold`, and the warm reserve itself is put out and re-warmed after
# (review s.166 r1: the old copy stayed open, UBIFS freed nothing, and the new copy failed with the old one already gone).
inpl_stop() {   # $1 = unit, $2 = the active transport
    case "$1" in
        main)      sh "$ENODIA_DIR/transport.sh" down "$2"; [ "$2" = awg ] && sh "$ENODIA_DIR/transport.sh" cold awg ;;
        warm-awg)  sh "$ENODIA_DIR/transport.sh" cold awg ;;
        slot[2-7]) sh "$ENODIA_DIR/transport.sh" slot-down "${1#slot}" ;;
    esac >> "$RST_OWNER_LOG" 2>&1
}
inpl_start() {   # $1 = unit, $2 = the active transport
    case "$1" in
        main)      sh "$ENODIA_DIR/transport.sh" up "$2" ;;
        warm-awg)  sh "$ENODIA_DIR/transport.sh" rewarm awg ;;
        slot[2-7]) sh "$ENODIA_DIR/transport.sh" slot-up "${1#slot}" ;;
    esac >> "$RST_OWNER_LOG" 2>&1
}
# Server tests are kept out for the swap: their admission (xray-test.sh) is held by us, and the marker makes a test that comes now
# answer `busy` — between the old copy's removal and the new one «xray не установлен» read as a dead server, and «Удалять мёртвые»
# deleted it (review s.166 r1). Both go away with the swap, or at the engine's exit (pkg_exit).
INPL_ADM=/tmp/enodia-xray-test.admit
INPL_MARK=/tmp/enodia-pkg-inplace
INPL_MINE=0
INPL_TOK=""
PKG_XA_MINE=0
PKG_XA_TOK=""
INPL_OLD_PFX=/tmp/enodia-inpl-old
INPL_OLD=; INPL_MOVE_SRC=; INPL_MOVE_NEW=; INPL_COMMIT=0
INPL_ARMED=0; INPL_PUBLISH=0; INPL_LIVE_REMOVED=0; INPL_RESTART=0
INPL_OWNERS=; INPL_KEEP=0; INPL_LOCAL_ONLY=0; INPL_PRE_CHECK=
INPL_STATE=; INPL_RESCUE_KEPT=; INPL_RST_FAIL=; INPL_HAD_DST=0

pkg_sw_drop() {
    [ "${SWMINE:-0}${DL_HOLD_MINE:-0}" = 00 ] || [ -z "${SWLOCK:-}" ] || [ "$(cat "$SWLOCK" 2>/dev/null | tr -cd '0-9')" != "$$" ] || rm -f "$SWLOCK" 2>/dev/null
    SWMINE=0; SWHELD=0; DL_HOLD_MINE=0
}

# The same ordered set covers both volumes, both forms, and the explicit source
# of a layout change (which may already be outside the current resolver).
# A carrier's file is NEVER renamed away from its boot-visible name before a verified replacement is durable:
# same-name replacement takes a hard link (or same-dir copy where links are unsupported) to .prev before atomic mv;
# other backings stay at their boot names until publish+sync+verify succeed (only shadowers move to .mvold after
# verification so owners restart on $_is_dst), and old sources are unlinked only at commit after sync.
inpl_is_backing() {
    for _iib_f in "$INPL_MOVE_SRC" "$_is_old_file" \
        "${BIN_RESIDENT:-$ENODIA_BIN}/$_is_b" "${BIN_RESIDENT:-$ENODIA_BIN}/$_is_b.sqfs" "$BIN_DIR/$_is_b" "$BIN_DIR/$_is_b.sqfs"; do
        [ -n "$_iib_f" ] && [ "$_iib_f" != "$_is_dst" ] && [ "$_iib_f" = "$1" ] && return 0
    done
    return 1
}
inpl_backings() {
    _ib_synced=0
    for _ib_f in "$_is_dst" "$INPL_MOVE_SRC" "$_is_old_file" \
        "${BIN_RESIDENT:-$ENODIA_BIN}/$_is_b" "${BIN_RESIDENT:-$ENODIA_BIN}/$_is_b.sqfs" "$BIN_DIR/$_is_b" "$BIN_DIR/$_is_b.sqfs"; do
        [ -n "$_ib_f" ] || continue
        [ "$INPL_LIVE_REMOVED" != 1 ] || [ "$_ib_f" != "$_is_old_file" ] || continue
        [ "$_ib_f" != "$_is_dst" ] || [ "$INPL_KEEP" != 1 ] || continue
        _ib_bak=$_ib_f.mvold; [ "$_ib_f" != "$_is_dst" ] || _ib_bak=$_ib_f.prev
        case "$1" in
            check)
                [ ! -L "$_ib_bak" ] && [ ! -d "$_ib_bak" ] || return 1
                if [ -e "$_ib_bak" ]; then
                    [ -n "$_is_old_file" ] && [ -f "$_is_old_file" ] || return 1
                    rm -f "$_ib_bak" || return 1
                fi ;;
            save)
                [ "$_ib_f" = "$_is_dst" ] && [ "$INPL_HAD_DST" != 1 ] && [ -f "$_ib_f" ] || continue
                if ln "$_ib_f" "$_ib_bak" 2>/dev/null; then
                    INPL_HAD_DST=1
                elif cp "$_ib_f" "$_ib_bak" 2>/dev/null && cmp -s "$_ib_f" "$_ib_bak"; then
                    sync 2>/dev/null
                    INPL_HAD_DST=1
                else
                    rm -f "$_ib_bak" 2>/dev/null
                    return 1
                fi ;;
            restore)
                # Restore and sync all shadowers before the destination. A
                # hidden UPX twin saved in .prev need not be runnable.
                [ "$_ib_f" != "$_is_dst" ] && [ -f "$_ib_bak" ] || continue
                sync 2>/dev/null
                mv -f "$_ib_bak" "$_ib_f" && sync 2>/dev/null || return 1 ;;
            drop)
                if [ "$_ib_f" = "$_is_dst" ]; then
                    [ ! -f "$_ib_bak" ] || rm -f "$_ib_bak" || return 1
                elif [ -f "$_ib_bak" ] || [ -f "$_ib_f" ]; then
                    [ "$INPL_KEEP" != 1 ] || [ "$_ib_synced" = 1 ] || { sync 2>/dev/null; _ib_synced=1; }
                    [ ! -f "$_ib_bak" ] || rm -f "$_ib_bak" || return 1
                    [ ! -f "$_ib_f" ] || rm -f "$_ib_f" || return 1
                fi ;;
        esac
    done
    if [ "$1" = restore ] && [ "$INPL_KEEP" != 1 ] && [ -f "$_is_dst.prev" ]; then
        # TERM can interrupt the fallback copy. Until publication the live
        # name is still the original, even if a partial .prev exists.
        if [ "$INPL_HAD_DST" != 1 ] || [ "$INPL_PUBLISH" != 1 ]; then
            rm -f "$_is_dst.prev"
            return $?
        fi
        _ib_i1=$(stat -c '%d:%i' "$_is_dst" 2>/dev/null)
        _ib_i2=$(stat -c '%d:%i' "$_is_dst.prev" 2>/dev/null)
        if [ -n "$_ib_i1" ] && [ "$_ib_i1" = "$_ib_i2" ]; then
            rm -f "$_is_dst.prev" || return 1
        else
            sync 2>/dev/null
            mv -f "$_is_dst.prev" "$_is_dst" && sync 2>/dev/null || return 1
        fi
    fi
    return 0
}

inpl_rescue() {
    _ir_n=$(stat -c %s "$_is_old_file") || return 1
    _ir_n=$(update_ws_round "$_ir_n") || return 1
    _ir_path=$INPL_OLD_PFX.$_is_b
    update_ws_lease_ok || return 1
    if [ "$UPDATE_WS_KIND" = RAM ] && [ -n "$UPDATE_WS_DIR" ]; then
        _ir_path=$UPDATE_WS_DIR/rescue.$_is_b
        update_ws_grow "$_ir_n" || {
            [ -z "$REIMAGE_BIN" ] || I_WHY="недостаточно ОЗУ для резервной копии (${DAEMON_RAM_WHY:-${UPDATE_WS_BOUND:-ram}})"
            return 1
        }
    else
        update_ws_room "$UPDATE_WS_RAM" RAM "$_ir_n" "${UPDATE_WS_RAM_BASE:-0}" || return 1
    fi
    [ ! -e "$_ir_path" ] && [ ! -L "$_ir_path" ] || return 1
    INPL_OLD=$_ir_path
    cp "$_is_old_file" "$INPL_OLD" && cmp -s "$_is_old_file" "$INPL_OLD" || return 1
    if [ -n "$REIMAGE_BIN" ]; then
        # A reboot loses this rescue. The workspace owner preserves it while the journal names it.
        I_WHY="не удалось записать восстановление переустановки"
        _ir_sha=$(sh "$GH" bin-hash "$INPL_OLD")
        [ "${#_ir_sha}" = 64 ] && update_ws_write_sync "$REIMAGE_PENDING" "$REIMAGE_PKG
$_is_old_file
$_ir_sha
$INPL_OLD
$(update_ws_boot_id)
$UPDATE_WS_ID" || return 1
        REIMAGE_JOURNALED=1
        I_WHY="не удалось снять прежнюю сборку"
    fi
    INPL_LIVE_REMOVED=1
    rm -f "$_is_old_file" || return 1
    sync 2>/dev/null
}
inpl_restore_rescue() {
    _irr_mode=755; [ "$_is_old_form" != image ] || _irr_mode=644
    if [ "$REIMAGE_JOURNALED" = 1 ]; then
        sh "$GH" bin-publish "$_is_b" "$_is_old_file" "$INPL_OLD"
        return $?
    fi
    cp "$INPL_OLD" "$_is_old_file" && cmp -s "$_is_old_file" "$INPL_OLD" &&
        chmod "$_irr_mode" "$_is_old_file" && return 0
    rm -f "$_is_old_file"
    return 1
}
pkg_xray_admit_drop() {
    if [ "$PKG_XA_MINE" = 1 ]; then
        if command -v daemon_admit_drop >/dev/null 2>&1 && [ -n "$PKG_XA_TOK" ]; then daemon_admit_drop "$INPL_ADM" "$PKG_XA_TOK"
        else rm -rf "$INPL_ADM" 2>/dev/null; fi
    fi
    PKG_XA_MINE=0; PKG_XA_TOK=""
}
pkg_fetch_bin() {   # $1 = bin, $2 = dst — keep INPL_ADM held via sup.pid while gh-update.sh runs if packages.sh dies (R9-M2)
    if [ -n "${UPDATE_WS_TOKEN:-}" ]; then
        update_ws_lease_ok || return 1
        [ -z "${UPDATE_WS_DIR:-}" ] || update_ws_valid || return 1
    fi
    _pfb_tok=""
    if [ "$INPL_MINE" = 1 ] && [ -n "$INPL_TOK" ]; then _pfb_tok=$INPL_TOK
    elif [ "$PKG_XA_MINE" = 1 ] && [ -n "$PKG_XA_TOK" ]; then _pfb_tok=$PKG_XA_TOK; fi
    if [ -n "$_pfb_tok" ] && command -v daemon_admit_write >/dev/null 2>&1; then
        (
            _pfb_self=$(exec sh -c 'echo $PPID' 2>/dev/null)
            case "$_pfb_self" in ''|*[!0-9]*) exit 1 ;; esac
            daemon_admit_write "$INPL_ADM" "$_pfb_tok" sup.pid "$_pfb_self" 5 || exit 1
            trap 'daemon_admit_write "$INPL_ADM" "$_pfb_tok" sup.pid "" 5 >/dev/null 2>&1; [ -d "/proc/$$" ] || daemon_admit_drop "$INPL_ADM" "$_pfb_tok" >/dev/null 2>&1' EXIT
            trap 'exit 1' INT TERM HUP PIPE
            FB_LOCAL_ONLY="${INPL_LOCAL_ONLY:-0}" sh "$GH" fetch-bin "$1" "$2" >> "$LOG" 2>&1
        )
        return $?
    fi
    FB_LOCAL_ONLY="${INPL_LOCAL_ONLY:-0}" sh "$GH" fetch-bin "$1" "$2" >> "$LOG" 2>&1
}
pkg_xray_admit_take() {   # serialize spacious-flash xray fetch-bin against xp_prepare / save_config_raw without INPL_MARK
    _pxw=0
    _pxt="$$:xa:$((${_inpl_seq:-0}+1))"; _inpl_seq=$((${_inpl_seq:-0}+1))
    while :; do
        if command -v daemon_admit_try >/dev/null 2>&1; then
            if daemon_admit_try "$INPL_ADM" 'xray-test|subs-import|subs-update|cgi-bin/action' "$_pxt"; then
                PKG_XA_MINE=1; PKG_XA_TOK=$_pxt; return 0
            fi
        elif mkdir "$INPL_ADM" 2>/dev/null; then
            if echo $$ > "$INPL_ADM/pid" 2>/dev/null && printf '%s\n' "$_pxt" > "$INPL_ADM/tok" 2>/dev/null; then
                PKG_XA_MINE=1; PKG_XA_TOK=$_pxt; return 0
            fi
            rm -rf "$INPL_ADM" 2>/dev/null
        fi
        [ "$_pxw" -ge 60 ] && return 1
        sleep 1; _pxw=$((_pxw + 1))
    done
}
inpl_revert() {
    if [ "$INPL_RESTART" = 1 ]; then
        inpl_units "$_is_b"
        _irp=$INPL_PIDS
        for u in $INPL_OWNERS; do inpl_stop "$u" "$_ist"; done
        for _ip in $_irp; do daemon_wait_gone "$_ip" 5 || return 1; done
    fi
    if [ "$INPL_PUBLISH" = 1 ] || [ "$INPL_KEEP" = 1 ]; then
        [ "$_is_img" != 1 ] || img_unmount "$_is_b" || return 1
    fi
    if [ "$INPL_PUBLISH" = 1 ]; then
        rm -f "$_is_dst.dl" || return 1
        if [ "${INPL_LIVE_REMOVED:-0}" = 1 ]; then rm -f "$_is_dst" || return 1; fi
    fi
    inpl_backings restore || return 1
    if [ "$INPL_KEEP" = 1 ] && [ -n "$INPL_MOVE_SRC" ]; then
        # Prepared full-store handoff only. Commit flash while both boot
        # names exist, then retire the USB copy before bin_path can prefer
        # it again. The caller also covers failures before we armed rollback.
        [ "$IMG_LOCK_HELD" = "$_is_b" ] && [ -f "$INPL_MOVE_SRC" ] &&
            [ "$INPL_MOVE_SRC" = "$ENODIA_BIN/$_is_b.sqfs" ] && [ "$INPL_MOVE_SRC" != "$_is_dst" ] &&
            [ -n "$STORE_DIR" ] && [ "$_is_dst" = "$STORE_DIR/bin/$_is_b.sqfs" ] || return 1
        sh "$ENODIA_BOOT/boot.sh" commit-store "" "$STORE_DIR" || return 1
        # Hardening can make a truncated USB twin executable. Keep it
        # covered by the verified image until its rename is durable.
        _ir_bare=$STORE_DIR/bin/$_is_b
        if [ -e "$_ir_bare" ] || [ -L "$_ir_bare" ]; then
            mv "$_ir_bare" "$_ir_bare.mvold" && sync 2>/dev/null || return 1
        fi
        rm -f "$_is_dst" && sync 2>/dev/null || return 1
    fi
    if [ "${INPL_LIVE_REMOVED:-0}" = 1 ] && [ -n "$INPL_OLD" ]; then
        inpl_restore_rescue || return 1
    fi
    if [ "$INPL_PUBLISH" = 1 ] && [ "${INPL_HAD_DST:-0}" != 1 ] && [ "${INPL_LIVE_REMOVED:-0}" != 1 ]; then
        sync 2>/dev/null
        rm -f "$_is_dst" || return 1
    fi
    [ "$_is_old_form" != image ] || img_mount_locked "$_is_b" "$_is_old_file"
}
inpl_release() {
    # Never re-enter rollback after the saved file has already been renamed back.
    trap '' INT TERM HUP PIPE
    _irl_rc=0; _irl_rev_ok=1
    if [ "$INPL_ARMED" = 1 ]; then
        if [ "$INPL_COMMIT" = 1 ]; then
            if inpl_backings drop; then INPL_STATE=ok
            else INPL_STATE=commit_dirty; _irl_rc=1; fi
        elif inpl_revert; then
            INPL_STATE=reverted
            I_WHY="$I_WHY — вернул прежнюю сборку"
        else
            INPL_STATE=revert_fail; _irl_rev_ok=0; _irl_rc=1
            if [ -n "$INPL_OLD" ]; then
                INPL_RESCUE_KEPT=$INPL_OLD
                log "Сохранена прежняя сборка: $INPL_OLD"
                case "$REIMAGE_JOURNALED:$INPL_OLD" in
                    0:"$UPDATE_WS_DIR"/*) UPDATE_WS_KEEP=1; : > "$UPDATE_WS_DIR/.keep" ;;
                esac
                INPL_OLD=
            fi
            I_WHY="$I_WHY — не удалось вернуть прежнюю сборку, проверьте «Компоненты»"
        fi
    fi
    if [ "$REIMAGE_JOURNALED" = 1 ]; then
        if [ "$INPL_COMMIT" = 1 ] || [ "$_irl_rev_ok" = 1 ]; then
            reimage_clear_pending || { _irl_rc=1; log "не удалось закрыть запись восстановления переустановки"; }
        fi
        REIMAGE_JOURNALED=0
    fi
    [ -z "$INPL_OLD" ] || rm -f "$INPL_OLD"
    # A flash mount alone does not determine what the transport will run.
    if [ "$INPL_COMMIT" != 1 ] && [ -n "$INPL_OWNERS" ] && [ "$INPL_KEEP" = 1 ] && [ -n "$INPL_MOVE_SRC" ] &&
       { [ "$_irl_rev_ok" != 1 ] || [ "$(bin_file "$_is_b")" != "$INPL_MOVE_SRC" ]; }; then
        INPL_OWNERS=; INPL_STATE=revert_fail; _irl_rc=1
        log "$_is_b: не удалось подтвердить запуск с флеша, перезапуск отменён"
    fi
    [ -z "$IMG_LOCK_HELD" ] || img_lock_drop "$IMG_LOCK_HELD"
    if [ "$INPL_COMMIT" != 1 ] && [ -n "$INPL_OWNERS" ]; then
        _irl_started=
        for u in $INPL_OWNERS; do
            inpl_start "$u" "$_ist"; _irl_urc=$?
            [ "$u:$_irl_urc" != warm-awg:3 ] || continue
            if [ "$_irl_urc" = 0 ]; then _irl_started="$_irl_started $u"
            else _irl_rc=1; INPL_RST_FAIL="$INPL_RST_FAIL${INPL_RST_FAIL:+, }$(rst_label "$u")"; fi
        done
        if [ -n "$_irl_started" ] && [ "$_irl_rev_ok" = 1 ]; then
            _irl_f=${_is_old_file:-$(bin_file "$_is_b")}; _irl_fm=${_is_old_form:-$(bin_form "$_is_b")}
            _irl_want=$_irl_f; [ "$_irl_fm" != image ] || _irl_want="${IMG_ROOT:-/tmp/enodia-img}/$_is_b/$_is_b"
            inpl_units "$_is_b" "$_irl_want"
            for u in $_irl_started; do
                in_list "$u" "$INPL_U" || { _irl_rc=1; INPL_RST_FAIL="$INPL_RST_FAIL${INPL_RST_FAIL:+, }$(rst_label "$u")"; }
            done
        fi
        if [ -n "$INPL_RST_FAIL" ] && [ "$_irl_rev_ok" = 1 ]; then INPL_STATE=revert_rst_fail; fi
    fi
    INPL_OWNERS=; INPL_OLD=; INPL_COMMIT=0; INPL_ARMED=0; INPL_HAD_DST=0; _is_old_file=; _is_old_form=
    INPL_LIVE_REMOVED=0; INPL_PUBLISH=0; INPL_RESTART=0
    pkg_xray_admit_drop
    if [ "$INPL_MINE" = 1 ]; then
        if command -v daemon_admit_drop >/dev/null 2>&1 && [ -n "$INPL_TOK" ]; then daemon_admit_drop "$INPL_ADM" "$INPL_TOK"
        else rm -rf "$INPL_ADM" 2>/dev/null; fi
        rm -f "$INPL_MARK" 2>/dev/null
    fi
    INPL_MINE=0; INPL_TOK=""
    trap 'exit 1' INT TERM HUP PIPE
    return "$_irl_rc"
}
inpl_admit() {
    pkg_xray_admit_take || return 1
    INPL_MINE=1; INPL_TOK=$PKG_XA_TOK; PKG_XA_MINE=0
    echo "$$ $1" > "$INPL_MARK"
}
# THE ONE SWAP OWNER (tight flash UPX, roomy/tight image replace, UPX<->image form switch).
# Holds switch_hold + INPL_ADM/INPL_MARK (drains server-test holders) + per-program img_lock_take
# across detach -> preserve old bytes -> publish -> final verification -> restart -> commit.
# Old backing bytes stay intact until final verification succeeds; on failure they are restored & remounted before restarting owners.
inpl_swap() {   # $1 = bin name, $2 = target dst path, [$3 = target form (upx|image, default upx)]
    _is_b=$1; _is_dst=$2; _is_form=${3:-upx}
    INPL_STATE=fail; INPL_RESCUE_KEPT=; INPL_RST_FAIL=
    _is_tight=0; in_list "$_is_b" "$P_INPLACE" && _is_tight=1
    # Apply's lock was taken without waiting for a tick or heal — trade it for switch_hold's waited lock.
    if [ "$SWMINE" = 1 ] && [ "${SWHELD:-0}" != 1 ]; then pkg_sw_drop; fi
    if [ "$SWMINE" != 1 ]; then
        SWITCH_LOCK=$SWLOCK
        if ! switch_hold "$SWLOCK" "$RST_HOLD_WAIT" "$RST_HOLD_GAP" "$REIMAGE_BOOT_PARENT"; then
            I_WHY="роутер сейчас сам ведёт туннель — $_is_b не заменил, повторите через пару минут"; log "$I_WHY"; return 1
        fi
        SWMINE=1; SWHELD=1
    fi
    if ! inpl_admit "$_is_b"; then
        I_WHY="$_is_b сейчас запускает проверка сервера — повторите через минуту"; log "$I_WHY"; return 1
    fi
    if [ "$_is_form" = recover ]; then
        inpl_units "$_is_b"
        [ -z "$INPL_U$INPL_HOLD$INPL_WAIT" ] && [ "$INPL_ODD" = 0 ] && reimage_recover_bin
        return $?
    fi
    # A throwaway process ends by itself in seconds (a test that started before we held admission) — ALWAYS wait for it.
    inpl_drain || return 1
    if [ "$_is_form" = remove ]; then
        [ -z "$INPL_U" ] && img_lock_take "$_is_b" && img_unmount "$_is_b" && return 0
        I_WHY="не удалось освободить образ $_is_b — файл не удалял"; inpl_release; return 1
    fi
    inpl_replace
}
inpl_drain() {
    _isw=0
    while :; do
        inpl_units "$_is_b"
        if [ -n "$INPL_HOLD" ]; then
            I_WHY="$_is_b сейчас держит: $INPL_HOLD — их на время замены движок не останавливает; освободите место иначе — снимите другой компонент"
            log "$I_WHY"; inpl_release; return 1
        fi
        if [ -n "$INPL_WAIT" ]; then I_WHY="$_is_b на месте не заменил: $INPL_WAIT"; log "$I_WHY"; inpl_release; return 1; fi
        [ "$INPL_ODD" = 0 ] && break
        if [ "$_isw" -ge 60 ]; then
            I_WHY="$_is_b держит процесс без хозяина (проверка сервера или выключенный выход) — повторите через минуту или после перезагрузки роутера"
            log "$I_WHY"; inpl_release; return 1
        fi
        [ "$_isw" = 0 ] && log "$_is_b сейчас держит проверка сервера — жду, пока она кончится…"
        sleep 2; _isw=$((_isw + 2))
    done
    # No transport flag (a legacy install) = the implied AmneziaWG, as rst_comp reads it.
    return 0
}
inpl_replace() {
    _isp=$INPL_PIDS; _ist=$(sh "$ENODIA_DIR/transport.sh" active 2>/dev/null); _ist=${_ist:-awg}
    [ -z "${INPL_PRE_CHECK:-}" ] || "$INPL_PRE_CHECK" || { log "$I_WHY"; inpl_release; return 1; }
    INPL_OWNERS=$INPL_U
    log "Заменяю $_is_b${INPL_OWNERS:+ — на время замены останавливаю: $INPL_OWNERS}"
    for u in $INPL_OWNERS; do inpl_stop "$u" "$_ist"; done
    _is_wfail=0
    for _ip in $_isp; do daemon_wait_gone "$_ip" 5 || _is_wfail=1; done
    _isg=0
    while :; do
        inpl_units "$_is_b"
        if [ -n "$INPL_U$INPL_HOLD$INPL_WAIT" ] || [ "$INPL_ODD" = 0 ] || [ "$_isg" -ge 10 ]; then break; fi
        sleep 1; _isg=$((_isg + 1))
    done
    if [ "$_is_wfail" = 1 ] || [ -n "$INPL_U$INPL_HOLD$INPL_WAIT" ] || [ "$INPL_ODD" != 0 ]; then
        I_WHY="$_is_b после остановки всё ещё исполняется — прежнюю сборку не снимал, всё вернул как было; повторите после перезагрузки роутера"
        log "$I_WHY"; inpl_release; return 1
    fi
    if ! inpl_publish; then
        inpl_release; log "$I_WHY"; return 1
    fi
    INPL_COMMIT=1; I_WHY=
    inpl_release || { I_WHY="$_is_b: не удалось убрать запасную копию"; return 1; }
    return 0
}

inpl_publish() {
    _is_img=0
    if [ "$_is_form" = image ] || img_present "$_is_b"; then
        _is_img=1
        img_lock_take "$_is_b" || { I_WHY="$_is_b: занят лок образа"; return 1; }
    fi
    _is_old_file=$(bin_file "$_is_b"); _is_old_form=$(bin_form "$_is_b")
    if [ -n "$INPL_MOVE_SRC" ] && [ -f "$INPL_MOVE_SRC" ]; then
        _is_old_file=$INPL_MOVE_SRC
        case "$INPL_MOVE_SRC" in *.sqfs) _is_old_form=image ;; *) _is_old_form=upx ;; esac
    fi
    INPL_HAD_DST=0
    I_WHY="$_is_b: не удалось сохранить прежнюю сборку"
    inpl_backings check || return 1
    INPL_ARMED=1
    if [ "$_is_img" = 1 ] && ! img_unmount "$_is_b"; then
        I_WHY="$_is_b: не удалось размонтировать прежний образ — прежнюю сборку сохранил"; return 1
    fi
    if [ "$_is_tight" = 1 ]; then inpl_rescue || return 1; fi
    inpl_backings save || return 1
    I_WHY="не удалось поставить $_is_b"
    if [ "$INPL_KEEP" != 1 ]; then
        INPL_PUBLISH=1
        if [ -n "$INPL_MOVE_NEW" ]; then
            sync 2>/dev/null
            mv -f "$INPL_MOVE_NEW" "$_is_dst" && sync 2>/dev/null || return 1
        elif ! pkg_fetch_bin "${_is_dst##*/}" "$_is_dst"; then
            _is_err=$(grep '^\[fetch-bin\] FAIL: ' "$LOG" 2>/dev/null | tail -n 1 | sed 's/^\[fetch-bin\] FAIL: //')
            I_WHY=${_is_err:-$I_WHY}; return 1
        fi
    fi
    if [ "$_is_form" = image ]; then
        if [ -n "$REIMAGE_BIN" ] && ! img_probe "$_is_b" "$_is_dst"; then
            I_WHY="проба образа не прошла (${IMG_WHY:-ошибка})"; return 1
        fi
        img_mount_locked "$_is_b" "$_is_dst" || {
            [ -z "$REIMAGE_BIN" ] || I_WHY="не удалось смонтировать образ (${IMG_WHY:-ошибка})"
            return 1
        }
    else
        [ -f "$_is_dst" ] && [ -x "$_is_dst" ] || return 1
        if [ "$_is_img" = 1 ]; then
            _is_id=$(img_id "$_is_dst") && [ -n "$_is_id" ] && img_version_ok "$_is_b" "$_is_dst" &&
                [ "$_is_id" = "$(img_id "$_is_dst")" ] || return 1
        fi
    fi
    # Destination is now published, synced and verified runnable; hide only higher-priority shadowers before restart.
    _is_hn=0
    while [ "$_is_hn" -lt 6 ]; do
        _is_cur=$(bin_file "$_is_b")
        [ "$_is_cur" != "$_is_dst" ] || break
        [ -f "$_is_cur" ] && inpl_is_backing "$_is_cur" || break
        mv "$_is_cur" "$_is_cur.mvold" || return 1
        _is_hn=$((_is_hn + 1))
    done
    [ "$(bin_file "$_is_b")" = "$_is_dst" ] || return 1
    # Keep every backup until the last owner has restarted and stays alive on the new executable.
    INPL_RESTART=1; _is_started=""
    for u in $INPL_OWNERS; do
        inpl_start "$u" "$_ist"; _iurc=$?
        [ "$u:$_iurc" != warm-awg:3 ] || continue
        [ "$_iurc" = 0 ] || { I_WHY="$_is_b: не запустился $(rst_label "$u")"; return 1; }
        _is_started="$_is_started $u"
        rst_works "$u" || log "  $(rst_label "$u") — поднят, но пока не отвечает: сторож проверит на своём тике"
    done
    if [ "$_is_form" = image ]; then img_gen_ok "$_is_b" "$_is_dst" || return 1
    elif [ "$_is_img" = 1 ]; then bin_check_exec "$_is_b" "$_is_dst" && [ "$_is_id" = "$(img_id "$_is_dst")" ] || return 1
    else [ -f "$_is_dst" ] && [ -x "$_is_dst" ] || return 1; fi
    if [ -n "$_is_started" ]; then
        _is_want=$_is_dst; [ "$_is_form" != image ] || _is_want="${IMG_ROOT:-/tmp/enodia-img}/$_is_b/$_is_b"
        inpl_units "$_is_b" "$_is_want"
        for u in $_is_started; do in_list "$u" "$INPL_U" || { I_WHY="$_is_b: после запуска упал $(rst_label "$u")"; return 1; }; done
    fi
}

# --- ПЛАН ------------------------------------------------------------------------------
# Считает вердикт БЕЗ побочных эффектов: «останется = свободно + Σснимаемое − Σставимое».
# Заполняет P_* для cmd_apply, чтобы арифметика жила в ОДНОМ месте (иначе кнопка и сама
# операция начнут расходиться в оценке — классика «в панели влезало, а на роутере нет»).
COMPLETE_SHARED=0
plan_calc() {       # $1 = ставим, $2 = снимаем, [$3 = upx (принудительно UPX при нехватке места под образ)]
    bst_load
    P_INS=$(norm_list "$1"); P_DEL=$(norm_list "$2"); _pc_mode=${3:-}; P_IMG_IDS=
    P_ERR=""; P_BLOCK=""; P_NEED=0; P_FREED=0; P_UNK=0; P_NEED_ST=0; P_FREED_ST=0; P_TAKES=0; P_SHORT=0; P_UPD=""; P_FILES=""; P_IMG_TRY=""; _pcnt=" "; _pnfq=0
    _pc_stg=""; [ -f "$GH" ] && _pc_stg=$(sh "$GH" bin-staged 2>/dev/null | tr '\n' ' ')
    for p in $P_INS; do
        pkg_known "$p" || { P_ERR="$P_ERR неизвестный компонент: $p"; continue; }
        in_list "$p" "$P_DEL" && { P_ERR="$P_ERR $p указан и на установку, и на удаление"; continue; }
        # Стоящая целиком связка с устаревшим файлом в «ставим» — это ОБНОВЛЕНИЕ; журнал и панель называют его своим словом.
        # Частичная — «доставим» (установка, даже если заодно что-то устарело); свежая — пустая операция, а не «обновляю».
        if [ "$p" = trusttunnel ] && ! sh "$GH" bin-arch trusttunnel-client >/dev/null; then P_ERR="$P_ERR Для TrustTunnel требуется ARM64 или ARMv7 с VFPv3."; continue; fi
        if [ "$COMPLETE_SHARED" = 1 ]; then
            _pc_files=$(pkg_missing_shared "$p"); _pst=partial
        else
            _pc_files=$(pkg_files "$p"); _pst=$(pkg_state "$p")
        fi
        [ -z "$REIMAGE_BIN" ] && [ "$_pst" = installed ] && pkg_upd "$p" && P_UPD="$P_UPD${P_UPD:+ }$p"
        # КАЖДЫЙ ФАЙЛ — ОДИН РАЗ НА ПЛАН: общий hev нужен каждой своей связке, и сумма весов по связкам считала его столько раз,
        # сколько их в плане («займут» втрое при обновлении hev у Xray, ByeDPI и Hysteria2 разом; у границы резерва — ложный
        # отказ). Снятия это знают давно (`_hevdone` ниже), установка — с ревью ветки fix/dot-tails, круг 2. Вес делим по месту
        # жительства: в резерв /data идёт только то, что там осядет (bin_dest). «Не знаю размер» ≠ «ноль»: манифест может не
        # доехать (старый публичный снимок, нет сети), и недостающий файл молча считался бы БЕСПЛАТНЫМ — вердикт «влезет» врал бы
        # на мегабайты. Панели это флаг (`unknown`), машинным вызывающим (plan-ok) — ОТКАЗ.
        for b in $_pc_files; do
            if [ -n "$REIMAGE_BIN" ]; then [ "$b" = "$REIMAGE_BIN" ] || continue
            else bin_needs "$_pst" "$b" || continue; fi
            case "$_pcnt" in *" $b "*) continue ;; esac
            _pcnt="$_pcnt$b "
            _pcm=$b
            if [ "$_pc_mode" = fixed ]; then
                if in_list "$b" "$P_IMG_OK"; then _pcm="$b.sqfs"; P_IMG_TRY="$P_IMG_TRY $b"; fi
            elif [ "$_pc_mode" != upx ] && pkg_want_img "$b" "$_pc_stg"; then
                _pcm="$b.sqfs"
                P_IMG_TRY="$P_IMG_TRY $b"
                P_IMG_IDS="$P_IMG_IDS${P_IMG_IDS:+,}\"$p\""
            fi
            _n=$(sh "$GH" bin-size "$_pcm" 2>/dev/null | tr -d ' \r'); case "$_n" in ''|*[!0-9]*) _n=0 ;; esac
            [ "$_n" = 0 ] && P_UNK=1
            if [ "$(bin_dest "$b")" = "$ENODIA_BIN/$b" ]; then P_NEED=$((P_NEED + _n)); else P_NEED_ST=$((P_NEED_ST + _n)); fi
        done
        # Kernel support always lives in ENODIA_BIN, independently of the nfqws binary destination.
        if [ "$p" = zapret ] && [ "$_pnfq" = 0 ] && [ -f "$ENODIA_DIR/nfq-platform.sh" ]; then
            _pnfq=1
            _nk=$(sh "$ENODIA_DIR/nfq-platform.sh" bytes-needed)
            P_NEED=$((P_NEED + ${_nk:-0}))
        fi
    done
    # Reinstallation replaces just the image-capable binary. Credit its old
    # bytes on the actual volume and leave the shared hev on disk.
    if [ -n "$REIMAGE_BIN" ]; then
        P_FREED=$(pkg_del_b "$P_INS" "" data "$(pkg_shared "$P_INS")")
        P_FREED_ST=$(($(pkg_del_b "$P_INS" "" "" "$(pkg_shared "$P_INS")") - P_FREED))
    fi
    # ЧТО ВЕЗТИ — решение ПЛАНА, и закачка его не пересматривает (ревью ветки, круг 3): do_install считал состояние связки заново,
    # уже после предыдущих связок того же плана, и частичная Hysteria2, которой Xray только что привёз hev, становилась «целой» —
    # качалась и устаревшая hysteria (4.5 МБ мимо веса плана и гарда резерва), а журнал писал «Ставлю… Обновляю…».
    P_FILES=$_pcnt
    # Each shared file has a different set of owners. Count it once per plan.
    _shared_done=""
    for p in $P_DEL; do
        pkg_known "$p" || { P_ERR="$P_ERR неизвестный компонент: $p"; continue; }
        _h=$(pkg_hold "$p")
        [ -n "$_h" ] && { P_BLOCK="$P_BLOCK|$p: $_h"; continue; }
        _a=$(pkg_del_b "$p" "$P_DEL" "" "$_shared_done"); _d=$(pkg_del_b "$p" "$P_DEL" data "$_shared_done")
        P_FREED=$((P_FREED + _d)); P_FREED_ST=$((P_FREED_ST + _a - _d))
        _shared_done="$_shared_done $(pkg_shared "$p")"
    done
    P_FREE=$(disk_free_b); case "$P_FREE" in ''|*[!0-9]*) P_FREE=0 ;; esac
    P_LEFT=$((P_FREE + P_FREED - P_NEED))
    P_OK=1
    [ -n "$P_ERR" ] && P_OK=0
    [ -n "$P_BLOCK" ] && P_OK=0
    # ГАРД МЕСТА — ПО ДЕЛЬТЕ, а не по абсолюту. Отказывать надо плану, который ЗАБИРАЕТ место у
    # тома; человек, пришедший место ОСВОБОДИТЬ, не может быть остановлен нехваткой места.
    # Прежняя форма судила по одному «останется < резерва» — и на роутере, уже перебравшем
    # резерв, панель отвечала «не хватает 2.11 МБ» и на план «снять ByeDPI», и на ПУСТОЙ план
    # (панель считает им полосу флеша, то есть карточка блокировала сама себя).
    # P_SHORT — размер нехватки: считает РОУТЕР, панель его только печатает (её инвариант
    # «своей арифметики во фронте НЕТ»; вторая копия этого вычитания там и жила).
    P_TAKES=$((P_NEED - P_FREED))
    if [ "$P_TAKES" -gt 0 ] && [ "$P_LEFT" -lt "$RESERVE_B" ]; then
        P_OK=0
        P_SHORT=$((RESERVE_B - P_LEFT))
    fi
    # IN PLACE ON A TIGHT FLASH (BE6500 tester, 26.10.2026: an Xray update of 8.05 MB with 2.2 MB free — «short 8.4 MB» for ever,
    # because the plan counted the new copy BESIDE the old one, freed 0; AX3600 the same with 9.7 MB free). Only when the plan does
    # not fit as is: a file it UPDATES that already lies on the router's flash may take the old one's place — the old bytes count as
    # freed (P_INPLACE; do_install → inpl_swap: its daemons stop for the copy and come back on the new build). A roomy flash keeps
    # today's path byte for byte: the new copy beside the old, nothing stopped.
    P_INPLACE=$REIMAGE_BIN
    if [ -z "$REIMAGE_BIN" ] && [ "$P_SHORT" -gt 0 ] && [ -z "$P_ERR" ] && [ -z "$P_BLOCK" ]; then
        _pib=0; _pih=""
        for b in $P_FILES; do
            [ "$COMPLETE_SHARED" = 0 ] || break
            _pbf=$(bin_file "$b")
            [ "$(bin_dest "$b")" = "$ENODIA_BIN/$b" ] || continue
            case "$_pbf" in "$ENODIA_BIN/$b"|"$ENODIA_BIN/$b.sqfs") [ -f "$_pbf" ] || continue ;; *) continue ;; esac
            # Zapret installs through its own owner (do_install → zapret.sh install update), which fetches BESIDE the old copy: counted
            # as freed, its old bytes undercounted the peak (review s.166 r2).
            case " $(pkg_own zapret) " in *" $b "*) continue ;; esac
            _n=$(stat -c%s "$_pbf" 2>/dev/null); case "$_n" in ''|*[!0-9]*) continue ;; esac
            # A file held by an owner the swap does not stop, or not swappable now (INPL_WAIT), goes BESIDE its old copy as on a roomy
            # flash. Its reason is said BEFORE «Применить» (review s.166 r1) — but only when the plan does not fit without it: as an error
            # always, it refused a plan that another file's swap made fit, after the screen had offered it as ok (review s.166 r2).
            inpl_units "$b"
            if [ -n "$INPL_HOLD" ]; then _pih="$_pih $b на месте не заменить: его держит $INPL_HOLD — освободите место иначе"; continue; fi
            if [ -n "$INPL_WAIT" ]; then _pih="$_pih $b на месте не заменить: $INPL_WAIT"; continue; fi
            P_INPLACE="$P_INPLACE $b"; _pib=$((_pib + _n))
        done
        if [ -n "$P_INPLACE" ] && [ $((P_LEFT + _pib)) -ge "$RESERVE_B" ]; then
            P_FREED=$((P_FREED + _pib)); P_LEFT=$((P_LEFT + _pib)); P_TAKES=$((P_NEED - P_FREED)); P_SHORT=0; P_OK=1
        else
            P_INPLACE=""; P_ERR="$P_ERR$_pih"
        fi
    fi
    # Вторая сторона: место на накопителе. Спрашиваем ТОЛЬКО когда туда что-то поедет — иначе
    # это лишний df на роутере без флешки (а таких большинство).
    P_SFREE=0; P_SLEFT=0
    if [ "$P_NEED_ST" -gt 0 ] || [ "$P_FREED_ST" -gt 0 ]; then
        P_SFREE=$(store_free_b); case "$P_SFREE" in ''|*[!0-9]*) P_SFREE=0 ;; esac
        P_SLEFT=$((P_SFREE + P_FREED_ST - P_NEED_ST))
        if [ "$P_NEED_ST" -gt 0 ] && [ "$P_SLEFT" -lt "$STORE_RESERVE_B" ]; then
            P_ERR="$P_ERR на внешнем накопителе не хватает места"
            P_OK=0
        fi
    fi
    # Unknown weights cannot authorize installation or retirement. Seal the
    # same verdict for the panel, plan-ok and cmd_apply before any action.
    if [ "$P_UNK" = 1 ]; then
        P_ERR="$P_ERR Неизвестен размер файлов для этого роутера. Обновите систему."
        P_OK=0
    fi
    if store_ro; then
        P_ERR="Накопитель доступен только для чтения"
        P_OK=0
    fi
}

pkg_rescue_max() {
    PF_RESCUE=0
    for _prm_b in $P_INPLACE; do
        _prm_n=$(stat -c %s "$(bin_file "$_prm_b")" 2>/dev/null) || _prm_n=0
        [ "$_prm_n" -le "$PF_RESCUE" ] || PF_RESCUE=$_prm_n
    done
}
pkg_staged_bytes() {
    PF_STAGED=0; PF_STAGED_LIST=""; [ -f "$GH" ] || return 0
    PF_STAGED_LIST=$(sh "$GH" bin-staged 2>/dev/null | tr '\n' ' ')
    for _psb_b in $PF_STAGED_LIST; do
        _psb_n=$(sh "$GH" bin-size "$_psb_b" 2>/dev/null)
        case "$_psb_n" in ''|0|*[!0-9]*) continue ;; esac
        PF_STAGED=$((PF_STAGED + (_psb_n + 4095) / 4096 * 4096))
    done
}
pkg_workspace_plan() {
    PF_LIST=; PF_BYTES=0; PF_RESCUE=0; PF_STAGED=0; PF_BOUND=
    UPDATE_WS_RAM_BASE=0
    if [ -n "$P_INS$P_DEL" ] && command -v update_work_alive >/dev/null 2>&1 &&
        update_work_alive && [ -z "${UPDATE_WS_OWNER:-}" ]; then
        PF_BOUND=busy
        P_ERR="$P_ERR Рабочее место занято другой операцией."
        P_OK=0
        return 0
    fi
    [ "$P_OK" = 1 ] && [ -n "$P_FILES" ] && [ -f "$GH" ] || return 0
    pkg_staged_bytes
    _pwp_staged=$PF_STAGED_LIST
    UPDATE_WS_RAM_BASE=$PF_STAGED
    export UPDATE_WS_RAM_BASE
    for _pwp_b in $P_FILES; do
        _pwp_m=$_pwp_b
        if in_list "$_pwp_b" "$P_IMG_TRY"; then _pwp_m="$_pwp_b.sqfs"; fi
        in_list "$_pwp_m" "$_pwp_staged" && continue
        _pwp_n=$(sh "$GH" bin-size "$_pwp_m" 2>/dev/null)
        case "$_pwp_n" in ''|*[!0-9]*) _pwp_n=0 ;; esac
        PF_LIST="$PF_LIST $_pwp_b"
        PF_BYTES=$((PF_BYTES + (_pwp_n + 4095) / 4096 * 4096))
    done
    pkg_rescue_max
    UPDATE_WS_IMG_RAM=0
    [ -z "$P_IMG_TRY" ] || UPDATE_WS_IMG_RAM=1
    export UPDATE_WS_IMG_RAM
    command -v update_ws_parent >/dev/null 2>&1 && command -v daemon_ram_room >/dev/null 2>&1 || return 0
    if [ "$PF_RESCUE" -gt 0 ] && ! update_ws_room "$UPDATE_WS_RAM" RAM "$(update_ws_round "$PF_RESCUE")" "$UPDATE_WS_RAM_BASE"; then
        PF_BOUND=$UPDATE_WS_BOUND
    elif [ "$PF_BYTES" -gt 0 ] && ! update_ws_parent "$PF_BYTES" "$P_NEED" "$P_NEED_ST"; then
        PF_BOUND=$UPDATE_WS_BOUND
    elif [ "$PF_RESCUE" -gt 0 ] && [ "$PF_BYTES" -gt 0 ] && [ "$UPDATE_WS_KIND" = RAM ] &&
        ! update_ws_room "$UPDATE_WS_RAM" RAM "$((PF_BYTES + $(update_ws_round "$PF_RESCUE")))" "$UPDATE_WS_RAM_BASE"; then
        PF_BOUND=$UPDATE_WS_BOUND
    elif [ "$UPDATE_WS_IMG_RAM" = 1 ] && [ "$PF_BYTES" = 0 ] && [ "$PF_RESCUE" = 0 ] &&
        ! update_ws_room "$UPDATE_WS_RAM" RAM 0 "$UPDATE_WS_RAM_BASE"; then
        PF_BOUND=$UPDATE_WS_BOUND
    fi
    if [ -n "$PF_BOUND" ] && { [ -n "$P_INPLACE" ] || [ -n "$P_DEL" ]; }; then
        P_OK=0
        P_ERR="$P_ERR Не хватает рабочего места для безопасной замены ($PF_BOUND)."
    fi
}

# D3 no-room fallback: if the image form does not fit on flash or in the RAM workspace
# (including the 128 MiB floor), fall back to UPX and record the reason in P_IMG_FALLBACK.
plan_with_fallback() {   # $1 = ins, $2 = del
    P_IMG_FALLBACK=""
    P_IMG_SKIPPED=
    plan_calc "$1" "$2"
    pkg_workspace_plan
    if [ -n "$P_IMG_TRY" ] && [ -z "$P_BLOCK" ] && [ "$P_UNK" != 1 ] && ! store_ro &&
        { [ "$P_OK" != 1 ] || [ -n "$PF_BOUND" ]; }; then
        _pwf_why=""
        if [ -n "$PF_BOUND" ] && [ "$PF_BOUND" != busy ]; then _pwf_why="нет места в рабочем пространстве ($PF_BOUND)"
        elif [ "$P_SHORT" -gt 0 ]; then _pwf_why="не хватает места на флеше для образа"
        elif [ "$P_OK" != 1 ]; then _pwf_why="не хватает места для образа"
        fi
        if [ -n "$_pwf_why" ]; then
            P_IMG_SKIPPED=$P_IMG_TRY
            plan_calc "$1" "$2" upx
            pkg_workspace_plan
            P_IMG_FALLBACK=$_pwf_why
        fi
    fi
}

# Что МОЖНО снять, чтобы освободить место (панель показывает это списком «сними лишнее»).
# Только установленное, без гарда и не участвующее в текущем плане.
# need_b/freed_b/left_b — ПРО /data: панель считает по ним «останется свободно» и рисует полосу
# флеша, поэтому смешивать сюда накопитель нельзя (арифметика перестала бы сходиться). Что
# уедет на флешку, отдаём отдельными полями — они появились вместе с накопителем и на роутере
# без него всегда нули.
cmd_plan() {
    plan_with_fallback "$1" "$2"
    # upd — какие из «ставим» обновления (имена через пробел): CGI пишет план в журнал операции ДО старта движка, и без этого
    # поля карточка «Идёт установка» первые секунды называла обновление «Поставить» (замер BE7000 29.09.2026).
    printf '{"ok":%s,"free_b":%s,"need_b":%s,"freed_b":%s,"left_b":%s,"reserve_b":%s,"short_b":%s,"mount":"%s","unknown":%s,"upd":"%s"' \
        "$([ "$P_OK" = 1 ] && echo true || echo false)" "$P_FREE" "$P_NEED" "$P_FREED" "$P_LEFT" "$RESERVE_B" \
        "$P_SHORT" "$(disk_mount)" \
        "$([ "$P_UNK" = 1 ] && echo true || echo false)" "$P_UPD"
    # inplace — the files that go in place of the old copy (tight flash; plan_calc): the screen warns that their programs stop
    printf ',"inplace":"%s"' "$(printf '%s' "$P_INPLACE" | sed 's/^ *//')"
    printf ',"workspace_bound":"%s"' "$PF_BOUND"
    printf ',"images":[%s]' "$P_IMG_IDS"
    printf ',"store":%s,"need_store_b":%s,"freed_store_b":%s,"store_free_b":%s' \
        "$(store_ready && echo true || echo false)" "$P_NEED_ST" "$P_FREED_ST" "$P_SFREE"
    printf ',"errors":['
    [ -n "$P_ERR" ] && printf '"%s"' "$(printf '%s' "$P_ERR" | sed 's/^ *//')"
    printf '],"blocked":['
    _f=1
    if [ -n "$P_BLOCK" ]; then
        # `printf '%s\n'` ОБЯЗАТЕЛЕН: без завершающего перевода строки `while read` возвращает
        # ненулевой код на последней записи и молча её теряет — а записей тут обычно ровно одна,
        # так что «нельзя снять, потому что…» не печаталось вовсе (ok=false без единой причины).
        printf '%s\n' "$P_BLOCK" | tr '|' '\n' | while IFS= read -r b; do
            [ -n "$b" ] || continue
            [ "$_f" = 1 ] || printf ','
            _f=0
            printf '{"id":"%s","why":"%s"}' "${b%%:*}" "$(printf '%s' "${b#*: }")"
        done
    fi
    printf '],"free_candidates":['
    _f=1
    for p in $PKGS; do
        [ "$(pkg_state "$p")" = absent ] && continue
        [ -n "$(pkg_hold "$p")" ] && continue
        in_list "$p" "$P_DEL" && continue
        in_list "$p" "$P_INS" && continue
        # Кандидат, освобождающий 0 байт (частичная связка, чьи файлы держит кто-то ещё), в списке
        # «сними, чтобы влезло» — обман: человек снимет и не получит ни мегабайта. Считаем строго
        # по /data: список нужен ровно тогда, когда упёрлись в резерв ФЛЕША, и связка, целиком
        # уехавшая на накопитель, там не помогает ничем.
        _d=$(pkg_del_b "$p" "$p" data); [ "$_d" -gt 0 ] || continue
        [ "$_f" = 1 ] || printf ','
        _f=0
        printf '{"id":"%s","label":"%s","del_b":%s}' "$p" "$(pkg_label "$p")" "$_d"
    done
    printf ']}\n'
}

# --- ВЫПОЛНЕНИЕ ------------------------------------------------------------------------
# Пидфайл(ы) демона связки. Нужны, чтобы снятие не оставляло ЖИВОЙ процесс без бинаря:
# гарды выше берегут лишь то, что числится активным (.transport, слоты), а осиротевшийся демон
# (упавший switch, прерванный failover) в них не виден — и продолжает держать общий socks 10808
# или xtun. Ровно за этим `_kill_alt_daemon` стоит в purge-alt установщика; панельный путь
# остался без него, хотя теперь именно он — единственный экран установки.
pkg_pids() { case "$1" in
        xray) echo /tmp/enodia-xray.pid ;; hy2) echo /tmp/enodia-hysteria.pid ;; trusttunnel) echo "$RST_PIDDIR/enodia-trusttunnel.pid" ;; byedpi) echo /tmp/enodia-byedpi.pid ;;
        doh) echo /tmp/enodia-doh.pid ;; tls) echo /tmp/enodia-panel-tls.pid ;; filter) echo /tmp/enodia-dns-filter.pid ;;
    esac; }
kill_by_pidfile() { [ -f "$1" ] || return 0; start-stop-daemon -K -p "$1" >/dev/null 2>&1; rm -f "$1"; return 0; }

do_remove() {       # $1 = связка, $2 = весь список снимаемых
    I_WHY=$(pkg_hold "$1")
    [ -z "$I_WHY" ] || return 1
    log "Снимаю $(pkg_label "$1")…"
    # Zapret снимает СЕБЯ САМ: у него не только бинарь, но и правила NFQUEUE, dnsmasq и флаг
    # десинка — вторая копия этого teardown разъехалась бы с zapret.sh на первой же правке.
    # Гард `-f` + `sh` (класс Б5-9): при `-x` снятый бит выполнения давал ТИХИЙ пропуск teardown
    # и бодрое «Снимаю Zapret…» в логе при живых правилах и живом nfqws.
    if [ "$1" = zapret ]; then
        [ -f "$ENODIA_DIR/zapret.sh" ] || { I_WHY="нет zapret.sh — обновите скрипты"; return 1; }
        if ! sh "$ENODIA_DIR/zapret.sh" remove >> "$LOG" 2>&1; then
            I_WHY=$(grep '^\[zapret\] FAIL: ' "$LOG" 2>/dev/null | tail -n 1 | sed 's/^\[zapret\] FAIL: //')
            I_WHY=${I_WHY:-"Zapret не снят — причина в журнале операции"}
            return 1
        fi
        return 0
    fi
    for _pf in $(pkg_pids "$1"); do kill_by_pidfile "$_pf"; done
    # Сносим ОБЕ возможные копии — резидентную и на внешнем накопителе. Инвариант store-lib
    # «копия ровно одна» держится именно здесь: оставь мы файл на накопителе, bin_path (он
    # предпочитает накопитель) продолжил бы отдавать снятый бинарь как живой.
    for b in $(pkg_own "$1"); do
        _dr_img=0
        if img_present "$b"; then
            _dr_img=1
            inpl_swap "$b" "" remove || return 1
        fi
        rm -f "$ENODIA_BIN/$b" "$ENODIA_BIN/$b.sqfs"
        [ "$BIN_DIR" != "$ENODIA_BIN" ] && rm -f "$BIN_DIR/$b" "$BIN_DIR/$b.sqfs"
        [ "$_dr_img" != 1 ] || inpl_release
    done
    for b in $(pkg_shared "$1"); do
        shared_needed_after "$b" "$2" && continue
        log "$b больше никому не нужен — снимаю"
        [ "$b" != hev ] || kill_by_pidfile /tmp/enodia-hev.pid
        rm -f "$ENODIA_BIN/$b"
        [ "$BIN_DIR" != "$ENODIA_BIN" ] && rm -f "$BIN_DIR/$b"
    done
    return 0
}
do_install() {      # $1 = связка
    if in_list "$1" "$P_UPD"; then log "Обновляю $(pkg_label "$1")…"; else log "Ставлю $(pkg_label "$1")…"; fi
    if [ "$1" = zapret ]; then
        # У zapret своя установка: бинарь + фейки TLS/QUIC + переигрыш правил, если десинк был включён.
        [ -f "$ENODIA_DIR/zapret.sh" ] || { log "нет zapret.sh — обновите скрипты"; I_WHY=${I_WHY:-"нет zapret.sh — обновите скрипты"}; return 1; }
        # Причину отказа называет zapret.sh строкой «[zapret] FAIL: …» (закачку он ведёт в СВОЙ журнал, и строк fetch-bin здесь
        # нет) — без неё итог говорил только «zapret не установился» (ревью шага 6c, круг 2).
        # Обновление — тот же верб с ключом: стоящий nfqws без него zapret.sh честно оставляет как есть («уже установлен»).
        # The partial component may only need kernel support. Fetch exactly what the plan budgeted.
        _zu=""; in_list nfqws "$P_FILES" && _zu=update
        if ! sh "$ENODIA_DIR/zapret.sh" install $_zu >> "$LOG" 2>&1; then
            _zw=$(grep '^\[zapret\] FAIL: ' "$LOG" 2>/dev/null | tail -n 1 | sed 's/^\[zapret\] FAIL: //')
            log "zapret не установился"; I_WHY=${I_WHY:-${_zw:-"zapret не установился"}}; return 1
        fi
        # ОБНОВЛЕНИЕ — своими словами и БЕЗ совета «включить» (ревью ветки, круг 1): ветка zapret выходит раньше общей, и прежде
        # обновление писало «Zapret установлен. Включить — …», а про прежнюю сборку nfqws в работе молчало (её строка уходит в
        # свой журнал zapret.sh). Спрашиваем тот же факт, что и общая ветка.
        if in_list zapret "$P_UPD"; then
            bst_mark_fresh nfqws
            _ro=$(sh "$GH" bin-status nfqws 2>/dev/null | awk -F'\t' '$5 == "old" { print $1 }')
            if [ -n "$_ro" ]; then log "Zapret обновлён. Сейчас работает прежняя сборка (nfqws) — новая заработает после перезапуска компонента: кнопка «Перезапустить» в его строке, а где её нет — перезагрузка роутера."
            else log "Zapret обновлён."; fi
            return 0
        fi
        # Звать включать — только если ядро умеет NFQUEUE (AX3600 на 4.4 не умеет): иначе строка предлагала бы действие, которого нет
        # (карта проекта: `nfq-ok` обязан звать КАЖДЫЙ, кто предлагает действие).
        if sh "$ENODIA_DIR/zapret.sh" nfq-ok >/dev/null 2>&1; then log "Zapret установлен. Включить — в «Соединение → Транспорт»."
        else log "Zapret установлен, но ядро роутера без NFQUEUE — включить его здесь нельзя."; fi
        return 0
    fi
    _upd_b=""
    for b in $(pkg_files "$1"); do
        # Файл из решения плана (P_FILES) и ещё нужен: общий, уже привезённый предыдущей связкой, свеж (bst_mark_fresh).
        in_list "$b" "$P_FILES" || continue
        if [ "$COMPLETE_SHARED" = 1 ]; then have_bin "$b" && continue; fi
        { [ "$b" = "$REIMAGE_BIN" ] || ! have_bin "$b" || bin_outdated "$b"; } || continue
        _sel_k=$b; in_list "$b" "$P_IMG_OK" && _sel_k="$b.sqfs"
        if have_bin "$b"; then
            # Какая стоит и какая приедет — словами апдейтера; стоящую он знает не всегда (поставлена до учёта версий).
            _bc=$(bst_field "$b" 3); _ba=$(bst_field "$b" 4)
            log "Обновляю $b: ${_bc:-прежняя сборка} → ${_ba:-свежая сборка}…"; _upd_b="$_upd_b $b"
        elif in_list "$_sel_k" "$_stg"; then
            log "Ставлю $b из файла, загруженного с компьютера…"   # «Скачиваю» было бы неправдой: сети этот шаг не касается
        elif [ "$PF_ON" = 1 ] && in_list "$b" "$PF_LIST"; then
            log "Ставлю $b (скачан заранее)…"
        else
            log "Скачиваю $b…"
        fi
        # КУДА качать решает bin_dest (store-lib.sh), а не этот цикл: с включённым накопителем
        # тяжёлое едет сразу туда, минуя 20-МБ флеш (иначе «поставить три транспорта» упиралось бы
        # в место ровно так же, как до накопителя). bin_prune следом убирает копию с другой
        # стороны — bin_path предпочитает накопитель, и забытый там старый файл выдавал бы себя
        # за свежескачанный. Порог обрыва и арку выбирает сам gh-update (bin-manifest.txt).
        _dst=$(bin_dest "$b")
        mkdir -p "${_dst%/*}" 2>/dev/null
        # ПРИЧИНУ отказа называет fetch-bin (его последняя строка FAIL: код GitHub, обрыв, целостность); её и поднимаем в итог —
        # строки прогресса идут раз в 2 с, и на медленном канале хвост журнала вытеснил бы её вовсе (ревью шага 6c, круг 1).
        _di_form=upx; _di_k=$b; _di_d=$_dst
        if in_list "$b" "$P_IMG_OK"; then _di_form=image; _di_k="$b.sqfs"; _di_d="$_dst.sqfs"; fi
        if in_list "$b" "$P_INPLACE" || [ "$_di_form" = image ] || img_present "$b"; then
            inpl_swap "$b" "$_di_d" "$_di_form" || return 1
        else
            _xa_held=0
            if [ "$b" = xray ] && [ "$INPL_MINE" != 1 ]; then
                if ! pkg_xray_admit_take; then
                    log "движок Xray сейчас занят проверкой — $b не обновил, повторите позже"
                    I_WHY=${I_WHY:-"движок Xray сейчас занят — повторите позже"}; return 1
                fi
                _xa_held=1
            fi
            if ! pkg_fetch_bin "$_di_k" "$_di_d"; then
                [ "$_xa_held" != 1 ] || pkg_xray_admit_drop
                _fw=$(grep '^\[fetch-bin\] FAIL: ' "$LOG" 2>/dev/null | tail -n 1 | sed 's/^\[fetch-bin\] FAIL: //')
                log "не скачал $b"; I_WHY=${I_WHY:-${_fw:-"не скачал $b"}}; return 1
            fi
            bin_prune "$b" upx || { I_WHY="не удалось проверить установленный $b"; return 1; }
            [ "$_xa_held" != 1 ] || pkg_xray_admit_drop
        fi
        # Record the plan's actual refusal after publication, so it is
        # bound to the new UPX file. This was not an update swap refusal.
        if [ "$_di_form" = upx ] && img_capable "$b"; then
            _di_reason=
            if in_list "$b" "$P_IMG_SKIPPED"; then _di_reason=$P_IMG_FALLBACK
            elif [ -n "$_p_img_errors" ]; then
                _di_reason=$(printf '%s\n' "$_p_img_errors" | awk -v b="$b" '$1==b {print substr($0,length(b)+2); exit}')
            fi
            [ -z "$_di_reason" ] || iug_note "$b" left "осталась UPX: $_di_reason" >/dev/null
        fi
        [ "$_di_form" != image ] || log "  $b установлен в форме образа (squashfs-xz)"
        bst_mark_fresh "$b"
        [ "$_dst" = "$ENODIA_BIN/$b" ] || log "  $b лёг на внешний накопитель"
    done
    # ЗАМЕНА ФАЙЛА ДЕМОН НЕ ПЕРЕЗАПУСКАЕТ — и движок не будет: он ставит, а не активирует. Перезапуск несущей роняет туннель,
    # прокси шифрованного DNS встаёт ~28 с (сеть всё это время без имён) — решать такое за человека нельзя. Но СКАЗАТЬ обязаны:
    # иначе «обновил, а ничего не изменилось». Спрашиваем по факту (живой процесс исполняет заменённый файл), а не гадаем.
    [ "$COMPLETE_SHARED" = 0 ] && [ -z "$REIMAGE_BIN" ] || return 0
    if [ -n "$_upd_b" ] && [ -f "$GH" ]; then
        _ro=$(sh "$GH" bin-status $_upd_b 2>/dev/null | awk -F'\t' '$5 == "old" { printf "%s%s", s, $1; s=", " }')
        [ -n "$_ro" ] && log "Сейчас работает прежняя сборка ($_ro) — новая заработает после перезапуска компонента: кнопка «Перезапустить» в его строке, а где её нет — перезагрузка роутера."
    fi
    # «Установлен ≠ активен» — про это надо СКАЗАТЬ, иначе «поставил и ничего не изменилось». Обновлению — не надо: оно не меняет,
    # включён ли компонент, и совет «включить — там-то» уводил бы человека включать уже включённое.
    in_list "$1" "$P_UPD" && return 0
    case "$1" in
        # Куда идти включать — адресом панели («раздел → экран»): прежнее «Транспорт VPN» было карточкой главной, которой нет.
        awg|xray|hy2|trusttunnel) log "$(pkg_label "$1") установлен. Включить — в «Соединение → Транспорт» (нужен активный конфиг)." ;;
        byedpi) log "ByeDPI установлен. Включить — в «Соединение → Транспорт»." ;;
        doh) log "Компоненты шифрованного DNS установлены. Включить — в «Сеть → Шифрованный DNS»." ;;
        quic) log "DoQ и DoH3 установлены. Выбрать — в «Сеть → Шифрованный DNS», «Протокол и резолвер»." ;;
        tls) log "Компонент HTTPS установлен. Включить — в «Панель → Доступ к панели»." ;;
        filter) log "Фильтр по категориям установлен. Действует в окнах «ограничено» — «Маршрутизация → Расписания доступа»." ;;
    esac
    return 0
}

cmd_apply() {
    : > "$LOG"; set_state RUNNING
    if [ "$COMPLETE_SHARED" = 0 ] && [ -f "$GH" ]; then
        sh "$GH" bin-purge >>"$LOG" 2>&1 || :
    fi
    # «Чья операция» — сразу, до расчёта плана (он читает бинари и стоит секунды). Третье поле («из них обновления») знает только
    # план; его уже записал CGI для ЭТОЙ ЖЕ операции (pkg_bg) — сохраняем, а не затираем: панель рисует карточку «Идёт установка»
    # именно в это окно, и прежняя запись двумя полями называла обновление «Поставить» (замер BE7000 29.09.2026).
    _pu=-
    if [ -f "$PLANF" ]; then
        IFS="$(printf '\t')" read -r _pa _pd _pc < "$PLANF" 2>/dev/null
        [ "$_pa" = "${1:--}" ] && [ "$_pd" = "${2:--}" ] && [ -n "$_pc" ] && _pu=$_pc
    fi
    printf '%s\t%s\t%s\n' "${1:--}" "${2:--}" "$_pu" > "$PLANF" 2>/dev/null
    plan_with_fallback "$1" "$2"
    # Третье поле плана — какие из «ставим» на деле ОБНОВЛЕНИЯ: по окончании связка «установлена» в обоих случаях, и отличить
    # «Поставить» от «Обновить» в «Последней операции» задним числом нечем. Пишем ПОСЛЕ plan_calc — он это и решает.
    printf '%s\t%s\t%s\n' "${1:--}" "${2:--}" "$(printf '%s' "${P_UPD:--}" | tr ' ' ',')" > "$PLANF" 2>/dev/null
    log "План: ставим [${P_INS:-—}], снимаем [${P_DEL:-—}]${P_UPD:+, из них обновляем [$P_UPD]}"
    if [ -n "$P_ERR" ]; then set_state FAIL; log "Отказ:$P_ERR"; return 1; fi
    if [ "$COMPLETE_SHARED" = 1 ] && [ -n "$PF_BOUND" ]; then
        set_state FAIL; log "Не хватает рабочего места для загрузки ($PF_BOUND)."; return 1
    fi
    if [ -n "$P_BLOCK" ]; then
        set_state FAIL
        printf '%s\n' "$P_BLOCK" | tr '|' '\n' | while IFS= read -r b; do [ -n "$b" ] && log "Нельзя снять $b"; done
        return 1
    fi
    log "Свободно $(mb "$P_FREE") МБ; освободим $(mb "$P_FREED"), займём $(mb "$P_NEED"), останется $(mb "$P_LEFT") МБ"
    [ "$P_NEED_ST" -gt 0 ] && log "На внешний накопитель уедет $(mb "$P_NEED_ST") МБ (свободно там $(mb "$P_SFREE") МБ) — флеш это не тронет"
    [ "$P_UNK" = 1 ] && log "ВНИМАНИЕ: размеры части файлов неизвестны (нет bin-manifest.txt) — оценка занятого НЕПОЛНАЯ."
    # ГАРД — ТОТ ЖЕ, ЧТО У ПЛАНА (по ДЕЛЬТЕ, `P_SHORT` считает plan_calc): прежний абсолютный «останется < резерва» здесь
    # отказывал и в СНЯТИИ на переполненном флеше — план панели говорил «можно», движок «не хватает места», и освободить место
    # было нечем (найдено ревью ветки fix/dot-tails, круг 2: свободно 0.9 МБ, «снять ByeDPI» — отказ).
    if [ "$P_SHORT" -gt 0 ]; then
        set_state FAIL
        log "Не хватает места: после операции осталось бы $(mb "$P_LEFT") МБ при неснижаемом резерве $(mb "$RESERVE_B") МБ. Снимите что-нибудь ещё."
        return 1
    fi
    # Пре-чек сети ДО удалений: иначе снимем рабочий компонент и не скачаем новый (тот же довод,
    # что в proto-install — там на этом уже обжигались). reachable = проба СЕТИ, не наличия файла.
    # Гард `-f`, а не `-x`: при снятом бите пре-чек молча ПРОПУСКАЛСЯ (условие ложно) — то есть
    # ровно в том случае, когда качать всё равно будем через `sh "$GH"`, мы сперва сносили
    # рабочий компонент и только потом узнавали, что сети нет.
    # ПРИЧИНУ берём у пре-чека, а не выдумываем: «GitHub недоступен» на отказе по частоте (429)
    # отправляло человека чинить интернет, которого не ломали. Пусто = старая копия gh-update,
    # которая причин ещё не печатает ⇒ прежний текст.
    # ВСЁ НУЖНОЕ УЖЕ ЗАГРУЖЕНО С КОМПЬЮТЕРА (gh-update.sh bin-stage) — GitHub не нужен вовсе, и пре-чек сети отказал бы ровно тому,
    # кто загрузил файлы, потому что GitHub у него закрыт (решение пользователя 30.09.2026). Пустой список качаемого — то же самое.
    # Перечень — В ОДНУ СТРОКУ через пробел: in_list ищет « имя »; построчный вывод находил имя, только когда файл один (ревью с.88).
    _stg=""; [ -f "$GH" ] && _stg=$(sh "$GH" bin-staged 2>/dev/null | tr '\n' ' ')
    _cov=1; for b in $P_FILES; do
        _cb=$b; if in_list "$b" "$P_IMG_TRY"; then _cb="$b.sqfs"; fi
        in_list "$_cb" "$_stg" || in_list "$b" "$_stg" || _cov=0
    done
    _net_ok=0
    if [ -n "$P_INS" ] && [ -f "$GH" ] && [ "$_cov" = 1 ]; then
        # P_FILES начинается пробелом (разделитель plan_calc) — «есть что качать» судим по НЕпробельному символу, иначе строка писалась бы
        # и при пустом плане закачки (ревью с.88, круг 2).
        case "$P_FILES" in *[!\ ]*) log "Нужные файлы загружены с компьютера — GitHub не спрашиваю." ;; esac
    elif [ -n "$P_INS" ] && [ -f "$GH" ]; then
        _why=$(sh "$GH" reachable 2>/dev/null)
        if [ "$?" != 0 ]; then
            [ -n "$_why" ] || _why="GitHub недоступен — проверьте интернет"
            set_state FAIL; log "$_why. НИЧЕГО не тронул."; return 1
        fi
        _net_ok=1
    fi
    # ЗАКАЧКА ЗАРАНЕЕ — ДО ПЕРВОЙ ПЕРЕМЕНЫ (решение пользователя 01.10.2026). Прежде снятия шли ПЕРВЫМИ, а пре-чек выше спрашивает
    # только СЕТЬ: «на GitHub другая сборка» (нет тега, чужой .gh-repo, дев-код без опубликованного тега) — отказ детерминированный, и
    # план «снять Xray, поставить Hysteria2» оставлял без обоих; так же — связка из двух файлов (amneziawg-go + awg), где второй не
    # скачался. Теперь всё, что план качает, сперва ложится в ОЗУ (gh-update.sh bin-prefetch — та же сверка с подписанным манифестом),
    # и только потом снятия и установка из скачанного (она сверяет копию ещё раз). Загруженное с компьютера не качаем — оно уже в ОЗУ.
    # Цена — ОЗУ на время операции (xray — 8 МБ); не хватает — прежний порядок, и журнал говорит это словами. Скачанное, но не взятое
    # (отказ, упавшая связка, обрыв) из ОЗУ убирает ловушка выхода — при любом исходе, одна на все дороги.
    PF_ON=0; P_IMG_OK=""; _p_img_try_orig=$P_IMG_TRY; _p_stg_fail=""; _p_img_errors=""
    # Хвост операции, убитой без ловушек (SIGKILL, OOM), — вон ДО решения: иначе при нехватке ОЗУ (прежний порядок) установка молча
    # взяла бы его, а журнал писал бы «Скачиваю» (ревью порции «закачка заранее», находка 7).
    [ -f "$GH" ] && sh "$GH" bin-unprefetch >/dev/null 2>&1
    # Probe any PC-staged .sqfs images before touching live files (D3).
    # On probe failure, consume a staged UPX locally if present instead of hitting GitHub.
    for b in $_p_img_try_orig; do
        if in_list "$b.sqfs" "$_stg"; then
            IMG_WHY=
            _st_p=$(sh "$GH" bin-stage-path "$b.sqfs" 2>/dev/null)
            if [ -n "$_st_p" ] && [ -f "$_st_p" ] && img_probe "$b" "$_st_p"; then
                P_IMG_OK="$P_IMG_OK $b"
                log "$b: проба загруженного образа squashfs-xz пройдена — ставлю образ"
            else
                [ -z "$_st_p" ] || rm -f "$_st_p" "$_st_p.sha" 2>/dev/null
                _p_stg_fail="$_p_stg_fail $b"
                _p_img_errors="$_p_img_errors
$b проба образа не прошла (${IMG_WHY:-не найден})"
                if in_list "$b" "$_stg"; then
                    log "$b: загруженный образ не подошёл (${IMG_WHY:-не найден}) — ставлю загруженный UPX"
                else
                    log "$b: загруженный образ не подошёл (${IMG_WHY:-не найден}) — перехожу на UPX"
                    if [ "$_net_ok" != 1 ]; then
                        _why=$(sh "$GH" reachable 2>/dev/null)
                        if [ "$?" != 0 ]; then
                            [ -n "$_why" ] || _why="GitHub недоступен — проверьте интернет"
                            set_state FAIL; log "$_why. НИЧЕГО не тронул."; return 1
                        fi
                        _net_ok=1
                    fi
                fi
            fi
        fi
    done
    if [ -n "$_p_stg_fail" ]; then
        # Keep not-yet-probed downloads in the plan. A rejected staged image
        # can turn an all-local plan into the first workspace allocation.
        _saved_ok=$P_IMG_OK
        for b in $_p_img_try_orig; do in_list "$b" "$_p_stg_fail" || P_IMG_OK="$P_IMG_OK $b"; done
        plan_calc "$1" "$2" fixed
        pkg_workspace_plan
        P_IMG_OK=$_saved_ok
        [ "$P_OK" = 1 ] || { set_state FAIL; log "Не хватает места для UPX. НИЧЕГО не тронул."; return 1; }
    fi
    if [ -n "$P_INS" ] && [ -f "$GH" ] && [ -n "$PF_LIST" ]; then
        _pfn=$PF_BYTES
        _pfr=$(ram_room_b)
        if [ -n "$PF_BOUND" ] || { [ -z "${UPDATE_WS_OWNER:-}" ] && [ "$_pfr" -lt $((_pfn + PF_MARGIN_B)) ]; }; then
            log "Заранее не скачать: в ОЗУ свободно $(mb "$_pfr") МБ, нужно $(mb "$_pfn") МБ и запас — качаю по ходу установки, как прежде."
        else
            if [ -n "${UPDATE_WS_OWNER:-}" ] && ! update_ws_open; then
                set_state FAIL; log "Не удалось создать рабочий каталог. НИЧЕГО не тронул."; return 1
            fi
            PF_ON=1
            for b in $PF_LIST; do
                if in_list "$b" "$_p_img_try_orig" && ! in_list "$b" "$_p_stg_fail"; then
                    log "Скачиваю заранее образ: $b.sqfs…"
                    _pf_img=$(sh "$GH" bin-pf-path "$b.sqfs" 2>/dev/null)
                    if sh "$GH" bin-prefetch "$b.sqfs" >> "$LOG" 2>&1; then
                        IMG_WHY=
                        if [ -n "$_pf_img" ] && [ -f "$_pf_img" ] && img_probe "$b" "$_pf_img"; then
                            P_IMG_OK="$P_IMG_OK $b"
                            log "$b: проба образа squashfs-xz пройдена — ставлю образ"
                            continue
                        fi
                        log "$b: образ не подошёл (${IMG_WHY:-не найден}) — ставлю UPX"
                        _p_img_errors="$_p_img_errors
$b проба образа не прошла (${IMG_WHY:-не найден})"
                        [ -z "$_pf_img" ] || rm -f "$_pf_img" 2>/dev/null
                    else
                        _fw=$(grep '^\[fetch-bin\] FAIL: ' "$LOG" 2>/dev/null | tail -n 1 | sed 's/^\[fetch-bin\] FAIL: //')
                        log "$b: образ не скачался (${_fw:-ошибка}) — ставлю UPX"
                        _p_img_errors="$_p_img_errors
$b не удалось скачать образ (${_fw:-ошибка})"
                        [ -z "$_pf_img" ] || rm -f "$_pf_img" 2>/dev/null
                    fi
                    if in_list "$b" "$_stg"; then log "$b: беру загруженный с компьютера UPX"; continue; fi
                fi
                log "Скачиваю заранее: $b…"
                if ! sh "$GH" bin-prefetch "$b" >> "$LOG" 2>&1; then
                    _fw=$(grep '^\[fetch-bin\] FAIL: ' "$LOG" 2>/dev/null | tail -n 1 | sed 's/^\[fetch-bin\] FAIL: //')
                    set_state FAIL; log "Не скачал $b: ${_fw:-причина в журнале операции}. НИЧЕГО не тронул."; return 1
                fi
            done
            log "Всё нужное скачано — меняю набор."
        fi
    fi
    # Log image refusal for image-capable binaries that did not attempt/pass image probe.
    for b in $P_FILES; do
        if img_capable "$b" && ! in_list "$b" "$P_IMG_OK" && ! in_list "$b" "$_p_stg_fail" &&
            ! { [ "$PF_ON" = 1 ] && in_list "$b" "$_p_img_try_orig"; }; then
            if [ -n "$P_IMG_FALLBACK" ]; then log "$b: образ пропущен ($P_IMG_FALLBACK) — ставлю UPX"
            elif ! pkg_want_img "$b" "$_stg"; then log "$b: образ недоступен (${PKG_IMG_WHY:-не поддерживается}) — ставлю UPX"
            else log "$b: нет рабочего места в ОЗУ для пробы образа — ставлю UPX"; fi
        fi
    done
    # Recompute flash/in-place admission for the SELECTED forms (P_IMG_OK vs UPX fallback) BEFORE any removal (M2).
    if [ -n "$_p_img_try_orig" ]; then
        plan_calc "$1" "$2" fixed
        if [ -n "$P_ERR" ] || [ "$P_SHORT" -gt 0 ] || [ "$P_OK" != 1 ]; then
            set_state FAIL; log "Не хватает места для выбранной формы:${P_ERR:- осталось бы $(mb "$P_LEFT") МБ при резерве $(mb "$RESERVE_B") МБ}. НИЧЕГО не тронул."; return 1
        fi
        pkg_rescue_max
        if [ "$PF_RESCUE" -gt 0 ] && command -v update_ws_room >/dev/null 2>&1 && command -v daemon_ram_room >/dev/null 2>&1; then
            _pfr_ok=1
            if [ "${UPDATE_WS_KIND:-}" = RAM ] && [ -n "${UPDATE_WS_DIR:-}" ]; then update_ws_grow "$(update_ws_round "$PF_RESCUE")" || _pfr_ok=0
            else update_ws_room "$UPDATE_WS_RAM" RAM "$(update_ws_round "$PF_RESCUE")" "${UPDATE_WS_RAM_BASE:-0}" || _pfr_ok=0; fi
            [ "$_pfr_ok" = 1 ] || { set_state FAIL; log "Не хватает памяти для резервной копии при замене на месте (${UPDATE_WS_BOUND:-ram}). НИЧЕГО не тронул."; return 1; }
        fi
    fi
    # IN PLACE NEEDS THE SELECTED CANDIDATE IN RAM: verify the selected manifest key (image or UPX) is staged or prefetched.
    for b in $P_INPLACE; do
        _sel_k=$b; in_list "$b" "$P_IMG_OK" && _sel_k="$b.sqfs"
        if ! in_list "$_sel_k" "$_stg" && ! { [ "$PF_ON" = 1 ] && in_list "$b" "$PF_LIST"; }; then
            set_state FAIL
            log "Флеш тесный: $b ставится на место прежнего, а для этого новый файл должен заранее лечь в память — её не хватило. НИЧЕГО не тронул."
            return 1
        fi
    done
    I_WHY=""
    for p in $P_DEL; do
        if { [ -n "${UPDATE_WS_DIR:-}" ] && ! update_ws_valid; } || ! do_remove "$p" "$P_DEL"; then
            set_state FAIL
            log "Снятие компонентов не завершено: ${I_WHY:-причина в журнале операции}"
            return 1
        fi
    done
    [ -n "$P_DEL" ] && sync 2>/dev/null
    _rc=0; I_WHY=""
    for p in $P_INS; do do_install "$p" || _rc=1; done
    if [ "$_rc" = 0 ]; then
        set_state OK; log "Готово. Свободно $(mb "$(disk_free_b)") МБ."
    else
        # Итог — ПОСЛЕДНЕЙ строкой и С ПРИЧИНОЙ первого отказа: панель и тост показывают именно её, а «см. журнал выше» при хвосте
        # в 40 строк может ссылаться на вытесненное.
        set_state FAIL; log "Часть компонентов не установилась: ${I_WHY:-причина в журнале операции}"
    fi
    return $_rc
}

reimage_check() {
    pkg_known "$1" || { REIMAGE_WHY="недопустимый список компонентов"; return 1; }
    _ri_b=$(pkg_own "$1")
    reimage_gate "$1" "$_ri_b"
}

reimage_pre_stop() {
    reimage_gate "$REIMAGE_PKG" "$REIMAGE_BIN" || { I_WHY=$REIMAGE_WHY; return 1; }
    [ -z "$INPL_U" ] || { I_WHY="программа сейчас используется — повторите позже"; return 1; }
    [ "$(bin_file "$REIMAGE_BIN")" = "${_is_dst%.sqfs}" ] || {
        I_WHY="программа не на своём месте (перенос — отдельно)"; return 1
    }
}

cmd_reimage() {
    REIMAGE_PKG=$1
    _ri_b=$(pkg_own "$1")
    : > "$LOG"
    printf -- '-\t-\t-\t-\t%s\n' "$1" > "$PLANF"
    set_state RUNNING
    if ! switch_hold "$SWLOCK" "$RST_HOLD_WAIT" "$RST_HOLD_GAP"; then
        I_WHY="роутер сейчас сам ведёт туннель — повторите через пару минут"; return 1
    fi
    SWMINE=1; SWHELD=1
    reimage_check "$1" || { I_WHY=$REIMAGE_WHY; return 1; }
    REIMAGE_BIN=$_ri_b; P_IMG_OK=$REIMAGE_BIN
    plan_calc "$1" "" fixed
    [ "$P_OK" = 1 ] || { I_WHY=${P_ERR:-"не хватает места на флеше для образа"}; return 1; }
    pkg_staged_bytes
    if ! in_list "$REIMAGE_BIN.sqfs" "$PF_STAGED_LIST"; then
        I_WHY=$(sh "$GH" reachable 2>/dev/null) || {
            I_WHY=${I_WHY:-"GitHub недоступен — проверьте интернет"}; return 1
        }
    fi
    # Only the verified rescue copy uses RAM. The image goes to the space
    # freed by removal; staging both would exceed the 128 MiB router budget.
    pkg_rescue_max
    UPDATE_WS_RAM_BASE=$PF_STAGED; UPDATE_WS_IMG_RAM=1
    export UPDATE_WS_RAM_BASE UPDATE_WS_IMG_RAM
    if ! update_ws_parent "$(update_ws_round "$PF_RESCUE")" 0 0 || ! update_ws_open; then
        I_WHY="недостаточно ОЗУ для резервной копии (${DAEMON_RAM_WHY:-${UPDATE_WS_BOUND:-ram}})"; return 1
    fi
    INPL_PRE_CHECK=reimage_pre_stop
    do_install "$1"
}

reimage_result() {
    _rrc=$1
    case "$INPL_STATE:$(bin_form "$_ri_b")" in
        ok:image|commit_dirty:image) log "$_ri_b: переведена в образ squashfs-xz — проба пройдена${I_WHY:+ — $I_WHY}" ;;
        revert_fail:*) reimage_unavailable "$_ri_b" ;;
        # The restored UPX is a new file: without a verdict keyed to it the row loses the reason.
        *:upx) log "$_ri_b: осталась UPX: ${I_WHY:-не удалось заменить на образ}"
               iug_note "$_ri_b" left "осталась UPX: ${I_WHY:-не удалось заменить на образ}" >/dev/null ;;
        *) reimage_unavailable "$_ri_b" ;;
    esac
    if [ "$_rrc" = 0 ]; then set_state OK; else set_state FAIL; fi
    return "$_rrc"
}

reimage_unavailable() {
    log "$1: программа недоступна: ${I_WHY:-не удалось установить}${INPL_RESCUE_KEPT:+; резервная копия: $INPL_RESCUE_KEPT}"
}
reimage_clear_pending() {
    sync 2>/dev/null && rm -f "$REIMAGE_PENDING" && sync 2>/dev/null
}
reimage_matches() {   # live or staged path in the journal's destination
    [ -f "$1" ] && [ ! -L "$1" ] || return 1
    _rm_sha=$(sh "$GH" bin-hash "$1")
    [ -n "$_rm_sha" ] || return 1
    _rm_name=${1##*/}; _rm_name=${_rm_name%.dl}
    _rm_meta=$(sh "$GH" bin-meta "$_rm_name")
    [ "$_rm_sha" = "${_rm_meta#* }" ] || { [ "$_rm_name" = "$_is_b" ] && [ "$_rm_sha" = "$_rc_original" ]; }
}
reimage_recover_bin() {   # entered through inpl_swap with both admission locks held
    img_lock_take "$_is_b" 0 || return 1
    _rr_upx=$_is_dst; _rr_img=$_is_dst.sqfs
    for _rr_pipe in "$_rr_upx"*.dl.pipe; do
        [ ! -p "$_rr_pipe" ] || rm -f "$_rr_pipe" || return 1
    done
    for _rr_dl in "$_rr_upx.dl" "$_rr_img.dl"; do
        reimage_matches "$_rr_dl" || rm -f "$_rr_dl" || return 1
    done
    if [ -x "$_rr_upx" ] && reimage_matches "$_rr_upx"; then :
    elif { { reimage_matches "$_rr_img" && img_probe "$_is_b" "$_rr_img"; } ||
           { [ -f "$_rr_img.dl" ] && img_probe "$_is_b" "$_rr_img.dl" &&
               sh "$GH" bin-publish "$_is_b.sqfs" "$_rr_img"; }; } &&
        img_mount_locked "$_is_b" "$_rr_img"; then
        rm -f "$_rr_upx"; return $?
    elif [ -f "$_rr_upx.dl" ]; then
        sh "$GH" bin-publish "$_is_b" "$_rr_upx" || return 1
    elif [ -n "$_rc_rescue" ] && [ "$(sh "$GH" bin-hash "$_rc_rescue")" = "$_rc_original" ]; then
        sh "$GH" bin-publish "$_is_b" "$_rr_upx" "$_rc_rescue" || return 1
    else
        [ -z "$REIMAGE_BOOT_PARENT" ] || return 1
        _rr_size=$(sh "$GH" bin-size "$_is_b")
        _rr_volume=data; path_on_store "${_rr_upx%/*}" && _rr_volume=store
        [ "${_rr_size:-0}" -gt 0 ] && update_ws_room "${_rr_upx%/*}" "$_rr_volume" "$_rr_size" &&
            GH_FETCH_DEADLINE=$(($(uptime_s) + 20)) pkg_fetch_bin "$_is_b" "$_rr_upx" || return 1
    fi
    img_unmount "$_is_b" && rm -f "$_rr_img" || return 1
    iug_note "$_is_b" room "осталась UPX: восстановлена после сбоя"
}
cmd_reimage_recover() {
    [ -f "$REIMAGE_PENDING" ] || return 0
    { read -r _rc_pkg && read -r _rc_dst && read -r _rc_original || return 1
      read -r _rc_rescue; read -r _rc_boot; read -r _rc_id; } < "$REIMAGE_PENDING"
    pkg_known "$_rc_pkg" && [ "${#_rc_original}" = 64 ] || return 1
    _rc_bin=$(pkg_own "$_rc_pkg")
    img_capable "$_rc_bin" && [ "$_rc_dst" = "$(bin_dest "$_rc_bin")" ] || return 1
    case "$(bin_file "$_rc_bin"):$(bin_form "$_rc_bin")" in "$_rc_dst":*|"$_rc_dst.sqfs":*|*:) ;; *) return 1 ;; esac
    [ -n "$_rc_boot" ] && [ "$_rc_boot" = "$(update_ws_boot_id)" ] || _rc_rescue=
    RST_HOLD_WAIT=0 RST_HOLD_GAP=0 inpl_swap "$_rc_bin" "$_rc_dst" recover && reimage_clear_pending || return 1
    [ -z "$_rc_rescue" ] || update_ws_reap_dir "${_rc_rescue%/*}" "$_rc_id"
}

# ИДЁТ ЛИ ОПЕРАЦИЯ И КАКАЯ (заполняет _bs · _bp · _br · _bi · _bd). Держатель — ЖИВОЙ ПРОЦЕСС, а не строка в файле (разбор —
# у верба `busy` ниже). Состояние пишем в JSON как есть, поэтому берём из файла только буквы: сбойная запись не должна рвать
# ответ, по которому панель запирает кнопки.
# ДЕРЖАТЕЛЬ — ЖИВОЙ процесс ИМЕННО НАШЕГО скрипта (движок или его CLI-двойник), а не «какой-то pid жив» (разбор у
# daemon-lib.sh::pid_runs). Спрашивают ДВОЕ — `busy` (гард кнопки) и проверка протухшего лока ниже: разойдись они, `busy` пускал бы
# «Применить», а движок отказывал бы «уже выполняется» (ревью шага 6c, круг 3).
pkg_pid_ours() { pid_runs "$1" 'packages\.sh|proto-install\.sh'; }
busy_calc() {
    _bs=$(cat "$STATE" 2>/dev/null | tr -cd 'A-Z'); [ -n "$_bs" ] || _bs=IDLE
    _bp=$(cat "$LOCK/pid" 2>/dev/null | tr -cd '0-9')
    # Pid в каталоге лока МЁРТВ (OOM, `kill -9` — трапов нет, лок остался) — судим по пидфайлу фона: иначе новая операция из панели в
    # первые мгновения (до того, как движок перехватит лок) читалась бы «не идёт» (ревью шага 6c, круг 1).
    pkg_pid_ours "$_bp" || _bp=$(cat "$BGPID" 2>/dev/null | tr -cd '0-9')
    _br=false
    [ "$_bs" = RUNNING ] && pkg_pid_ours "$_bp" && _br=true
    # План — словами движка (`ins`/`del`, имена связок через пробел, «-» = ничего); чужого в строку не пускаем.
    # Третье поле (`_bu`) — какие из «ставим» обновления; у плана прежнего формата (и у записи из CGI до старта движка) его нет.
    _bi=""; _bd=""; _bu=""; _brs=""; _bri=""
    if [ -f "$PLANF" ]; then
        IFS="$(printf '\t')" read -r _bi _bd _bu _brs _bri < "$PLANF" 2>/dev/null
        _bi=$(printf '%s' "$_bi" | tr ',' ' ' | tr -cd 'a-z0-9 -'); _bd=$(printf '%s' "$_bd" | tr ',' ' ' | tr -cd 'a-z0-9 -')
        _bu=$(printf '%s' "$_bu" | tr ',' ' ' | tr -cd 'a-z0-9 -'); _brs=$(printf '%s' "$_brs" | tr ',' ' ' | tr -cd 'a-z0-9 -')
        pkg_known "$_bri" || _bri=
    fi
    return 0
}
# Журнал — ХВОСТ: у полной установки строк два десятка, а панели нужен смысл, а не простыня. `at` — отметка ЖУРНАЛА (последняя
# запись = конец операции), `now` — часы роутера: возраст панель считает по ним обоим, как у журнала событий, и часы браузера
# тут ни при чём. Журнала нет — операций не было: `at` = 0 и пустой массив. Смену набора из CLI (proto-install.sh) пишет тот же
# журнал, а план стирает — тогда `ins`/`del` пусты, и панель называет операцию общими словами.
cmd_op_json() {
    busy_calc
    _at=$(stat -c %Y "$LOG" 2>/dev/null); case "$_at" in ''|*[!0-9]*) _at=0 ;; esac
    printf '{"running":%s,"state":"%s","ins":"%s","del":"%s","upd":"%s","rst":"%s","reimage":"%s","at":%s,"now":%s,"log":[' "$_br" "$_bs" "$_bi" "$_bd" "$_bu" "$_brs" "$_bri" "$_at" "$(date +%s)"
    # Потолок строки — 600 байт: итог отказа с причиной 429 весит ~330, и при 300 обрывался посреди фразы, а под английским
    # оставался русским целиком (перевод по обрывку не ложится; ревью шага 6c, круг 3).
    [ -f "$LOG" ] && tail -n 40 "$LOG" 2>/dev/null | jlines 600
    printf ']}\n'
}

pkg_lock_take() {
    if command -v daemon_pkg_take >/dev/null 2>&1; then
        daemon_pkg_take "$1" || { echo "уже выполняется"; return 1; }
        return 0
    fi
    # Never use the legacy PID-only fallback for a migration lease.
    [ -z "$1" ] || return 1
    # Compatibility with an older or missing daemon library.
    PKG_LOCK_TOKEN=
    (
        if ! mkdir "$LOCK" 2>/dev/null; then
            # ЛОК МОЖЕТ БЫТЬ ПРОТУХШИМ, и признать это обязаны МЫ. Держатель снимает его trap'ом, но
            # `kill -9` (OOM на 176-МБ модели) трапов не знает, а `ram-lib.sh` мог принести сюда лок,
            # взятый кодом ПРОШЛОЙ эпохи под прежним именем — снять его по старому пути уже некому.
            # Судим ПО ДЕРЖАТЕЛЮ: pid внутри каталога. Пусто — это либо ОКНО между `mkdir` и записью
            # ПИДа (микросекунды), либо как раз прошлая эпоха (тогда pid внутрь не писали вовсе).
            # Различаем ОДНОЙ секундой сна, без часов: окно закрывается само, эпоха — нет. Часам тут
            # верить нельзя (RTC нет, они прыгают через ~13 мин после загрузки), поэтому не возраст.
            _pl=$(cat "$LOCK/pid" 2>/dev/null | tr -cd '0-9')
            [ -n "$_pl" ] || { sleep 1; _pl=$(cat "$LOCK/pid" 2>/dev/null | tr -cd '0-9'); }
            # Держатель — ЖИВОЙ процесс движка или этого скрипта (тот же ответ, что у packages.sh::pkg_pid_ours и `busy`).
            if pid_runs "$_pl" 'packages\.sh|proto-install\.sh'; then echo "уже выполняется"; exit 1; fi
            rm -rf "$LOCK" 2>/dev/null
            mkdir "$LOCK" 2>/dev/null || { echo "уже выполняется"; exit 1; }
        fi
        echo $$ > "$LOCK/pid" 2>/dev/null
    )
}
pkg_lock_drop() {
    if [ -n "$PKG_LOCK_TOKEN" ]; then
        daemon_admit_drop "$LOCK" "$PKG_LOCK_TOKEN"
    elif [ "$(cat "$LOCK/pid" 2>/dev/null)" = "$$" ]; then
        rm -rf "$LOCK" 2>/dev/null
    fi
}
IMG_DENY="$ENODIA_STATE/.img-probe-deny"
img_deny_hit() { [ -f "$IMG_DENY" ] && awk -F'\t' -v n="$1" -v r="$2" -v s="$3" '$1==n&&$2==r&&$3==s{f=1;exit}END{exit !f}' "$IMG_DENY" 2>/dev/null; }
img_deny_set() {
    _ids_body=; [ -f "$IMG_DENY" ] && _ids_body=$(awk -F'\t' -v n="$1" '$1!=n&&NF>=3' "$IMG_DENY" 2>/dev/null)
    if [ -n "$2" ] && [ -n "$3" ]; then _ids_body="${_ids_body:+$_ids_body
}$1	$2	$3"; fi
    if [ -n "$_ids_body" ]; then mkdir -p "$ENODIA_STATE" 2>/dev/null; update_ws_write_sync "$IMG_DENY" "$_ids_body" || :
    else rm -f "$IMG_DENY" 2>/dev/null || :; fi
}

# System-update UPX -> squashfs-xz migration (C1-C3): one path reusing bin-prefetch/staged, D3 img_probe, inpl_swap.
iug_left() { [ -n "${_iug_end:-}" ] || return 0; _iug_rem=$((_iug_end - $(uptime_s))); [ "$_iug_rem" -gt 0 ]; }
iug_store_rw() {
    ! path_on_store "${_iug_dst%/*}" || [ -z "${STORE_DIR:-}" ] ||
        { store_is_ours "$STORE_DIR" && { ! command -v store_device >/dev/null 2>&1 || store_device "$STORE_DIR" >/dev/null; }; }
}
iug_admit_dst() { _iug_kind=data; path_on_store "${_iug_dst%/*}" && _iug_kind=store; update_ws_room "${_iug_dst%/*}" "$_iug_kind" "$_iug_sz"; }
iug_note() {   # binary, verdict, human-readable outcome (also streamed to the update log)
    [ "$2" != fail ] || printf 'ВНИМАНИЕ: '
    printf '%s: %s\n' "$1" "$3"
    _iun_stamp=$(reimage_stamp "$1") || return 0
    printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$(printf '%s' "$3" | tr '\t\r\n' '   ')" "$_iun_stamp" >> "$IMG_RESULTS" 2>/dev/null || :
}
iug_left_all() {
    for _iug_b in $_iug_list; do iug_note "$_iug_b" left "осталась UPX: $1"; done
}
iug_pre_stop() {
    _iug_stop_room=0
    iug_left || { I_WHY="истекло время ожидания перевода в образ"; return 1; }
    [ "$(bin_file "$_iug_b").sqfs" = "$_iug_dst" ] || { I_WHY="программа не на своём месте (перенос — отдельно)"; return 1; }
    [ -n "$_iug_cand" ] && [ -f "$_iug_cand" ] || { I_WHY="подготовленный файл $_iug_b.sqfs пропал"; return 1; }
    update_ws_valid || { I_WHY="рабочее место недоступно (${UPDATE_WS_BOUND:-ws})"; return 1; }
    [ "$(update_ws_id "${_iug_dst%/*}")" = "$_iug_dst_id" ] || { I_WHY="каталог назначения сменился"; return 1; }
    iug_store_rw || { I_WHY="накопитель недоступен для записи"; return 1; }
    iug_admit_dst || {
        case "$UPDATE_WS_BOUND" in data_free|store_free) _iug_stop_room=1 ;; esac
        I_WHY="не хватает места на флеше (${UPDATE_WS_BOUND:-${_iug_kind}_free})"; return 1
    }
}
cmd_img_upgrade() {
    true 2>/dev/null > "$IMG_RESULTS" || :
    _iug_list=; for _iug_b in ${IMG_BINS:-}; do [ "$(bin_form "$_iug_b")" = upx ] && _iug_list="$_iug_list $_iug_b"; done
    [ -n "$_iug_list" ] || return 0
    if ! img_host_capable; then iug_left_all "образы squashfs-xz недоступны (${IMG_WHY:-нет squashfs/loop})"; return 0; fi
    if store_ro; then iug_left_all "накопитель только для чтения"; return 0; fi
    SWLOCK=${SWITCH_LOCK:-/tmp/enodia-switching.lock}; SWMINE=0; SWHELD=0; DL_HOLD_MINE=0; _iug_ws=; _iug_rel=$(uname -r 2>/dev/null); LOG=/dev/null; _iug_lock_mine=0; _iug_lock_tok=
    pkg_upgrade_exit() {
        inpl_release; [ -z "$_iug_ws" ] || [ "${UPDATE_WS_KEEP:-0}" = 1 ] || update_ws_reap_dir "$_iug_ws" "$UPDATE_WS_ID"
        [ -z "$UPDATE_WS_OWNER" ] || update_ws_clean
        [ "$_iug_lock_mine" != 1 ] || pkg_lock_drop
        pkg_sw_drop; return 0
    }
    trap pkg_upgrade_exit EXIT; trap 'exit 1' INT TERM HUP PIPE
    if [ -n "${UPDATE_WS_TOKEN:-}" ]; then update_ws_join; else update_ws_take component; fi || { iug_left_all "рабочее место занято"; return 0; }
    _iug_start=$(proc_start_id "$$") && [ -n "$_iug_start" ] || { iug_left_all "рабочее место недоступно"; return 0; }
    _iug_lock_tok="$$.$_iug_start"
    daemon_admit_write "$UPDATE_WORK_LOCK" "$UPDATE_WS_TOKEN" pkg_lock "$LOCK" 5 &&
        daemon_admit_write "$UPDATE_WORK_LOCK" "$UPDATE_WS_TOKEN" pkg_owner "$_iug_lock_tok" 5 || { iug_left_all "рабочее место недоступно"; return 0; }
    pkg_lock_take "$_iug_lock_tok" || { iug_left_all "движок компонентов занят"; return 0; }
    _iug_lock_mine=1
    _iug_base=${UPDATE_WS_RAM_BASE:-0}
    case "$_iug_base" in ''|*[!0-9]*) _iug_base=0 ;; esac
    if [ "${UPDATE_WS_KIND:-}" = RAM ] && [ -n "${UPDATE_WS_DIR:-}" ]; then
        _iug_pused=$(update_ws_used "$UPDATE_WS_DIR") || { iug_left_all "нет места в рабочем пространстве (counter)"; return 0; }
        _iug_base=$((_iug_base + _iug_pused))
    fi
    _iug_ws=$(umask 077; mktemp -d "$UPDATE_WS_RAM/enodia-pkg.XXXXXX" 2>/dev/null) || { iug_left_all "нет места в ОЗУ"; return 0; }
    LOG=$_iug_ws/op.log; log() { printf '%s\n' "$*" >> "$LOG"; }
    UPDATE_WS_DIR=$_iug_ws; UPDATE_WS_ID=$(update_ws_id "$_iug_ws") &&
        daemon_admit_write "$UPDATE_WORK_LOCK" "$UPDATE_WS_TOKEN" work "$_iug_ws" 5 &&
        daemon_admit_write "$UPDATE_WORK_LOCK" "$UPDATE_WS_TOKEN" work_id "$UPDATE_WS_ID" 5 || { iug_left_all "рабочее место недоступно"; return 0; }
    UPDATE_WS_KIND=RAM; UPDATE_WS_IMG_RAM=1; UPDATE_WS_CODE_KB=; UPDATE_WS_RAM_BASE=$_iug_base
    export UPDATE_WS_DIR UPDATE_WS_ID UPDATE_WS_KIND UPDATE_WS_IMG_RAM UPDATE_WS_CODE_KB UPDATE_WS_RAM_BASE
    _iug_now=$(uptime_s); _iug_end=; [ "$_iug_now" = 999999999 ] || _iug_end=$((_iug_now + ${IMG_UPGRADE_BUDGET:-120}))
    for _iug_b in $_iug_list; do
        : > "$LOG"
        _iug_meta=$(sh "$GH" bin-meta "$_iug_b.sqfs" 2>/dev/null); _iug_sz=${_iug_meta%% *}; _iug_sha=${_iug_meta#* }
        case "$_iug_sz" in ''|0|*[!0-9]*) iug_note "$_iug_b" left "осталась UPX: нет образа в манифесте"; continue ;; esac
        if [ "${#_iug_sha}" != 64 ]; then iug_note "$_iug_b" left "осталась UPX: нет суммы образа в манифесте"; continue; fi
        if [ -n "$_iug_rel" ] && img_deny_hit "$_iug_b" "$_iug_rel" "$_iug_sha"; then
            iug_note "$_iug_b" left "осталась UPX: проба образа уже не прошла на ядре $_iug_rel"; continue
        fi
        _iug_dst=$(bin_dest "$_iug_b").sqfs; P_INPLACE=; _iug_sz_r=$(update_ws_round "$_iug_sz")
        [ "$(bin_file "$_iug_b").sqfs" = "$_iug_dst" ] || { iug_note "$_iug_b" left "осталась UPX: программа не на своём месте (перенос — отдельно)"; continue; }
        mkdir -p "${_iug_dst%/*}" 2>/dev/null && _iug_dst_id=$(update_ws_id "${_iug_dst%/*}") || { iug_note "$_iug_b" left "осталась UPX: каталог недоступен"; continue; }
        iug_admit_dst || {
            _iug_reason=left; case "$UPDATE_WS_BOUND" in data_free|store_free) _iug_reason=room ;; esac
            iug_note "$_iug_b" "$_iug_reason" "осталась UPX: не хватает места на флеше (${UPDATE_WS_BOUND:-${_iug_kind}_free})"; continue
        }
        pkg_staged_bytes; UPDATE_WS_RAM_BASE=$((_iug_base + PF_STAGED)); export UPDATE_WS_RAM_BASE; _iug_cand=; _iug_from_stg=0
        if in_list "$_iug_b.sqfs" "$PF_STAGED_LIST"; then
            _iug_cand=$(sh "$GH" bin-stage-path "$_iug_b.sqfs" 2>/dev/null)
            [ -n "$_iug_cand" ] && [ -f "$_iug_cand" ] && _iug_from_stg=1
        fi
        _iug_ram_need=$_iug_sz_r; [ "$_iug_from_stg" != 1 ] || _iug_ram_need=0
        if ! update_ws_room "$UPDATE_WS_RAM" RAM "$_iug_ram_need" "$UPDATE_WS_RAM_BASE"; then
            iug_note "$_iug_b" left "осталась UPX: нет места в рабочем пространстве (${UPDATE_WS_BOUND:-ram})"; continue
        fi
        inpl_units "$_iug_b"
        [ -z "$INPL_HOLD" ] || { iug_note "$_iug_b" left "осталась UPX: держит $INPL_HOLD"; continue; }
        [ -z "$INPL_WAIT" ] || { iug_note "$_iug_b" left "осталась UPX: $INPL_WAIT"; continue; }
        iug_left || { iug_note "$_iug_b" left "осталась UPX: истекло время ожидания перевода в образ"; continue; }
        if [ "$_iug_from_stg" != 1 ]; then
            printf '%s\n' "перевожу $_iug_b в образ: скачиваю $(mb "$_iug_sz") МБ"
            _iug_cand=$(sh "$GH" bin-pf-path "$_iug_b.sqfs" 2>/dev/null)
            if ! GH_FETCH_DEADLINE="$_iug_end" sh "$GH" bin-prefetch "$_iug_b.sqfs" >> "$LOG" 2>&1; then
                _iug_fw=$(grep '^\[fetch-bin\] FAIL: ' "$LOG" 2>/dev/null | tail -n 1 | sed 's/^\[fetch-bin\] FAIL: //')
                rm -f "$_iug_cand" 2>/dev/null; iug_note "$_iug_b" left "осталась UPX: ${_iug_fw:-не удалось скачать образ}"; continue
            fi
        fi
        [ -n "$_iug_cand" ] && [ -f "$_iug_cand" ] || { iug_note "$_iug_b" left "осталась UPX: подготовленный файл пропал"; continue; }
        iug_left || { [ "$_iug_from_stg" = 1 ] || rm -f "$_iug_cand" 2>/dev/null; iug_note "$_iug_b" left "осталась UPX: истекло время ожидания перевода в образ"; continue; }
        if ! img_probe "$_iug_b" "$_iug_cand"; then
            _iug_csha=$(openssl dgst -sha256 -r "$_iug_cand" 2>/dev/null | awk '{print $1; exit}')
            [ "$IMG_VERDICT" != deny ] || [ -z "$_iug_rel" ] || [ "$_iug_csha" != "$_iug_sha" ] || img_deny_set "$_iug_b" "$_iug_rel" "$_iug_sha"
            rm -f "$_iug_cand" 2>/dev/null; [ "$_iug_from_stg" != 1 ] || rm -f "$_iug_cand.sha" 2>/dev/null
            iug_note "$_iug_b" left "осталась UPX: проба образа не прошла (${IMG_WHY:-ошибка})"; continue
        fi
        iug_left || { [ "$_iug_from_stg" = 1 ] || rm -f "$_iug_cand" 2>/dev/null; iug_note "$_iug_b" left "осталась UPX: истекло время ожидания перевода в образ"; continue; }
        _iug_hw=$RST_HOLD_WAIT; [ -z "$_iug_end" ] || [ "$_iug_rem" -ge "$RST_HOLD_WAIT" ] || RST_HOLD_WAIT=$_iug_rem
        INPL_LOCAL_ONLY=1; INPL_PRE_CHECK=iug_pre_stop; _iug_stop_room=0
        inpl_swap "$_iug_b" "$_iug_dst" image; _iug_rc=$?
        RST_HOLD_WAIT=$_iug_hw; INPL_LOCAL_ONLY=0; INPL_PRE_CHECK=; pkg_sw_drop; rm -f "$_iug_ws/prefetch/$_iug_b.sqfs" 2>/dev/null
        if [ "$_iug_rc" = 0 ]; then
            img_deny_set "$_iug_b"; iug_note "$_iug_b" image "переведена в образ squashfs-xz"
        else
            case "$INPL_STATE" in
                commit_dirty) img_deny_set "$_iug_b"; iug_note "$_iug_b" image "образ работает, не убран старый файл" ;;
                revert_fail|revert_rst_fail)
                    iug_note "$_iug_b" fail "${I_WHY:-сбой восстановления}${INPL_RST_FAIL:+; не удалось перезапустить: $INPL_RST_FAIL}${INPL_RESCUE_KEPT:+; резервная копия: $INPL_RESCUE_KEPT}"
                    break ;;
                *) _iug_reason=left; [ "$_iug_stop_room" != 1 ] || _iug_reason=room
                   iug_note "$_iug_b" "$_iug_reason" "осталась UPX: ${I_WHY:-не удалось заменить на образ}" ;;
            esac
        fi
    done
    return 0
}

# Wait only for this update's workspace. The component lock is never queued.
if [ "$1" = complete-shared ]; then
    COMPLETE_SHARED=1
    BST_DONE=1
    _pcs_left=30
    while [ -n "$3" ] && [ "$(cat "$UPDATE_WORK_LOCK/tok" 2>/dev/null)" = "$3" ] && update_work_alive code; do
        if [ "$_pcs_left" = 0 ]; then
            logger -t enodia-components "Не удалось дополнить компоненты после обновления: рабочее место занято"
            exit 1
        fi
        sleep 1
        _pcs_left=$((_pcs_left - 1))
    done
    busy_calc
    [ "$_br" != true ] || exit 0
    # A complete installation should never contend for the component lock.
    [ -n "$(pkg_shared_candidates)" ] || exit 0
fi

case "$1" in
    list-json) cmd_list_json ;;
    plan)      cmd_plan "$2" "$3" ;;
    # МАШИННЫЙ вердикт для sh-вызывающих (proto-install.sh, установщик с ПК): код 0 = «влезет,
    # сносить ради места ничего не надо». JSON на busybox не парсят, а вторая копия арифметики
    # ровно там и разъезжается («в панели влезало, а на роутере нет»). Неизвестные размеры =
    # ОТКАЗ: лучше отработать по-старому (снести лишнее), чем соврать «места хватит».
    # Обновлений plan-ok НЕ считает (срез пуст ⇒ устаревших нет): его машинные вызыватели (proto-install.sh) ставят только
    # недостающее, и новые сборки устаревших файлов, которых они качать не будут, у границы резерва давали лишний purge-alt
    # установленных альтов (ревью ветки, круг 1).
    plan-ok)   BST_DONE=1; BST=""; plan_with_fallback "$2" "$3"; [ "$P_OK" = 1 ] && [ "$P_UNK" = 0 ] && exit 0; exit 1 ;;
    img-upgrade) cmd_img_upgrade ;;
    reimage-check) reimage_check "$2" || { printf '%s\n' "$REIMAGE_WHY"; exit 1; } ;;
    # Лок — mkdir (атомарно, без TOCTOU): два клика в панели на 20-МБ флеше = «No space».
    # Тот же лок, что у proto-install.sh: смена набора и правка компонентов — одна очередь.
    # ВТОРОЙ лок — switching: между `do_remove` (гасим демоны снимаемой связки) и концом закачек
    # лежат МИНУТЫ, и тик сторожа в это окно волен уводить транспорт/переподнимать несущую поверх
    # идущей установки. proto-install.sh это уже держит (батч 10), а панельный путь — единственный
    # экран установки — ходит СЮДА. Идиома общая: чужой лок не трогаем, свой снимаем trap'ом.
    img-move|img-keep|img-convert)
               _im_b=$2; _im_dst=$4; _im_form=image
               img_capable "$_im_b" || exit 2
               pkg_lock_take || exit 1
               SWLOCK=${SWITCH_LOCK:-/tmp/enodia-switching.lock}; SWMINE=0; SWHELD=0; DL_HOLD_MINE=0
               if [ "${ENODIA_IMG_MOVE_SWHELD:-0}" = 1 ]; then SWHELD=1; SWMINE=1; fi
               log() { printf '%s\n' "  $*"; }
               pkg_move_exit() {
                   inpl_release
                   [ -z "$UPDATE_WS_OWNER" ] || update_ws_clean
                   pkg_lock_drop
                   [ "${ENODIA_IMG_MOVE_SWHELD:-0}" = 1 ] || pkg_sw_drop
                   return 0
               }
               trap pkg_move_exit EXIT; trap 'exit 1' INT TERM HUP PIPE
               case "$1" in
                   img-convert)
                       _im_dst=$(bin_dest "$_im_b"); mkdir -p "${_im_dst%/*}" || exit 1
                       _im_sz=$(sh "$GH" bin-size "$_im_b") || exit 1
                       [ "$_im_sz" -gt 0 ] || exit 1
                       if [ -z "$UPDATE_WS_TOKEN" ]; then update_ws_take component || exit 1; fi
                       if [ -n "$3" ]; then
                           UPDATE_WS_RAM_BASE=$(update_ws_round "$_im_sz")
                       else
                           if [ -z "$UPDATE_WS_DIR" ]; then
                               update_ws_parent "$_im_sz" "$_im_sz" "$_im_sz" && update_ws_open || exit 1
                           fi
                           sh "$GH" bin-prefetch "$_im_b" || exit 1
                       fi
                       _im_kind=data; path_on_store "${_im_dst%/*}" && _im_kind=store
                       if ! update_ws_room "${_im_dst%/*}" "$_im_kind" "$_im_sz"; then
                           [ "$(bin_file "$_im_b")" = "$_im_dst.sqfs" ] || exit 1
                           P_INPLACE=$_im_b
                       fi ;;
                   img-move) [ -f "$3" ] && [ -f "$4.new" ] || exit 2
                             INPL_MOVE_SRC=$3; INPL_MOVE_NEW=$4.new ;;
                   img-keep) [ -f "$4" ] || exit 2; INPL_KEEP=1; [ -z "$3" ] || INPL_MOVE_SRC=$3 ;;
               esac
               case "$_im_dst" in */"$_im_b") _im_form=upx ;; */"$_im_b.sqfs") ;; *) exit 2 ;; esac
               inpl_swap "$_im_b" "$_im_dst" "$_im_form"; exit $? ;;
    apply|install|remove|restart|reimage|reimage-recover|complete-shared)
               if [ "$1" = reimage-recover ] && [ ! -f "$REIMAGE_PENDING" ]; then exit 0; fi
               if [ "$COMPLETE_SHARED" = 0 ]; then
                   if store_ro; then echo "Накопитель доступен только для чтения" >&2; exit 1; fi
               fi
               pkg_lock_take || exit 1
               trap pkg_lock_drop EXIT
               trap 'exit 1' INT TERM HUP PIPE
               # A SYSTEM UPDATE replaces this very file, gh-update.sh and bin-manifest.txt under a running operation (fetch-bin would
               # check against another manifest), and both peak on the 20-MB /data at once (review of bins-2026-10, round 3: the visible
               # «Обновление» door made it one click away). For shared completion the workspace lease below guards the update; the
               # panel wrapper can still be writing its final receipt after the workspace has been released.
               if [ "$COMPLETE_SHARED" = 1 ]; then
                   if command -v pkg_install_alive >/dev/null 2>&1 && pkg_install_alive; then exit 0; fi
                   # The code may have changed again before this job took the lock.
                   [ -n "$2" ] && grep -Fqx "CODE=$2" "$ENODIA_DIR/VERSION" || exit 0
                   _pcs_ins=$(pkg_shared_candidates)
                   [ -n "$_pcs_ins" ] || exit 0
                   if store_ro; then
                       logger -t enodia-components "Не удалось дополнить компоненты после обновления: накопитель только для чтения"
                       exit 1
                   fi
               else
                   if { command -v pkg_install_alive >/dev/null 2>&1 && pkg_install_alive; } || { [ -f "$GH" ] && sh "$GH" upd-busy >/dev/null 2>&1; }; then
                       : > "$LOG"; set_state FAIL; log "Идёт обновление системы — компоненты не трогал; дождитесь его конца и повторите"
                       exit 1
                   fi
               fi
               if command -v update_ws_take >/dev/null 2>&1 && command -v daemon_admit_try >/dev/null 2>&1; then
                   if ! update_ws_take component || store_mode_alive || { [ "$COMPLETE_SHARED" = 1 ] && uninstall_alive; }; then
                       [ -z "${UPDATE_WS_OWNER:-}" ] || update_ws_clean
                       if [ "$COMPLETE_SHARED" = 1 ]; then
                           logger -t enodia-components "Не удалось дополнить компоненты после обновления: рабочее место занято"
                           exit 1
                       fi
                       : > "$LOG"; set_state FAIL; log "Рабочее место занято — компоненты не трогал"
                       exit 1
                   fi
               fi
               SWLOCK=/tmp/enodia-switching.lock; SWMINE=0; SWHELD=0; DL_HOLD_MINE=0
               # Уборка — ОДНА, на выходе, при ЛЮБОМ исходе: скачанное заранее из ОЗУ (иначе мегабайты лежали бы в /tmp до ребута) —
               # ДО снятия лока, иначе следующая операция успела бы начать свою закачку в тот же каталог. СИГНАЛ — это ВЫХОД (ревью
               # порции «закачка заранее», находка 5): ловушка INT/TERM/HUP/PIPE без `exit` убирала лок и ОЗУ, а шелл шёл ДАЛЬШЕ — к
               # снятиям без лока (HUP при обрыве SSH у CLI-запуска). EXIT-ловушка busybox на сигнале сама не срабатывает — отсюда
               # `exit 1` в сигнальной: он и зовёт уборку.
               pkg_exit() {
                   inpl_release
                   if [ -n "${UPDATE_WS_OWNER:-}" ]; then update_ws_clean
                   else [ -f "$GH" ] && sh "$GH" bin-unprefetch >/dev/null 2>&1; fi
                   pkg_lock_drop; pkg_sw_drop
                   return 0
               }
               trap pkg_exit EXIT
               trap 'exit 1' INT TERM HUP PIPE
                if [ "$1" = reimage-recover ]; then
                    # A heal caller can only finish from local bytes.
                    [ -z "$2" ] || [ "$2" = "$PPID" ] || exit 1
                    REIMAGE_BOOT_PARENT=$2
                    LOG=/dev/stdout
                    cmd_reimage_recover; exit $?
               fi
               # Verbs that remove files or restart processes take the waited lock themselves.
               case "$1:${3:--}" in
                   restart:*|reimage:*|remove:*|apply:[!-]*|complete-shared:*) ;;
                   *) [ -e "$SWLOCK" ] || { ( set -C; printf '%s\n' "$$" > "$SWLOCK" ) 2>/dev/null && { SWMINE=1; ENODIA_SWITCH_HOLDER=$$; export ENODIA_SWITCH_HOLDER; }; } ;;
               esac
               # Removal is now allowed when the selected transport is idle.
               # Keep the switching lock through admission, removal and install.
               if [ "$1" = remove ] || { [ "$1" = apply ] && [ -n "$3" ] && [ "$3" != - ]; }; then
                   if [ "$SWMINE" != 1 ] && ! switch_hold "$SWLOCK" "$RST_HOLD_WAIT" "$RST_HOLD_GAP"; then
                       set_state FAIL; log "роутер сейчас сам ведёт туннель — повторите через пару минут"; exit 1
                   fi
                   SWMINE=1; SWHELD=1
               fi
               case "$1" in
                   apply)   cmd_apply "$2" "$3" ;;
                   complete-shared) cmd_apply "$_pcs_ins" "" ;;
                   install) cmd_apply "$2" "" ;;
                   remove)  cmd_apply "" "$2" ;;
                   restart) cmd_restart "$2" "$3" ;;
                   reimage) pkg_known "$2" || exit 2
                            cmd_reimage "$2"; reimage_result "$?" ;;
               esac ;;
    state)     cat "$STATE" 2>/dev/null || echo IDLE ;;
    # ЕДИНСТВЕННЫЙ ОТВЕТ «идёт ли установка ПРЯМО СЕЙЧАС». До 03.09.2026 на него отвечали ТРОЕ и
    # по-разному: web-ui.sh — по pid-файлу фонового запуска, гард панели — по .state плюс pid
    # внутри лока, а `data` отдавал сырой .state. Разъезд стоил бага: карточка предлагала кнопку
    # «Установить», а гард на неё отказывал. Держатель — ЖИВОЙ ПРОЦЕСС, а не строка в файле:
    # RUNNING без держателя (ребут посреди операции, `kill -9` от OOM) — осиротевший статус, и
    # «идёт» он не значит, иначе панель залипает в «устанавливаю…» навсегда.
    # Код возврата: 0 = идёт, 1 = нет. JSON — для панели (ей нужен и сам статус).
    busy)      busy_calc
               # `busy <связка>` — ещё и `mine`: ставит ли текущая (или последняя) операция ЭТУ связку. Ответ один на всех
               # читателей (секция doh, карточка HTTPS): своя копия разбора плана у каждого разъехалась бы (ревью 5a, круг 3).
               _bm=false
               [ -n "$2" ] && case " $_bi " in *" $2 "*) _bm=true ;; esac
               printf '{"running":%s,"state":"%s","pid":%s,"ins":"%s","del":"%s","upd":"%s","rst":"%s","mine":%s}\n' "$_br" "$_bs" "${_bp:-0}" "$_bi" "$_bd" "$_bu" "$_brs" "$_bm"
               [ "$_br" = true ] && exit 0
               exit 1 ;;
    # ПОСЛЕДНЯЯ ОПЕРАЦИЯ — экрану «Компоненты»: что делали, чем кончилось, когда и журнал словами движка. Тост с отказом
    # исчезает, а причина («GitHub ограничил…», «не скачал xray») остаётся только здесь. Отдельный верб, а не поля в `busy`:
    # `busy` зовут гард кнопки и опрос раз в две секунды, и журнал им не нужен.
    op-json)   cmd_op_json ;;
    # ТОЧЕЧНЫЙ и ДЕШЁВЫЙ ответ «стоит ли связка» (absent|partial|installed) — для тех, кому нужен
    # один пакет, а не весь срез. `list-json` для этого не годится: он на КАЖДУЮ связку зовёт
    # `gh-update.sh bin-ver` и сверку сборок. Здесь — только файловая система. Владелец состояния остаётся один (pkg_state), копий не заводим.
    pkg-state) pkg_known "$2" || { echo "неизвестный компонент: $2" >&2; exit 2; }
               pkg_state "$2" ;;
    *) echo "usage: $0 list-json | plan <ставим> <снимаем> | plan-ok <ставим> <снимаем> | apply <ставим> <снимаем> | install <список> | remove <список> | restart <список|-> [владельцы] | state | busy [компонент] | op-json | pkg-state <компонент>"; echo "       списки через запятую, «-» = пусто; компоненты: $PKGS"; exit 2 ;;
esac
