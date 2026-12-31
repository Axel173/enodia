#!/bin/sh
# Resident transaction recovery. The journal and undo bytes survive /tmp and
# the recovery program lives outside the code and legacy BOOT_FILES.

mod_tx_value() {
    {
        while :; do
            _mrv_line= _mrv_end=
            if IFS= read -r _mrv_line; then
                _mrv_end='
'
            elif [ -z "$_mrv_line" ]; then
                break
            fi
            case "$_mrv_line" in "$2="*) printf '%s%s' "${_mrv_line#*=}" "$_mrv_end"; return $? ;; esac
        done
    } 2>/dev/null < "$1" || :
}

mod_tx_boot_id() {
    _mrbid=
    read -r _mrbid 2>/dev/null < "${ENODIA_BOOT_ID_FILE:-/proc/sys/kernel/random/boot_id}" || :
    printf '%s\n' "$_mrbid"
}

mod_tx_child_alive() {
    mod_tx_child_ref_alive .mod-post-child || mod_tx_child_ref_alive .mod-post-fetch ||
        mod_tx_child_ref_alive .mod-post-remove
}

mod_tx_child_ref_alive() (
    [ -s "$ENODIA_BOOT/$1" ] || exit 1
    read -r _mrc_owner _mrc_pid _mrc_start < "$ENODIA_BOOT/$1" || exit 1
    [ -z "${2:-}" ] || [ "$_mrc_pid" = "$2" ] || exit 1
    _mrc_parent=$(mod_tx_value "$MOD_TX_MARK" pid)
    _mrc_ref=$(mod_tx_value "$MOD_TX_MARK" pid_start)
    [ "$_mrc_owner" = "$_mrc_parent:$_mrc_ref" ] && [ -n "$_mrc_start" ] &&
        [ "$(mod_tx_boot_id)" = "$(mod_tx_value "$MOD_TX_MARK" boot_id)" ] &&
        [ "$(mod_tx_start_id "$_mrc_pid")" = "$_mrc_start" ]
)

mod_tx_start_id() {
    if [ "$#" -gt 0 ]; then
        case "$1" in ''|*[!0-9]*) return 1 ;; esac
    fi
    awk '{sub(/^.*\) /,""); if ($1!="Z") print $20}' "/proc/${1-self}/stat" 2>/dev/null
}

mod_tx_dir_id() (
    [ -d "$1" ] && cd -P -- "$1" && [ "$(pwd -P)" = "$1" ] &&
        stat -c '%i:%u:%a' .
)

# A verified store can be remounted with synthetic inode numbers and modes.
# Its undo receipt must still carry the original ID, never a rebound one.
mod_tx_dir_matches() (
    _md_now=$(mod_tx_dir_id "$1") && _md_saved=$(mod_tx_value "$MOD_TX_MARK" "$2") &&
        [ -n "$_md_saved" ] && update_ws_no_submounts "$1" || exit 1
    if [ "$2" = undo_id ]; then
        [ "$1" = "$ENODIA_STATE/$(mod_tx_value "$MOD_TX_MARK" undo)" ] &&
            [ -f "$1/.prepare" ] && [ ! -L "$1/.prepare" ] &&
            [ "$(cat "$1/.prepare")" = "$_md_saved" ] || exit 1
    fi
    case "$1" in
        "${_mr_store:-/}"/*)
            mount_path_entry "$1" || exit 1
            _md_now=${_md_now#*:} _md_saved=${_md_saved#*:}
            if ! fs_keeps_perms "$MOUNT_PATH_FS"; then
                _md_now=${_md_now%:*} _md_saved=${_md_saved%:*}
            fi ;;
    esac
    [ "$_md_now" = "$_md_saved" ]
)

mod_tx_state_files='.code-modules .pkg-sums.full .pkg-release .pkg-release.repo'
mod_tx_boot_files='boot.sh mount-lib.sh store-lib.sh router-lib.sh stub/index.html VERSION'
mod_tx_helpers='mod-tx-label-lib.sh mod-tx-store-lib.sh mod-tx-mount-lib.sh mod-tx-cron-lib.sh mod-recover.sh'

mod_tx_copy() {
    lbl_durable "$2" "$3" cat "$1"
}

mod_tx_check_path() (
    LC_ALL=C; export LC_ALL
    case "/$2/" in *//*|*/./*|*/../*) exit 1 ;; esac
    case "$2/" in *./*|*[!A-Za-z0-9._/-]*) exit 1 ;; esac
    case "$2" in .pkg-sums|pkg-sums.txt|zapret-tls.bin|zapret-quic.bin) ;; *) update_ws_safe_rel "$2" || exit 1 ;; esac
    [ ! -L "$1/$2" ] || exit 1
    _mr_parent=${2%/*}
    [ "$_mr_parent" != "$2" ] || exit 0
    while [ "${_mr_parent%/*}" != "$_mr_parent" ]; do
        [ ! -L "$1/$_mr_parent" ] || exit 1
        _mr_parent=${_mr_parent%/*}
    done
    [ ! -L "$1/$_mr_parent" ]
)

mod_tx_priv_dir_ok() (
    _mtp_u=$(id -u) || exit 1
    [ "$(stat -c '%u:%a' "$1")" = "$_mtp_u:700" ] && exit 0
    [ -f "$ENODIA_BOOT/.full-store" ] && [ "$(stat -c '%u' "$1")" = "$_mtp_u" ] || exit 1
    for _mtp_ml in "$ENODIA_DIR/mount-lib.sh" "$ENODIA_BOOT/mount-lib.sh"; do
        [ -f "$_mtp_ml" ] || continue
        . "$_mtp_ml" && mount_path_entry "$1" && ! fs_keeps_perms "$MOUNT_PATH_FS" && exit 0
    done
    exit 1
)

mod_tx_reap_preparations() (
    for _mrp_dir in "$ENODIA_STATE"/.mod-undo.??????; do
        [ -d "$_mrp_dir" ] && [ ! -L "$_mrp_dir" ] || continue
        _mrp_name=${_mrp_dir##*/}
        [ "$(mod_tx_value "$ENODIA_BOOT/.mod-recovery" undo)" != "$_mrp_name" ] || continue
        if [ -f "$_mrp_dir/.prepare" ] && [ ! -L "$_mrp_dir/.prepare" ] &&
            [ "$(cat "$_mrp_dir/.prepare")" = "$(mod_tx_dir_id "$_mrp_dir")" ] &&
            mod_tx_priv_dir_ok "$_mrp_dir" &&
            update_ws_no_submounts "$_mrp_dir"; then
            rm -rf "$_mrp_dir" || exit 1
        fi
    done
)

# PROGRAMS NEVER TRAVEL THROUGH THE UNDO DIRECTORY. An original waits beside its
# live name under a private one, so both undo and commit are a rename or an
# unlink on its own volume. This ledger is the only list of them and outlives the
# transaction: code, metadata and cron finish without the drive, and what is left
# on an absent volume settles when that very volume is back and writable.
# A line: restore|sweep, undo name, volume, file, size, digest, incoming digest.
# The volume is a store UUID, or the resident directory itself. No digest = the
# file did not exist. «retire» for the incoming one = nothing replaces the file.
mod_tx_park_write() {
    if [ -n "$1" ]; then lbl_durable "$ENODIA_BOOT/.bin-parked" 600 text "$1"
    else sync && rm -f "$ENODIA_BOOT/.bin-parked" && sync; fi
}

mod_tx_park_root() (
    _mpr_dir=$1
    case "$1" in
        /*) [ "$1" = "$ENODIA_BIN" ] || exit 1 ;;
        *)  _mpr_kind=bins
            [ "$(sed -n '2p' "$ENODIA_BOOT/.full-store" 2>/dev/null)" != "$1" ] || _mpr_kind=full
            _mpr_dir=$(find_mounted_store "$_mpr_kind" "" "$1" rw) && [ -n "$_mpr_dir" ] || exit 1
            _mpr_dir=$_mpr_dir/bin ;;
    esac
    [ -d "$_mpr_dir" ] && [ "$(cd -P -- "$_mpr_dir" && pwd -P)" = "$_mpr_dir" ] &&
        update_ws_no_submounts "$_mpr_dir" && printf '%s\n' "$_mpr_dir"
)

mod_tx_park_is() {   # path, size, digest
    [ -f "$1" ] && [ "$(stat -c %s "$1")" = "$2" ] && [ "$(update_sha256 "$1")" = "$3" ]
}

mod_tx_park_list() (   # list of files to be replaced, programs to be retired
    for _mpl_side in resident external; do
        _mpl_vol=$ENODIA_BIN
        case "$_mr_layout:$_mpl_side" in
            full:resident|bins:external) _mpl_vol=$_mr_uuid ;;
            *:external) continue ;;
        esac
        _mpl_root=$(mod_tx_park_root "$_mpl_vol") || exit 1
        {
            if [ -s "${1:-}" ]; then cat "$1"; fi
            for _mpl_file in $2; do printf '%s retire\n%s.sqfs retire\n' "$_mpl_file" "$_mpl_file"; done
        } | while read -r _mpl_file _mpl_new; do
            case "${_mpl_file%.sqfs}" in ''|*[!a-z0-9-]*) exit 1 ;; esac
            if [ -z "$_mpl_new" ]; then
                _mpl_new=$(sh "$ENODIA_DIR/gh-update.sh" bin-meta "$_mpl_file" < /dev/null) || _mpl_new=
                _mpl_new=${_mpl_new##* }
                [ "${#_mpl_new}" = 64 ] || _mpl_new=-
            fi
            _mpl_live="$_mpl_root/$_mpl_file" _mpl_size=0 _mpl_sha=-
            [ ! -L "$_mpl_live" ] || exit 1
            if [ -e "$_mpl_live" ]; then
                [ -f "$_mpl_live" ] && _mpl_size=$(stat -c %s "$_mpl_live") &&
                    _mpl_sha=$(update_sha256 "$_mpl_live") || exit 1
            fi
            case "$_mpl_sha$_mpl_new" in --|-retire) continue ;; esac
            printf 'restore %s %s %s %s %s %s\n' "${MOD_TX_DIR##*/}" "$_mpl_vol" "$_mpl_file" "$_mpl_size" "$_mpl_sha" "$_mpl_new"
        done || exit 1
    done
)

# With a name: hide that retired program. Without: keep the originals of the files
# about to be replaced. A hard link costs no room and never hides the live name.
mod_tx_park() (
    if [ -s "$ENODIA_BOOT/.bin-parked" ]; then
        _mtp_book=$(cat "$ENODIA_BOOT/.bin-parked") || exit 1
        while read -r _mtp_dir _mtp_undo _mtp_vol _mtp_file _mtp_size _mtp_sha _mtp_new; do
            [ "$_mtp_undo" = "${MOD_TX_DIR##*/}" ] && [ "$_mtp_sha" != - ] || continue
            case "${1:-}:$_mtp_new" in :retire) continue ;; :*) ;;
                *) [ "${_mtp_file%.sqfs}:retire" = "$1:$_mtp_new" ] || continue ;;
            esac
            _mtp_root=$(mod_tx_park_root "$_mtp_vol") || exit 1
            _mtp_live="$_mtp_root/$_mtp_file" _mtp_park="$_mtp_root/$_mtp_undo.$_mtp_file"
            [ -e "$_mtp_live" ] || continue
            [ ! -L "$_mtp_live" ] && [ ! -e "$_mtp_park" ] || exit 1
            if [ -n "${1:-}" ]; then mv "$_mtp_live" "$_mtp_park" || exit 1
            else
                ln "$_mtp_live" "$_mtp_park" 2>/dev/null || { cp -p "$_mtp_live" "$_mtp_park" &&
                    cmp -s "$_mtp_live" "$_mtp_park"; } || exit 1
            fi
        done <<EOF
