#!/bin/sh
# store-lib.sh — ЕДИНСТВЕННЫЙ ответ на вопрос «где лежит бинарь».

# Reclaim process-owned workspaces. The caller supplies an exact prefix
# in the router's RAM filesystem; links never count as workspaces.
store_pid_live() {
    case "$1" in ''|0*|*[!0-9]*) return 1 ;; esac
    [ -d "/proc/$1" ]
}
store_tmp_pid_sweep() (
    for _stp_dir in "$1".[0-9]*; do
        _stp_pid=${_stp_dir##*.}
        case "$_stp_pid" in ''|0*|*[!0-9]*) continue ;; esac
        [ -d "$_stp_dir" ] && [ ! -L "$_stp_dir" ] && ! store_pid_live "$_stp_pid" || continue
        rm -rf "$_stp_dir"
    done
    return 0
)

# Caller owns the namespace and verifies that the worker is gone before removing it.
store_tmp_dir_expired() {
    [ -d "$1" ] && [ ! -L "$1" ] || return 1
    _stde_mtime=$(date -r "$1" +%s 2>/dev/null)
    case "$_stde_mtime" in ''|0|*[!0-9]*) return 1 ;; esac
    [ "$(age_since "$_stde_mtime")" -gt "$2" ]
}
#
# ЗАЧЕМ. На BE7000 /data = 20.6 МБ, и львиную долю занимают ДВА файла: xray 7.56 МБ и
# hysteria 4.55 МБ. Внешний накопитель снимает потолок «все протоколы разом». Но проект
# рассчитан на СТОКОВЫЙ роутер без доп-оборудования — у большинства пользователей флешки нет
# и не будет, — поэтому внешнее хранилище остаётся ОПЦИЕЙ, а вся его опциональность собрана
# ЗДЕСЬ, вместо россыпи проверок `[ -d /mnt/… ]` по транспортам, установщику и панели.
#
# ГЛАВНОЕ РЕШЕНИЕ: bin_path судит по ФАКТУ, а не по намерению. Нигде не записано «xray живёт
# на USB» — истина в том, где лежит исполняемый файл. Отсюда три свойства, за которые не
# пришлось платить ни одной новой веткой:
#   * РОУТЕР БЕЗ USB (основной сценарий) — маркера нет, BIN_DIR остаётся $ENODIA_BIN (каталог
#     бинарей на флеше). Ничего не «включается по умолчанию».
#   * ФЛЕШКУ ВЫДЕРНУЛИ — путь на ней перестаёт быть -x, возвращается резидентный, а его нет ⇒
#     transport_ready честно говорит «не установлен» ⇒ штатный fail-open и failover на
#     резидентную несущую. Отдельной обработки «а вдруг USB пропал» не существует.
#   * СМЕШАННАЯ раскладка бесплатна: тяжёлый xray на флешке, мелкий hev на /data — само собой,
#     без реестра «что где». Это и есть ожидаемая раскладка: выносить стоит только тяжёлое,
#     потому что каждый вынесенный бинарь — ещё одна вещь, умирающая вместе с флешкой.
#
# ИДЕНТИЧНОСТЬ ХРАНИЛИЩА — ПО СЕНТИНЕЛУ, не по устройству: `blkid` на роутере НЕТ, имя sdX
# динамическое (на переткычке ядро давало то sda, то sdb), серийник тома есть только у exFAT.
# Маркер хранит ПУТЬ к каталогу-хранилищу, а не устройство/точку монтирования — точка у
# стокового automount зовётся `/mnt/usb-<серийник>` и от флешки к флешке разная.
#
# ЕДИНСТВЕННАЯ КОПИЯ. bin_path предпочитает хранилище резиденту, поэтому движок оффлоада
# обязан держать ровно одну копию бинаря: ставим в одно место — сносим из другого. Иначе
# обновление версии запишет новый файл рядом со старым, и «где лежит» разойдётся с «что
# запускается». Копии одного и того же файла (момент миграции) безопасны — они идентичны.
#
# КАК ЭТОТ ФАЙЛ СОРСИТЬ (касается ВСЕХ библиотек проекта, не только этой):
#   if [ -f "$ENODIA_DIR/store-lib.sh" ]; then . "$ENODIA_DIR/store-lib.sh"; fi
# и ТОЛЬКО так. Провалившийся `.` в busybox ash — фатальная ошибка спецбилтина: шелл выходит
# НА МЕСТЕ, не выполнив ни следующей строки, ни шима (замерено на BE7000, busybox v1.25.1:
# `. /нет-файла 2>/dev/null` → rc=2 и тишина; `|| true` НЕ спасает — исключение поднимается
# мимо него). Прежняя форма `. "$ENODIA_DIR/store-lib.sh" 2>/dev/null` + `command -v … || шим`
# означала: файла нет ⇒ потребитель молча умирает, а шим ниже — мёртвый код. Для transport.sh
# и web-ui.sh это «нет VPN и нет панели» после частично доехавшего apply-scripts (тот
# обновляет ПОФАЙЛОВО и переживает провал отдельного файла).

: "${ENODIA_DIR:=/data/usr/app/enodia}"
: "${ENODIA_STATE:=/data/usr/app/enodia-state}"
: "${ENODIA_BIN:=/data/usr/app/enodia-bin}"

STORE_MARK="$ENODIA_STATE/.bin-store"        # путь к каталогу-хранилищу; пишет usb-offload.sh
STORE_SENTINEL=.enodia-bin-store        # им опознаём СВОЙ каталог на чужом накопителе
# Раскладка и точка монтирования — ЗДЕСЬ, а не в движке: их знает и uninstall.sh (сносит наш
# каталог на флешке и отпускает нашу точку), а три копии строки «enodia-store» разъехались бы
# на первой же правке. Движок эти имена только ИСПОЛЬЗУЕТ.
# ИМЕНА ОБЯЗАНЫ НЕСТИ ПРЕФИКС `enodia-`: накопитель и /mnt — ЧУЖОЙ namespace (там файлы человека
# и стоковые точки монтирования), а имя модели в имени каталога вдобавок врёт на всех остальных
# роутерах — на BE10000 наш каталог назывался «be7000-store». Следит C54.
STORE_SUB=enodia-store                  # подкаталог на накопителе (остальное там — файлы юзера)
STORE_MNT=/mnt/enodia-usb               # СВОЯ точка монтирования (если сток не смонтировал сам)
# ПРЕЖНИЕ имена (до ребрендинга 29.08.2026). Нужны РОВНО ОДНОМУ месту — снятию: каталог лежит на
# ЧУЖОМ диске и наше удаление его переживёт, если не назвать по-старому (тот же класс, что
# `awg-custom.conf`, переживший `purge`). Движок ими не пользуется и НИЧЕГО не переносит: прежнюю
# установку снимает её собственный uninstall.sh, который эти имена знал как свои.
STORE_SUB_OLD=be7000-store
STORE_SENTINEL_OLD=.be7000-bin-store
STORE_MNT_OLD=/mnt/be7000-usb
# Неснижаемый резерв /data. Живёт тут по той же причине: его сторожат ОБЕ стороны — packages.sh
# (план установки) и usb-offload.sh (возврат бинарей с накопителя), и разъехавшись, они начали
# бы спорить о том, влезет ли.
# AX3600 UBIFS, 28.11.2026: starting from 1180 KiB free, separate 64 and 512 KiB incompressible
# writes succeeded and left 1152 and 724 KiB free, respectively. UBIFS stored the 2205 KiB
# panel.js in 1252 KiB. Keep 1 MiB free for writes and filesystem overhead.
DATA_RESERVE_B=1048576                  # 1 MiB
DATA_TIGHT_B=41943040                   # 40 MiB snapshot policy ceiling for resident flash
STORE_RESERVE_B=16777216                # 16 MiB

# --- ПРАВА НА НАШИ КАТАЛОГИ: ВОССТАНАВЛИВАЕМ, А НЕ НАСЛЕДУЕМ ------------------------------
# ЕДИНСТВЕННЫЙ владелец ответа «какие права у наших каталогов»: зовут его установщик (на каждом
# прогоне) и движок накопителя (после каждого переезда). Двух ответов тут быть не должно —
# разъедутся, и разъедутся молча.
#
# ЗАЧЕМ. Права, приехавшие с ФС, которая их НЕ ХРАНИТ, — не права, а мусор, и на носителе,
# который их хранит, этот мусор становится настоящим. exFAT монтируется с `dmask=0000`, то есть
# КАЖДЫЙ каталог на нём 0777; `cp -rp` честно переносит этот режим дальше — и на ext4-флешку, и
# ОБРАТНО на флеш роутера, где права настоящие всегда.
#
# ЗАМЕР (BE7000, 02.09.2026, после переезда exFAT→флеш→ext4): каталоги `enodia`, `enodia/web`,
# `web/cgi-bin` и `web/assets` оказались 0777, и проба из-под `nobody` СОЗДАЛА файл в `cgi-bin`
# (rc=0, владелец nobody). А CGI оттуда запускает uhttpd ОТ ROOT, и свой файл `nobody` вправе
# сделать исполняемым — то есть это подъём привилегий, а не косметика. Ключи при этом уцелели
# ($ENODIA_STATE = 0700 от install.sh), но полагаться на один каталог-крышку нельзя.
# Свежая установка не затронута: `mkdir` под обычной umask даёт 0755 — беда приходит РОВНО через
# накопитель, поэтому чиним оба конца тракта, а не только тот, куда едем.
#
# ФАЙЛЫ КОДА НЕ ТРОГАЕМ: там 0755 у скриптов и CGI и 0644 у данных — это уже верно, а
# уравнять их одним режимом значило бы либо снять +x с CGI, либо раздать его картинкам.
# Каталоги — трогаем: именно они приехали 0777. У состояния наоборот, файлы важны: писатели
# секретов ставят 600 каждый сам (`action`, `totp.sh`), но файл, ОДНАЖДЫ приехавший с exFAT,
# второй раз никто не перезапишет — а панель обещает человеку, что на ext4 ключи закрыты.
#
# `find -exec` — не роскошь: путь к хранилищу законно содержит ПРОБЕЛ (`/mnt/My Flash/…`), а
# `for` по подстановке порвал бы его. Опция в белом списке C39 и проверена на ОБОИХ ядрах
# (5.4 BE7000 и 4.4 AX3600) — busybox молча игнорирует неизвестные опции, поэтому её нельзя
# было брать «по документации».
harden_tree() {     # $1 = корень, $2 = режим каталогов, $3 = режим файлов («-» = не трогать)
    [ -d "$1" ] || return 0
    # `|| :` on each find: the callers run under `set -e` (install.sh), and busybox `find` returns 1 when an entry vanishes mid-walk —
    # the state directory is written every minute (cron's ticks: a temp file, then mv) — and the installer died there without a word
    # (the test release of 15.10.2026). A mode not set on a file that is gone is nothing to stop for.
    find "$1" -type d -exec chmod "$2" {} ';' 2>/dev/null || :
    [ "$3" = "-" ] || find "$1" -type f -exec chmod "$3" {} ';' 2>/dev/null || :
    return 0
}

# …и САМА ПОЛИТИКА — тоже здесь, одной строкой на каталог. Вызывателей два (install.sh на каждом
# прогоне, usb-offload.sh после каждого переезда), и «какой режим у состояния» они обязаны знать
# одинаково: разъехавшись, один заботливо ставил бы 700, а второй возвращал 777 следующим шагом.
bin_exec_mode() {
    # Mounts without POSIX modes can ignore chmod. Use the resulting access, not the chmod exit code.
    chmod 755 "$1" 2>/dev/null || :
    [ -x "$1" ]
}

bin_check_exec() {   # $1 = binary name, $2 = final or staged program path
    [ -f "$2" ] && [ -x "$2" ] || return 1
    [ "$1" = byedpi ] || return 0
    [ "$(id -u)" = 0 ] || return 0
    # The empty pidfile makes this a foreground exec with no PID matching or state to write.
    start-stop-daemon -S -p /dev/null -c nobody -x /bin/sh -- -c '[ -x "$1" ]' sh "$2"
}

harden_bin_access() {
    [ -d "$1" ] && [ ! -L "$1" ] && [ ! -L "${1%/*}" ] || return 0
    if { [ -n "${ENODIA_BOOT:-}" ] && [ "$1" = "${ENODIA_BOOT%/*}/enodia-bin" ]; } ||
       { [ "${1##*/}" = bin ] && store_is_ours "${1%/*}"; }; then
        # Only add traversal of managed parents. Preserve the pre-existing read and write bits.
        chmod a+x "$1" "${1%/*}" 2>/dev/null || :
    fi
}

bin_install_junk() {
    [ ! -L "$1" ] && [ ! -L "${1%/*}" ] || return 0
    for _bi_orphan in "$1"/.enodia-bin-install.*.*; do
        [ -d "$_bi_orphan" ] && [ ! -L "$_bi_orphan" ] || continue
        _bi_pid=${_bi_orphan##*/.enodia-bin-install.}; _bi_pid=${_bi_pid%%.*}
        case "$_bi_pid" in ''|0*|*[!0-9]*) continue ;; esac
        kill -0 "$_bi_pid" 2>/dev/null || printf '%s\n' "$_bi_orphan"
    done
}

