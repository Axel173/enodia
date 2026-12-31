#!/bin/sh
# mount-lib.sh — ЕДИНСТВЕННЫЙ ответ на вопрос «где сейчас наше хранилище на накопителе и как
# сделать его доступным». Третий в семье: store-lib.sh отвечает «где лежит бинарь»,
# usb-offload.sh делает так, чтобы ответ был правдой, а этот — находит и монтирует сам носитель.
#
# ЗАЧЕМ ОТДЕЛЬНЫМ ФАЙЛОМ. Потребителей стало ДВА, и живут они в РАЗНЫХ каталогах:
#   * usb-offload.sh — движок в $ENODIA_DIR (каталог кода, обновление заменяет его целиком);
#   * boot.sh — резидентный бутстрап на /data, который в режиме `full` обязан смонтировать
#     накопитель ДО того, как узнает, где вообще лежит код.
# Вторая копия перебора кандидатов и `try_mount` на /data была бы копией, которая разъедется
# при первой же правке, — ровно тот класс багов, что стоил трёх бинарей на живом BE7000
# 01.09.2026 (два ответа на «наш ли это каталог», см. store-lib.sh::store_is_ours).
#
# ЧТО ЗДЕСЬ НЕ ЖИВЁТ: маркер `.bin-store`, закрепления и переезд файлов — это движок. Здесь
# только «найти носитель и подать его смонтированным». Поиск НЕ пишет ничего, кроме самих
# монтирований: решение «считать ли это хранилищем навсегда» принимает вызыватель.
#
# Store discovery needs store-lib.sh for layout names and sentinel checks.
# Mount facts and the cleanup guard can also be loaded independently.
#   if [ -f "$D/store-lib.sh" ]; then . "$D/store-lib.sh"; fi
#   if [ -f "$D/mount-lib.sh" ]; then . "$D/mount-lib.sh"; fi
# Провалившийся `.` в busybox ash — фатальная ошибка спецбилтина: шелл выходит НА МЕСТЕ, и
# `|| true` не спасает (замерено, см. шапку store-lib.sh).

MNT=${STORE_MNT:-}
# /proc/mounts и /proc/partitions — ЕДИНСТВЕННЫЙ источник «что уже смонтировано и что воткнуто».
# Вынесены в переменные не ради гибкости, а ради ПРОВЕРЯЕМОСТИ: без подменяемого списка
# монтирований ни одна ветка поиска хранилища (усыновление, свой монтаж, подсчёт накопителей)
# не гоняется вовсе — а именно там жил баг, стоивший трёх бинарей на живом BE7000 01.09.2026.
MOUNTS=${ENODIA_MOUNTS:-/proc/mounts}
PARTS=${ENODIA_PARTS:-/proc/partitions}

# Decode one kernel escape at a time. Keep the output separate so a literal
# backslash followed by three digits can never be interpreted twice.
unesc_mount() {
    _um_tail=$1
    MNT_UNESC=
    while [ "${_um_tail#*\\}" != "$_um_tail" ]; do
        MNT_UNESC="$MNT_UNESC${_um_tail%%\\*}"
        _um_tail=${_um_tail#*\\}
        case "$_um_tail" in
            040*) _um_chr=' ' ;;
            011*) _um_chr=$(printf '\t') ;;
            012*) _um_chr='
' ;;
            134*) _um_chr='\' ;;
            *) MNT_UNESC="$MNT_UNESC\\"; continue ;;
        esac
        MNT_UNESC="$MNT_UNESC$_um_chr"
        _um_tail=${_um_tail#???}
    done
    MNT_UNESC="$MNT_UNESC$_um_tail"
}