$_mtp_book
EOF
    fi
    [ -n "${1:-}" ] || { sync; exit $?; }
    # A copy nobody listed must not stay behind as an installed program.
    for _mtp_root in "$ENODIA_BIN" "${_mr_store:+$_mr_store/bin}"; do
        [ -z "$_mtp_root" ] || { [ ! -e "$_mtp_root/$1" ] && [ ! -e "$_mtp_root/$1.sqfs" ]; } || exit 1
    done
)

# From now on the parked originals of the committed undo are garbage.
mod_tx_park_commit() (   # undo name
    [ -s "$ENODIA_BOOT/.bin-parked" ] || exit 0
    _mtc_book=$(cat "$ENODIA_BOOT/.bin-parked") || exit 1
    _mtc_new=$(printf '%s\n' "$_mtc_book" | awk -v undo="$1" '
        $2==undo {if ($6=="-") next; $1="sweep"}
        {print}') || exit 1
    [ "$_mtc_new" = "$_mtc_book" ] || mod_tx_park_write "$_mtc_new"
)

# A program installed on the flash after its original was parked on a drive is a
# later choice: the drive must not bring the older copy back over it. While the
# flash itself has an open row for it, that copy may be an unfinished one, or
# the program was on both sides from the start: then the drive gets its own back.
mod_tx_park_stale() {
    case "$_ms_dir:$_ms_vol" in restore:/*|sweep:*|"restore:$_ms_full") return 1 ;; esac
    _ms_name=${_ms_file%.sqfs}
    [ -n "$_ms_name" ] && { [ -f "$ENODIA_BIN/$_ms_name" ] || [ -f "$ENODIA_BIN/$_ms_name.sqfs" ]; } || return 1
    printf '%s\n' "$_ms_book" | awk -v root="$ENODIA_BIN" -v name="$_ms_name" '
        {sub(/[.]sqfs$/, "", $4)}
        $1=="restore" && $3==root && $4==name {open=1}
        END {exit open}'
}

mod_tx_settle_line() {
    case "$_ms_undo" in .mod-undo.??????) ;; *) return 1 ;; esac
    case "$_ms_dir:${_ms_file%.sqfs}" in restore:|sweep:|*:*[!a-z0-9-]*) return 1 ;; restore:*|sweep:*) ;; *) return 1 ;; esac
    _ms_live="$_ms_root/$_ms_file" _ms_park="$_ms_root/$_ms_undo.$_ms_file"
    [ ! -L "$_ms_live" ] && [ ! -L "$_ms_park" ] || return 1
    if [ "$_ms_dir" = restore ]; then
        _ms_have=-
        if [ -e "$_ms_live" ]; then _ms_have=$(update_sha256 "$_ms_live") || return 1; fi
        # A draft beside a foreign program is not ours either.
        case "$_ms_have" in -|"$_ms_sha"|"$_ms_new") rm -f "$_ms_live.dl" || return 1 ;; esac
    fi
    if [ ! -e "$_ms_park" ]; then
        # Never parked, or settled before a cut. Take back only our own file.
        # An original that is in neither place means a copy of the volume.
        if [ "$_ms_dir:$_ms_sha" = restore:- ] && [ "$_ms_have" = "$_ms_new" ]; then rm -f "$_ms_live"; return $?; fi
        [ "$_ms_dir" = sweep ] || [ "$_ms_sha" = - ] || [ -e "$_ms_live" ]
        return $?
    fi
    if [ "$_ms_dir" = restore ] && ! mod_tx_park_is "$_ms_live" "$_ms_size" "$_ms_sha"; then
        case "$_ms_have" in -|"$_ms_new") ;; *) return 1 ;; esac
        mod_tx_park_is "$_ms_park" "$_ms_size" "$_ms_sha" && mv -f "$_ms_park" "$_ms_live"
        return $?
    fi
    [ "$_ms_dir" = restore ] || mod_tx_park_is "$_ms_park" "$_ms_size" "$_ms_sha" || return 1
    rm -f "$_ms_park"
}

# Idempotent, for every volume that is here now. It fails only when the ledger
# itself cannot be read or written: neither an absent drive nor a file that is not the
# recorded one may hold the caller. Such lines stay, and the latter are reported.
mod_tx_settle() (
    [ -s "$ENODIA_BOOT/.bin-parked" ] || exit 0
    _ms_left= _ms_held= _ms_was= _ms_root=
    _ms_book=$(cat "$ENODIA_BOOT/.bin-parked") || exit 1
    _ms_full=$(sed -n '2p' "$ENODIA_BOOT/.full-store" 2>/dev/null)
    while read -r _ms_dir _ms_undo _ms_vol _ms_file _ms_size _ms_sha _ms_new; do
        if [ "$_ms_vol" != "$_ms_was" ]; then _ms_was=$_ms_vol; _ms_root=$(mod_tx_park_root "$_ms_vol") || _ms_root=; fi
        if mod_tx_park_stale; then
            [ "$_ms_sha" != - ] || continue
            _ms_dir=sweep
        fi
        if [ -n "$_ms_root" ]; then
            mod_tx_settle_line && continue
            _ms_held="$_ms_held $_ms_file"
        fi
        _ms_left="$_ms_left${_ms_left:+
}$_ms_dir $_ms_undo $_ms_vol $_ms_file $_ms_size $_ms_sha $_ms_new"
    done <<EOF
$_ms_book
EOF
    if [ -n "$_ms_held" ]; then
        logger -t enodia-components "Сохранённые копии программ не удалось вернуть или убрать:$_ms_held" 2>/dev/null || :
        if [ ! -f "$ENODIA_BOOT/.mod-recovery" ]; then
            if ! command -v nf_lang >/dev/null 2>&1 && [ -f "$ENODIA_DIR/nf-i18n.sh" ]; then . "$ENODIA_DIR/nf-i18n.sh"; fi
            if command -v nf_lang >/dev/null 2>&1 && [ "$(nf_lang)" = en ]; then
                sh "$ENODIA_DIR/events.sh" add update-cleanup 0 "Program files need attention" \
                    "Could not restore or remove the saved copy, nothing was deleted:$_ms_held" >/dev/null 2>&1 || :
            else
                sh "$ENODIA_DIR/events.sh" add update-cleanup 0 "Файлы программ требуют внимания" \
                    "Сохранённую копию не удалось вернуть или убрать, ничего не удалено:$_ms_held" >/dev/null 2>&1 || :
            fi
        fi
    fi
    [ "$_ms_left" = "$_ms_book" ] || mod_tx_park_write "$_ms_left"
)

# Called with the package writer's locks held. The touched list includes files
# that did not exist before the transaction.
mod_tx_archive_kb() (
    [ -s "$1" ] || { printf '0\n'; exit 0; }
    _mra_bytes=$( (tar -czf - -C "$ENODIA_DIR" -T "$1" || : > "$1.error") | wc -c) || exit 1
    [ ! -e "$1.error" ] && [ "$_mra_bytes" -gt 0 ] || exit 1
    printf '%s\n' "$(((_mra_bytes + 1023) / 1024))"
)

mod_tx_room() {
    # Component admission already budgeted undo and restore on each volume.
    # In a split layout the boot volume only needs its resident metadata.
    if [ "${_mr_body_kind:-}" = modules ]; then
        _mrr_free=$(fs_line "$1" | awk '{print $2}')
        [ -n "$_mrr_free" ] && [ "$_mrr_free" -ge "$(($2 + 64))" ]
        return $?
    fi
    if [ -n "${3:-}" ] && command -v pi_mod_room >/dev/null 2>&1; then
        pi_mod_room "$3" "$1" "$(($2 + 256))"
        return $?
    fi
    _mrr_free=$(fs_line "$1" | awk '{print $2}')
    [ -n "$_mrr_free" ] && [ "$_mrr_free" -ge "$(($2 + 256))" ]
}

mod_tx_archive() {
    lbl_commit_out "$1" tar -czf - -C "$ENODIA_DIR" -T "$2" &&
        mod_tx_archive_matches "$1" "$2" && update_sha256 "$1"
}

mod_tx_archive_matches() (
    mod_tx_required "$2" || exit $?
    _mram_members=$(tar -tzf "$1") && _mram_have=$(cat "$2") || exit 1
    [ "$_mram_members" = "$_mram_have" ] || exit 4
)

mod_tx_archive_covers() {
    tar -tzf "$1" > "$3" &&
        awk 'FILENAME == ARGV[1] {have[$0]=1; next} !($0 in have) {exit 1}' "$3" "$2"
}

# A 1.7 tick can still hold the old script open and refresh from the live tree.
# Its lock attempt must fail until it leaves the launcher. Sample the kernel's
# start clock after the rename, including processes born in the same tick.
mod_tx_boot_drain() {
    _mbd_cut=$(mod_tx_start_id) && [ -n "$_mbd_cut" ] || return 1
    _mbd_pid=$1 _mbd_ancestors=' '
    while [ "$_mbd_pid" -gt 1 ]; do
        _mbd_ancestors="$_mbd_ancestors$_mbd_pid "
        { IFS= read -r _mbd_stat < "/proc/$_mbd_pid/stat"; } 2>/dev/null || break
        set -- ${_mbd_stat##*) }
        _mbd_pid=$2
    done
    _mbd_wait=0
    while :; do
        _mbd_busy=0
        for _mbd_file in /proc/[0-9]*/stat; do
            _mbd_pid=${_mbd_file%/stat} _mbd_pid=${_mbd_pid##*/}
            case "$_mbd_ancestors" in *" $_mbd_pid "*) continue ;; esac
            { IFS= read -r _mbd_stat < "$_mbd_file"; } 2>/dev/null || continue
            _mbd_comm=${_mbd_stat#*(}
            case "${_mbd_comm%)*}" in *sh|busybox*|boot.sh) ;; *) continue ;; esac
            set -- ${_mbd_stat##*) }
            [ "$1" != Z ] && [ "${20}" -le "$_mbd_cut" ] || continue
            if { tr '\000' '\n' < "/proc/$_mbd_pid/cmdline"; } 2>/dev/null | grep -qxE '(.*/)?boot\.sh'; then
                _mbd_busy=1
                break
            fi
        done
        [ "$_mbd_busy" = 1 ] || return 0
        [ "$_mbd_wait" -lt 20 ] || return 1
        _mbd_wait=$((_mbd_wait + 1))
        sleep 1
    done
}

# Serialize with ordinary refresh. Recheck the resident generation after
# publishing the gate, before any changes to the installed tree.
mod_tx_boot() (
    BOOT_SYNC_LOCK=/tmp/enodia-boot-sync.lock
    read -r _mb_owner _mb_stat < /proc/self/stat || exit 1
    [ ! -L "$ENODIA_BOOT/stub" ] && mkdir -p "$ENODIA_BOOT/stub" && boot_sync_lock 10 "$_mb_owner" || exit 1
    trap 'lbl_lock_drop_owned "$BOOT_SYNC_LOCK" "$_mb_owner"' EXIT
    if [ -f "$ENODIA_STATE/.code-modules" ] && ! lbl_boot_same "$1/VERSION" "$ENODIA_BOOT/VERSION" 644; then
        rm -f "$ENODIA_BOOT/VERSION" && sync || exit 1
    fi
    for _mb_pass in lbl_boot_copy lbl_boot_same; do
        for _mb_file in $mod_tx_helpers $mod_tx_boot_files; do
            _mb_src="$1/${_mb_file#mod-tx-}" _mb_mode=755
            case "$_mb_file" in
                stub/*) _mb_src="$1/web/$_mb_file"; [ -f "$_mb_src" ] || continue; _mb_mode=644 ;;
                VERSION) _mb_mode=644 ;;
            esac
            "$_mb_pass" "$_mb_src" "$ENODIA_BOOT/$_mb_file" "$_mb_mode" || exit 1
        done
        [ "$_mb_pass" = lbl_boot_copy ] || exit 0
        case "$2" in
            prepare)
                if [ "${3:-}" = update ]; then mod_tx_boot_drain "$_mb_owner" || exit 5; fi
                # The recovery lease keeps settle from dropping lines before the mark exists.
                if [ -n "${_mr_parked:-}" ]; then
                    _mb_book=
                    if [ -e "$ENODIA_BOOT/.bin-parked" ]; then _mb_book=$(cat "$ENODIA_BOOT/.bin-parked") || exit 1; fi
                    mod_tx_park_write "$_mb_book${_mb_book:+
}$_mr_parked" || exit 1
                fi
                mod_tx_publish_mark || exit 1 ;;
            verify) ;;
            *) exit 0 ;;
        esac
    done
)

mod_tx_prepare() {
    _mr_list=$1 _mr_body_kind=$2 _mr_boot_src=$3 _mr_work=$4
    MOD_TX_MARK="$ENODIA_BOOT/.mod-recovery"
    [ ! -e "$MOD_TX_MARK" ] || return 1
    mod_tx_reap_preparations || return 1
    MOD_TX_DIR=$(mktemp -d "$ENODIA_STATE/.mod-undo.XXXXXX") || return 1
    _mr_tid=$(mod_tx_dir_id "$MOD_TX_DIR") &&
        printf '%s\n' "$_mr_tid" > "$MOD_TX_DIR/.prepare" &&
        [ "$(cat "$MOD_TX_DIR/.prepare")" = "$_mr_tid" ] && sync || return 1
    case "$_mr_body_kind" in update) MOD_TX_JOURNAL="$ENODIA_STATE/.gh-update.recovery" ;;
        modules) MOD_TX_JOURNAL="$ENODIA_STATE/.proto-install.tx" ;;
        *) return 1 ;;
    esac
    mkdir -p "$ENODIA_BOOT" "$MOD_TX_DIR/state" || return 1
    cp "$_mr_list" "$MOD_TX_DIR/touched" || return 1
    _mr_undo_sha= _mr_undo_ref= _mr_web_sha=
    if [ "${7:-}" = plan ]; then
        cp "$_mr_work/mod-have" "$MOD_TX_DIR/have" &&
            cp "$_mr_work/mod-web" "$MOD_TX_DIR/undo-web" || return 1
        _mr_need=${PI_MOD_UNDO_KB:-0}
        _mr_undo_ref=${PI_MOD_UNDO_REF:-}
    else
        : > "$MOD_TX_DIR/have" || return 1
        while IFS= read -r _mr_f; do
            mod_tx_check_path "$ENODIA_DIR" "$_mr_f" || return 1
            if [ -e "$ENODIA_DIR/$_mr_f" ]; then
                [ -f "$ENODIA_DIR/$_mr_f" ] && printf '%s\n' "$_mr_f" >> "$MOD_TX_DIR/have" || return 1
            fi
        done < "$MOD_TX_DIR/touched"
        _mr_need=$(mod_tx_archive_kb "$MOD_TX_DIR/have") || return 1
    fi
    mod_tx_room "$ENODIA_BOOT" 0 boot || return 1
    if [ -s "$MOD_TX_DIR/undo-web" ]; then
        mod_tx_room "$ENODIA_STATE" "$PI_MOD_WEB_KB" state &&
            _mr_web_sha=$(mod_tx_archive "$MOD_TX_DIR/undo-web.tar.gz" "$MOD_TX_DIR/undo-web") || return 1
    elif [ -n "$_mr_undo_ref" ]; then
        [ -f "$_mr_undo_ref" ] && [ ! -L "$_mr_undo_ref" ] &&
            _mr_undo_sha=$(update_sha256 "$_mr_undo_ref") &&
            [ "$_mr_undo_sha" = "$PI_MOD_REF_SHA" ] || return 1
    elif [ -s "$MOD_TX_DIR/have" ]; then
        mod_tx_room "$ENODIA_STATE" "$_mr_need" state &&
            _mr_undo_sha=$(mod_tx_archive "$MOD_TX_DIR/undo.tar.gz" "$MOD_TX_DIR/have") || return 1
    fi
    for _mr_f in $mod_tx_state_files; do
        [ ! -L "$ENODIA_STATE/$_mr_f" ] || return 1
        if [ -f "$ENODIA_STATE/$_mr_f" ]; then cp -p "$ENODIA_STATE/$_mr_f" "$MOD_TX_DIR/state/$_mr_f" || return 1; fi
    done
    if [ "$_mr_body_kind" = modules ] &&
        { grep -qxF zapret.sh "$MOD_TX_DIR/touched" || case " ${8:-} " in *" nfqws "*) true ;; *) false ;; esac; }; then
        [ ! -L "$ENODIA_STATE/.nfq-kmods" ] || return 1
        if [ -f "$ENODIA_STATE/.nfq-kmods" ]; then
            cp -p "$ENODIA_STATE/.nfq-kmods" "$MOD_TX_DIR/state/.nfq-kmods" || return 1
        fi
        if [ -f "$ENODIA_DIR/nfq-platform.sh" ] &&
            sh "$ENODIA_DIR/nfq-platform.sh" installed >/dev/null 2>&1; then
            : > "$MOD_TX_DIR/nfq-cache-ready" || return 1
        fi
        : > "$MOD_TX_DIR/nfq-tracked" || return 1
    fi
    if [ "${6:-0}" = 1 ]; then
        _mr_cron=${ENODIA_CRONTAB:-/etc/crontabs/root}
        [ ! -L "$_mr_cron" ] || return 1
        if [ -f "$_mr_cron" ]; then cp -p "$_mr_cron" "$MOD_TX_DIR/crontab" || return 1; fi
        : > "$MOD_TX_DIR/cron-tracked" || return 1
    fi
    _mr_uuid= _mr_store= _mr_layout=
    if [ -f "$ENODIA_BOOT/.full-store" ]; then
        _mr_store=${ENODIA_DIR%/*}
        command -v store_device >/dev/null 2>&1 || . "$_mr_boot_src/mount-lib.sh"
        [ "$ENODIA_DIR" = "$_mr_store/enodia" ] && [ "$ENODIA_STATE" = "$_mr_store/enodia-state" ] &&
            [ "$ENODIA_BIN" = "$_mr_store/bin" ] && store_device "$_mr_store" rw >/dev/null || return 1
        _mr_uuid=$(cat "$_mr_store/.full-store-id" 2>/dev/null) || return 1
        [ -n "$_mr_uuid" ] || return 1
        _mr_layout=full
    elif [ -f "$ENODIA_STATE/.bin-store" ]; then
        _mr_store=$(store_root)
        [ -n "$_mr_store" ] || return 1
        _mr_uuid=$(store_bin_identity "$_mr_store") &&
            lbl_commit "$ENODIA_STATE/.bin-store-id" "$_mr_uuid" || return 1
        _mr_layout=bins
    fi
    _mr_parked=
    if [ -n "${8:-}" ] || { [ -n "${5:-}" ] && [ -s "$5" ]; }; then
        mkdir -p "$ENODIA_BIN" && _mr_parked=$(mod_tx_park_list "${5:-}" "${8:-}") || return 1
    fi
    _mr_cid=$(mod_tx_dir_id "$ENODIA_DIR") && _mr_sid=$(mod_tx_dir_id "$ENODIA_STATE") &&
        _mr_tid=$(mod_tx_dir_id "$MOD_TX_DIR") || return 1
    _mr_start=$(mod_tx_start_id "$$")
    [ -n "$_mr_start" ] || return 1
    _mr_boot_id=$(mod_tx_boot_id)
    MOD_TX_OWNER="$$:$_mr_start"; export MOD_TX_OWNER
    MOD_TX_BODY="$(printf 'kind=%s\ndir=%s' "$_mr_body_kind" "$ENODIA_DIR")
dir_id=$_mr_cid
state=$ENODIA_STATE
state_id=$_mr_sid
bin=$ENODIA_BIN
store=$_mr_store
uuid=$_mr_uuid
layout=$_mr_layout
undo=${MOD_TX_DIR##*/}
undo_id=$_mr_tid
undo_ref=$_mr_undo_ref
undo_web_sha=$_mr_web_sha
pid=$$
pid_start=$_mr_start
boot_id=$_mr_boot_id"
    # The next publication replaces the only link to any pending sweep.
    if [ "$_mr_body_kind" = update ] && [ -f "$ENODIA_BOOT/.mod-gone" ]; then
        [ ! -L "$ENODIA_BOOT/.mod-gone" ] &&
            mod_tx_copy "$ENODIA_BOOT/.mod-gone" "$MOD_TX_DIR/prior-gone" 600 || return 1
        MOD_TX_BODY="$MOD_TX_BODY
prior_gone=saved"
    fi
    if [ "$_mr_body_kind" = update ] && [ "${LOCK_MINE:-0}" = 1 ]; then
        MOD_TX_BODY="$MOD_TX_BODY
switch_lock=$SWITCH_LOCK"
    elif [ "$_mr_body_kind" = modules ] && [ "${SWMINE:-0}" = 1 ]; then
        MOD_TX_BODY="$MOD_TX_BODY
switch_lock=$SWLOCK"
    fi
    if [ "$_mr_body_kind" = update ] && [ -n "${UPDATE_WS_DIR:-}" ]; then
        _mr_work_id=$(update_ws_id "$_mr_work") || return 1
        MOD_TX_BODY="$MOD_TX_BODY
work=$_mr_work
work_id=$_mr_work_id
ws=$UPDATE_WS_DIR
ws_id=$UPDATE_WS_ID"
    fi
    (
        read -r _mr_owner _mr_stat < /proc/self/stat && mod_tx_lock "$_mr_owner" || exit 1
        trap 'lbl_lock_drop_owned "$ENODIA_BOOT/.mod-recovery.lock" "$_mr_owner"' EXIT
        mod_tx_boot "$_mr_boot_src" prepare "$_mr_body_kind"
    )
}