bin_reap_install_junk() {
    bin_install_junk "$1" | while IFS= read -r _bi_old; do
        for _bi_file in "$_bi_old"/*; do
            if [ -f "$_bi_file" ] && [ ! -L "$_bi_file" ]; then rm -f "$_bi_file" 2>/dev/null || :; fi
        done
        rmdir "$_bi_old" 2>/dev/null || :
    done
}

harden_bin_tree() {
    [ -d "$1" ] && [ ! -L "$1" ] || return 0
    bin_reap_install_junk "$1"
    # Generated AWG exit configs live alongside executables. Set their private mode before allowing traversal.
    find "$1" -type f -name 'awg[0-9]*.conf' -exec chmod 600 {} ';' 2>/dev/null || :
    # Squashfs-xz program images are read-only data containers mounted via loop, never executed directly.
    find "$1" -type f -name '*.sqfs' -exec chmod 644 {} ';' 2>/dev/null || :
    harden_tree "$1" 755 -
    find "$1" -type f ! -name 'awg[0-9]*.conf' ! -name '*.sqfs' -exec chmod 755 {} ';' 2>/dev/null || :
    harden_bin_access "$1"
}

store_probe_private() (
    _spp_file=$(mktemp "$1/.enodia-private.XXXXXX") || exit 1
    trap 'rm -f "$_spp_file"' EXIT
    chmod 600 "$_spp_file" && [ "$(stat -c %a "$_spp_file")" = 600 ]
)

harden_perms() {    # $1 = каталог кода, $2 = каталог состояния, $3 = каталог бинарей
    harden_tree "$1" 755 -      # код: каталоги 755, файлы уже верны (0755 скрипты, 0644 данные)
    harden_tree "$2" 700 600    # состояние: секреты, читать их некому, кроме root
    harden_bin_tree "$3"
    # In bins mode the resident directory and the verified offload directory can both contain executables.
    if [ "$3" = "$ENODIA_BIN" ] && [ "$BIN_DIR" != "$3" ] && [ ! -L "$STORE_DIR" ]; then
        harden_bin_tree "$BIN_DIR"
    fi
    return 0
}

# --- СКОЛЬКО МЕСТА НА ТОМЕ, КОТОРОМУ ПРИНАДЛЕЖИТ ПУТЬ ------------------------------------
# ЕДИНСТВЕННЫЙ ответ на «сколько у нас флеша» — и единственное место, где решается, У КОГО
# спрашивать. ГРАБЛЯ (BE10000/RC01, замер у тестера 30.08.2026): `df /data` — ЛИТЕРАЛ, а флеш
# там поделён на ТРИ ubifs: `/data` = стоковый cfg (4.7 МБ, забит Xiaomi), `/data/usr` = НАШ
# (18.6 МБ), `/userdisk` = plugin (29 МБ, пуст). Гард компонентов вычитал резерв 2.5 МБ из
# 708 КБ ЧУЖОГО тома и отказывал ЛЮБОМУ плану («не хватает 2.11 МБ») при 11 МБ свободных у
# нас. На BE7000/AX3600 `/data` и `/data/usr` — один том, поэтому грабля дремала полгода.
# Спрашивать место — ВСЕГДА по ПУТИ нашего каталога (следит C50).
# fs_line печатает ОДНОЙ строкой «<всего_КБ> <свободно_КБ> <точка монтирования>»: ТОЧКА ПОСЛЕДНЕЙ и
# ЦЕЛИКОМ — в ней бывает пробел («/mnt/My Flash»), а поля от конца (`$NF`, `$(NF-4)`) он сдвигал: точкой
# становилось «Flash», числами — слова (ревью ветки pkg-update, круг 2; ПК-сторону чинили раньше — `_dfl` в
# enodia.py). Опора — колонка «NN%»: ищем её справа, числа стоят за три и за одну колонку до неё. Длинное
# имя устройства busybox-df переносит на свою строку — `tail -1` берёт строку с числами, опора та же.
# Точку отдельно печатает fs_mount (своих разборов строки у потребителей нет).
# Байты считает awk (`%.0f`): целочисленный busybox-awk 32-битен, а КБ×1024 на 32-ГБ
# накопителе — это 3.4e10, то есть переполнение.
# СПРАШИВАЕМ О ПУТИ, КОТОРЫЙ СУЩЕСТВУЕТ. `df` по несуществующему пути печатает в stdout ОДИН
# ЗАГОЛОВОК («Filesystem 1K-blocks Used Available Use% Mounted on», rc=1), а `tail -1` честно
# отдаёт его как «строку данных»: NF=7, $NF="on". Отсюда `"mount":"on"` в json и «Флеш on» в
# панели, а `%.0f` от слова «Used» — ноль, то есть ещё и деление на ноль у потребителей.
# Путь может не существовать ЗАКОННО: ПК-установщик спрашивает место ДО заливки payload, а
# хранилище на флешке исчезает вместе с ней. Поэтому поднимаемся к ближайшему СУЩЕСТВУЮЩЕМУ
# предку: для /data/usr/app/enodia на свежем роутере это /data/usr — то есть НАШ том и на
# BE10000 тоже. Фолбэк на литерал /data был бы возвратом ровно к той грабле, от которой ушли.
fs_anchor()  { _fan="${1:-$ENODIA_DIR}"; while [ -n "$_fan" ] && [ ! -e "$_fan" ]; do _fan="${_fan%/*}"; done; printf '%s' "${_fan:-/}"; }
# ГАРД ЧИСЛОВОЙ (`~ /^[0-9]+$/` и `+0>0`), а не `>0`: у awk сравнение ПОЛЯ с числом идёт как СТРОКОВОЕ,
# когда поле не похоже на число, и "Used" > "0" лексикографически ИСТИННО (замерено на busybox
# awk 1.25.1 31.08.2026) — то есть прежний гард заголовок пропускал. Цикл и склейка — без функций awk
# (у busybox-awk нет пользовательских, а `m (…)` он читает вызовом — C118).
fs_line()    { df -k "$(fs_anchor "$1")" 2>/dev/null | tail -1 | awk '{for(i=NF;i>1;i--) if($i ~ /%$/) break; if(i>=4 && $(i-3) ~ /^[0-9]+$/ && $(i-1) ~ /^[0-9]+$/ && $(i-3)+0>0){m=""; for(j=i+1;j<=NF;j++){ if(j>i+1) m=m " "; m=m $j }; print $(i-3), $(i-1), m}}'; }
fs_free_b()  { _fsb=$(fs_line "$1" | awk '{printf "%.0f", $2*1024}'); case "$_fsb" in ''|*[!0-9]*) _fsb=0 ;; esac; printf '%s' "$_fsb"; }
fs_total_b() { _fst=$(fs_line "$1" | awk '{printf "%.0f", $1*1024}'); case "$_fst" in ''|*[!0-9]*) _fst=0 ;; esac; printf '%s' "$_fst"; }
fs_mount()   { _fsm=$(fs_line "$1"); printf '%s' "${_fsm#* * }"; }
fs_same_volume() {
    _fsv=$(fs_mount "$1")
    [ -n "$_fsv" ] && [ "$_fsv" = "$(fs_mount "$2")" ]
}

# A resident volume of at most 40 MiB, or below its free-space reserve, is tight.
# State on a drive and unknown df data keep the normal rotation.
data_flash_tight() {
    _dft=$(fs_total_b "$ENODIA_BOOT")
    [ "$_dft" -gt 0 ] || return 1
    fs_same_volume "$1" "$ENODIA_BOOT" || return 1
    [ "$_dft" -le "$DATA_TIGHT_B" ] || [ "$(fs_free_b "$ENODIA_BOOT")" -lt "$DATA_RESERVE_B" ]
}

# Update workspaces: physical directory, mount generation and inode must all
# match. A path can resolve onto resident flash after the drive disappears.
UPDATE_WS_RAM_B=8388608
# A release archive and receipt can accompany a full program budget above 128 MiB.
UPDATE_WS_PAIR_B=2097152
UPDATE_WS_OVERHEAD_B=65536
UPDATE_WS_MAX_B=67108864
# AX code staging needs about 10 MiB even with a saved prior archive. Leave
# growth room while limiting overlap with a concurrent Go launch.
UPDATE_WS_CODE_RAM_B=25165824
# One squashfs-xz image (xray ~9.65 MB) on models above the 128 MiB floor;
# 128 MiB models keep the 8 MiB baseline, and two large components together still refuse.
UPDATE_WS_IMG_RAM_B=10485760
UPDATE_WS_RAM=${UPDATE_WS_RAM_DIR:-/tmp}
UPDATE_RECOVERY_FILE="$ENODIA_STATE/.gh-update.recovery"
UPDATE_RESTORED_FILE="$ENODIA_STATE/.gh-update.restored"
UPDATE_SWAP_MINFREE_KB=${PKG_MINFREE_KB:-1024}

# Stock BusyBox does not always include sha256sum. Keep the same digest
# format for live verification and the store library pinned in resident boot.
update_sha256() (
    if command -v sha256sum >/dev/null 2>&1 &&
        _usha_value=$(sha256sum < "$1" 2>/dev/null); then
        _usha_value=${_usha_value%% *}
    else
        _usha_value=$(openssl dgst -sha256 < "$1" 2>/dev/null) || exit 1
        _usha_value=${_usha_value##* }
    fi
    [ "${#_usha_value}" = 64 ] || exit 1
    case "$_usha_value" in *[!0-9a-f]*) exit 1 ;; esac
    printf '%s\n' "$_usha_value"
)

update_verify_sums() (
    cd -P -- "$1" || exit 1
    # sha256sum -c accepts malformed lines if at least one valid row matches.
    LC_ALL=C awk '
        length($1)!=64 || $1 ~ /[^0-9a-f]/ || NF!=2 ||
        $0 != $1 "  " $2 || $2 !~ /^[A-Za-z0-9._+\/-]+$/ || $2 ~ /\/\// ||
        $2 ~ /(^|\/)(\.|\.\.)(\/|$)/ || $2 ~ /^\// ||
        $2 in paths {exit 1}
        {paths[$2]=1}
        END {if (!NR) exit 1}
    ' "$2" || exit 1
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum -c "$2" >/dev/null 2>&1 && exit 0
    fi
    while IFS=' ' read -r _uvs_expected _uvs_file || [ -n "$_uvs_expected" ]; do
        [ -f "$_uvs_file" ] && [ "$(update_sha256 "$_uvs_file")" = "$_uvs_expected" ] || exit 1
    done < "$2"
)

mod_recovery_guard() {
    if [ -f "$ENODIA_BOOT/.mod-recovery" ]; then
        sh "$ENODIA_BOOT/mod-recover.sh" "$@"
        return $?
    fi
    # Parked programs of an earlier job settle before the next one plans.
    if [ -f "$UPDATE_RECOVERY_FILE" ] || [ -f "$ENODIA_STATE/.proto-install.tx" ] || [ -s "$ENODIA_BOOT/.bin-parked" ]; then
        if [ -f "$ENODIA_BOOT/mod-recover.sh" ]; then
            sh "$ENODIA_BOOT/mod-recover.sh" "$@" && return 0
            [ ! -f "$ENODIA_BOOT/.mod-recovery" ] || return 1
            case "$(update_ws_journal_path stage)" in rotate|swap) return 1 ;; esac
        elif [ -f "$UPDATE_RECOVERY_FILE" ]; then
            case "$(update_ws_journal_path stage)" in mod_*) return 0 ;; esac
            update_ws_recover_legacy "$@"
        fi
    fi
}

# The swap writes adjacent copies before unlinking any obsolete paths.
update_ws_swap_need_kb() { printf '%s\n' "$((($1 + 1023) / 1024 + UPDATE_SWAP_MINFREE_KB))"; }
update_ws_swap_preflight_kb() {
    # A placement estimate until the incoming archive member sizes are known.
    _uwpf_max=$1
    if [ -f "$ENODIA_DIR/update-manifest.txt" ]; then
        _uwpf_max=$(sed 's/^[[:space:]]*//; s/[[:space:]]*$//' "$ENODIA_DIR/update-manifest.txt" |
            while IFS= read -r _uwpf_file || [ -n "$_uwpf_file" ]; do
                update_ws_safe_rel "$_uwpf_file" && [ -f "$ENODIA_DIR/$_uwpf_file" ] || continue
                stat -c %s "$ENODIA_DIR/$_uwpf_file" 2>/dev/null
            done | awk -v largest="$1" '$1+0>largest {largest=$1+0} END {printf "%.0f", largest}')
    fi
    update_ws_swap_need_kb "$_uwpf_max"
}