# Both purge and cleaner must see bind mounts, including ancestors of the candidate.
# The root itself belongs to the installation directory, below its backing volume.
mount_tree_clear() {    # $1 = owned root, $2 = candidate
    [ -n "$1" ] && [ ! -L "$1" ] || return 1
    case "$2" in "$1"|"$1"/*) ;; *) return 1 ;; esac
    _mtc_parent=$2
    while [ "$_mtc_parent" != "$1" ]; do
        _mtc_parent=${_mtc_parent%/*}
        [ ! -L "$_mtc_parent" ] || return 1
    done
    while read -r _mtc_dev _mtc_mp _mtc_rest; do
        unesc_mount "$_mtc_mp"
        case "$MNT_UNESC" in "$2"|"$2"/*) return 1 ;; esac
        case "$MNT_UNESC" in
            "$1"|"$1"/*) case "$2" in "$MNT_UNESC"/*) return 1 ;; esac ;;
        esac
    done < "${MOUNTS:-${ENODIA_MOUNTS:-/proc/mounts}}" || return 1
    return 0
}

# ФС точки монтирования — из /proc/mounts (третье поле). `mount` без аргументов на busybox
# печатает то же самое, но /proc/mounts не зависит от наличия /etc/mtab.
fs_of_mount() {
    while read -r _d _m _t _rest; do
        unesc_mount "$_m"
        [ "$MNT_UNESC" = "$1" ] && { printf '%s' "$_t"; return 0; }
    done < "$MOUNTS"
    return 1
}

# Find the deepest mount containing an absolute path. Equal-depth matches at
# the same mount point are ambiguous in /proc/mounts.
mount_path_entry() {
    case "$1" in /*) ;; *) return 1 ;; esac
    _mpe_best=0; _mpe_tied=0
    while read -r _mpe_dev _mpe_mp _mpe_fs _mpe_opts _mpe_rest; do
        unesc_mount "$_mpe_mp"
        case "$1" in "$MNT_UNESC"|"$MNT_UNESC"/*) ;; *) [ "$MNT_UNESC" = / ] || continue ;; esac
        _mpe_len=${#MNT_UNESC}
        if [ "$_mpe_len" -gt "$_mpe_best" ]; then
            _mpe_best=$_mpe_len; _mpe_tied=0
            MOUNT_PATH_FS=$_mpe_fs; MOUNT_PATH_OPTS=$_mpe_opts
        elif [ "$_mpe_len" -eq "$_mpe_best" ]; then
            _mpe_tied=1
        fi
    done < "$MOUNTS" || return 1
    [ "$_mpe_best" -gt 0 ] && [ "$_mpe_tied" = 0 ]
}

# A read-only OverlayFS view can still expose mutable backing files. Require
# an upper-free view and visible read-only lower layers. Other union layouts
# and nested overlay layers do not establish read-only backing here.
mount_path_readonly() {
    mount_path_entry "$1" || return 1
    case ",$MOUNT_PATH_OPTS," in *,ro,*) ;; *) return 1 ;; esac
    case "$MOUNT_PATH_FS" in
        overlay|overlayfs) ;;
        aufs|*union*|*overlay*) return 1 ;;
        *) return 0 ;;
    esac
    _mpr_opts=,$MOUNT_PATH_OPTS,
    case "$_mpr_opts" in
        *,upperdir=*|*,workdir=*) return 1 ;;
        *,lowerdir=*) _mpr_layers=${_mpr_opts#*,lowerdir=} ;;
        *) return 1 ;;
    esac
    _mpr_layers=${_mpr_layers%%,*}
    while :; do
        _mpr_lower=${_mpr_layers%%:*}
        # Escaped layer separators and inaccessible backing paths are ambiguous.
        case "$_mpr_lower" in *'\'*) return 1 ;; /*) ;; *) return 1 ;; esac
        [ -d "$_mpr_lower" ] || return 1
        _mpr_lower=$(readlink -f "$_mpr_lower") || return 1
        mount_path_entry "$_mpr_lower" || return 1
        case ",$MOUNT_PATH_OPTS," in *,ro,*) ;; *) return 1 ;; esac
        case "$MOUNT_PATH_FS" in aufs|*union*|*overlay*) return 1 ;; esac
        [ "$_mpr_layers" != "${_mpr_layers#*:}" ] || return 0
        _mpr_layers=${_mpr_layers#*:}
    done
}

# Точка монтирования, на которой лежит хранилище: путь МИНУС ПОСЛЕДНИЙ КОМПОНЕНТ, а не минус
# литерал $STORE_SUB. Усыновлённый каталог называется ПО-ПРЕЖНЕМУ (`be7000-store`), срез по
# нынешнему имени с ним не совпадал и оставлял весь путь ⇒ «ФС: ?» в статусе и пустое поле
# `fs` в json панели (замерено на BE7000 01.09.2026). Спрашивать ФС по каталогу ВНУТРИ точки
# бесполезно: /proc/mounts знает только сами точки.
# Пустой вход ⇒ ПУСТОЙ выход (rc=1), а не «/»: спросить ФС корня вместо ФС накопителя — это
# «ФС: squashfs» в статусе, то есть враньё уверенным тоном. `/` печатаем только тогда, когда
# хранилище и правда лежит в корне точки монтирования.
store_mp() { [ -n "$1" ] || return 1; _smp=${1%/*}; printf '%s' "${_smp:-/}"; }

# Каталог-хранилище внутри точки монтирования, если он НАШ (иначе пусто).
# ЗНАЕМ И ПРЕЖНЕЕ ИМЯ КАТАЛОГА (до ребрендинга 29.08.2026) — но только чтобы ПРИЗНАТЬ уже
# лежащее хранилище своим, не перенося его. Иначе на роутере, где накопитель включили ДО
# переименования, сканирование не нашло бы каталог, завело бы рядом пустой `enodia-store`, и
# бинари протоколов стали бы сиротами: маркер уехал бы на новый путь, а `bin_path` перестал их
# находить. Перенос именно поэтому не нужен — каталог работает под своим именем, а снятие знает
# оба (uninstall.sh).
# «НАШ ЛИ КАТАЛОГ» РЕШАЕТ store_is_ours ИЗ БИБЛИОТЕКИ, а не своё условие здесь: своё разошлось
# с библиотечным на прежнем сентинеле и удалило три бинаря (см. store-lib.sh::store_is_ours).
# Здесь остаётся только перебор ИМЁН подкаталога — то, чего библиотека не знает.
store_of_mount() {
    store_is_ours "$1/$STORE_SUB" && { printf '%s' "$1/$STORE_SUB"; return 0; }
    [ -n "$STORE_SUB_OLD" ] && store_is_ours "$1/$STORE_SUB_OLD" && { printf '%s' "$1/$STORE_SUB_OLD"; return 0; }
    return 1
}

# WHICH BLOCK DEVICE IS AN EXTERNAL DRIVE — THE ONLY ANSWER (this file, usb-offload.sh and boot.sh's hotplug ask it; C147). By
# NAME, because that is all /proc/partitions and /proc/mounts give: `sd*` (USB) and `nvme*` (an M.2 slot — BE10000 Pro, where the
# stock mounts it itself at /mnt/nvme-<id>). Until 30.10.2026 every site matched `sd*` only, and `${n%%[0-9]*}` read the disk of
# `nvme0n1p1` as `nvme` ⇒ the panel said «Накопителя нет» over a mounted 1-TB SSD. A WHITE list: NEVER `mmcblk*` — on eMMC routers
# that is the router's own firmware storage, and a probe there mounts system partitions.
ext_is_part() { case "$1" in sd[a-z][0-9]|sd[a-z][0-9][0-9]|nvme[0-9]n[0-9]p[0-9]|nvme[0-9]n[0-9]p[0-9][0-9]) return 0 ;; esac; return 1; }
ext_is_disk() { case "$1" in sd[a-z]|nvme[0-9]n[0-9]) return 0 ;; esac; return 1; }
# The disk a name belongs to — into EXT_DISK, not stdout: callers ask it per line of /proc/mounts (`$(…)` = a fork each). An NVMe
# partition is `<disk>p<N>` (nvme0n1p1 → nvme0n1), a SCSI one `<disk><N>` (sdb2 → sdb); a disk is its own.
ext_disk_of() {
    case "$1" in
        nvme[0-9]n[0-9]p*) EXT_DISK=${1%p*} ;;
        sd[a-z][0-9]*)     EXT_DISK=${1%%[0-9]*} ;;
        *)                 EXT_DISK=$1 ;;
    esac
}

INTERNAL_STORE_DEV=/dev/mapper/other_enc
INTERNAL_STORE_MP=/data/other

# Exact mountpoint of a supported device ($2 = ro checks read-only remount; default rw). Overmounted paths are ambiguous.
external_mount_device() {
    [ -n "$1" ] && [ "$1" != "$INTERNAL_STORE_MP" ] || return 1
    _emd_want=${2:-rw}
    _emd_dev=
    while read -r _emd_d _emd_m _emd_t _emd_o _emd_rest; do
        case "$_emd_m" in *'\011'*|*'\012'*) continue ;; esac
        unesc_mount "$_emd_m"
        [ "$MNT_UNESC" = "$1" ] || continue
        [ -z "$_emd_dev" ] || return 1
        case "$_emd_d" in /dev/*) ;; *) return 1 ;; esac
        ext_is_part "${_emd_d#/dev/}" || ext_is_disk "${_emd_d#/dev/}" || return 1
        case ",$_emd_o," in *,"$_emd_want",*) ;; *) return 1 ;; esac
        _emd_dev=$_emd_d
    done < "$MOUNTS"
    [ -n "$_emd_dev" ] || return 1
    printf '%s' "$_emd_dev"
}

# The stock firmware owns this mount. A mapper name alone never authorizes mounting or adoption.
internal_store_mount() {
    _ism_want=${2:-rw}
    _ism_fs=
    while read -r _ism_dev _ism_mp _ism_type _ism_opts _ism_rest; do
        unesc_mount "$_ism_mp"
        if [ -n "$1" ]; then
            case "$MNT_UNESC" in "$1"|"$1"/*) return 1 ;; esac
        fi
        [ "$MNT_UNESC" = "$INTERNAL_STORE_MP" ] || continue
        [ -z "$_ism_fs" ] || return 1
        [ "$_ism_dev" = "$INTERNAL_STORE_DEV" ] || return 1
        case "$_ism_type" in ext2|ext3|ext4) ;; *) return 1 ;; esac
        case ",$_ism_opts," in *,"$_ism_want",*) ;; *) return 1 ;; esac
        _ism_fs=$_ism_type
    done < "$MOUNTS"
    [ -n "$_ism_fs" ] || return 1
    [ "$(fs_mount "$INTERNAL_STORE_MP")" = "$INTERNAL_STORE_MP" ] || return 1
    _ism_boot=$(fs_mount "${ENODIA_BOOT:-/data/usr/app/enodia-boot}")
    [ -n "$_ism_boot" ] && [ "$_ism_boot" != "$INTERNAL_STORE_MP" ] || return 1
    printf '%s' "$_ism_fs"
}

internal_store_path() { [ "$1" = "$INTERNAL_STORE_MP/$STORE_SUB" ]; }

# Refuse an underlying directory or a linked/bind-mounted tree at the internal store path.
internal_store_safe() {
    internal_store_mount "$1" "${2:-}" >/dev/null &&
        [ ! -L "$1" ] && [ ! -L "$1/bin" ] &&
        [ "$(fs_mount "$1")" = "$INTERNAL_STORE_MP" ] &&
        [ "$(fs_mount "$1/bin")" = "$INTERNAL_STORE_MP" ]
}

# One admission verdict for a recorded store, a new store, and boot ($2 = ro probes a read-only remount).
store_device() {
    [ -n "$1" ] && [ ! -L "$1" ] && [ ! -L "$1/bin" ] || return 1
    if internal_store_path "$1"; then
        internal_store_safe "$1" "${2:-}" || return 1
        printf '%s' "$INTERNAL_STORE_DEV"
    else
        mount_tree_clear "$1" "$1" || return 1
        _sdv_mp=${1%/*}   # store_mp's answer without its subshell: every script of ours asks this while it loads
        external_mount_device "${_sdv_mp:-/}" "${2:-}"
    fi
}

# Full bootstrap search skips bin-only stores. A committed layout also carries
# the receipt from the selected volume, even when automount gives it a new path.
store_matches_layout() {
    if [ -n "$3" ]; then
        case "$2" in bins) _sml_file=.bin-store-id ;; *) _sml_file=.full-store-id ;; esac
        _sml_id=
        [ -f "$1/$_sml_file" ] && [ ! -L "$1/$_sml_file" ] && IFS= read -r _sml_id < "$1/$_sml_file" &&
            [ "$_sml_id" = "$3" ] || return 1
    fi
    [ "$2" != full ] ||
        [ -f "$1/enodia/heal.sh" ] || [ -f "$1/enodia.new/heal.sh" ] || [ -f "$1/enodia.old/heal.sh" ]
}

# Уже смонтированное хранилище (обошли /proc/mounts). Стоковый automount отрабатывает раньше нас
# в большинстве загрузок — тогда своей точки не заводим вовсе.
find_mounted_store() {
    _internal_store="$INTERNAL_STORE_MP/$STORE_SUB"
    if [ "$2" != external ] && [ -z "$ENODIA_ONLY_DEV" ] && internal_store_safe "$_internal_store" "${4:-rw}" &&
        store_is_ours "$_internal_store" && store_matches_layout "$_internal_store" "$1" "$3"; then
        printf '%s' "$_internal_store"
        return 0
    fi
    while read -r _d _m _t _rest; do
        case "$_d" in /dev/*) ;; *) continue ;; esac
        ext_is_part "${_d#/dev/}" || ext_is_disk "${_d#/dev/}" || continue
        case "$_m" in *'\011'*|*'\012'*) continue ;; esac
        unesc_mount "$_m"
        _s=$(store_of_mount "$MNT_UNESC")
        if [ -n "$_s" ] && store_device "$_s" "${4:-rw}" >/dev/null && store_matches_layout "$_s" "$1" "$3"; then
            printf '%s' "$_s"; return 0
        fi
    done < "$MOUNTS"
    return 1
}

# Разделы-кандидаты, которые ЕЩЁ НЕ смонтированы. Разделы первыми, целое устройство — следом:
# ФС прямо на устройстве (без таблицы разделов) редка, но встречается, а неудачный mount дёшев.
# ENODIA_ONLY_DEV (имя, «sdb2») — только ЭТО устройство: так зовёт хук hotplug (boot.sh::cmd_hotplug). Сток монтирует раздел на
# ЕГО событии, раньше нашего хука, и соседний раздел того же диска, чьё событие ещё впереди, мы смонтировали бы первыми — тот же
# двойной монтаж, что был на событии диска (GPT-разметка: sdb1 — служебный EFI/MSR, данные — на sdb2; ревью, круг 1).
mount_candidates() {
    while read -r _maj _min _blk _name; do
        ext_is_part "$_name" || continue
        [ -z "$ENODIA_ONLY_DEV" ] || [ "$_name" = "$ENODIA_ONLY_DEV" ] || continue
        [ -b "/dev/$_name" ] || continue
        grep -q "^/dev/$_name " "$MOUNTS" && continue
        printf '/dev/%s\n' "$_name"
    done < "$PARTS"
    while read -r _maj _min _blk _name; do
        ext_is_disk "$_name" || continue
        [ -z "$ENODIA_ONLY_DEV" ] || [ "$_name" = "$ENODIA_ONLY_DEV" ] || continue
        [ -b "/dev/$_name" ] || continue
        grep -q "^/dev/$_name " "$MOUNTS" && continue
        printf '/dev/%s\n' "$_name"
    done < "$PARTS"
}

# CAN THIS ROUTER HAVE A STORE AT ALL — the only answer (packages.sh offers the drive module by it): a USB bus, an M.2 drive
# (BE10000 Pro) or the firmware's internal volume (BE6500 Pro has no USB). A test for USB alone hid the module on the last two,
# and once removed it could not come back. Needs store-lib.sh (the internal volume is told by its mount).
store_possible() {
    [ -d /sys/bus/usb/devices/usb1 ] && return 0
    internal_store_mount "" >/dev/null 2>&1 && return 0
    [ -r "$PARTS" ] || return 1
    while read -r _sp_maj _sp_min _sp_blk _sp_name; do
        case "$_sp_name" in nvme*) ext_is_disk "$_sp_name" && return 0 ;; esac
    done < "$PARTS"
    return 1
}

# Есть ли у диска разделы — по тому же списку разделов ядра, что и у кандидатов выше. Спрашивает хук hotplug
# (boot.sh::cmd_hotplug): событие ДИСКА, у которого есть разделы, — не его, работа ждёт события раздела.
dev_has_parts() {
    while read -r _dhp_maj _dhp_min _dhp_blk _dhp_name; do
        ext_is_part "$_dhp_name" || continue
        ext_disk_of "$_dhp_name"
        [ "$EXT_DISK" = "$1" ] && return 0
    done < "$PARTS"
    return 1
}

# ХРАНИТ ЛИ ЭТА ФС ПРАВА ДОСТУПА — ЕДИНСТВЕННЫЙ ответ на проект. Спрашивают двое, и оба
# фронты: карточка «О роутере» в панели и экран раскладки в мастере (там от ответа зависит,
# что человеку обещают про ключи). Своей таблицы ФС во фронте быть не должно — их две,
# panel.js и wizard/index.html, и разошлись бы они на первой же правке.
#
# СПИСОК БЕЛЫЙ, А НЕ ЧЁРНЫЙ, и это не осторожность ради осторожности: цена ошибок разная.
# Лишнее «прав нет» стоит одного предупреждения, которое можно было не показывать; ложное
# «права есть» — это обещание защиты, которой на носителе не будет. Поэтому неизвестная ФС
# (и `?` от cmd_detect у несмонтированного кандидата) отвечает «не хранит».
#
# ГРАНИЦА ТА ЖЕ, ЧТО У try_mount НИЖЕ: ext* монтируются без fmask/dmask именно потому, что
# права у них свои, — два места, где проходит одна и та же линия, обязаны читать её одинаково.
# ntfs3 сюда НЕ входит намеренно: права он показывает, но по умолчанию синтетические
# (из опций монтирования), а не хранимые — обещать по ним нечего.
#
# И ЧЕГО ЭТОТ ОТВЕТ НЕ ЗНАЧИТ: он про роутер, а не про сам носитель. Права защищают файлы от
# ДРУГИХ ПРОЦЕССОВ на роутере (у нас есть чужие: проба десинка бежит из-под nobody). Того, кто
# накопитель ВЫНУЛ, не останавливает ни одна ФС — это отдельный факт, и говорить его надо
# отдельно (см. экран раскладки в мастере).
fs_keeps_perms() {
    case "$1" in
        ext2|ext3|ext4) return 0 ;;
        *) return 1 ;;
    esac
}

# Смонтировать что угодно в $2. АВТОДЕТЕКТ ФС: сперва `-t auto` (busybox перебирает
# /proc/filesystems сам), затем явный перебор — на стоке есть exfat/ext4/vfat/ntfs3.
# fmask/dmask ставят FAT-семейству права 0777 (иначе бинарь на exFAT не исполняемый), а ext4
# такие опции ОТВЕРГАЕТ ⇒ каждый тип пробуем дважды: с опциями и без.
try_mount() {
    for _t in auto exfat ext4 vfat ntfs3 ntfs ext3 ext2; do
        case "$_t" in
            ext*) _o="rw,noatime" ;;
            *)    _o="rw,noatime,fmask=0000,dmask=0000" ;;
        esac
        mount -t "$_t" -o "$_o" "$1" "$2" 2>/dev/null && return 0
        mount -t "$_t" "$1" "$2" 2>/dev/null && return 0
    done
    return 1
}

# ПРОБА чужого накопителя — ТОЛЬКО на чтение. Нас зовёт cron: поиск перебирает кандидатов
# на КАЖДОМ тике сторожа (2 минуты), пока хранилища нет — то есть ровно тогда, когда в порт
# воткнута ЧУЖАЯ флешка. Монтировать чужие данные на запись 720 раз в сутки только чтобы
# прочитать сентинел — так нельзя: у exFAT/NTFS каждый rw-цикл ставит и снимает «грязный» бит
# тома, и обрыв питания в этот момент бьёт файлы пользователя, а не наши.
# Опознали своё — размонтируем и поднимем заново на запись через try_mount (перемонтировать
# `remount,rw` мало: fmask/dmask у FAT-семейства задаются только при монтировании, а без них
# бинарь на флешке не исполняемый).
try_mount_ro() {
    for _t in auto exfat ext4 vfat ntfs3 ntfs ext3 ext2; do
        mount -t "$_t" -o ro "$1" "$2" 2>/dev/null && return 0
    done
    return 1
}

# store_locate — НАЙТИ наше хранилище и подать его смонтированным на запись.
#
# РЕЗУЛЬТАТ — В ПЕРЕМЕННЫХ, а не в stdout, и это принципиально: вызыватель, пишущий
# `_s=$(store_locate)`, получил бы путь, но ПОТЕРЯЛ бы всё остальное — подстановка команды в ash
# это подоболочка, и присвоенные внутри переменные умирают вместе с ней. Заодно экономим форк
# на каждом тике cron у тех, у кого накопителя нет.
#   STORE_FOUND      — путь к каталогу-хранилищу (пусто, если не нашли)
#   STORE_FOUND_HOW  — `system` (носитель смонтировал сток) | /dev/sdX (смонтировали мы)
#   STORE_FOUND_WARN — накопитель с хранилищем нашли, но он не поднялся на запись
# Код 0 = хранилище доступно. Ничего НЕ пишет на диск и НЕ трогает маркер: «запомнить это
# хранилище» — решение вызывателя (движок пишет .bin-store, бутстрап не пишет ничего).
store_locate() {
    STORE_FOUND=; STORE_FOUND_HOW=; STORE_FOUND_WARN=
    STORE_FOUND=$(find_mounted_store "$1" "$2" "$3")
    if [ -n "$STORE_FOUND" ]; then
        STORE_FOUND_HOW=system
        # НА ЗАПИСЬ ЛИ ОН СМОНТИРОВАН — спрашиваем ФАКТОМ, и только в этой ветке: своё
        # монтирование мы поднимаем сами и знаем, что оно rw, а ЧУЖОЕ бывает каким угодно.
        # «Грязный» после отключения питания exFAT/NTFS сток монтирует ТОЛЬКО НА ЧТЕНИЕ — и
        # тогда система поднимается как ни в чём не бывало, но не сохраняет НИЧЕГО: панель
        # принимает настройки и молча их теряет. Путь не отвергаем (код с него читается, VPN
        # работает), но вызыватель обязан иметь возможность сказать об этом человеку.
        if ! : > "$STORE_FOUND/.enodia-write-probe" 2>/dev/null; then
            STORE_FOUND_WARN="хранилище $STORE_FOUND смонтировано ТОЛЬКО НА ЧТЕНИЕ — настройки не сохранятся"
        fi
        rm -f "$STORE_FOUND/.enodia-write-probe" 2>/dev/null
        return 0
    fi
    STORE_FOUND=
    [ -n "$MNT" ] && ! fs_of_mount "$MNT" >/dev/null || return 1
    mkdir -p "$MNT" 2>/dev/null || return 1
    for _ml_dev in $(mount_candidates); do
        try_mount_ro "$_ml_dev" "$MNT" || continue
        _ml_s=$(store_of_mount "$MNT")
        _ml_have=
        if [ -n "$_ml_s" ] &&
            store_matches_layout "$_ml_s" "$1" "$3"; then _ml_have=yes; fi
        umount "$MNT" 2>/dev/null        # проба окончена: чужое не держим, своё поднимем на запись
        [ -n "$_ml_s" ] && [ -n "$_ml_have" ] || continue
        if ! try_mount "$_ml_dev" "$MNT"; then
            STORE_FOUND_WARN="хранилище на $_ml_dev есть, но накопитель не монтируется на запись — пропускаю"
            continue
        fi
        _ml_s=$(store_of_mount "$MNT")
        if [ -n "$_ml_s" ] &&
            store_device "$_ml_s" >/dev/null && store_matches_layout "$_ml_s" "$1" "$3"; then
            STORE_FOUND="$_ml_s"; STORE_FOUND_HOW="$_ml_dev"
            unset _ml_dev _ml_s _ml_have
            return 0
        fi
        umount "$MNT" 2>/dev/null        # чужой накопитель — не держим его смонтированным
    done
    unset _ml_dev _ml_s _ml_have
    return 1
}