mod_tx_publish_mark() {
    lbl_durable "$MOD_TX_MARK" 600 text "stage=$1
listener_restart=${MOD_TX_LISTENER_RESTART:-0}
$MOD_TX_BODY
undo_sha=$_mr_undo_sha"
}

mod_tx_web_unlink() (
    while IFS= read -r _mrw_f; do
        case "$_mrw_f" in web/assets/panel.js|web/assets/panel.css) ;; *) exit 1 ;; esac
        mod_tx_check_path "$ENODIA_DIR" "$_mrw_f" && rm -f "$ENODIA_DIR/$_mrw_f" || exit 1
    done < "$MOD_TX_DIR/undo-web"
    sync
)

mod_tx_web_swap() {
    if [ -s "$MOD_TX_DIR/have" ]; then
        mod_tx_room "$ENODIA_STATE" "$PI_MOD_UNDO_KB" state &&
            _mr_undo_sha=$(mod_tx_archive "$MOD_TX_DIR/undo.tar.gz" "$MOD_TX_DIR/have") || return 1
    fi
}

# The state-side copy keeps a frozen parent from reclaiming live work.
# Only the resident record determines how to restore a mixed tree.
mod_tx_stage() {
    lbl_durable "$MOD_TX_JOURNAL" 600 text "stage=$1
listener_restart=${MOD_TX_LISTENER_RESTART:-0}
$MOD_TX_BODY" && mod_tx_publish_mark "$1"
}