update_ws_swap_measure() {   # unpacked root + paths, or archive member sizes and paths
    UPDATE_WS_SWAP_GROWTH=0 UPDATE_WS_SWAP_PROBE_GROWTH=0
    UPDATE_WS_SWAP_FILE= UPDATE_WS_SWAP_OTHER=0
    UPDATE_WS_SWAP_NEW=
    _uwsm_probe=0 _uwsm_overlap=0
    while IFS=' ' read -r _uwsm_size _uwsm_path || [ -n "$_uwsm_size" ]; do
        if [ -n "$1" ]; then
            _uwsm_path=$_uwsm_size
            update_ws_safe_rel "$_uwsm_path" && [ -f "$1/$_uwsm_path" ] || continue
            cmp -s "$1/$_uwsm_path" "$ENODIA_DIR/$_uwsm_path" && continue
            _uwsm_size=$(stat -c %s "$1/$_uwsm_path" 2>/dev/null)
        else
            update_ws_safe_rel "$_uwsm_path" || continue
        fi
        case "$_uwsm_size" in ''|*[!0-9]*) continue ;; esac
        _uwsm_old=0
        if [ -f "$ENODIA_DIR/$_uwsm_path" ]; then
            _uwsm_old=$(stat -c %s "$ENODIA_DIR/$_uwsm_path" 2>/dev/null) || _uwsm_old=0
        elif [ -n "$1" ] && [ "$_uwsm_size" -ge 65536 ]; then
            # Pay for large incoming-only files in full, but allow an allocation probe.
            UPDATE_WS_SWAP_NEW="${UPDATE_WS_SWAP_NEW}${UPDATE_WS_SWAP_NEW:+
}$_uwsm_size $_uwsm_path"
        fi
        _uwsm_growth=$((_uwsm_size > _uwsm_old ? _uwsm_size - _uwsm_old : 0))
        UPDATE_WS_SWAP_GROWTH=$((UPDATE_WS_SWAP_GROWTH + _uwsm_growth))
        # Growth already includes the part of this copy that outlives its old file.
        _uwsm_extra=$((_uwsm_size - _uwsm_growth))
        if [ "$_uwsm_old" -gt 0 ] && [ "$_uwsm_size" -gt "$_uwsm_probe" ]; then
            UPDATE_WS_SWAP_FILE=$_uwsm_path UPDATE_WS_SWAP_PROBE_GROWTH=$_uwsm_growth
            _uwsm_probe=$_uwsm_size
            _uwsm_previous=$_uwsm_overlap
            _uwsm_overlap=$_uwsm_extra
            _uwsm_extra=$_uwsm_previous
        fi
        [ "$_uwsm_extra" -le "$UPDATE_WS_SWAP_OTHER" ] || UPDATE_WS_SWAP_OTHER=$_uwsm_extra
    done
    UPDATE_WS_SWAP_BYTES=$((UPDATE_WS_SWAP_GROWTH + (_uwsm_overlap > UPDATE_WS_SWAP_OTHER ? _uwsm_overlap : UPDATE_WS_SWAP_OTHER)))
}
update_ws_ram_rescue() {
    [ "$PKG_SNAP_ACK" = 1 ] && data_flash_tight "$ENODIA_STATE/.gh-backup"
}
update_ws_mount() {
    awk -v p="$1" -v rw="${2:-0}" '{
        m=$5; gsub(/\\040/, " ", m)
        if ((m=="/" || p==m || index(p,m "/")==1) && length(m)>=n) {
            n=length(m); found=$1 ":" $3; writable=($6 ~ /(^|,)rw(,|$)/)
        }
    } END {if (found!="" && (!rw || writable)) print found; else exit 1}' "${ENODIA_MOUNTINFO:-/proc/self/mountinfo}"
}
update_ws_id() (
    case "$1" in /*) ;; *) return 1 ;; esac
    case "$1" in *\\*|*[[:cntrl:]]*) return 1 ;; esac
    cd -P -- "$1" 2>/dev/null && [ "$(pwd -P)" = "$1" ] || return 1
    _uwi_mnt=$(update_ws_mount "$1") && _uwi_gen=$(stat -c '%d:%i:%u:%a' .) || return 1
    printf '%s:%s\n' "$_uwi_mnt" "$_uwi_gen"
)

# Use only after verifying the writable resident mount or the store UUID and
# writable mount. A reboot or remount can change the first four ID fields.
update_ws_rebound_id() (
    [ -n "$2" ] && _uwi_now=$(update_ws_id "$1") &&
        [ "${_uwi_now#*:*:*:*:}" = "${2#*:*:*:*:}" ] || return 1
    printf '%s\n' "$_uwi_now"
)

# The resident parent is where we create persistent staging. A child mount
# must never inherit the identity of the resident volume around it.
update_ws_resident_rebound_id() (
    [ -n "$ENODIA_BOOT" ] && [ -w "$1" ] && _uwr_mount=$(update_ws_mount "$1" 1) &&
        [ "$_uwr_mount" = "$(update_ws_mount "${ENODIA_BOOT%/*}")" ] || return 1
    update_ws_rebound_id "$1" "$2"
)

update_ws_resident_stage_id() (
    _uwr_stage=${1%/work}
    case "${_uwr_stage##*/}:${_uwr_stage%/*}" in
        enodia-pkg.??????:"${ENODIA_BOOT%/*}") update_ws_resident_rebound_id "$1" "$2" ;;
        *) return 1 ;;
    esac
)

update_ws_no_submounts() {
    awk -v p="$1" '{m=$5; gsub(/\\040/, " ", m); if (index(m,p "/")==1) bad=1}
        END {exit bad}' "${ENODIA_MOUNTINFO:-/proc/self/mountinfo}"
}
# Snapshot selection and installation must agree on the sidecar requirement.
update_mod_live() {
    grep -qsE "^MOD_CODE='[0-9]+'$" "$ENODIA_DIR/modules-lib.sh" ||
        grep -qsxF modules-lib.sh "$ENODIA_DIR/update-manifest.txt"
}

# Payload whitelist: relative code/panel paths only, no '..', no secrets/configs.
# Single owner for pkg-install.sh and update_ws_recover (checked by C6 and C138).
update_ws_safe_rel() {
    case "$1" in
        ''|/*|*..*|*[!A-Za-z0-9._/-]*) return 1 ;;
        awg.conf|notify.conf|xray.json|hysteria.yaml) return 1 ;;
        configs/*|xray-configs/*|hy2-configs/*) return 1 ;;
        *.sh|*.conf.example|VERSION|update-manifest.txt|hev.yaml|web/*) return 0 ;;
        geo-*-catalog.txt|bin-manifest.txt) return 0 ;;
        proton-free.list) return 0 ;; # reviewed data in the signed mod-proton package
        nfq-kmods.txt|nfq-kmods/*.tar.gz) return 0 ;; # signed, exact-firmware support data
        nfq-kmods/README.txt|nfq-kmods/enodia_noflow.c) return 0 ;;
        amnezia-gw.pem) return 0 ;;   # Amnezia's PUBLIC key for Premium (premium.sh) — by its one name, not «any .pem»
        *) return 1 ;;
    esac
}
# Executable on the router — same rule as dev/build-release.py::is_exec.
update_ws_exec_rel() { case "$1" in *.sh|web/cgi-bin/*|web/htmlwrap|web/gzwrap) return 0 ;; *) return 1 ;; esac; }
update_ws_boot_id() {
    _uwbi=
    read -r _uwbi < "${ENODIA_BOOT_ID_FILE:-/proc/sys/kernel/random/boot_id}" 2>/dev/null || :
    printf '%s' "$_uwbi"
}
update_ws_lease_ok() {
    [ -n "${UPDATE_WS_TOKEN:-}" ] && [ ! -L "$UPDATE_WORK_LOCK" ] &&
        [ "$(cat "$UPDATE_WORK_LOCK/tok" 2>/dev/null)" = "$UPDATE_WS_TOKEN" ] &&
        update_work_ref_alive "$UPDATE_WORK_LOCK/tok"
}
update_ws_reap_dir() {   # $1 = dir path, $2 = expected update_ws_id (optional for sweep)
    _uwrd_d=$1; _uwrd_id=${2:-}
    [ -n "$_uwrd_d" ] && [ -d "$_uwrd_d" ] && [ ! -L "$_uwrd_d" ] || return 0
    case "${_uwrd_d##*/}" in enodia-pkg.??????|enodia-pkg-inst.??????) ;; *) return 0 ;; esac
    [ ! -e "$_uwrd_d/.keep" ] && [ ! -e "$_uwrd_d/.pending" ] || return 0
    _uwrd_rescue=$(sed -n '4p' "$ENODIA_STATE/.proto-install.reimage" 2>/dev/null)
    [ "$_uwrd_d" != "${_uwrd_rescue%/*}" ] || return 0
    if [ -n "$_uwrd_id" ]; then
        [ "$(update_ws_id "$_uwrd_d")" = "$_uwrd_id" ] || return 0
    else
        [ "$(stat -c '%u:%a' "$_uwrd_d" 2>/dev/null)" = "$(id -u):700" ] || return 0
    fi
    update_ws_no_submounts "$_uwrd_d" || return 0
    rm -rf "$_uwrd_d" 2>/dev/null || :
}
update_ws_journal_path() {
    [ -f "$UPDATE_RECOVERY_FILE" ] && [ ! -L "$UPDATE_RECOVERY_FILE" ] || return 0
    sed -n "s/^$1=//p" "$UPDATE_RECOVERY_FILE" | tail -n 1
}
update_ws_sweep_stale() {
    # A previous installer can leave an external rescue without a marker.
    _uwss_rec_ws=$(update_ws_journal_path ws)
    _uwss_rec_work=$(update_ws_journal_path work)
    for _uwss_ref in "$UPDATE_WORK_LOCK/reclaim_ws" "$UPDATE_WORK_LOCK/reclaim_work"; do
        [ -f "$_uwss_ref" ] && [ ! -L "$_uwss_ref" ] || continue
        _uwss_path=; _uwss_id=
        read -r _uwss_path < "$_uwss_ref" 2>/dev/null || :
        read -r _uwss_id < "${_uwss_ref}_id" 2>/dev/null || :
        rm -f "$_uwss_ref" "${_uwss_ref}_id" 2>/dev/null || :
        [ "$_uwss_path" != "$_uwss_rec_ws" ] && [ "$_uwss_path" != "$_uwss_rec_work" ] || continue
        update_ws_reap_dir "$_uwss_path" "$_uwss_id"
    done
    # Across reboots /tmp loses the lease lock; sweep orphaned persistent staging under our exclusive lease.
    for _uwss_p in "${ENODIA_BOOT%/*}" "${STORE_DIR:-}" "$UPDATE_WS_RAM"; do
        [ -n "$_uwss_p" ] && [ -d "$_uwss_p" ] && [ ! -L "$_uwss_p" ] || continue
        for _uwss_d in "$_uwss_p"/enodia-pkg.?????? "$_uwss_p"/enodia-pkg-inst.??????; do
            [ -d "$_uwss_d" ] || continue
            [ "$_uwss_d" != "$_uwss_rec_ws" ] && [ "$_uwss_d" != "$_uwss_rec_work" ] || continue
            case "${1:-}" in "$_uwss_d"|"$_uwss_d"/*) continue ;; esac
            update_ws_reap_dir "$_uwss_d"
        done
    done
    return 0
}
update_ws_take() {
    UPDATE_WS_TOKEN=$$.$(proc_start_id "$$")
    daemon_admit_try "$UPDATE_WORK_LOCK" '' "$UPDATE_WS_TOKEN" nosleep update || {
        UPDATE_WS_TOKEN=; UPDATE_WS_BOUND=busy; return 1;
    }
    UPDATE_WS_OWNER=1
    export UPDATE_WS_TOKEN
    daemon_admit_write "$UPDATE_WORK_LOCK" "$UPDATE_WS_TOKEN" kind "${1:-code}" 5 || {
        update_ws_clean; UPDATE_WS_BOUND=lease; return 1;
    }
    update_ws_sweep_stale "${2:-}"
    return 0
}
update_ws_join() {
    update_ws_lease_ok &&
        daemon_admit_write "$UPDATE_WORK_LOCK" "$UPDATE_WS_TOKEN" worker "$$.$(proc_start_id "$$")" 5
}
update_ws_valid() {
    update_ws_lease_ok || { UPDATE_WS_BOUND=lease; return 1; }
    [ -n "${UPDATE_WS_DIR:-}" ] && [ "$(update_ws_id "$UPDATE_WS_DIR")" = "$UPDATE_WS_ID" ] ||
        { UPDATE_WS_BOUND=mount; return 1; }
}
update_ws_used() {
    du -sk "$1" 2>/dev/null | awk '$1 ~ /^[0-9]+$/ {printf "%.0f", $1*1024; found=1} END {exit !found}'
}
update_ws_round() { printf '%s\n' "$(( ($1 + 4095) / 4096 * 4096 ))"; }
update_upload_reap() (
    for _uur_dir in "$UPDATE_WS_RAM"/enodia-binup-*.*; do
        [ -d "$_uur_dir" ] && [ ! -L "$_uur_dir" ] || continue
        _uur_pid=${_uur_dir##*/enodia-binup-}; _uur_pid=${_uur_pid%%.*}
        case "$_uur_pid" in ''|*[!0-9]*) continue ;; esac
        if [ "$(stat -c '%u:%a' "$_uur_dir")" = "$(id -u):700" ] &&
            ! pid_runs "$_uur_pid" 'cgi-bin/binup' && update_ws_no_submounts "$_uur_dir"; then
            rm -rf "$_uur_dir" || exit 1
        fi
    done
)

update_ws_large_ram() {
    awk '$1=="MemTotal:" && $2 ~ /^[0-9]+$/ && $2 > 131072 { large=1 }
         END { exit !large }' "${MEMINFO:-/proc/meminfo}" 2>/dev/null
}

# Charge the same overlap at capture (optional incoming name and rounded size)
# and in Apply's RAM base. Only the pair earns headroom, never a lone body.
update_upload_ram() (
    _uur_total=0
    _uur_stage="$UPDATE_WS_RAM/enodia-bin-stage"
    for _uur_dir in "$_uur_stage" "$UPDATE_WS_RAM"/enodia-binup-*.*; do
        [ -d "$_uur_dir" ] && [ ! -L "$_uur_dir" ] || continue
        _uur_bytes=$(update_ws_used "$_uur_dir") || exit 1
        _uur_total=$((_uur_total + _uur_bytes))
    done
    _uur_pair=0
    case "${1:-}" in release.txt|enodia-*.tar.gz) _uur_pair=$2 ;; esac
    if [ "$_uur_total" -gt 0 ] && [ ! -L "$_uur_stage" ]; then
        for _uur_file in "$_uur_stage/.module-archive" "$_uur_stage/.module-receipt"; do
            [ ! -L "$_uur_file" ] && [ -f "$_uur_file" ] || continue
            _uur_bytes=$(update_ws_used "$_uur_file") || exit 1
            _uur_pair=$((_uur_pair + _uur_bytes))
        done
    fi
    if [ "$_uur_total" -gt 0 ] && [ "$_uur_pair" -gt 0 ] && update_ws_large_ram; then
        [ "$_uur_pair" -le "$UPDATE_WS_PAIR_B" ] || _uur_pair=$UPDATE_WS_PAIR_B
        [ "$_uur_pair" -le "$_uur_total" ] || _uur_pair=$_uur_total
        _uur_total=$((_uur_total - _uur_pair))
    fi
    printf '%s\n' "$_uur_total"
)

# Report the same limit that denied capture. The workspace cap excludes prior
# uploads, while tmpfs free and MemAvailable already reflect those bytes.
update_upload_room() {
    UPDATE_UPLOAD_WHY='не удалось определить размер загрузок'
    _uur_need=$(update_ws_round "$1") || return 1
    _uur_used=$(update_upload_ram "${2:-}" "$_uur_need") || return 1
    update_ws_room "$UPDATE_WS_RAM" RAM "$_uur_need" "$_uur_used" && return 0
    case "$UPDATE_WS_BOUND" in
        ram_ceiling) _uur_left=$((UPDATE_WS_RAM_B - _uur_used)) ;;
        tmpfs_free) _uur_left=$_uwr_free ;;
        mem_available) UPDATE_UPLOAD_WHY="не хватает ОЗУ — $DAEMON_RAM_WHY"; return 1 ;;
        *) return 1 ;;
    esac
    [ "$_uur_left" -ge 0 ] || _uur_left=0
    UPDATE_UPLOAD_WHY="не хватает ОЗУ для загрузки — нужно $(((_uwr_need + UPDATE_WS_OVERHEAD_B + 1023) / 1024)) КБ, доступно $((_uur_left / 1024)) КБ"
    return 1
}

