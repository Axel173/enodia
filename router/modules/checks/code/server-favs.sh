#!/bin/sh
# Router-wide favourites in user order. Subscription keys follow the stable filenames
# assigned by subs-import.sh using .sub-names. A complete refresh retires vanished keys.
ENODIA_DIR=${ENODIA_DIR:-/data/usr/app/enodia}
ENODIA_STATE=${ENODIA_STATE:-/data/usr/app/enodia-state}
FAV_STORE="$ENODIA_STATE/.server-favs"
if [ -f "$ENODIA_DIR/daemon-lib.sh" ]; then . "$ENODIA_DIR/daemon-lib.sh"; fi
if [ -f "$ENODIA_DIR/label-lib.sh" ]; then . "$ENODIA_DIR/label-lib.sh"; else exit 1; fi
if [ -f "$ENODIA_DIR/backup-lib.sh" ]; then . "$ENODIA_DIR/backup-lib.sh"; fi

fav_error() { printf '%s\n' "$*" >&2; exit 1; }

_fv_cmd=${1:-}; [ "$#" -eq 0 ] || shift
case "$_fv_cmd" in
    list) bk_fav_keys "$FAV_STORE" | bk_fav_live; exit ;;
    json) bk_fav_keys "$FAV_STORE" | bk_fav_live | awk '{ printf "%s\"%s\"", (NR>1 ? "," : ""), $0 }'; exit ;;
    import) command -v bk_fav_import >/dev/null 2>&1 || { echo "Не установлен backup-lib.sh." >&2; exit 1; } ;;
    set|del|mv) ;;
    *) exit 1 ;;
esac
command -v pid_runs >/dev/null 2>&1 || fav_error 'не удалось открыть избранное'
lbl_lock_take "$LBL_FAV_LOCK" "$LBL_FAV_HOLDERS" || fav_error 'избранное сейчас меняется — повторите'
trap 'lbl_lock_drop "$LBL_FAV_LOCK"' EXIT
trap 'exit 1' HUP INT TERM PIPE
_fv_old=$(bk_fav_keys "$FAV_STORE")
_fv_result=0
case "$_fv_cmd" in
    set|del|mv) lbl_cfg_key "${1:-}" || fav_error 'плохое имя конфига' ;;
esac
case "$_fv_cmd" in
    set)
        bk_config_exists "$1" || fav_error 'конфиг не найден'
        _fv_new="$_fv_old$LBL_NL$1"
        ;;
    del) _fv_new=$(printf '%s\n' "$_fv_old" | awk -v k="$1" '$0 != k') ;;
    mv)
        lbl_cfg_key "${2:-}" || fav_error 'плохое имя конфига'
        _fv_new=$(printf '%s\n' "$_fv_old" | awk -v o="$1" -v n="$2" '{ print ($0==o ? n : $0) }')
        ;;
    import)
        bk_fav_import "$FAV_STORE" "$1" "${2:-}"
        exit $? ;;
esac
_fv_new=$(printf '%s\n' "$_fv_new" | awk 'NF && !seen[$0]++')
if [ "$_fv_new" != "$_fv_old" ]; then
    _fv_rows=$(printf '%s\n' "$_fv_new" | awk 'NF {print $0 "\t1"}')
    (umask 077; lbl_commit "$FAV_STORE" "$_fv_rows") || fav_error 'не удалось сохранить избранное'
fi
exit "$_fv_result"