mod_tx_workspace_release() (
    [ "$(mod_tx_value "$MOD_TX_MARK" kind)" = update ] || exit 0
    _mrw_old_store=$(mod_tx_value "$MOD_TX_MARK" store)
    for _mrw_key in work ws; do
        _mrw_path=$(mod_tx_value "$MOD_TX_MARK" "$_mrw_key")
        _mrw_id=$(mod_tx_value "$MOD_TX_MARK" "${_mrw_key}_id")
        [ -n "$_mrw_path" ] && [ -n "$_mrw_id" ] || continue
        if [ "$_mr_layout" = bins ] && [ -z "$_mr_store" ] && [ -n "$_mrw_old_store" ]; then
            case "$_mrw_path" in "$_mrw_old_store"/*) continue ;; esac
        fi
        if [ -n "$_mrw_old_store" ] && [ -n "$_mr_store" ]; then
            case "$_mrw_path" in "$_mrw_old_store"/*)
                _mrw_path="$_mr_store/${_mrw_path#"$_mrw_old_store"/}"
                _mrw_id=$(update_ws_rebound_id "$_mrw_path" "$_mrw_id") || continue ;;
            esac
        fi
        if [ -n "${1:-}" ] && [ -n "${2:-}" ] && [ "$1" != "$2" ] &&
            _mrw_rebound=$(update_ws_resident_stage_id "$_mrw_path" "$_mrw_id"); then
            _mrw_id=$_mrw_rebound
        fi
        update_ws_rescue_markers clear "$_mrw_path" "$_mrw_id" || exit 1
    done
)

mod_tx_retire() {
    mod_tx_dir_matches "$MOD_TX_DIR" undo_id &&
        mod_tx_dir_matches "$ENODIA_STATE" state_id || return 1
    # Every successful undo, including a web-only retry, ends here. A cut
    # must never expose the aborted update's list without its recovery fence.
    _mrt_list="$ENODIA_BOOT/.mod-gone"
    if [ "$(mod_tx_value "$MOD_TX_MARK" kind)" = update ]; then
        _mrt_prior=$(mod_tx_value "$MOD_TX_MARK" prior_gone)
        if [ "$_mrt_prior" = saved ]; then
            mod_tx_required "$MOD_TX_DIR/prior-gone" || return "$?"
            mod_tx_copy "$MOD_TX_DIR/prior-gone" "$_mrt_list" 600 || return 1
        elif [ -f "$_mrt_list" ]; then
            # Older markers identified an untouched list by inode only.
            _mrt_ino=$(stat -c %i "$_mrt_list") || return 1
            [ "$_mrt_ino" = "$_mrt_prior" ] || { rm -f "$_mrt_list" && sync; } || return 1
        fi
    fi
    mod_tx_locks_release || return 1
    mod_tx_drop_records || :
    rm -f "$MOD_TX_MARK" && sync || return 1
    mod_tx_discard
}

mod_tx_drop_records() {
    for _mrd in "$MOD_TX_JOURNAL" "$ENODIA_BOOT/.mod-post-child" "$ENODIA_BOOT/.mod-post-fetch" "$ENODIA_BOOT/.mod-post-remove"; do
        lbl_durable "$_mrd" clean && rm -f "$_mrd" || return 1
    done
    lbl_durable "$MOD_TX_MARK" clean && sync
}

mod_tx_discard() {
    [ -d "$MOD_TX_DIR" ] && [ ! -L "$MOD_TX_DIR" ] && update_ws_no_submounts "$MOD_TX_DIR" || return 1
    rm -rf "$MOD_TX_DIR"
}

mod_tx_locks_release() (
    _mrs_lock=$(mod_tx_value "$MOD_TX_MARK" switch_lock)
    _mrs_owner=$(mod_tx_value "$MOD_TX_MARK" pid)
    [ -n "$_mrs_owner" ] || exit 0
    if [ "$(mod_tx_value "$MOD_TX_MARK" boot_id)" = "$(mod_tx_boot_id)" ]; then
        [ -z "$(mod_tx_start_id "$_mrs_owner")" ] || exit 0
    else
        # The selection lease is persistent. The switch and cron locks are RAM.
        _mrs_lock=
    fi
    if [ -n "$_mrs_lock" ] && [ ! -L "$_mrs_lock" ] &&
        [ "$(cat "$_mrs_lock" 2>/dev/null)" = "$_mrs_owner" ]; then
        rm -f "$_mrs_lock" || exit 1
    fi
    _mrs_cron=
    if [ -f "$MOD_TX_DIR/cron-tracked" ]; then
        . "$ENODIA_BOOT/mod-tx-cron-lib.sh" || exit 1
        _mrs_cron=$(cron_lock_of "${ENODIA_CRONTAB:-/etc/crontabs/root}")
    fi
    for _mrs_lock in "$ENODIA_STATE/.mod-selection.lock" "$_mrs_cron"; do
        [ -n "$_mrs_lock" ] && [ -d "$_mrs_lock" ] && [ ! -L "$_mrs_lock" ] || continue
        if [ "$_mrs_lock" != "$_mrs_cron" ]; then
            lbl_take_guard "$_mrs_lock"
            if lbl_selection_lease_live "$_mrs_lock/lease" || lbl_fd_busy 7 "$_lbl_parent"; then exit 1; fi
        fi
        # A cut between mkdir and the pid write leaves an empty directory.
        if [ ! -e "$_mrs_lock/pid" ]; then
            sleep 1
            rmdir "$_mrs_lock" 2>/dev/null && continue
        fi
        [ ! -L "$_mrs_lock/pid" ] && lbl_lock_drop_owned "$_mrs_lock" "$_mrs_owner" || exit 1
    done
)

mod_tx_check_sweep() (
    [ -f "$1" ] && [ ! -L "$1" ] || exit 1
    _mrs_man="$ENODIA_DIR/update-manifest.txt"
    _mrs_sums="$ENODIA_DIR/.pkg-sums"
    [ -s "$_mrs_man" ] && [ ! -L "$_mrs_man" ] && [ ! -L "$_mrs_sums" ] || exit 1
    _mrs_live=$(awk '{
        if ($0 !~ /^[[:space:]]*#/ && NF) print
    }' "$_mrs_man") || exit 1
    [ -n "$_mrs_live" ] || exit 1
    if [ -f "$_mrs_sums" ]; then
        _mrs_hash_paths=$(awk 'NF != 2 {bad=1} {print $2} END {exit bad}' "$_mrs_sums") || exit 1
        _mrs_live=$(printf '%s\n%s\n' "$_mrs_live" "$_mrs_hash_paths")
    fi
    _mrs_live=$(printf '%s\n' "$_mrs_live" .pkg-sums update-manifest.txt)
    printf '%s\n' "$_mrs_live" | while IFS= read -r _mrs_f; do
        mod_tx_check_path "$ENODIA_DIR" "$_mrs_f" || exit 1
    done || exit 1
    while IFS= read -r _mrs_f || [ -n "$_mrs_f" ]; do
        case "$_mrs_f" in @tight-flash|@proton) continue ;; esac
        mod_tx_check_path "$ENODIA_DIR" "$_mrs_f" || exit 1
        [ ! -e "$ENODIA_DIR/$_mrs_f" ] || [ -f "$ENODIA_DIR/$_mrs_f" ] || exit 1
        printf '%s\n' "$_mrs_live" | LC_ALL=C grep -ixF -e "$_mrs_f" >/dev/null
        [ "$?" = 1 ] || exit 1
    done < "$1"
)

mod_tx_retire_snaps() (
    _mrs_dir="$ENODIA_STATE/.gh-backup"
    [ ! -L "$_mrs_dir" ] && mkdir -p "$_mrs_dir" && update_ws_id "$_mrs_dir" >/dev/null &&
        update_ws_no_submounts "$_mrs_dir" || exit 1
    for _mrs_file in "$_mrs_dir"/*.tar.gz "$_mrs_dir"/*.tar.gz.meta; do
        printf '%s\n' "${_mrs_file##*/}" | grep -qE '^[0-9]{8}-[0-9]{6}\.tar\.gz(\.meta)?$' || continue
        rm -f "$_mrs_file" || exit 1
    done
    lbl_durable "$_mrs_dir/.tight-flash" 600 :
)

mod_tx_sweep() (
    _mrs_list=${1:-"$ENODIA_BOOT/.mod-gone"}
    [ -f "$_mrs_list" ] || exit 0
    sync && mod_tx_check_sweep "$_mrs_list" && update_ws_no_submounts "$ENODIA_DIR" || exit 1
    if grep -qxF -e proton.sh -e @proton "$_mrs_list"; then
        rm -f "$ENODIA_STATE/.proton-source.conf" "$ENODIA_STATE/.proton-results" \
            "$ENODIA_STATE/.proton-source.conf.enodia-new" "$ENODIA_STATE/.proton-results.enodia-new" || exit 1
        if grep -qxF proton.sh "$_mrs_list"; then rm -f "$ENODIA_STATE/.proton-sites" || exit 1; fi
    fi
    while IFS= read -r _mrs_f || [ -n "$_mrs_f" ]; do
        [ "$_mrs_f" != @proton ] || continue
        if [ "$_mrs_f" = @tight-flash ]; then
            [ -z "$1" ] && mod_tx_retire_snaps || exit 1
            continue
        fi
        mod_tx_check_path "$ENODIA_DIR" "$_mrs_f" || exit 1
        rm -f "$ENODIA_DIR/$_mrs_f" || exit 1
    done < "$_mrs_list"
    # Only the update sweep owns selection here. Release it before the last
    # retry marker disappears. The recovery lease still serializes commit.
    if [ -z "$1" ]; then lbl_lock_drop_owned "$ENODIA_STATE/.mod-selection.lock" || exit 1; fi
    sync && rm -f "$_mrs_list" && sync
)