update_ws_room() {    # directory, RAM|data|store, remaining bytes, current RAM workspace bytes
    _uwr_need=$3; _uwr_used=${4:-0}; _uwr_res=; _uwr_free=; _uwr_admit=; _uwr_run=
    UPDATE_WS_BOUND=counte
    DAEMON_RAM_WHY=
    case "$_uwr_need:$_uwr_used" in *[!0-9:]*|:*|*:) return 1 ;; esac
    _uwr_free=$(fs_free_b "$1")
    case "$2" in
        RAM)
            UPDATE_WS_BOUND=ram_ceiling
            _uwr_peak=$((_uwr_need + _uwr_used + UPDATE_WS_OVERHEAD_B))
            if [ "$_uwr_peak" -gt "$UPDATE_WS_RAM_B" ]; then
                # Code can outgrow the baseline when its unpacked tree and rescue
                # overlap. Keep the 128 MiB model budget and the component limit.
                if { [ -n "${UPDATE_WS_CODE_KB:-}" ] && [ "$_uwr_peak" -le "$UPDATE_WS_CODE_RAM_B" ]; } ||
                    { [ "${UPDATE_WS_IMG_RAM:-0}" = 1 ] && [ "$_uwr_peak" -le "$UPDATE_WS_IMG_RAM_B" ]; }; then
                    update_ws_large_ram || return 1
                else
                    return 1
                fi
            fi
            UPDATE_WS_BOUND=tmpfs_free
            [ "$_uwr_free" -ge "$((_uwr_need + UPDATE_WS_OVERHEAD_B))" ] || return 1
            # MemAvailable already reflects the bytes allocated by earlier phases.
            # AX list + watchdog measured up to ~8 MiB transient pressure.
            # A published test/import admission can still launch a Go child.
            _uwr_admit=24576
            _uwr_run=/tmp/enodia-xray-test.admit
            _uwr_pid=$(cat "$_uwr_run/pid" 2>/dev/null)
            _uwr_self=0
            if [ -n "${REIMAGE_BIN:-}" ]; then
                # Keep the normal daemon reserve before the rescue copy. Only a
                # token held by this reimage can rule out a second Go launch.
                _uwr_admit=$DAEMON_RAM_RESERVE_KB
                if [ "${INPL_MINE:-0}:$_uwr_pid" = "1:$$" ] && [ -n "${INPL_TOK:-}" ] &&
                    [ "$(cat "$_uwr_run/tok" 2>/dev/null)" = "$INPL_TOK" ]; then _uwr_self=1; fi
            fi
            if { [ "$_uwr_self" = 0 ] && pid_runs "$_uwr_pid" 'xray-test|xray-profile|packages'; } ||
                pid_runs "$(cat "$_uwr_run/sup.pid" 2>/dev/null)" 'sh|ash|bash'; then
                _uwr_admit=$((_uwr_admit + DAEMON_GO_NEED_KB))
            fi
            UPDATE_WS_BOUND=mem_available
            daemon_ram_room "$(( (_uwr_need + UPDATE_WS_OVERHEAD_B + 1023) / 1024 ))" strict "$_uwr_admit" || return 1
            ;;
        data|store)
            _uwr_res=$DATA_RESERVE_B
            [ "$2" != store ] || _uwr_res=$STORE_RESERVE_B
            UPDATE_WS_BOUND="${2}_free"
            if [ -n "${UPDATE_WS_CODE_KB:-}" ] && fs_same_volume "$1" "$ENODIA_DIR"; then
                [ "${UPDATE_WS_RAM_RESCUE:-0}" != 1 ] || return 1
                # The free bytes left after staging satisfy both reserves.
                _uwr_code=$((UPDATE_WS_CODE_KB * 1024))
                [ "$_uwr_res" -ge "$_uwr_code" ] || _uwr_res=$_uwr_code
            fi
            [ "$_uwr_free" -ge "$((_uwr_need + _uwr_res))" ] || return 1
            ;;
        *) return 1 ;;
    esac
    UPDATE_WS_BOUND=
}
# Private 0700 staging requires a POSIX-permission store filesystem (not exFAT/vfat/NTFS mounted with dmask=0000).
update_ws_store_private() {
    _uwsp_fs=
    if command -v fs_of_mount >/dev/null 2>&1 && command -v fs_keeps_perms >/dev/null 2>&1; then
        _uwsp_mp=$(fs_mount "$1")
        [ -n "$_uwsp_mp" ] && _uwsp_fs=$(fs_of_mount "$_uwsp_mp")
        if [ -n "$_uwsp_fs" ] && ! fs_keeps_perms "$_uwsp_fs"; then return 1; fi
    fi
    if [ -z "$_uwsp_fs" ]; then
        _uwsp_fs=$(awk -v p="$1" '{
            m=$5; gsub(/\\040/, " ", m)
            if ((m=="/" || p==m || index(p,m "/")==1) && length(m)>=n) {
                n=length(m)
                for (i=7; i<=NF; i++) if ($i=="-") { found=$(i+1); break }
            }
        } END {if (found!="") print found}' "${ENODIA_MOUNTINFO:-/proc/self/mountinfo}" 2>/dev/null)
        case "$_uwsp_fs" in exfat|vfat|msdos|ntfs|ntfs3|fuseblk) return 1 ;; esac
    fi
    return 0
}
update_ws_parent_select() {
    _uwp_plan=$1; _uwp_data=${2:-0}; _uwp_store=${3:-0}; _uwp_res="${ENODIA_BOOT%/*}"
    _uwp_pers=${4:-$1}
    if [ "${UPDATE_WS_IMG_RAM:-0}" = 1 ]; then
        # D3 image probe candidates must stay in RAM (never flash) and obey the 128 MiB floor; refusal falls back to UPX.
        if update_ws_room "$UPDATE_WS_RAM" RAM "$_uwp_plan" "${UPDATE_WS_RAM_BASE:-0}"; then
            UPDATE_WS_PARENT=$UPDATE_WS_RAM UPDATE_WS_KIND=RAM
        else
            return 1
        fi
    elif [ "${UPDATE_WS_SKIP_STORE:-0}" != 1 ] && store_ready && path_on_store "$STORE_DIR" &&
        update_ws_store_private "$STORE_DIR" && update_ws_id "$STORE_DIR" >/dev/null &&
        update_ws_room "$STORE_DIR" store "$((_uwp_pers + _uwp_store))"; then
        UPDATE_WS_PARENT=$STORE_DIR UPDATE_WS_KIND=store
    elif [ "${UPDATE_WS_SKIP_DATA:-0}" != 1 ] && [ -d "$_uwp_res" ] && ! fs_same_volume "$_uwp_res" "$UPDATE_WS_RAM" &&
        update_ws_id "$_uwp_res" >/dev/null && update_ws_room "$_uwp_res" data "$((_uwp_pers + _uwp_data))"; then
        UPDATE_WS_PARENT=$_uwp_res UPDATE_WS_KIND=data
    elif update_ws_room "$UPDATE_WS_RAM" RAM "$_uwp_plan" "${UPDATE_WS_RAM_BASE:-0}"; then
        UPDATE_WS_PARENT=$UPDATE_WS_RAM UPDATE_WS_KIND=RAM
    else
        return 1
    fi
}
update_ws_parent() {    # planned bytes, component publish bytes on each resident/store volume, optional persistent bytes
    UPDATE_WS_SKIP_STORE=0; UPDATE_WS_SKIP_DATA=0
    UPDATE_WS_PLAN_P=$1; UPDATE_WS_PLAN_D=${2:-0}; UPDATE_WS_PLAN_S=${3:-0}; UPDATE_WS_PLAN_R=${4:-$1}
    update_ws_parent_select "$UPDATE_WS_PLAN_P" "$UPDATE_WS_PLAN_D" "$UPDATE_WS_PLAN_S" "$UPDATE_WS_PLAN_R"
}
update_ws_open() {      # candidate already selected by update_ws_parent; falls back if volume cannot give 0700
    while :; do
        update_ws_lease_ok && _uwo_pid=$(update_ws_id "$UPDATE_WS_PARENT") || return 1
        UPDATE_WS_DIR=$(umask 077; mktemp -d "$UPDATE_WS_PARENT/enodia-pkg.XXXXXX" 2>/dev/null) || UPDATE_WS_DIR=
        if [ -n "$UPDATE_WS_DIR" ] &&
            UPDATE_WS_ID=$(update_ws_id "$UPDATE_WS_DIR") &&
            [ "$(update_ws_id "$UPDATE_WS_PARENT")" = "$_uwo_pid" ] &&
            [ "$(stat -c '%u:%a' "$UPDATE_WS_DIR" 2>/dev/null)" = "$(id -u):700" ]; then
            if daemon_admit_write "$UPDATE_WORK_LOCK" "$UPDATE_WS_TOKEN" ws "$UPDATE_WS_DIR" 5 &&
                daemon_admit_write "$UPDATE_WORK_LOCK" "$UPDATE_WS_TOKEN" ws_id "$UPDATE_WS_ID" 5; then
                export UPDATE_WS_DIR UPDATE_WS_ID UPDATE_WS_KIND
                UPDATE_WS_CREATED=1
                return 0
            fi
            rmdir "$UPDATE_WS_DIR" 2>/dev/null || :
            UPDATE_WS_DIR=; UPDATE_WS_ID=; UPDATE_WS_BOUND=lease; return 1
        fi
        [ -z "$UPDATE_WS_DIR" ] || rmdir "$UPDATE_WS_DIR" 2>/dev/null || :
        UPDATE_WS_DIR=; UPDATE_WS_ID=
        if [ -n "${UPDATE_WS_PLAN_P:-}" ] && [ "$UPDATE_WS_KIND" = store ]; then
            UPDATE_WS_SKIP_STORE=1
            update_ws_parent_select "$UPDATE_WS_PLAN_P" "$UPDATE_WS_PLAN_D" "$UPDATE_WS_PLAN_S" "$UPDATE_WS_PLAN_R" || return 1
            continue
        elif [ -n "${UPDATE_WS_PLAN_P:-}" ] && [ "$UPDATE_WS_KIND" = data ]; then
            UPDATE_WS_SKIP_DATA=1
            update_ws_parent_select "$UPDATE_WS_PLAN_P" "$UPDATE_WS_PLAN_D" "$UPDATE_WS_PLAN_S" "$UPDATE_WS_PLAN_R" || return 1
            continue
        fi
        UPDATE_WS_BOUND=mount; return 1
    done
}
update_ws_grow() {
    _uwg_used=0
    update_ws_valid || return 1
    if [ "$UPDATE_WS_KIND" = RAM ]; then
        _uwg_used=$(update_ws_used "$UPDATE_WS_DIR") || { UPDATE_WS_BOUND=counter; return 1; }
        _uwg_used=$((_uwg_used + ${UPDATE_WS_RAM_BASE:-0}))
    fi
    update_ws_room "$UPDATE_WS_DIR" "$UPDATE_WS_KIND" "$1" "$_uwg_used"
}
# Pending code-update recovery journal (single owner for updater EXIT trap, next updater run and heal).
update_ws_rescue_markers() {   # marker (or clear), then path/id pairs for work and staging
    _uwrm_mark=$1; shift
    while [ "$#" -ge 2 ]; do
        if [ -n "$1" ] && [ -n "$2" ] && [ "$(update_ws_id "$1")" = "$2" ]; then
            case "$_uwrm_mark" in
                clear) rm -f "$1/.pending" "$1/.keep" 2>/dev/null || return 1 ;;
                *) : > "$1/$_uwrm_mark" 2>/dev/null || return 1 ;;
            esac
        fi
        shift 2
    done
}
update_ws_write_sync() (
    # A subshell keeps the label globals out of hot-path callers.
    if ! command -v lbl_durable >/dev/null 2>&1; then
        [ -f "$ENODIA_DIR/label-lib.sh" ] && . "$ENODIA_DIR/label-lib.sh" || exit 1
    fi
    lbl_durable "$1" 600 text "$2"
)
update_ws_mark_pending() {   # complete key=val body, work path/id
    update_ws_rescue_markers .pending "$2" "$3" "${UPDATE_WS_DIR:-}" "${UPDATE_WS_ID:-}" || return 1
    update_ws_write_sync "$UPDATE_RECOVERY_FILE" "$1"
}
update_ws_clear_pending() {   # work path/id, staging path/id, optional original work path
    _uwcp_work=$(update_ws_journal_path work)
    update_ws_rescue_markers clear "$1" "$2" "$3" "$4" || return 1
    if [ "$_uwcp_work" = "${5-$1}" ]; then
        rm -f "$UPDATE_RECOVERY_FILE" 2>/dev/null || return 1
    fi
}
# Single swap-restore core (pkg-install.sh::pi_restore and update_ws_recover).
update_ws_restore_swap() {   # $1 = code_dir, $2 = snap (empty when fresh=1), $3 = work_dir, $4 = fresh (0|1)
    _uwrs_dir=$1; _uwrs_snap=$2; _uwrs_work=$3; _uwrs_fresh=${4:-0}
    if [ -s "$_uwrs_work/absent" ]; then
        while IFS= read -r _uwrs_f || [ -n "$_uwrs_f" ]; do
            update_ws_safe_rel "$_uwrs_f" && rm -f "$_uwrs_dir/$_uwrs_f" 2>/dev/null
        done < "$_uwrs_work/absent"
    fi
    [ "$_uwrs_fresh" != 1 ] || return 0
    [ -n "$_uwrs_snap" ] && [ -f "$_uwrs_snap" ] && [ ! -L "$_uwrs_snap" ] || return 1
    # UBIFS makes the just-unlinked blocks reusable after a commit.
    sync 2>/dev/null
    tar -xzf "$_uwrs_snap" -C "$_uwrs_dir" 2>/dev/null || return 1
    if [ -s "$_uwrs_work/have" ]; then
        while IFS= read -r _uwrs_f || [ -n "$_uwrs_f" ]; do
            update_ws_safe_rel "$_uwrs_f" && update_ws_exec_rel "$_uwrs_f" &&
                chmod 755 "$_uwrs_dir/$_uwrs_f" 2>/dev/null
        done < "$_uwrs_work/have"
    fi
    return 0
}
# Single snapshot copy-back core (pkg-install.sh::pi_abort_snapshots and update_ws_recover).
update_ws_restore_snaps() {   # $1 = snap_dir, $2 = work_di
    _uwrc_sdir=$1; _uwrc_work=$2; _uwrc_rc=0
    [ -n "$_uwrc_work" ] && [ -f "$_uwrc_work/save-list" ] || return 1
    sync 2>/dev/null
    mkdir -p "$_uwrc_sdir" 2>/dev/null && chmod 700 "$_uwrc_sdir" 2>/dev/null || _uwrc_rc=1
    while IFS= read -r _uwrc_sn || [ -n "$_uwrc_sn" ]; do
        case "$_uwrc_sn" in [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9].tar.gz) ;; *) continue ;; esac
        [ -e "$_uwrc_sdir/$_uwrc_sn" ] && continue
        if ! cp -p "$_uwrc_work/saved-snaps/$_uwrc_sn" "$_uwrc_sdir/$_uwrc_sn.part" 2>/dev/null ||
            ! mv -f "$_uwrc_sdir/$_uwrc_sn.part" "$_uwrc_sdir/$_uwrc_sn" 2>/dev/null; then
            rm -f "$_uwrc_sdir/$_uwrc_sn.part" 2>/dev/null
            _uwrc_rc=1
        fi
        if [ -f "$_uwrc_work/saved-snaps/$_uwrc_sn.meta" ]; then
            cp -p "$_uwrc_work/saved-snaps/$_uwrc_sn.meta" "$_uwrc_sdir/$_uwrc_sn.meta" || _uwrc_rc=1
        fi
    done < "$_uwrc_work/save-list"
    sync 2>/dev/null
    return "$_uwrc_rc"
}
update_ws_verify_restore() (   # code dir, swap work di
    _uwvr_sums="$1/.pkg-sums"
    [ -f "$_uwvr_sums" ] && [ ! -L "$_uwvr_sums" ] && [ -s "$_uwvr_sums" ] && [ -s "$2/new" ] && cd "$1" || return 1
    # The full incoming list was synced with the journal. Appends to the unlink list might have been lost.
    _uwvr_added=$(awk 'NR == FNR { old[$2] = 1; next } !($0 in old)' "$_uwvr_sums" "$2/new") || return 1
    printf '%s\n' "$_uwvr_added" | while IFS= read -r _uwvr_p; do
        [ -n "$_uwvr_p" ] || continue
        update_ws_safe_rel "$_uwvr_p" && [ ! -e "$_uwvr_p" ] && [ ! -L "$_uwvr_p" ] || return 1
    done || return 1
    set --
    while read -r _uwvr_h _uwvr_p || [ -n "$_uwvr_h" ]; do
        [ "${#_uwvr_h}" = 64 ] && update_ws_safe_rel "$_uwvr_p" &&
            [ -f "$_uwvr_p" ] && [ ! -L "$_uwvr_p" ] || return 1
        set -- "$@" "./$_uwvr_p"
    done < "$_uwvr_sums"
    [ "$#" -gt 0 ] || return 1
    _uwvr_actual=$(openssl dgst -sha256 -r "$@" 2>/dev/null) &&
        [ "$_uwvr_actual" = "$(sed 's/  / *.\//' "$_uwvr_sums")" ]
)
update_ws_recover() {
    mod_recovery_guard "$@"
}