# Only after commit, still fenced, including recovery after a power cut.
mod_tx_adopt() (
    [ -f "$ENODIA_DIR/backup-lib.sh" ] || exit 0
    umask 077
    export ENODIA_DIR ENODIA_STATE
    if [ -f "$ENODIA_DIR/modules-lib.sh" ]; then . "$ENODIA_DIR/modules-lib.sh"; fi
    . "$ENODIA_DIR/backup-lib.sh"
    if command -v bk_leaves >/dev/null 2>&1; then bk_leaves bk_leaf_action adopt; fi
)

mod_tx_finish_modules() {
    # Once the resident stage is durable no restart may restore the old
    # projection. Keep the fence up until the code sweep is durable and every
    # parked program is written down as garbage. Its volume may be away.
    [ "$(mod_tx_value "$MOD_TX_MARK" kind)" = modules ] &&
        [ "$(mod_tx_value "$MOD_TX_MARK" stage)" = mod_committed ] &&
        mod_tx_dir_matches "$MOD_TX_DIR" undo_id &&
        sync && mod_tx_park_commit "${MOD_TX_DIR##*/}" && mod_tx_settle &&
        mod_tx_sweep "$MOD_TX_DIR/.mod-gone" && sync || return 1
    mod_tx_adopt || :
}

mod_tx_cleanup() {
    # Both the installer and boot recovery hold selection through adoption and unlinks.
    mod_tx_adopt || :
    mod_tx_sweep && return 0
    sh "$ENODIA_DIR/events.sh" add update-cleanup 0 \
        "Обновление установлено" "Не удалось удалить прежние файлы. Очистка отложена." >/dev/null 2>&1
    return 1
}

mod_panel_restart() {
    (unset GATEWAY_INTERFACE; sh "$ENODIA_DIR/web-ui.sh" restart) 6>&- 7>&- || return 1
    _mpp_host=$(sh "$ENODIA_DIR/web-ui.sh" status 2>/dev/null |
        sed -n 's/.*http:\/\/\([0-9.]*\):8088.*/\1/p')
    case "$_mpp_host" in ''|*[!0-9.]*) return 1 ;; esac
    wget -q -T 5 -O /dev/null "http://$_mpp_host:8088/"
}

mod_tx_restore_panel() {
    if { [ "$1" = mod_post ] || [ "$(mod_tx_value "$MOD_TX_MARK" listener_restart)" = 1 ]; } &&
        [ -s "$ENODIA_STATE/.panel-pass" ] && [ -f "$ENODIA_DIR/web-ui.sh" ]; then
        mod_panel_restart || :  # heal retries the listener independently
    fi
}

# 4 means a required preimage is gone or contradicts its receipt. A failed
# read, hash program or tar process alone proves nothing about those bytes.
mod_tx_required() {
    [ ! -L "$1" ] || return 1
    [ -e "$1" ] || return 4
    [ -f "$1" ]
}

mod_tx_restore_files() {
    _mr_out=$1
    _mr_web_expected=$(sed -n 's/^undo_web_sha=//p' "$MOD_TX_MARK") || return 1
    if [ -n "$_mr_web_expected" ]; then
        _mr_web="$MOD_TX_DIR/undo-web.tar.gz"
        mod_tx_required "$_mr_web" || return $?
        [ "$(update_sha256 "$_mr_web")" = "$_mr_web_expected" ] || {
            _mr_web_sha_now=$(update_sha256 "$_mr_web") || return 1
            [ "$_mr_web_sha_now" = "$_mr_web_expected" ] || { MOD_BAD_UNDO=$_mr_web; return 4; }
        }
        mod_tx_archive_matches "$_mr_web" "$MOD_TX_DIR/undo-web" || return $?
        while IFS= read -r _mr_f; do
            case "$_mr_f" in web/assets/panel.js|web/assets/panel.css) ;; *) return 1 ;; esac
            mod_tx_check_path "$ENODIA_DIR" "$_mr_f" || return 1
        done < "$MOD_TX_DIR/undo-web"
    fi
    case "$_mr_out" in mod_web_pack|mod_web_only)
        # A cut during the second archive can leave a partial adjacent draft.
        # Only private undo can be reclaimed here.
        rm -f "$MOD_TX_DIR/undo.tar.gz" "$MOD_TX_DIR"/undo.tar.gz.*.new && sync || return 1
        [ -n "$_mr_web_expected" ] && mod_tx_web_unlink &&
            tar -xzf "$_mr_web" -C "$ENODIA_DIR" && sync || return 1
        if [ "$_mr_out" = mod_web_only ]; then mod_tx_restore_panel "$_mr_out" || return 1; fi
        return 0
        ;;
    esac
    mod_tx_required "$MOD_TX_DIR/touched" && mod_tx_required "$MOD_TX_DIR/have" || return $?
    _mr_expected_sha=$(sed -n 's/^undo_sha=//p' "$MOD_TX_MARK") || return 1
    if [ -s "$MOD_TX_DIR/have" ]; then
        _mr_undo="$MOD_TX_DIR/undo.tar.gz"
        _mr_ref=$(sed -n 's/^undo_ref=//p' "$MOD_TX_MARK") || return 1
        if [ -n "$_mr_ref" ]; then
            _mr_snap=${_mr_ref##*/}
            [ "$_mr_ref" = "$(mod_tx_value "$MOD_TX_MARK" state)/.gh-backup/$_mr_snap" ] || return 1
            case "$_mr_snap" in ????????-??????.tar.gz) ;; *) return 1 ;; esac
            _mr_undo="$ENODIA_STATE/.gh-backup/$_mr_snap"
            [ ! -L "$ENODIA_STATE/.gh-backup" ] && [ ! -L "$_mr_undo" ] || return 1
        fi
        mod_tx_required "$_mr_undo" || return $?
        _mr_actual_sha=$(update_sha256 "$_mr_undo") || return 1
        [ -n "$_mr_expected_sha" ] && [ "$_mr_actual_sha" = "$_mr_expected_sha" ] || {
            [ -n "$_mr_ref" ] || MOD_BAD_UNDO=$_mr_undo
            return 4
        }
        if [ -z "$_mr_ref" ]; then
            mod_tx_archive_matches "$_mr_undo" "$MOD_TX_DIR/have" || return $?
        fi
    elif [ -n "$_mr_expected_sha" ]; then
        return 4
    fi
    while IFS= read -r _mr_f; do
        mod_tx_check_path "$ENODIA_DIR" "$_mr_f" || return 1
    done < "$MOD_TX_DIR/touched"
    if [ -f "$MOD_TX_DIR/nfq-tracked" ]; then
        if [ ! -f "$MOD_TX_DIR/state/.nfq-kmods" ] && [ ! -f "$MOD_TX_DIR/nfq-cache-ready" ] &&
            [ -f "$ENODIA_DIR/nfq-platform.sh" ]; then
            sh "$ENODIA_DIR/nfq-platform.sh" remove || return 1
        fi
        if grep -qxF zapret.sh "$MOD_TX_DIR/touched" && ! grep -qxF zapret.sh "$MOD_TX_DIR/have"; then
            rm -f "$ENODIA_DIR/zapret-tls.bin" "$ENODIA_DIR/zapret-quic.bin" || return 1
        fi
    fi
    if [ "$(mod_tx_value "$MOD_TX_MARK" kind)" = update ]; then
        rm -f "$ENODIA_BOOT/VERSION" || return 1
    fi
    lbl_durable "$ENODIA_BOOT/.mods-gen" clean &&
        lbl_durable "$ENODIA_BOOT/.mod-gone" clean || return 1
    while IFS= read -r _mr_f; do
        lbl_durable "$ENODIA_DIR/$_mr_f" clean || return 1
        rm -f "$ENODIA_DIR/$_mr_f.new" "$ENODIA_DIR/$_mr_f" || return 1
    done < "$MOD_TX_DIR/touched"
    sync || return 1
    if [ -s "$MOD_TX_DIR/have" ]; then
        tar -xzf "$_mr_undo" -C "$ENODIA_DIR" -T "$MOD_TX_DIR/have" || return 1
    fi
    for _mr_f in $mod_tx_state_files; do
        lbl_durable "$ENODIA_STATE/$_mr_f" clean || return 1
        if [ -f "$MOD_TX_DIR/state/$_mr_f" ]; then
            mod_tx_copy "$MOD_TX_DIR/state/$_mr_f" "$ENODIA_STATE/$_mr_f" 600 || return 1
        else
            rm -f "$ENODIA_STATE/$_mr_f" || return 1
        fi
    done
    if [ -f "$MOD_TX_DIR/nfq-tracked" ]; then
        # A firmware change can leave dormant intent. Rebuild only on an exact
        # supported profile, then restore the original intent independently.
        if { [ -f "$MOD_TX_DIR/state/.nfq-kmods" ] || [ -f "$MOD_TX_DIR/nfq-cache-ready" ]; } &&
            [ -f "$ENODIA_DIR/nfq-platform.sh" ] &&
            sh "$ENODIA_DIR/nfq-platform.sh" supported >/dev/null 2>&1; then
            sh "$ENODIA_DIR/nfq-platform.sh" install || return 1
        fi
        if [ -f "$MOD_TX_DIR/state/.nfq-kmods" ]; then
            mod_tx_copy "$MOD_TX_DIR/state/.nfq-kmods" "$ENODIA_STATE/.nfq-kmods" 600 || return 1
        else
            rm -f "$ENODIA_STATE/.nfq-kmods" || return 1
        fi
    fi
    if [ -f "$MOD_TX_DIR/cron-tracked" ]; then
        (
            . "$ENODIA_BOOT/mod-tx-cron-lib.sh" || exit 1
            _mrc_file=${ENODIA_CRONTAB:-/etc/crontabs/root}
            CRON_RECOVERING=1; cron_tx_hold "$_mrc_file" || exit 1
            trap 'cron_drop' EXIT
            [ -n "${ENODIA_CRON_HOLDER:-}" ] && [ "$(cat "$(cron_lock_of "$_mrc_file")/pid" 2>/dev/null)" = "$ENODIA_CRON_HOLDER" ] || exit 1
            [ ! -L "$_mrc_file" ] || exit 1
            if [ -f "$MOD_TX_DIR/crontab" ]; then
                mod_tx_copy "$MOD_TX_DIR/crontab" "$_mrc_file" 600 || exit 1
            else
                lbl_durable "$_mrc_file" clean && rm -f "$_mrc_file" || exit 1
            fi
            cron_module_reload
        ) || return 1
    fi
    sync || return 1
    if [ -n "$_mr_web_expected" ]; then
        # Persist the completed code and state restore before releasing undo.
        # A retry now needs only the validated web archive.
        _mr_probe=$(mod_tx_value "$MOD_TX_MARK" listener_restart)
        if [ "$_mr_out" = mod_post ]; then _mr_probe=1; fi
        lbl_durable "$MOD_TX_MARK" 600 sed -e 's/^stage=.*/stage=mod_web_only/' \
            -e "s/^listener_restart=.*/listener_restart=${_mr_probe:-0}/" "$MOD_TX_MARK" && sync || return 1
        mod_tx_restore_files mod_web_only || return 1
    else
        mod_tx_restore_panel "$_mr_out" || return 1
    fi
}

mod_tx_restore_ks() (
    _mrk_lock=/tmp/enodia-slot-rules.lock
    if ! lbl_lock_take "$_mrk_lock" 'mark-core\.sh' "" "" 5 2>/dev/null; then
        echo '[mod-recover] Killswitch rules lock busy; live selectors kept' >&2
        exit 0
    fi
    trap 'lbl_lock_drop "$_mrk_lock"' EXIT
    trap 'exit 1' HUP INT TERM PIPE

    # A delete can also match a rule with extra selectors. Only delete the
    # exact rows that precede any such rule with the same priority and mark.
    _mrk_scan='
        $1=="116:" || $1=="117:" {
            for (i=2; i<NF && $i!="fwmark"; i++) {}
            selector=$(i+1)
            if (i>=NF || selector !~ /^0x[1234567]\/0x[7f]$/) next
            k=substr($1,1,3) " " substr(selector,1,3)
            own=i==4 && $2=="from" && $3=="all" &&
                ($1=="116:" ? NF==9 && $6=="iif" && $7=="lo" &&
                    ($8=="lookup" || $8=="table") && ($9=="main" || $9=="254") :
                    NF==6 && ($6=="unreachable" || $6=="7"))
            if (selector ~ /\/0x7$/) { if (own) narrow[k]=1 }
            else if (!own) foreign[k]=1
            else {
                if ($1=="117:") block[k]=1
                if (!foreign[k]) wide[k]++
            }
        }
        END {
            if (phase=="add") {
                for (p=116; p<=117; p++) for (m=1; m<=7; m++) {
                    k=p " 0x" m
                    if (wide[k]) print k, narrow[k]+0
                }
            } else if (phase=="verify") {
                for (m=1; m<=7; m++) if (block["117 0x" m]) printf " 0x%d/0xf", m
            } else {
                for (p=117; p>=116; p--) for (m=1; m<=7; m++) {
                    k=p " 0x" m
                    if (wide[k] && narrow[k] && index(ready,"\n" k "\n") &&
                        (phase=="del" || index(retry,"\n" k "\n"))) print k, wide[k]
                }
            }
        }'
    _mrk_ready= _mrk_retry=
    # Read back the narrow rule before deleting, and confirm it again before
    # retrying a failed delete. Keep the same lock through the final readback.
    for _mrk_phase in add del retry verify; do
        case "$_mrk_phase" in
            del) [ -n "$_mrk_ready" ] || continue ;;
            retry) [ -n "$_mrk_retry" ] || continue ;;
        esac
        _mrk_rules=$(LC_ALL=C ip rule show 2>&1) || exit 0
        case "$_mrk_rules" in *'Dump was interrupted'*) exit 0 ;; esac
        _mrk_plan=$(printf '%s\n' "$_mrk_rules" |
            awk -v phase="$_mrk_phase" -v ready="$_mrk_ready" -v retry="$_mrk_retry" "$_mrk_scan") || exit 0
        [ -n "$_mrk_plan" ] || continue
        if [ "$_mrk_phase" = verify ]; then
            echo "[mod-recover] Legacy killswitch blocks remain at pref 117:$_mrk_plan" >&2
            break
        fi
        while read -r _mrk_pref _mrk_mark _mrk_count; do
            case "$_mrk_pref" in
                116) set -- iif lo lookup main ;;
                117) set -- unreachable ;;
            esac
            if [ "$_mrk_phase" = add ]; then
                [ "$_mrk_count" = 1 ] ||
                    ip rule add fwmark "$_mrk_mark/0x7" "$@" pref "$_mrk_pref" 2>/dev/null || continue
                _mrk_ready="$_mrk_ready
$_mrk_pref $_mrk_mark
"
            else
                while [ "$_mrk_count" -gt 0 ]; do
                    if ! ip rule del fwmark "$_mrk_mark/0xf" "$@" pref "$_mrk_pref" 2>/dev/null; then
                        if [ "$_mrk_phase" = del ]; then
                            _mrk_retry="$_mrk_retry
$_mrk_pref $_mrk_mark
"
                        fi
                        break
                    fi
                    _mrk_count=$((_mrk_count - 1))
                done
            fi
        done <<EOF
$_mrk_plan
EOF
    done
    exit 0
)

mod_tx_restore() {
    mod_tx_restore_files "$1" || return $?
    if [ "$(mod_tx_value "$ENODIA_DIR/ip-lib.sh" PBR_MASK)" = 0x7 ]; then
        _mrr_boot=$(mod_tx_boot_id)
        [ -n "$_mrr_boot" ] && [ "$_mrr_boot" = "$(mod_tx_value "$MOD_TX_MARK" boot_id)" ] || return 0
        # 1.7.0 checks the lock holder's cmdline for mark-core.sh.
        ENODIA_BOOT="$ENODIA_BOOT" sh "$ENODIA_BOOT/mod-recover.sh" restore-ks mark-core.sh || :
    fi
}

mod_tx_recover_legacy() {
    for _mrl_j in "$ENODIA_STATE/.proto-install.tx" "$ENODIA_STATE/.gh-update.recovery"; do
        [ -f "$_mrl_j" ] || continue
        case "$(mod_tx_value "$_mrl_j" stage)" in
            mod_*) rm -f "$_mrl_j" && sync || : ;;
        esac
    done
    UPDATE_RECOVERY_FILE="$ENODIA_STATE/.gh-update.recovery"
    UPDATE_RESTORED_FILE="$ENODIA_STATE/.gh-update.restored"
    [ -f "$UPDATE_RECOVERY_FILE" ] || return 0
    case "$(mod_tx_value "$UPDATE_RECOVERY_FILE" stage)" in rotate|swap) ;; mod_*) return 0 ;; *) return 1 ;; esac
    _mrl_pid=$(mod_tx_value "$UPDATE_RECOVERY_FILE" pid)
    _mrl_start=$(mod_tx_start_id "$_mrl_pid")
    if [ -n "$_mrl_start" ] && [ "$_mrl_start" = "$(mod_tx_value "$UPDATE_RECOVERY_FILE" pid_start)" ] &&
        [ "$(mod_tx_boot_id)" = "$(mod_tx_value "$UPDATE_RECOVERY_FILE" boot_id)" ]; then
        [ "$_mrl_pid" = "$PPID" ] || [ "${1:-}" = allow-live ]
        return $?
    fi
    update_ws_recover_legacy boot
}

mod_tx_find_store() {
    [ -n "$2" ] || return 1
    _mr_store=$(find_mounted_store "$1" "" "$2" rw) && return 0
    # This runs under recovery admission, before normal boot dispatch.
    # The resident helper probes candidates read-only before mounting our volume.
    store_locate "$1" "" "$2" &&
        store_device "$STORE_FOUND" rw >/dev/null &&
        store_matches_layout "$STORE_FOUND" "$1" "$2" || return 1
    _mr_store=$STORE_FOUND
}

mod_tx_owner_live() {
    [ -f "$MOD_TX_MARK" ] || return 1
    _mr_pid=$(mod_tx_value "$MOD_TX_MARK" pid)
    _mr_expected=$(mod_tx_value "$MOD_TX_MARK" pid_start)
    [ -n "$_mr_pid" ] && [ -n "$_mr_expected" ] || return 1
    _mr_running=$(mod_tx_start_id "$_mr_pid")
    _mr_recorded_boot=$(mod_tx_value "$MOD_TX_MARK" boot_id)
    _mr_current_boot=$(mod_tx_boot_id)
    [ -n "$_mr_running" ] && [ "$_mr_running" = "$_mr_expected" ] &&
        [ "$_mr_current_boot" = "$_mr_recorded_boot" ]
}