update_ws_rotate_rebind() {
    _uwrr_store=${ENODIA_STATE%/*}
    [ "$_uwrv_state" = "$_uwrv_store/enodia-state" ] &&
        [ "$_uwrv_dir" = "$_uwrv_store/enodia" ] &&
        [ "$ENODIA_STATE" = "$_uwrr_store/enodia-state" ] &&
        [ "$ENODIA_DIR" = "$_uwrr_store/enodia" ] &&
        [ "$(sed -n '2p' "$ENODIA_BOOT/.full-store")" = "$_uwrv_uuid" ] &&
        store_device "$_uwrr_store" rw >/dev/null &&
        store_matches_layout "$_uwrr_store" full "$_uwrv_uuid" || return 1
    update_ws_rebound_id "$ENODIA_DIR" "$_uwrv_did" >/dev/null &&
        _uwrv_sid=$(update_ws_rebound_id "$ENODIA_STATE" "$_uwrv_sid") || return 1

    if [ -n "$_uwrv_psnap" ]; then
        _uwrr_name=${_uwrv_psnap##*/}
        case "$_uwrr_name" in *.tar.gz) ;; *) return 1 ;; esac
        [ "$_uwrv_psnap" = "$_uwrv_state/.gh-backup/$_uwrr_name" ] &&
            [ ! -L "$ENODIA_STATE/.gh-backup" ] || return 1
        _uwrv_psnap="$ENODIA_STATE/.gh-backup/$_uwrr_name"
    fi
    case "$_uwrv_work" in "$_uwrv_store"/*)
        _uwrv_work="$_uwrr_store/${_uwrv_work#"$_uwrv_store"/}"
        _uwrv_wid=$(update_ws_rebound_id "$_uwrv_work" "$_uwrv_wid") || _uwrv_wid= ;;
    esac
    case "$_uwrv_ws" in "$_uwrv_store"/*)
        _uwrv_ws="$_uwrr_store/${_uwrv_ws#"$_uwrv_store"/}"
        _uwrv_wsid=$(update_ws_rebound_id "$_uwrv_ws" "$_uwrv_wsid") || _uwrv_wsid= ;;
    esac
    _uwrv_state=$ENODIA_STATE
}

update_ws_recover_legacy() {
    [ -f "$UPDATE_RECOVERY_FILE" ] && [ ! -L "$UPDATE_RECOVERY_FILE" ] || return 0
    _uwrv_stage=; _uwrv_boot=; _uwrv_work=; _uwrv_wid=; _uwrv_ws=; _uwrv_wsid=
    _uwrv_dir=; _uwrv_did=; _uwrv_state=; _uwrv_sid=; _uwrv_snap=
    _uwrv_store=; _uwrv_uuid=
    _uwrv_mode=; _uwrv_fresh=0; _uwrv_ram=0; _uwrv_rot=0
    _uwrv_psnap=; _uwrv_tight=0; _uwrv_saved=0; _uwrv_psn=
    _uwrv_pid=; _uwrv_pstart=; _uwrv_lockd=; _uwrv_swlock=; _uwrv_plog=0
    while IFS='=' read -r _uwrv_k _uwrv_v || [ -n "$_uwrv_k" ]; do
        case "$_uwrv_k" in
            stage)         _uwrv_stage=$_uwrv_v ;;
            boot_id)       _uwrv_boot=$_uwrv_v ;;
            work)          _uwrv_work=$_uwrv_v ;;
            work_id)       _uwrv_wid=$_uwrv_v ;;
            ws)            _uwrv_ws=$_uwrv_v ;;
            ws_id)         _uwrv_wsid=$_uwrv_v ;;
            dir)           _uwrv_dir=$_uwrv_v ;;
            dir_id)        _uwrv_did=$_uwrv_v ;;
            state)         _uwrv_state=$_uwrv_v ;;
            state_id)      _uwrv_sid=$_uwrv_v ;;
            rotate_store)  _uwrv_store=$_uwrv_v ;;
            rotate_uuid)   _uwrv_uuid=$_uwrv_v ;;
            snap)          _uwrv_snap=$_uwrv_v ;;
            mode)          _uwrv_mode=$_uwrv_v ;;
            fresh)         _uwrv_fresh=$_uwrv_v ;;
            ram_only)      _uwrv_ram=$_uwrv_v ;;
            rotated)       _uwrv_rot=$_uwrv_v ;;
            pending_snap)  _uwrv_psnap=$_uwrv_v ;;
            tight_created) _uwrv_tight=$_uwrv_v ;;
            saved_snaps)   _uwrv_saved=$_uwrv_v ;;
            psn)           _uwrv_psn=$_uwrv_v ;;
            pid)           _uwrv_pid=$_uwrv_v ;;
            pid_start)     _uwrv_pstart=$_uwrv_v ;;
            lockd)         _uwrv_lockd=$_uwrv_v ;;
            swlock)        _uwrv_swlock=$_uwrv_v ;;
            panel_log)     _uwrv_plog=$_uwrv_v ;;
        esac
    done < "$UPDATE_RECOVERY_FILE"
    _uwrv_cboot=$(update_ws_boot_id)
    if [ "$_uwrv_boot" = "$_uwrv_cboot" ] && command -v proc_ref_alive >/dev/null 2>&1 &&
        proc_ref_alive "$_uwrv_pid" "$_uwrv_pstart"; then
        [ "$_uwrv_pid" = "$$" ]
        return $?
    fi
    _uwrv_recorded_work=$_uwrv_work
    if [ "$_uwrv_stage" = rotate ] && [ -n "$_uwrv_uuid" ]; then
        update_ws_rotate_rebind || return 1
    fi
    _uwrv_reboot=0
    if [ -n "$_uwrv_boot" ] && [ -n "$_uwrv_cboot" ] && [ "$_uwrv_boot" != "$_uwrv_cboot" ]; then
        _uwrv_reboot=1
        if [ "$_uwrv_stage" = rotate ]; then
            if [ -z "$_uwrv_uuid" ] && [ "$_uwrv_state" = "$ENODIA_STATE" ] &&
                [ "${_uwrv_state%/*}" = "${ENODIA_BOOT%/*}" ]; then
                _uwrv_sid=$(update_ws_resident_rebound_id "$_uwrv_state" "$_uwrv_sid") || return 1
            fi
            if _uwrv_rebound=$(update_ws_resident_stage_id "$_uwrv_work" "$_uwrv_wid"); then _uwrv_wid=$_uwrv_rebound; fi
            if _uwrv_rebound=$(update_ws_resident_stage_id "$_uwrv_ws" "$_uwrv_wsid"); then _uwrv_wsid=$_uwrv_rebound; fi
        fi
        _uwrv_lost=0
        case "$_uwrv_work" in "$UPDATE_WS_RAM"/*)
            if [ ! -e "$_uwrv_work" ]; then
                case "$_uwrv_stage:$_uwrv_saved" in swap:*|rotate:1) _uwrv_lost=1 ;; esac
            fi ;;
        esac
        if [ "$_uwrv_lost" = 0 ] && [ "$_uwrv_stage" = swap ] && [ "$_uwrv_fresh" != 1 ]; then
            case "$_uwrv_snap" in "$UPDATE_WS_RAM"/*) [ -e "$_uwrv_snap" ] || _uwrv_lost=1 ;; esac
        fi
        if [ "$_uwrv_lost" = 1 ]; then
            case "$_uwrv_work" in "$UPDATE_WS_RAM"/*) [ ! -e "$_uwrv_work" ] || _uwrv_lost=0 ;; esac
            case "$_uwrv_ws" in "$UPDATE_WS_RAM"/*) [ ! -e "$_uwrv_ws" ] || _uwrv_lost=0 ;; esac
            case "$_uwrv_snap" in "$UPDATE_WS_RAM"/*) [ ! -e "$_uwrv_snap" ] || _uwrv_lost=0 ;; esac
        fi
        if [ "$_uwrv_lost" = 1 ]; then
            if [ "$_uwrv_stage" = rotate ]; then
                [ -z "$_uwrv_psnap" ] || rm -f "$_uwrv_psnap.part" "$_uwrv_psnap" "$_uwrv_psnap.meta" 2>/dev/null || :
                _uwrv_msg="Прежние точки отката были в ОЗУ и пропали при перезагрузке; набор файлов не менялся — обновление можно продолжить."
            else
                _uwrv_msg="Точка отката была в ОЗУ и пропала при перезагрузке; набор файлов может быть смешанным и список новых файлов утерян — обновление его заменит."
            fi
            if [ -f "$ENODIA_DIR/events.sh" ]; then
                ENODIA_DIR="$ENODIA_DIR" ENODIA_STATE="$ENODIA_STATE" sh "$ENODIA_DIR/events.sh" add update-recovery-lost 0 \
                    "Прерванное обновление: точка отката в ОЗУ потеряна при перезагрузке" \
                    "$_uwrv_msg" >/dev/null 2>&1 || :
            fi
            update_ws_clear_pending "$_uwrv_work" "$_uwrv_wid" "$_uwrv_ws" "$_uwrv_wsid" "$_uwrv_recorded_work"
            return $?
        fi
    fi
    _uwrv_keep() {
        update_ws_rescue_markers .keep "$_uwrv_work" "$_uwrv_wid" "$_uwrv_ws" "$_uwrv_wsid" || :
        [ "$_uwrv_ws" != "${UPDATE_WS_DIR:-}" ] || UPDATE_WS_KEEP=1
    }
    _uwrv_rc=0
    case "$_uwrv_stage" in
        swap)
            if [ -z "$_uwrv_work" ] || [ "$(update_ws_id "$_uwrv_work")" != "$_uwrv_wid" ] ||
                [ -z "$_uwrv_dir" ] || [ "$(update_ws_id "$(fs_anchor "$_uwrv_dir")")" != "$_uwrv_did" ]; then
                _uwrv_keep; return 1
            fi
            if update_ws_restore_swap "$_uwrv_dir" "$_uwrv_snap" "$_uwrv_work" "$_uwrv_fresh"; then
                _uwrv_log="$ENODIA_STATE/.gh-update.log"
                if [ "${1:-}:$_uwrv_reboot:$_uwrv_fresh:$_uwrv_mode:$_uwrv_plog" = boot:1:0:install:1 ] &&
                    [ -f "$_uwrv_log" ] && [ ! -L "$_uwrv_log" ] && [ -s "$_uwrv_log" ] &&
                    update_ws_verify_restore "$_uwrv_dir" "$_uwrv_work"; then
                    _uwrv_sum=$(openssl dgst -sha256 -r "$_uwrv_log" 2>/dev/null | awk '{print $1; exit}')
                    if [ "${#_uwrv_sum}" = 64 ]; then
                        # Make the restored bytes and receipt durable before retiring the journal.
                        update_ws_write_sync "$UPDATE_RESTORED_FILE" "$_uwrv_sum"
                    fi
                fi
                if [ "$_uwrv_fresh" != 1 ] && [ "$_uwrv_mode" = install ] && [ "$_uwrv_ram" = 0 ] && [ "$_uwrv_rot" = 0 ] && [ -n "$_uwrv_psn" ]; then
                    rm -f "$_uwrv_psn" 2>/dev/null
                fi
            else
                _uwrv_rc=1
            fi
            ;;
        rotate)
            _uwrv_sdir="$_uwrv_state/.gh-backup"
            if [ -z "$_uwrv_state" ] || [ "$(update_ws_id "$(fs_anchor "$_uwrv_state")")" != "$_uwrv_sid" ] ||
                [ -L "$_uwrv_sdir" ]; then
                _uwrv_keep; return 1
            fi
            if [ -n "$_uwrv_psnap" ]; then
                rm -f "$_uwrv_psnap.part" "$_uwrv_psnap" "$_uwrv_psnap.meta" 2>/dev/null || _uwrv_rc=1
            fi
            if [ "$_uwrv_tight" = 1 ]; then
                rm -f "$_uwrv_sdir/.tight-flash" 2>/dev/null || _uwrv_rc=1
            fi
            if [ "$_uwrv_saved" = 1 ]; then
                if [ -z "$_uwrv_wid" ] || [ "$(update_ws_id "$_uwrv_work")" != "$_uwrv_wid" ] ||
                    ! update_ws_restore_snaps "$_uwrv_sdir" "$_uwrv_work"; then
                    _uwrv_rc=1
                fi
            fi
            ;;
        *) _uwrv_rc=1 ;;
    esac
    if [ "$_uwrv_rc" != 0 ]; then
        _uwrv_keep
        return 1
    fi
    if [ -n "$_uwrv_pid" ] && command -v proc_ref_alive >/dev/null 2>&1 &&
        ! proc_ref_alive "$_uwrv_pid" "$_uwrv_pstart"; then
        if [ -n "$_uwrv_lockd" ] && [ -d "$_uwrv_lockd" ] &&
            [ "$(cat "$_uwrv_lockd/pid" 2>/dev/null | tr -cd '0-9')" = "$_uwrv_pid" ]; then
            rm -rf "$_uwrv_lockd" 2>/dev/null || :
        fi
        if [ -n "$_uwrv_swlock" ] && [ -f "$_uwrv_swlock" ] &&
            [ "$(cat "$_uwrv_swlock" 2>/dev/null | tr -cd '0-9')" = "$_uwrv_pid" ]; then
            rm -f "$_uwrv_swlock" 2>/dev/null || :
        fi
    fi
    update_ws_clear_pending "$_uwrv_work" "$_uwrv_wid" "$_uwrv_ws" "$_uwrv_wsid" "$_uwrv_recorded_work" || return 1
    if [ "$_uwrv_ws" != "${UPDATE_WS_DIR:-}" ] && [ -n "$_uwrv_wsid" ]; then
        update_ws_reap_dir "$_uwrv_ws" "$_uwrv_wsid"
    fi
    if [ -n "$_uwrv_work" ] && [ "$_uwrv_work" != "$_uwrv_ws/work" ] && [ -n "$_uwrv_wid" ]; then
        update_ws_reap_dir "$_uwrv_work" "$_uwrv_wid"
    fi
    return 0
}
update_ws_reap_work() {
    update_ws_lease_ok || return 0
    if [ -f "$UPDATE_WORK_LOCK/work" ] && [ ! -L "$UPDATE_WORK_LOCK/work" ]; then
        _uwc_w=; _uwc_wid=
        read -r _uwc_w < "$UPDATE_WORK_LOCK/work" 2>/dev/null || :
        read -r _uwc_wid < "$UPDATE_WORK_LOCK/work_id" 2>/dev/null || :
        [ -z "$_uwc_w" ] || [ -z "$_uwc_wid" ] || [ "$_uwc_w" = "$(update_ws_journal_path work)" ] || update_ws_reap_dir "$_uwc_w" "$_uwc_wid"
        if [ -z "$_uwc_w" ] || [ ! -e "$_uwc_w" ]; then
            daemon_admit_write "$UPDATE_WORK_LOCK" "$UPDATE_WS_TOKEN" work "" 5 >/dev/null 2>&1 || :
            daemon_admit_write "$UPDATE_WORK_LOCK" "$UPDATE_WS_TOKEN" work_id "" 5 >/dev/null 2>&1 || :
        fi
    fi
    if [ -f "$UPDATE_WORK_LOCK/pkg_lock" ] && [ ! -L "$UPDATE_WORK_LOCK/pkg_lock" ] &&
        [ -f "$UPDATE_WORK_LOCK/pkg_owner" ] && [ ! -L "$UPDATE_WORK_LOCK/pkg_owner" ]; then
        _uwc_pl=; _uwc_po=
        read -r _uwc_pl < "$UPDATE_WORK_LOCK/pkg_lock" 2>/dev/null || :
        read -r _uwc_po < "$UPDATE_WORK_LOCK/pkg_owner" 2>/dev/null || :
        if [ -n "$_uwc_pl" ] && [ -n "$_uwc_po" ] &&
            command -v proc_ref_alive >/dev/null 2>&1 &&
            ! proc_ref_alive "${_uwc_po%%.*}" "${_uwc_po#*.}"; then
            # Serialize even if the worker has not renamed its private dir
            # yet. A failed drop may also report success but leave our token.
            daemon_admit_drop "$_uwc_pl" "$_uwc_po" >/dev/null 2>&1 || return 1
            if [ -d "$_uwc_pl" ]; then
                [ ! -L "$_uwc_pl" ] && [ -f "$_uwc_pl/tok" ] && [ ! -L "$_uwc_pl/tok" ] &&
                    [ "$(cat "$_uwc_pl/tok" 2>/dev/null)" != "$_uwc_po" ] || return 1
            fi
            daemon_admit_write "$UPDATE_WORK_LOCK" "$UPDATE_WS_TOKEN" pkg_lock "" 5 >/dev/null 2>&1 || :
            daemon_admit_write "$UPDATE_WORK_LOCK" "$UPDATE_WS_TOKEN" pkg_owner "" 5 >/dev/null 2>&1 || :
        fi
    fi
}
update_ws_clean() {
    [ "${UPDATE_WS_CREATED:-0}:${UPDATE_WS_KEEP:-0}" != 1:0 ] || update_ws_reap_dir "$UPDATE_WS_DIR" "$UPDATE_WS_ID"
    if [ "${UPDATE_WS_OWNER:-0}" = 1 ]; then
        update_ws_reap_work || return 1
        daemon_admit_drop "$UPDATE_WORK_LOCK" "$UPDATE_WS_TOKEN"; UPDATE_WS_OWNER=
    fi
}

# Keep at most the admitted bytes even if HTTP has no Content-Length. Drain
# one byte to detect overflow without ever writing it to the destination.
update_ws_capture() {
    head -c "$1" > "$2" && [ "$(dd bs=1 count=1 2>/dev/null | wc -c)" -eq 0 ]
}

# Раскладка хранилища: <store>/.enodia-bin-store (сентинел) + <store>/bin/<имя>.
#
# store_is_ours <каталог> — НАШ ли это каталог-хранилище. ЕДИНСТВЕННЫЙ ответ на вопрос, и
# спрашивают его ДВОЕ: разбор маркера ниже и сканирование накопителя (usb-offload.sh
# store_of_mount). Своя копия условия была у каждого, и они РАЗОШЛИСЬ на прежнем сентинеле:
# сканирование признавало легаси-каталог своим, маркер на него писался, а библиотека его
# отвергала ⇒ BIN_DIR оставался резидентным и «переезд» получал src == dst. Замерено на живом
# BE7000 01.09.2026: три бинаря были УДАЛЕНЫ (move_verified честно снёс исходник после того,
# как положил копию на его же место). Отсюда и правило: условие ОДНО, живёт у владельца имён.
# ПРЕЖНИЙ сентинел признаём тоже — ровно за этим он и заведён; каталог при этом работает под
# своим прежним ИМЕНЕМ, переносить его незачем (маркер несёт полный путь).
# Только builtin'ы: этот файл сорсят heal.sh (раз в минуту) и watchdog.sh (раз в две).
store_is_ours() {
    [ -n "$1" ] && [ -d "$1/bin" ] && [ ! -L "$1" ] && [ ! -L "$1/bin" ] || return 1
    [ -f "$1/$STORE_SENTINEL" ] && return 0
    [ -n "$STORE_SENTINEL_OLD" ] && [ -f "$1/$STORE_SENTINEL_OLD" ]
}

store_bin_identity() {
    store_is_ours "$1" && store_device "$1" rw >/dev/null || return 1
    _sbi_uuid=
    if [ -f "$1/.bin-store-id" ]; then
        [ ! -L "$1/.bin-store-id" ] && IFS= read -r _sbi_uuid < "$1/.bin-store-id" || return 1
    else
        IFS= read -r _sbi_uuid 2>/dev/null < /proc/sys/kernel/random/uuid &&
            lbl_commit "$1/.bin-store-id" "$_sbi_uuid" && sync || return 1
    fi
    case "$_sbi_uuid" in ''|*[!0-9a-f-]*) return 1 ;; esac
    [ "${#_sbi_uuid}" = 36 ] || return 1
    printf '%s\n' "$_sbi_uuid"
}

# Only installations with a marker need the mount owner on this hot path.
# An older store-only installation still resolves its existing external sentinel.
STORE_DIR=
STORE_RO_DIR=
BIN_DIR="$ENODIA_BIN"
if [ -f "$STORE_MARK" ]; then
    _store_root=
    read -r _store_root < "$STORE_MARK" 2>/dev/null || :
    # A full installation can return at a new automount point. Its code, state
    # and binaries travel together. The resident launcher verifies its receipt.
    _sr_here=${ENODIA_DIR%/*}
    if [ "$ENODIA_DIR" = "$_sr_here/enodia" ] &&
        [ "$ENODIA_STATE" = "$_sr_here/enodia-state" ] && [ "$ENODIA_BIN" = "$_sr_here/bin" ]; then
        _store_root=$_sr_here
    fi
    # Package scripts read the installed layout with their own receipt rules (1.7 only knew full-store IDs).
    if [ -n "${UN_HERE:-}" ] && [ -f "$UN_HERE/mount-lib.sh" ]; then . "$UN_HERE/mount-lib.sh"
    elif [ -n "${PI_HERE:-}" ] && [ -f "$PI_HERE/mount-lib.sh" ]; then . "$PI_HERE/mount-lib.sh"
    elif [ -f "$ENODIA_DIR/mount-lib.sh" ]; then . "$ENODIA_DIR/mount-lib.sh"; fi
    _store_uuid=
    if [ -f "$ENODIA_STATE/.bin-store-id" ]; then read -r _store_uuid < "$ENODIA_STATE/.bin-store-id"; fi
    if store_is_ours "$_store_root" &&
        { [ -z "$_store_uuid" ] || [ "$ENODIA_DIR" = "$_store_root/enodia" ] ||
            { command -v store_matches_layout >/dev/null 2>&1 && store_matches_layout "$_store_root" bins "$_store_uuid"; }; }; then
        if command -v store_device >/dev/null 2>&1; then
            if store_device "$_store_root" >/dev/null; then
                STORE_DIR="$_store_root"
            elif store_device "$_store_root" ro >/dev/null; then
                STORE_RO_DIR="$_store_root"
            fi
        elif [ "$_store_root" != /data/other/enodia-store ]; then
            STORE_DIR="$_store_root"
        fi
    fi
    [ -z "$STORE_DIR" ] || BIN_DIR="$STORE_DIR/bin"
    unset _store_root _sr_here _store_uuid
fi

# store_ready — доступно ли внешнее хранилище ПРЯМО СЕЙЧАС (смонтировано rw и наше).
# Отвечает на вопрос «есть ли куда предлагать переезд»: панель и движок спрашивают ЭТО, а не
# «воткнута ли флешка» — воткнутая, но не подготовленная нам не хранилище.
store_ready() { [ -n "$STORE_DIR" ]; }

# store_ro — активно, смонтировано и наше, но ядро перевело том в режим только чтения (ro).
store_ro() { [ -n "$STORE_RO_DIR" ]; }

# store_root — каталог-хранилище (пусто, если недоступно для записи); store_ro_root — если смонтировано ro.
store_root() { printf '%s' "$STORE_DIR"; }
store_ro_root() { printf '%s' "$STORE_RO_DIR"; }

# store_state — ЕДИНСТВЕННЫЙ ответ «в каком состоянии внешнее хранилище»: `none` (не включали) ·
# `ok` (включено и доступно для записи) · `ro` (включено и смонтировано только для чтения) ·
# `lost` (включено, а каталога нет — флешку вынули, не смонтировалась, сменили разметку).
# Композиция до 10.09.2026 жила КОПИЯМИ — в json движка и во фронте (siStoreFacts). Здесь она одна;
# спрашивающие берут готовое слово.
store_state() {
    if store_ready; then printf 'ok'
    elif store_ro; then printf 'ro'
    elif [ -f "$STORE_MARK" ]; then printf 'lost'
    else printf 'none'; fi
}

# Even a code-only swap needs the selected drive's identity for undo.
store_update_guard() {
    [ -f "$STORE_MARK" ] && [ ! -f "$ENODIA_BOOT/.full-store" ] || return 0
    case "$(store_state)" in
        lost) printf '[%s] СТОП: подключите накопитель с программами или выберите внутреннюю память в панели\n' "$1" ;;
        ro) printf '[%s] СТОП: накопитель с программами доступен только для чтения — восстановите запись и повторите обновление\n' "$1" ;;
        *) return 0 ;;
    esac
    return 1
}

# Direct consumers can be invoked after the store that serves the panel turns
# read-only. Its bin directory is never the fallback in that case.
BIN_RESIDENT="$ENODIA_BIN"
_bres_here=${ENODIA_DIR%/*}
if [ "$ENODIA_DIR" = "$_bres_here/enodia" ] && [ "$ENODIA_STATE" = "$_bres_here/enodia-state" ] &&
    [ "$ENODIA_BIN" = "$_bres_here/bin" ] && [ -f "$STORE_MARK" ] &&
    [ "$STORE_DIR/bin" != "$ENODIA_BIN" ]; then
    BIN_RESIDENT="${ENODIA_BOOT%/*}/enodia-bin"
fi
unset _bres_here

# --- SQUASHFS-XZ PROGRAM IMAGES (/tmp/enodia-img/<name>/<name>) ----------------------------
IMG_ROOT=${IMG_ROOT:-/tmp/enodia-img}
IMG_LOCK_PFX=${IMG_LOCK_PFX:-${IMG_ROOT}-lock}
IMG_LOG=${IMG_LOG:-/tmp/enodia-img.log}
IMG_FAIL_PFX=${IMG_FAIL_PFX:-${IMG_ROOT}-fail}
IMG_MOUNTS=${ENODIA_MOUNTS:-/proc/mounts}
IMG_FILESYSTEMS=${ENODIA_FILESYSTEMS:-/proc/filesystems}
IMG_DEV_DIR=${ENODIA_DEV_DIR:-/dev}

img_mounted() {
    [ -r "$IMG_MOUNTS" ] || return 1
    while read -r _imm_d _imm_m _imm_f _imm_r; do
        if [ "$_imm_m" = "$IMG_ROOT/$1" ] && [ "$_imm_f" = squashfs ]; then unset _imm_d _imm_m _imm_f _imm_r; return 0; fi
    done < "$IMG_MOUNTS"
    unset _imm_d _imm_m _imm_f _imm_r; return 1
}

img_host_capable() {
    IMG_WHY=; _ihc_sq=0
    if [ -r "$IMG_FILESYSTEMS" ]; then
        while read -r _ihc_a _ihc_b _ihc_r; do
            if [ "$_ihc_a" = squashfs ] || [ "$_ihc_b" = squashfs ]; then _ihc_sq=1; break; fi
        done < "$IMG_FILESYSTEMS"
    fi
    unset _ihc_a _ihc_b _ihc_r
    if [ "$_ihc_sq" != 1 ]; then unset _ihc_sq; IMG_WHY="ядро без squashfs (/proc/filesystems)"; return 1; fi
    unset _ihc_sq
    if [ -c "$IMG_DEV_DIR/loop-control" ] || { [ "$IMG_DEV_DIR" != /dev ] && [ -e "$IMG_DEV_DIR/loop-control" ]; }; then return 0; fi
    for _ihc_l in "$IMG_DEV_DIR"/loop[0-9]*; do
        if [ -b "$_ihc_l" ] || { [ "$IMG_DEV_DIR" != /dev ] && [ -e "$_ihc_l" ]; }; then unset _ihc_l; return 0; fi
    done
    unset _ihc_l; IMG_WHY="ядро без loop-устройств (/dev/loop*)"; return 1
}

_img_timeout() {   # $1 = secs, $2... = cmd (BusyBox 1.25 -t vs GNU/newer BusyBox)
    _it_s=$1; shift
    if timeout -t 1 true >/dev/null 2>&1; then timeout -t "$_it_s" "$@"
    elif command -v timeout >/dev/null 2>&1; then timeout "$_it_s" "$@"
    else "$@"; fi
}
img_version_ok() {   # $1 = program name, $2 = executable path
    case "$1" in
        trusttunnel-client) _ivo_a=--version; _ivo_re='trusttunnel_client [0-9]' ;;
        hysteria)           _ivo_a=version;   _ivo_re='Version:[[:space:]]*v?[0-9]' ;;
        xray)               _ivo_a=version;   _ivo_re='Xray [0-9]' ;;
        *)                  _ivo_a=version;   _ivo_re='.' ;;
    esac
    # A ceiling against a hang, not a measure of the start: the process ends by itself. The first run from an xz
    # image decompresses the whole binary: BE3600 took 5.06 s from RAM (16.12.2026), more from flash; 5 s refused a good image.
    _ivo_out=$(_img_timeout 60 "$2" "$_ivo_a" 2>&1)
    [ "$?" = 0 ] && printf '%s\n' "$_ivo_out" | grep -qE "$_ivo_re"
    _ivo_ok=$?; unset _ivo_a _ivo_re _ivo_out; return "$_ivo_ok"
}

img_probe() {   # D3 fact probe: $1 = name, $2 = .sqfs path -> 0 pass, 1 fail (reason in IMG_WHY)
    IMG_WHY=; IMG_VERDICT=
    img_host_capable || return 1
    if [ ! -f "$2" ] || [ -L "$2" ]; then IMG_WHY="нет файла образа"; return 1; fi
    if [ "$(head -c 4 "$2" 2>/dev/null)" != hsqs ]; then IMG_WHY="файл не образ squashfs (magic)"; return 1; fi
    _ip_dir=$(umask 077; mktemp -d /tmp/enodia-img-probe.XXXXXX 2>/dev/null) || { IMG_WHY="не создать каталог для пробы образа в /tmp"; return 1; }
    _ip_err=$(mount -o loop,ro -t squashfs "$2" "$_ip_dir" 2>&1)
    if [ "$?" != 0 ]; then
        rmdir "$_ip_dir" 2>/dev/null || :
        IMG_VERDICT=deny; IMG_WHY="mount отказал${_ip_err:+: $_ip_err}"; unset _ip_dir _ip_err; return 1
    fi
    _ip_rc=0
    if [ ! -x "$_ip_dir/$1" ]; then IMG_VERDICT=deny; IMG_WHY="в образе нет исполняемого $1"; _ip_rc=1
    elif ! img_version_ok "$1" "$_ip_dir/$1"; then IMG_VERDICT=deny; IMG_WHY="$1 version не прошёл (неподдерживаемый BCJ или битый образ)"; _ip_rc=1; fi
    umount "$_ip_dir" 2>/dev/null || umount -l "$_ip_dir" 2>/dev/null || _ip_rc=1
    rmdir "$_ip_dir" 2>/dev/null || :
    unset _ip_dir _ip_err; return "$_ip_rc"
}

_img_admit() {
    if command -v daemon_admit_try >/dev/null 2>&1; then "$@"
    elif [ -f "$ENODIA_DIR/daemon-lib.sh" ]; then sh -c '. "$1" && shift && "$@"' _ "$ENODIA_DIR/daemon-lib.sh" "$@"
    else return 1; fi
}

IMG_LOCK_HELD=""; IMG_LOCK_TOK=""
img_lock_take() {   # $1 = name, [$2 = wait secs (default 10)]; re-entrant when already held
    if [ "${IMG_LOCK_HELD:-}" = "$1" ] && [ -n "${IMG_LOCK_TOK:-}" ]; then return 0; fi
    _ilt_st=$(_img_admit proc_start_id "$$") && [ -n "$_ilt_st" ] || return 1
    _ilt_tok="$$.$_ilt_st"; _ilt_w=0; _ilt_max=${2:-10}
    while ! _img_admit daemon_admit_try "${IMG_LOCK_PFX}.$1" '' "$_ilt_tok" nosleep proc-ref; do
        [ "$_ilt_w" -ge "$_ilt_max" ] && { unset _ilt_st _ilt_tok _ilt_w _ilt_max; return 1; }
        _ilt_w=$((_ilt_w + 1)); sleep 1
    done
    IMG_LOCK_HELD="$1"; IMG_LOCK_TOK="$_ilt_tok"; unset _ilt_st _ilt_tok _ilt_w _ilt_max; return 0
}
img_lock_drop() {
    if [ "${IMG_LOCK_HELD:-}" = "$1" ] && [ -n "${IMG_LOCK_TOK:-}" ]; then
        _img_admit daemon_admit_drop "${IMG_LOCK_PFX}.$1" "$IMG_LOCK_TOK" >/dev/null 2>&1 || :
        IMG_LOCK_HELD=""; IMG_LOCK_TOK=""
    fi
    return 0
}

# Timestamp equality alone misses atomic replacements on coarse filesystems.
img_id() { stat -c '%d:%i:%s:%Y' "$1" 2>/dev/null; }
img_gen_ok() {
    [ -r "$IMG_ROOT/.gen.$1" ] && [ -x "$IMG_ROOT/$1/$1" ] && img_mounted "$1" &&
        IFS= read -r _igo_gen < "$IMG_ROOT/.gen.$1" &&
        _igo_id=$(stat -c '%d:%i:%s:%Y' "$2" 2>/dev/null) && [ -n "$_igo_id" ] && [ "$_igo_gen" = "$2 $_igo_id" ]
}

_img_dir_prepare() {
    _idp_me=$(id -u 2>/dev/null)
    if [ -L "$IMG_ROOT" ] || { [ -e "$IMG_ROOT" ] && { [ ! -d "$IMG_ROOT" ] || [ "$(stat -c %u "$IMG_ROOT" 2>/dev/null)" != "$_idp_me" ]; }; }; then
        _idp_q=$(mktemp -d /tmp/enodia-img-foreign.XXXXXX 2>/dev/null) && mv -f "$IMG_ROOT" "$_idp_q/" 2>/dev/null || { unset _idp_me _idp_q; return 1; }
        unset _idp_q
    fi
    [ -d "$IMG_ROOT" ] || mkdir -m 755 "$IMG_ROOT" 2>/dev/null || { unset _idp_me; return 1; }
    if [ -L "$IMG_ROOT/$1" ] || { [ -e "$IMG_ROOT/$1" ] && [ ! -d "$IMG_ROOT/$1" ]; }; then
        rm -f "$IMG_ROOT/$1" 2>/dev/null || { unset _idp_me; return 1; }
    fi
    [ -d "$IMG_ROOT/$1" ] || mkdir -m 755 "$IMG_ROOT/$1" 2>/dev/null || { unset _idp_me; return 1; }
    unset _idp_me; return 0
}

_img_fail_note() {   # $1 = name, $2 = image file, $3 = reason (logged once per boot)
    if [ ! -f "${IMG_FAIL_PFX}.$1" ]; then
        printf '%s\n' "$3" > "${IMG_FAIL_PFX}.$1" 2>/dev/null || :
        printf '[%s] %s: не смонтирован образ (%s -> %s/%s): %s\n' \
            "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)" "$1" "$2" "$IMG_ROOT" "$1" "$3" >> "$IMG_LOG" 2>/dev/null || :
    fi
}

# Writers pass the published path under the lock. A generation becomes visible to
# readers (including the restarting transport) only after its executable passed.
img_mount_locked() {
    IMG_WHY="не удалось подготовить точку монтирования"
    [ "$IMG_LOCK_HELD" = "$1" ] && [ -f "$2" ] || return 1
    img_gen_ok "$1" "$2" && { IMG_WHY=; return 0; }
    img_unmount "$1" && _img_dir_prepare "$1" || return 1
    _iml_id=$(img_id "$2") && [ -n "$_iml_id" ] || return 1
    _iml_err=$(mount -o loop,ro -t squashfs "$2" "$IMG_ROOT/$1" 2>&1) &&
        img_mounted "$1" && [ -x "$IMG_ROOT/$1/$1" ] && img_version_ok "$1" "$IMG_ROOT/$1/$1" &&
        [ "$_iml_id" = "$(img_id "$2")" ] &&
        printf '%s %s\n' "$2" "$_iml_id" > "$IMG_ROOT/.gen.$1" && { IMG_WHY=; return 0; }
    img_unmount "$1"
    IMG_WHY=${_iml_err:-не прошла проверка образа $1}
    _img_fail_note "$1" "$2" "$IMG_WHY"
    return 1
}
img_ensure() {
    img_capable "$1" || return 1
    _bin_locate "$1"
    [ "$_BL_FORM" = image ] || return 1
    img_gen_ok "$1" "$_BL_FILE" && return 0
    _ie_mine=0
    if [ "$IMG_LOCK_HELD" != "$1" ]; then
        img_lock_take "$1" || return 1
        _ie_mine=1
    fi
    _bin_locate "$1"
    [ "$_BL_FORM" = image ] && img_mount_locked "$1" "$_BL_FILE"
    _ie_rc=$?
    [ "$_ie_mine" != 1 ] || img_lock_drop "$1"
    return "$_ie_rc"
}

img_unmount() {   # reports failure honestly (refuses without lock or if mount remains)
    _iu_n=$1; _iu_mine=0
    if [ "${IMG_LOCK_HELD:-}" != "$_iu_n" ]; then
        img_lock_take "$_iu_n" || { unset _iu_n _iu_mine; return 1; }
        _iu_mine=1
    fi
    _iu_rc=0
    if img_mounted "$_iu_n"; then
        if ! { umount "$IMG_ROOT/$_iu_n" 2>/dev/null || umount -l "$IMG_ROOT/$_iu_n" 2>/dev/null; } || img_mounted "$_iu_n"; then
            _iu_rc=1
        fi
    fi
    if [ "$_iu_rc" = 0 ]; then
        rm -f "$IMG_ROOT/.gen.$1" 2>/dev/null || _iu_rc=1
        rmdir "$IMG_ROOT/$_iu_n" 2>/dev/null || :
    fi
    [ "$_iu_mine" != 1 ] || img_lock_drop "$_iu_n"
    unset _iu_n _iu_mine
    return "$_iu_rc"
}

img_sync_mounts() {
    for _ism_n in $IMG_BINS; do
        if img_mounted "$_ism_n" || [ -f "$IMG_ROOT/.gen.$_ism_n" ]; then
            img_lock_take "$_ism_n" || return 1
            _bin_locate "$_ism_n"
            if [ "$_BL_FORM" != image ] || ! img_gen_ok "$_ism_n" "$_BL_FILE"; then
                img_unmount "$_ism_n" || { img_lock_drop "$_ism_n"; return 1; }
            fi
            img_lock_drop "$_ism_n"
        fi
    done
    unset _ism_n; return 0
}

img_unmount_all() {
    _iua_rc=0
    for _iua_n in $IMG_BINS; do img_unmount "$_iua_n" || _iua_rc=1; done
    if [ -r "$IMG_MOUNTS" ]; then
        _iua_list=
        while read -r _iua_dev _iua_mp _iua_fs _iua_rest; do
            case "$_iua_mp" in "$IMG_ROOT"/*) _iua_list="$_iua_list $_iua_mp" ;; esac
        done < "$IMG_MOUNTS"
        for _iua_mp in $_iua_list; do
            if umount "$_iua_mp" 2>/dev/null || umount -l "$_iua_mp" 2>/dev/null; then rmdir "$_iua_mp" 2>/dev/null || :; else _iua_rc=1; fi
        done
        unset _iua_list _iua_dev _iua_mp _iua_fs _iua_rest
    fi
    rm -f "$IMG_ROOT"/.gen.* 2>/dev/null || :; rmdir "$IMG_ROOT" 2>/dev/null || :
    unset _iua_n; return "$_iua_rc"
}

img_mount_all() {
    for _ima_n in $IMG_BINS; do
        _bin_locate "$_ima_n"
        if [ "$_BL_FORM" = image ]; then img_ensure "$_ima_n" >/dev/null 2>&1 || :; fi
    done
    unset _ima_n; return 0
}

# Parse one `ls -l <proc>/[0-9]*/exe` snapshot for live/detached image processes: `<pid> <name>`.
img_procs_from_ls() {   # $1 = proc dir; argv fallback only for IMG_BINS basenames outside BIN_RESIDENT/BIN_DIR
    _ipl_root=${IMG_ROOT:-/tmp/enodia-img}; _ipl_proc=${1:-/proc}
    while read -r _ipl_line; do
        _ipl_line=${_ipl_line%" (deleted)"}
        case "$_ipl_line" in *' -> '*) ;; *) continue ;; esac
        _ipl_tgt=${_ipl_line#*' -> '}; _ipl_lhs=${_ipl_line%%' -> '*}; _ipl_lhs=${_ipl_lhs##* }
        _ipl_pid=${_ipl_lhs#"$_ipl_proc/"}; _ipl_pid=${_ipl_pid%/exe}
        case "$_ipl_pid" in ''|*[!0-9]*) continue ;; esac
        _ipl_nm=
        case "$_ipl_tgt" in
            "$_ipl_root"/*/*) _ipl_b=${_ipl_tgt##*/}; img_capable "$_ipl_b" && _ipl_nm=$_ipl_b ;;
            "$BIN_RESIDENT"/*|"$BIN_DIR"/*) ;;
            *) _ipl_b=${_ipl_tgt##*/}
               if img_capable "$_ipl_b" && [ -r "$_ipl_proc/$_ipl_pid/cmdline" ]; then
                   _ipl_a0=$(tr '\000' '\n' 2>/dev/null < "$_ipl_proc/$_ipl_pid/cmdline" | head -n 1)
                   case "$_ipl_a0" in "$_ipl_root"/*/*) _ipl_nm=${_ipl_a0##*/} ;; esac
               fi ;;
        esac
        [ -n "$_ipl_nm" ] && printf '%s %s\n' "$_ipl_pid" "$_ipl_nm"
    done
    unset _ipl_root _ipl_proc _ipl_line _ipl_tgt _ipl_lhs _ipl_pid _ipl_nm _ipl_b _ipl_a0; return 0
}

# A running program can outlive a swap. Use the same argv fallback as the
# update engine when a lazy detach leaves exe outside the mount tree.
bin_proc_form() {   # /proc/pid, exe target; sets BIN_PROC_NAME and BIN_PROC_FORM
    _bpf_exe=${2% (deleted)}
    BIN_PROC_NAME=${_bpf_exe##*/}; BIN_PROC_FORM=
    img_capable "$BIN_PROC_NAME" || return 1
    case "$_bpf_exe" in
        "$BIN_RESIDENT/$BIN_PROC_NAME"|"$BIN_DIR/$BIN_PROC_NAME") BIN_PROC_FORM=upx ;;
        "$IMG_ROOT/$BIN_PROC_NAME/$BIN_PROC_NAME") BIN_PROC_FORM=image ;;
        *) [ "$(printf '%s/exe -> %s\n' "$1" "$_bpf_exe" | img_procs_from_ls "${1%/*}")" = "${1##*/} $BIN_PROC_NAME" ] || return 1
           BIN_PROC_FORM=image ;;
    esac
}

# One form selector for the resolver, mover and reconciliation.
_bin_dir_key() {
    _BD_KEY=
    if img_capable "$2" && [ -f "$1/$2.sqfs" ]; then _BD_KEY=$2.sqfs
    elif [ -f "$1/$2" ]; then _BD_KEY=$2; fi
}
bin_dir_key() { _bin_dir_key "$@"; printf '%s' "$_BD_KEY"; }

_bin_locate() {
    _BL_FORM=upx; _BL_WHERE=; _BL_FILE=$BIN_RESIDENT/$1
    if [ "$BIN_DIR" != "$ENODIA_BIN" ]; then
        _bin_dir_key "$BIN_DIR" "$1"
        if [ "$_BD_KEY" = "$1.sqfs" ] || bin_use_store "$1"; then
            _BL_FILE=$BIN_DIR/$_BD_KEY; _BL_WHERE=store
        fi
    fi
    if [ -z "$_BL_WHERE" ]; then
        _bin_dir_key "$BIN_RESIDENT" "$1"
        if [ "$_BD_KEY" = "$1.sqfs" ]; then _BL_FILE=$BIN_RESIDENT/$_BD_KEY; _BL_WHERE=router
        elif [ -x "$_BL_FILE" ]; then _BL_WHERE=router; fi
    fi
    case "$_BL_FILE" in *.sqfs) _BL_FORM=image ;; esac
    return 0
}

bin_file() { _bin_locate "$1"; printf '%s' "$_BL_FILE"; }
bin_form() { _bin_locate "$1"; [ -z "$_BL_WHERE" ] || printf '%s' "$_BL_FORM"; }

# bin_path <имя> — путь, по которому бинарь НАДО ЗАПУСКАТЬ. Хранилище имеет приоритет; если
# стоит образ `<имя>.sqfs`, отдаёт `/tmp/enodia-img/<имя>/<имя>` и идемпотентно монтирует его
# (без форков, когда уже смонтирован); при сбое монтирования путь неисполняем, причина в логе
# раз за загрузку. Нет файла там (или хранилища вовсе) — резидентный путь, даже если и его нет.
#
# ГРАБЛЯ (set -e, install.sh): условие вынесено в `if`, а НЕ в `[ … ] && printf`.
# Цепочка `&&` как простая команда пробрасывает код 1 наружу и роняет вызывающего под set -e —
# ровно этим когда-то обрывался purge-alt.
bin_use_store() {
    [ "$BIN_DIR" != "$ENODIA_BIN" ] && [ -x "$BIN_DIR/$1" ] || return 1
    # Fall back to a runnable resident ByeDPI. If neither copy can run, still report the installed copy.
    bin_check_exec "$1" "$BIN_DIR/$1" || ! bin_check_exec "$1" "$ENODIA_BIN/$1"
}

bin_path_v() {   # bin_path into BIN_P: no fork for a plain file and for an image already mounted
    _bin_locate "$1"
    if [ "$_BL_FORM" != image ]; then BIN_P=$_BL_FILE; return 0; fi
    if img_gen_ok "$1" "$_BL_FILE"; then BIN_P=$IMG_ROOT/$1/$1; return 0; fi
    BIN_P=$(bin_path "$1")
}
bin_path() {
    _bin_locate "$1"
    if [ "$_BL_FORM" = image ]; then
        img_ensure "$1" >/dev/null 2>&1 || { printf '%s/.unavailable/%s' "$IMG_ROOT" "$1"; return 1; }
        printf '%s/%s/%s' "$IMG_ROOT" "$1" "$1"
    else
        printf '%s' "$_BL_FILE"
    fi
}

# bin_where <имя> — `store` | `router` | пусто (бинаря нет вовсе). Для диагностики и панели:
# им нужен не путь, а место жительства. Отдельная функция, чтобы никто не парсил bin_path.
bin_where() {
    _bin_locate "$1"
    printf '%s' "$_BL_WHERE"
}

# bin_on_store <имя> — лежит ли бинарь на ВНЕШНЕМ НАКОПИТЕЛЕ (0 = да). Это НЕ то же, что
# bin_where, и разница поймана на живом BE7000 01.09.2026: bin_where отвечает «в каталоге-
# ХРАНИЛИЩЕ ли он», а в раскладке `full` на накопитель уехал САМ $ENODIA_BIN — каталоги там
# совпадают, и bin_where честно печатает «router» ПРО ФАЙЛ НА ФЛЕШКЕ. Кто спрашивает про
# НОСИТЕЛЬ (сроки старта демона — daemon-lib.sh: с накопителя 8-МБ бинарь читается 18 с), обязан
# спрашивать про ТОМ, а не про каталог. Спрашиваем про ФАЙЛ-НОСИТЕЛЬ (`bin_file`), а не про
# точку монтирования образа (`/tmp/enodia-img/...` всегда tmpfs/squashfs, вне /data).
# Метод тот же, что у packages.sh::disk_on_store (там вопрос соседний — «куда ляжет НОВЫЙ файл»):
# сравниваем точку монтирования с точкой БУТСТРАПА, а не с литералом `/data`, — на BE10000 `/data`
# и `/data/usr` РАЗНЫЕ тома, и сравнение с литералом объявило бы накопителем собственный флеш.
bin_on_store() { path_on_store "$(bin_file "$1")"; }
# path_on_store <path> — does this path live on the EXTERNAL drive (0 = yes): the question behind bin_on_store, asked of any path.
# The snapshots of lists and geo categories carry a cap that is the router FLASH's, not the list's (lists-lib.sh::snap_room): in the
# layout `full` they live on the drive, and the cap made a 29-GB drive refuse a 10-MB snapshot (BE7000, 26.10.2026).
path_on_store() {
    _bos_b=$(fs_mount "$1")
    _bos_r=$(fs_mount "${ENODIA_BOOT:-/data/usr/app/enodia-boot}")
    [ -n "$_bos_b" ] && [ -n "$_bos_r" ] && [ "$_bos_b" != "$_bos_r" ]
}

# ЧТО ВООБЩЕ МОЖНО выносить — БЕЛЫЙ список, а не «всё, кроме awg». Направление важно: новый
# бинарь по умолчанию РЕЗИДЕНТЕН, пока кто-то осознанно не решит, что он переживёт жизнь на
# съёмном носителе. Чёрный список молча уносил бы на флешку каждую новинку.
#
# Здесь ровно те пятеро, ради которых фича и затевалась: xray 8.2 + hysteria 5.2 = 13.4 МБ из
# 14.3, и все пятеро — «листья», чьё отсутствие уже обработано (transport_ready → fail-open).
# Остальные резидентны СОЗНАТЕЛЬНО, хотя технически съехали бы:
#   * amneziawg-go/awg — база: поднимается раньше любого монтирования, несёт awgs0 «доступа
#     домой», служит последним рубежом failover. Выдернул флешку — чиниться будет нечем;
#   * panel-tls — единственный вход снаружи (HTTPS). Выдернул флешку — и потерял доступ ровно
#     тогда, когда он нужнее всего, а выигрыш 0.28 МБ;
#   * https-dns-proxy/dot-proxy — 0.90 МБ на двоих (arm64 подорожал 0.02 → 0.58 МБ, когда ушёл
#     на статик): всё равно 6% набора, а лишняя точка отказа на пути DNS не нужна даже при том,
#     что doh_apply_dns умеет откатываться.
STORE_MOVABLE="xray hysteria trusttunnel-client usque hev byedpi nfqws"

store_movable() { case " $STORE_MOVABLE " in *" $1 "*) return 0 ;; esac; return 1; }

# Programs that also ship as a loop-mounted squashfs-xz image (`<name>.sqfs.user`).
# Kept right next to STORE_MOVABLE: a new program with an image form = one word here.
# amneziawg-go/awg stay UPX so the base carrier never depends on loop mounts.
IMG_BINS="xray hysteria trusttunnel-client"

img_present() { img_capable "$1" && { [ -f "$BIN_RESIDENT/$1.sqfs" ] || [ -f "$BIN_DIR/$1.sqfs" ] || img_mounted "$1"; }; }
img_capable() { case " $IMG_BINS " in *" $1 "*) return 0 ;; esac; return 1; }

# --- КТО ИЗ НИХ ОСТАЁТСЯ НА РОУТЕРЕ — ПОИМЁННО ----------------------------------------------
# STORE_MOVABLE отвечает на вопрос ПРОЕКТА: «кого вообще допустимо селить на съёмный носитель».
# Здесь второй вопрос, ПОЛЬЗОВАТЕЛЬСКИЙ: «кого из них не выносить именно у меня». Глобальным
# тумблером он не выражался вовсе — маркер .bin-store один на всех, уезжали либо все пятеро,
# либо никто, и просьба «на флешку только xray» кнопкой не набиралась. Ручной обход тоже не
# работал: bin_prune держит инвариант «копия РОВНО одна», и следующее обновление снова клало
# файл на накопитель — снаружи это выглядело как «обновил, и настройка сама сбросилась».
#
# ФАЙЛ — НАМЕРЕНИЕ, А НЕ ФАКТ. «Где лежит» по-прежнему отвечает bin_path по наличию -x, поэтому
# закрепление законно записать и при выдернутой флешке: оно сработает при следующем включении.
# Ровно та же граница, что у transport.sh между «configured» и «ready».
#
# ЧИТАЕМ БЕЗ ФОРКОВ. Этот файл сорсят heal.sh (раз в минуту) и watchdog.sh (раз в две) — по той
# же причине, по которой ниже разбор STORE_MARK идёт без подоболочки. Отсюда builtin-цикл вместо
# $(cat) и гард «[ -f ]»: на роутере без закреплений не тратится ни одного форка.
# Хвост «|| [ -n "$_bk" ]» обязателен: busybox «while read» ТЕРЯЕТ последнюю строку, если её не
# завершает перевод строки (наш писатель его ставит, но файл могли поправить руками).
# CR внутри строки сделает имя непохожим на закреплённое ⇒ бинарь уедет на накопитель. Это отказ
# в сторону ПРЕЖНЕГО поведения, а не в сторону мёртвого пути, — так и задумано.
KEEP_MARK="$ENODIA_STATE/.bin-keep"     # по имени в строке; пишет usb-offload.sh place
BIN_KEEP=
if [ -f "$KEEP_MARK" ]; then
    while read -r _bk || [ -n "$_bk" ]; do
        case "$_bk" in ''|'#'*) continue ;; esac
        BIN_KEEP="$BIN_KEEP $_bk"
    done < "$KEEP_MARK"
    unset _bk
fi

# bin_pinned <имя> — закреплён ли бинарь за роутером ЯВНЫМ решением человека.
bin_pinned() { case " $BIN_KEEP " in *" $1 "*) return 0 ;; esac; return 1; }

# bin_deps <имя> — кто ОБЯЗАН жить рядом, иначе закрепление бессмысленно.
# hev (tun2socks) — общая несущая ВСЕХ трёх альтов: xray/hysteria/byedpi отдают socks, а
# tun-интерфейс поднимает hev, и закреплённый на роутере альт без hev всё равно не встанет
# тогда, когда флешки не окажется. Замер на BE7000 (20-МБ флеш): вернуть xray физически можно
# ТОЛЬКО вместе с hev и ТОЛЬКО в одиночку — после этого над резервом остаётся 192 КБ.
# Список ЖИВЁТ ЗДЕСЬ, рядом со STORE_MOVABLE: его спрашивают и движок оффлоада, и панель.
bin_deps() { case "$1" in xray|hysteria|byedpi) printf 'hev' ;; esac; }

# bin_dest <имя> — КУДА КЛАСТЬ новый бинарь (установка, обновление, миграция). Пара к bin_path:
# тот отвечает «откуда запускать» по факту, этот — «где место» по политике. Разные вопросы:
# хранилище может быть готово, а бинаря на нём ещё нет.
bin_dest() {
    if store_ready && store_movable "$1" && ! bin_pinned "$1"; then
        printf '%s' "$BIN_DIR/$1"
    else
        printf '%s/%s' "$BIN_RESIDENT" "$1"
    fi
}

# bin_prune <имя> [image|upx] — снести копию, лежащую НЕ по bin_dest, и парную форму
# (UPX при установленном образе или образ при установленном UPX). Инвариант D4: на программу
# ровно одна копия (`<name>` ИЛИ `<name>.sqfs`, в одном месте).
bin_prune() (
    _bd=$(bin_dest "$1")
    _bpn_name=$1   # for the EXIT trap: ash runs it after the function's $1 is gone
    if img_present "$1"; then
        [ "$IMG_LOCK_HELD" = "$1" ] || { img_lock_take "$1" || exit 1; trap 'img_lock_drop "$_bpn_name"' EXIT; }
        if [ "$2" = image ] || { [ -z "$2" ] && [ ! -x "$_bd" ]; }; then
            _bd=$_bd.sqfs
            img_mount_locked "$1" "$_bd" || exit 1
        else
            bin_check_exec "$1" "$_bd" && img_version_ok "$1" "$_bd" && img_unmount "$1" || exit 1
        fi
    else
        [ "$2" != image ] && bin_check_exec "$1" "$_bd" || exit 1
    fi
    for _bp_d in "$BIN_RESIDENT" "$BIN_DIR"; do
        [ "$_bp_d" = "$BIN_RESIDENT" ] || store_ready || continue
        for _bp_file in "$_bp_d/$1" "$_bp_d/$1.sqfs"; do
            [ "$_bp_file" = "$_bd" ] || rm -f "$_bp_file" || exit 1
        done
    done
    [ -f "$_bd" ]
)

# The manifest owner supplies the closed list of program names and a byte verdict.
# Look at both copies: bin_path would hide the flash copy behind a USB executable.
store_purge_dir() {   # $1 = owned bin directory, $2 = keep callback, then names
    [ -d "$1" ] || return 0
    [ ! -L "$1" ] || { echo "soft-float: linked bin directory skipped: $1" >&2; return 1; }
    _spd_dir=$1; _spd_keep=$2; shift 2
    for _spd_name do
        for _spd_sfx in "" ".sqfs"; do
            if [ "$_spd_sfx" = ".sqfs" ]; then img_capable "$_spd_name" || continue; fi
            _spd_key="${_spd_name}${_spd_sfx}"
            _spd_path="$_spd_dir/$_spd_key"
            if [ ! -L "$_spd_path" ]; then
                [ -f "$_spd_path" ] || continue
                if "$_spd_keep" "$_spd_key" "$_spd_path"; then continue
                elif [ "$?" != 1 ]; then
                    echo "soft-float: cannot read digest: $_spd_path" >&2; return 1
                fi
            fi
            _spd_lk=0
            if [ "$_spd_sfx" = ".sqfs" ]; then
                [ "$IMG_LOCK_HELD" = "$_spd_name" ] || { img_lock_take "$_spd_name" || return 1; _spd_lk=1; }
                img_unmount "$_spd_name" || { [ "$_spd_lk" != 1 ] || img_lock_drop "$_spd_name"; return 1; }
            fi
            rm -f "$_spd_path" || { [ "$_spd_lk" != 1 ] || img_lock_drop "$_spd_name"; return 1; }
            [ "$_spd_lk" != 1 ] || img_lock_drop "$_spd_name"
            echo "soft-float: removed incompatible binary: $_spd_path"
            _sp_changed=1
        done
    done
}

store_purge_bins() {   # optional USB root about to be admitted; otherwise sweep the current layout
    _sp_root=$1; shift
    _sp_changed=0; _sp_rc=0
    if [ -z "$_sp_root" ]; then
        # In full layout the resident bin directory itself is on the store.
        if [ "${ENODIA_DIR##*/}" = enodia ] && [ "$ENODIA_BIN" = "${ENODIA_DIR%/*}/bin" ]; then
            _sp_root=${ENODIA_BIN%/*}
        else
            store_purge_dir "$ENODIA_BIN" "$@" || _sp_rc=1
            _sp_root=$STORE_DIR
        fi
    fi
    if [ -n "$_sp_root" ]; then
        if [ ! -L "$_sp_root" ] && store_is_ours "$_sp_root"; then
            store_purge_dir "$_sp_root/bin" "$@" || _sp_rc=1
        else
            echo "soft-float: purge skipped (storage ownership unconfirmed): $_sp_root" >&2
            _sp_rc=1
        fi
    fi
    [ "$_sp_changed" = 0 ] || sync 2>/dev/null
    return "$_sp_rc"
}

# bin_install <source> <name> verifies the actual destination inode before replacing any working copy.
# Same-volume staging only renames. Isolate the candidate from migration and older cleaners' top-level '*.new' glob.
bin_install() {
    _bid=$(bin_dest "$2")
    mkdir -p "${_bid%/*}" 2>/dev/null || return 1
    if [ "$2" = byedpi ]; then harden_bin_access "${_bid%/*}"; fi
    bin_reap_install_junk "${_bid%/*}"
    _bidir=$(mktemp -d "${_bid%/*}/.enodia-bin-install.$$.XXXXXX") || return 1
    _bistage="$_bidir/$2"
    if [ "$2" = byedpi ]; then chmod a+x "$_bidir" 2>/dev/null || :; fi
    _bimoved=0
    if fs_same_volume "$1" "${_bid%/*}"; then
        mv -f "$1" "$_bistage" 2>/dev/null || { rmdir "$_bidir" 2>/dev/null; return 1; }
        _bimoved=1
    else
        cp "$1" "$_bistage" 2>/dev/null || { rm -f "$_bistage" 2>/dev/null; rmdir "$_bidir" 2>/dev/null; return 1; }
    fi
    if ! { bin_exec_mode "$_bistage" && bin_check_exec "$2" "$_bistage" && mv -f "$_bistage" "$_bid"; }; then
        if [ "$_bimoved" = 1 ]; then mv -f "$_bistage" "$1" 2>/dev/null; else rm -f "$_bistage" 2>/dev/null; fi
        rmdir "$_bidir" 2>/dev/null || :
        return 1
    fi
    [ "$_bimoved" = 1 ] || rm -f "$1" 2>/dev/null || :
    rmdir "$_bidir" 2>/dev/null || :
    unset _bid _bidir _bistage _bimoved
    bin_prune "$2" upx
}