mod_tx_recover_locked() {
    _mr_store=
    if [ ! -f "$MOD_TX_MARK" ]; then
        . "$ENODIA_BOOT/mod-tx-store-lib.sh"
        if [ -f "$ENODIA_BOOT/mod-tx-mount-lib.sh" ]; then . "$ENODIA_BOOT/mod-tx-mount-lib.sh"; fi
        if [ "$1" = sweep ] && [ -f "$ENODIA_BOOT/.mod-gone" ]; then
            _mr_selection="$ENODIA_STATE/.mod-selection.lock"
            if lbl_lock_take "$_mr_selection" "$MOD_SELECTION_HOLDERS" "" first; then
                mod_tx_cleanup || :
                lbl_lock_drop_owned "$_mr_selection" || return 1
            fi
        fi
        mod_tx_settle || :
        mod_tx_recover_legacy "$1"
        return $?
    fi
    case "$1" in sweep|idle|settle) return 0 ;; esac
    MOD_TX_WHY="прежняя установка ещё работает"
    if mod_tx_owner_live; then
        [ "$MOD_TX_OWNER" = "$_mr_pid:$_mr_expected" ] || [ "${1:-}" = allow-live ]
        return $?
    fi
    _mr_wait=0
    while mod_tx_child_alive; do
        [ "$MOD_TX_OWNER" != "$_mr_pid:$_mr_expected" ] && [ "${1:-}" != allow-live ] || return 0
        [ "$_mr_wait" -lt 5 ] || return 1
        sleep 1
        _mr_wait=$((_mr_wait + 1))
    done
    _mr_recorded_dir=$(mod_tx_value "$MOD_TX_MARK" dir)
    MOD_TX_WHY="накопитель недоступен или каталоги установки изменились"
    _mr_recorded_state=$(mod_tx_value "$MOD_TX_MARK" state)
    _mr_recorded_bin=$(mod_tx_value "$MOD_TX_MARK" bin)
    _mr_recorded_boot=$(mod_tx_value "$MOD_TX_MARK" boot_id)
    _mr_current_boot=$(mod_tx_boot_id)
    ENODIA_DIR=$ENODIA_BOOT ENODIA_STATE=$ENODIA_BOOT ENODIA_BIN=$ENODIA_BOOT
    export ENODIA_DIR ENODIA_STATE ENODIA_BIN ENODIA_BOOT
    _mr_uuid=$(mod_tx_value "$MOD_TX_MARK" uuid)
    # Never source the tree under repair.
    if [ "$1" = pc ] && [ -n "$PI_HERE" ]; then
        . "$PI_HERE/mount-lib.sh"
    else
        [ -f "$ENODIA_BOOT/mod-tx-store-lib.sh" ] && [ -f "$ENODIA_BOOT/mod-tx-mount-lib.sh" ] || return 1
        . "$ENODIA_BOOT/mod-tx-store-lib.sh"
        . "$ENODIA_BOOT/mod-tx-mount-lib.sh"
    fi
    ENODIA_DIR=$_mr_recorded_dir ENODIA_STATE=$_mr_recorded_state ENODIA_BIN=$_mr_recorded_bin
    _mr_layout=$(mod_tx_value "$MOD_TX_MARK" layout)
    case "$_mr_layout" in
        full)
            [ "$(sed -n '2p' "$ENODIA_BOOT/.full-store")" = "$_mr_uuid" ] &&
                mod_tx_find_store recovery "$_mr_uuid" || return 1
            ENODIA_DIR="$_mr_store/enodia" ENODIA_STATE="$_mr_store/enodia-state" ENODIA_BIN="$_mr_store/bin" ;;
        bins)
            # Only the ledger concerns this drive, and the ledger can wait.
            [ ! -s "$ENODIA_BOOT/.bin-parked" ] || mod_tx_find_store bins "$_mr_uuid" || _mr_store= ;;
        '') ;;
        *) return 1 ;;
    esac
    mod_tx_dir_matches "$ENODIA_DIR" dir_id &&
        mod_tx_dir_matches "$ENODIA_STATE" state_id || return 1
    _mr_rel=$(mod_tx_value "$MOD_TX_MARK" undo)
    case "$_mr_rel" in .mod-undo.??????) ;; *) return 1 ;; esac
    MOD_TX_DIR="$ENODIA_STATE/$_mr_rel"
    if [ "$_mr_layout" = bins ] && [ -n "$_mr_store" ] &&
        [ "$(cat "$ENODIA_STATE/.bin-store" 2>/dev/null)" != "$_mr_store" ]; then
        lbl_commit "$ENODIA_STATE/.bin-store" "$_mr_store" && sync || return 1
    fi
    case "$(mod_tx_value "$MOD_TX_MARK" kind)" in
        update) MOD_TX_JOURNAL="$ENODIA_STATE/.gh-update.recovery" ;;
        modules) MOD_TX_JOURNAL="$ENODIA_STATE/.proto-install.tx" ;;
        *) return 1 ;;
    esac
    _mr_stage=$(mod_tx_value "$MOD_TX_MARK" stage)
    MOD_TX_WHY="не удалось прочитать или восстановить резервную копию — проверьте накопитель и свободную память"
    # Programs first: their originals do not depend on the undo archive, and
    # a forward repair that follows must find them in place.
    if [ "$_mr_stage" = mod_committed ]; then mod_tx_park_commit "$_mr_rel" || return 1; fi
    mod_tx_settle || return 1
    case "$_mr_stage" in
        mod_web_pack|mod_web_only|mod_swap|mod_post)
            if [ -e "$MOD_TX_DIR" ] || [ -L "$MOD_TX_DIR" ]; then
                mod_tx_dir_matches "$MOD_TX_DIR" undo_id || return 1
                _mr_rc=0
                mod_tx_restore "$_mr_stage" || _mr_rc=$?
            else
                _mr_rc=4
            fi
            if [ "$_mr_rc" = 4 ]; then
                # The lost undo held code and settings only. Declaring the
                # loss permanent requires proving their volume, not the bins.
                MOD_TX_WHY="накопитель недоступен или заменён"
                mod_tx_dir_matches "$ENODIA_DIR" dir_id && mod_tx_dir_matches "$ENODIA_STATE" state_id || return 1
                return 4
            fi
            [ "$_mr_rc" = 0 ] || return 1 ;;
        '') # The first publication precedes any destructive operation.
            mod_tx_dir_matches "$MOD_TX_DIR" undo_id || return 1
            if [ "$(mod_tx_value "$MOD_TX_JOURNAL" stage)" = rotate ] &&
                [ -z "$(mod_tx_value "$MOD_TX_MARK" undo_ref)" ]; then
                mod_tx_recover_legacy || return 1
            fi ;;
        mod_committed)
            # Without its directory the sweep list is gone for good, while the
            # selection on disk is the new one: only a full repair can finish.
            [ -e "$MOD_TX_DIR" ] || return 4
            mod_tx_finish_modules || return 1 ;;
        *) return 1 ;;
    esac
    mod_tx_workspace_release "$_mr_recorded_boot" "$_mr_current_boot" &&
        mod_tx_retire && mod_tx_recover_legacy
}

mod_tx_lock() {
    # This lease is never nested. A surviving pid equal to the new
    # interpreter is from a previous boot or a recycled process number.
    lbl_lock_take "$ENODIA_BOOT/.mod-recovery.lock" 'mod-recover\.sh|packages\.sh|pkg-install\.sh' "${1:-}" first
}

# The PC brings a complete kit, including this classifier. An older resident
# helper can only report a generic failure. Keep the same lease through commit.
mod_pc_gate() {
    MOD_TX_MARK="$ENODIA_BOOT/.mod-recovery"
    mod_tx_lock || { stop "восстановление уже занято — повторите позже"; return 1; }
    PI_RECOVERY_LOCK="$ENODIA_BOOT/.mod-recovery.lock"
    MOD_BAD_UNDO= MOD_TX_OWNER=
    daemon_ram_room 0 strict || { stop "не хватает ОЗУ — $DAEMON_RAM_WHY"; return 1; }
    _mpc_dir=$ENODIA_DIR _mpc_state=$ENODIA_STATE
    if [ -f "$MOD_TX_MARK" ]; then
        _mpc_rc=0
        mod_tx_recover_locked pc || _mpc_rc=$?
        case "$_mpc_rc" in
            0) MOD_TX_DIR= ;;
            4)
                # Older dispatchers return no paths on recovery failure.
                # Use only the verified roots even if the PC guessed flash.
                PI_LIVE=$ENODIA_DIR PI_STATE_ANCHOR=$ENODIA_STATE
                PI_LIVE_ID=$(update_ws_id "$PI_LIVE") && PI_STATE_ID=$(update_ws_id "$PI_STATE_ANCHOR") ||
                    { stop "каталоги установки недоступны"; return 1; }
                PI_FORWARD=1
                return 0 ;;
            *) stop "$MOD_TX_WHY"; return 1 ;;
        esac
    fi
    lbl_lock_drop_owned "$PI_RECOVERY_LOCK" || return 1
    PI_RECOVERY_LOCK=
    [ "$ENODIA_DIR" = "$_mpc_dir" ] && [ "$ENODIA_STATE" = "$_mpc_state" ] ||
        { stop "после восстановления изменился путь установки — запустите мастер ещё раз"; return 1; }
}

# Never count hypothetical reclaim: unlink first, then measure. No undo is left
# to need the files outside the projection. Of the private archives only one
# proved bad by a fresh digest may go. Its absence keeps recovery blocked.
mod_pc_room() {   # empty = a refusal is final, quiet = a smaller projection follows
    mod_pc_sweep || return 1
    if [ -n "$MOD_BAD_UNDO" ] && mod_tx_dir_matches "$MOD_TX_DIR" undo_id &&
        mod_tx_required "$MOD_BAD_UNDO"; then
        case "$MOD_BAD_UNDO" in
            "$MOD_TX_DIR/undo-web.tar.gz") _mpr_sha=$_mr_web_expected ;;
            "$MOD_TX_DIR/undo.tar.gz") _mpr_sha=$_mr_expected_sha ;;
            *) return 1 ;;
        esac
        [ -n "$_mpr_sha" ] && _mpr_actual=$(update_sha256 "$MOD_BAD_UNDO") &&
            [ "$_mpr_actual" != "$_mpr_sha" ] && rm -f "$MOD_BAD_UNDO" && sync || return 1
    fi
    pi_mod_admit 0 0 "$PI_FORWARD_QUIET"
}

# What the projection leaves out: modules of the signed catalog and web assets of
# other releases. The old manifest of a mixed tree is no authority to delete.
mod_pc_extras() (
    cd -P -- "$ENODIA_DIR" 2>/dev/null || exit 0
    {
        printf '%s\n' "$MOD_FILES" | awk -F '|' 'NF {print $2}'
        for _mpe_file in web/assets/panel.js web/assets/panel.css web/assets/lang-en.js web/assets/panel-*.gz web/assets/lang-en-*.gz; do
            printf '%s\n' "$_mpe_file"
        done
        # A screen chunk of any release, by the catalog's stems and our two spellings only: `ui-notes.js` beside them is not ours.
        printf '%s\n' "$MOD_FILES" | awk -F '|' '$2 ~ /^web\/assets\/ui-/ {print $2}' | while IFS= read -r _mpe_file; do
            case "$_mpe_file" in *.js.gz) _mpe_stem=${_mpe_file%-*} ;; *) _mpe_stem=${_mpe_file%.js} ;; esac
            printf '%s\n' "$_mpe_stem.js"
            for _mpe_file in "$_mpe_stem"-*.js.gz; do
                _mpe_code=${_mpe_file#"$_mpe_stem-"}; _mpe_code=${_mpe_code%.js.gz}
                case "$_mpe_code" in ''|*[!0-9]*) ;; *) printf '%s\n' "$_mpe_file" ;; esac
            done
        done
    } | awk '!seen[$0]++' | while IFS= read -r _mpe_file; do
        if [ -f "$_mpe_file" ] && ! grep -qxF -e "$_mpe_file" "$T/man"; then printf '%s\n' "$_mpe_file"; fi
    done
)

mod_pc_sweep() {
    while IFS= read -r _mps_file; do
        mod_tx_check_path "$ENODIA_DIR" "$_mps_file" && rm -f "$ENODIA_DIR/$_mps_file" || return 1
    done < "$T/mod-gone"
    sync
}

# The selection comes from a receipt when any can be trusted. Without one it is
# Full, and Lite with the owners of installed programs when Full cannot fit.
mod_pc_fit() {
    PI_FORWARD_PRESET=
    while :; do
        MOD_TX_WHY="не удалось проверить подпись, состав или суммы полного пакета"
        pi_mod_prepare && [ "$PI_CATALOG" = 1 ] || return 1
        MOD_TX_WHY="занята смена транспорта или компонентов"
        mod_tx_locks_release && pi_mod_hold || return 1
        MOD_TX_WHY="не удалось проверить пути или свободное место"
        PI_FORWARD_QUIET=
        [ "$PI_FORWARD_PRESET" != full ] || PI_FORWARD_QUIET=quiet
        lbl_commit_out "$T/old" mod_pc_extras && pi_prepare_swap || return 1
        pi_mod_plan && return 0
        [ "$PI_FORWARD_QUIET" = quiet ] || return 1
        log "полный состав не помещается — восстанавливаю «Лёгкий» и модули установленных программ"
        PI_FORWARD_PRESET=lite
    done
}

mod_pc_jobs() (
    . "$PI_HERE/cron-lib.sh" || exit 1
    _mpj_jobs="web-ui.sh"
    [ -f "$ENODIA_STATE/.vpn-deactivated" ] || _mpj_jobs="heal.sh watchdog.sh $_mpj_jobs"
    for _mpj_job in $_mpj_jobs; do
        [ -n "$(cron_owned_replace "${ENODIA_CRONTAB:-/etc/crontabs/root}" "$ENODIA_BOOT/boot.sh" "$ENODIA_DIR" "$_mpj_job" "" read)" ] || exit 1
    done
)

# Jobs of modules the projection left out would call files that are gone.
mod_pc_cron() (
    . "$PI_HERE/cron-lib.sh" || exit 1
    _mpc_table=${ENODIA_CRONTAB:-/etc/crontabs/root}
    _mpc_miss=$(cron_module_missing | tr '\n' ' ')
    [ -n "$_mpc_miss" ] || exit 0
    CRON_RECOVERING=1; cron_tx_hold "$_mpc_table" || exit 1
    trap cron_drop EXIT
    cron_module_project "$_mpc_miss" "$T" 1 "$_mpc_table" "$PI_HERE"
)

# A first installation can lose its undo before it ever reached cron. The tree is
# verified by now, so the ordinary installer finishes it under the same marker:
# success still means that the boot jobs exist, and a cut repeats the repair.
mod_pc_install() {
    log "заданий автозапуска нет — завершаю обычную установку"
    [ -f "$ENODIA_STATE/.prefs" ] || FRESH=1
    (
        PI_MOD=0 PI_CRON_DRAFT=
        # The installer borrows our switch lock. The resident kit is already
        # published and verified, so its own refresh has nothing to do.
        MOD_TX_OWNER="$$:$(mod_tx_start_id "$$")" ENODIA_RESIDENT_READY=1
        export MOD_TX_OWNER ENODIA_RESIDENT_READY
        pi_run_installer
    ) && mod_pc_jobs
}

# Do not run migrations, replay or a component job against a mixed generation.
# Existing boot cron entries stay in place. Only signed payload paths and
# derived receipts are replaced, so every prefix admits the same repair.
mod_pc_repair() {
    log "резервная копия отсутствует или повреждена — восстанавливаю файлы пакета без отката"
    MOD_TX_WHY="не удалось проверить подпись, состав или суммы полного пакета"
    [ -s "$SRC/release.txt" ] && [ ! -L "$SRC/release.txt" ] && pi_check_src || return 1
    mod_pc_fit || return 1
    MOD_TX_WHY="не удалось записать или проверить файлы и описание компонентов"
    pi_swap && pi_mod_publish && mod_verify_tree "$ENODIA_DIR" "$T/man" "$T/mod-sums" &&
        cmp -s "$ENODIA_STATE/.pkg-sums.full" "$PI_FULL_SUMS" &&
        pi_mod_receipt_valid "$ENODIA_STATE/.code-modules" "$MOD_IDS" && mod_pc_sweep || return 1
    MOD_TX_WHY="не удалось обновить загрузчик"
    pi_ws_guard && mod_tx_boot "$PI_HERE" verify && sync || return 1
    MOD_TX_WHY="не удалось завести задания автозапуска"
    PI_HANDOVER=1
    mod_pc_cron && { mod_pc_jobs || mod_pc_install; } || return 1
    MOD_TX_WHY="панель не ответила на порту 8088"
    sh "$PI_HERE/boot.sh" stub-down || return 1
    if [ -s "$ENODIA_STATE/.panel-pass" ]; then mod_panel_restart || return 1; fi
    MOD_TX_WHY="не удалось завершить восстановление — проверьте накопитель"
    if [ "$_mr_layout" = full ]; then store_device "$_mr_store" rw >/dev/null || return 1; fi
    _mpc_undo=
    if [ -e "$MOD_TX_DIR" ]; then
        mod_tx_dir_matches "$MOD_TX_DIR" undo_id && _mpc_undo=$(mod_tx_dir_id "$MOD_TX_DIR") || return 1
    fi
    pi_ws_guard && mod_tx_dir_matches "$ENODIA_STATE" state_id || return 1
    # The interrupted sweep can name files just restored. Only adoption
    # needs a retry marker after forward repair has swept the code.
    _mpc_adopt=0
    for _mpc_saved in "$ENODIA_STATE"/.*.restore-dormant "$ENODIA_STATE"/*.restore-dormant; do
        [ -f "$_mpc_saved" ] && [ ! -L "$_mpc_saved" ] || continue
        _mpc_adopt=1
        break
    done
    _mpc_gone="$ENODIA_BOOT/.mod-gone"
    if [ "$_mpc_adopt" = 1 ]; then
        lbl_durable "$_mpc_gone" 600 : || return 1
    elif [ -e "$_mpc_gone" ] || [ -L "$_mpc_gone" ]; then
        rm -f "$_mpc_gone" && sync || return 1
    fi
    mod_tx_workspace_release "$_mr_recorded_boot" "$_mr_current_boot" &&
        mod_tx_drop_records && rm -f "$MOD_TX_MARK" && sync || return 1
    if [ -n "$_mpc_undo" ] && [ "$(mod_tx_dir_id "$MOD_TX_DIR")" = "$_mpc_undo" ]; then mod_tx_discard || :; fi
    if [ "$_mpc_adopt" = 1 ]; then mod_tx_cleanup || :; fi
    log "пакет восстановлен, код $MOD_CODE, состав $PI_PRESET"
    # The PC side greps this exact token: a panel without a password never starts.
    [ -s "$ENODIA_STATE/.panel-pass" ] || log "PANEL_PASSWORD_REQUIRED: пароль панели не задан — задайте его, без пароля панель не запускается"
}

if [ "${0##*/}" = mod-recover.sh ]; then
    ENODIA_BOOT=${ENODIA_BOOT:-/data/usr/app/enodia-boot}
    ENODIA_DIR=${ENODIA_DIR:-/data/usr/app/enodia}
    ENODIA_STATE=${ENODIA_STATE:-/data/usr/app/enodia-state}
    ENODIA_BIN=${ENODIA_BIN:-/data/usr/app/enodia-bin}
    MOD_TX_MARK="$ENODIA_BOOT/.mod-recovery"
    # Use the same PID/start-time admission while resolving media and restoring.
    [ -f "$ENODIA_BOOT/mod-tx-label-lib.sh" ] || exit 1
    . "$ENODIA_BOOT/mod-tx-label-lib.sh"
    pid_runs() {
        [ -n "$(mod_tx_start_id "$1")" ] &&
            tr '\000' ' ' 2>/dev/null < "/proc/$1/cmdline" | grep -qE "$2"
    }
    if [ "$1" = restore-ks ]; then
        [ "$2" = mark-core.sh ] || exit 2
        mod_tx_restore_ks
        exit $?
    fi
    _mr_child_run=0
    case "$1" in run-installer|run-fetch|run-listener|run-gzip-listener|run-zapret|run-zapret-fetch|track-zapret-remove) _mr_child_run=1 ;; esac
    if [ "$1" = fence ]; then
        # A forward writer holds this lease but keeps the old marker.
        if [ "$2" = fallback ] && pid_runs "$(cat "$ENODIA_BOOT/.mod-recovery.lock/pid" 2>/dev/null)" 'pkg-install\.sh'; then exit 0; fi
        mod_tx_owner_live; exit $?
    fi
    if [ "$_mr_child_run" = 0 ]; then
        if mod_tx_owner_live; then
            [ "${MOD_TX_OWNER:-}" = "${_mr_pid:-}:${_mr_expected:-}" ] || [ "${1:-}" = allow-live ]
            exit $?
        fi
        if [ -f "$MOD_TX_MARK" ] && mod_tx_child_alive &&
            { [ "${MOD_TX_OWNER:-}" = "${_mr_pid:-}:${_mr_expected:-}" ] || [ "${1:-}" = allow-live ]; }; then
            exit 0
        fi
    fi
    _mr_lock="$ENODIA_BOOT/.mod-recovery.lock"
    case "$1" in idle|settle)
        _mr_holder=$(cat "$_mr_lock/pid" 2>/dev/null)
        if [ "$_mr_holder" != "$$" ] && pid_runs "$_mr_holder" 'mod-recover\.sh|packages\.sh|pkg-install\.sh'; then
            [ "$1" = idle ]; exit $?
        fi ;;
    esac
    mod_tx_lock || exit 1
    trap 'lbl_lock_drop_owned "$_mr_lock"' EXIT
    trap 'exit 1' INT TERM HUP
    if [ "$_mr_child_run" = 1 ]; then
        _mrc_parent=$(mod_tx_value "$MOD_TX_MARK" pid)
        _mrc_start=$(mod_tx_value "$MOD_TX_MARK" pid_start)
        [ -n "$_mrc_start" ] && [ "$MOD_TX_OWNER" = "$_mrc_parent:$_mrc_start" ] &&
            [ "$(mod_tx_start_id "$_mrc_parent")" = "$_mrc_start" ] &&
            [ "$(mod_tx_boot_id)" = "$(mod_tx_value "$MOD_TX_MARK" boot_id)" ] &&
            [ "$2" = "$(mod_tx_value "$MOD_TX_MARK" dir)" ] &&
            cd -P -- "$2" || exit 1
        _mrc_record=.mod-post-child
        _mrc_writer=$$
        if [ "$1" = run-zapret-fetch ]; then
            # Admit the writer under the same lock as rollback. A wrapper
            # that already died can no longer hand off its write.
            [ "$3" = nfqws ] && mod_tx_child_ref_alive .mod-post-child "$PPID" || exit 1
            _mrc_record=.mod-post-fetch
        elif [ "$1" = track-zapret-remove ]; then
            mod_tx_child_ref_alive .mod-post-child "$3" || exit 1
            _mrc_record=.mod-post-remove
            _mrc_writer=$PPID
        fi
        _mrc_writer_start=$(mod_tx_start_id "$_mrc_writer")
        [ -n "$_mrc_writer_start" ] && lbl_durable "$ENODIA_BOOT/$_mrc_record" 600 text "$MOD_TX_OWNER $_mrc_writer $_mrc_writer_start" && sync || exit 1
        lbl_lock_drop_owned "$_mr_lock"
        trap - EXIT INT TERM HUP
        case "$1" in
            run-installer) exec sh ./install.sh ;;
            run-fetch|run-zapret-fetch) exec sh "$2/gh-update.sh" fetch-bin "$3" "$4" ;;
            run-zapret)
                case "$3:$4" in
                    install:|install:update|remove:)
                        MOD_TX_ZAPRET=1
                        export ENODIA_BOOT MOD_TX_ZAPRET
                        exec sh "$2/zapret.sh" "$3" ${4:+"$4"} ;;
                    *) exit 2 ;;
                esac ;;
            run-listener) export ENODIA_DIR="$2"; mod_panel_restart ;;
            run-gzip-listener) unset GATEWAY_INTERFACE; exec sh "$2/web-ui.sh" start --require-gzip 6>&- 7>&- ;;
        esac
    else
        mod_tx_recover_locked "$1"
    fi
fi
