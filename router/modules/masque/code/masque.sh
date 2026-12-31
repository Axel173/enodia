#!/bin/sh
# One explicit device per router. No conversion, lookup or edit of AWG profiles.
ENODIA_DIR=${ENODIA_DIR:-/data/usr/app/enodia}
ENODIA_STATE=${ENODIA_STATE:-/data/usr/app/enodia-state}
ENODIA_BIN=${ENODIA_BIN:-/data/usr/app/enodia-bin}
umask 077
profile=$ENODIA_STATE/.masque-profile
options=$ENODIA_STATE/.masque-options
stage=$ENODIA_STATE/.masque-pending
guard=/tmp/enodia-masque.lock
job=/tmp/enodia-masque-job
validate() {
    case "$1" in auto|h3|h2) ;; *) return 1 ;; esac
    case "$2" in ''|*[!A-Za-z0-9.-]*|.*|*..*|*.) return 1 ;; esac
    [ "${#2}" -le 253 ]
}
get_options() {
    mode=auto sni=example.com
    if [ -f "$options" ]; then read -r mode sni < "$options" || return 1; fi
    validate "$mode" "$sni"
}
if [ "$1" = options ]; then get_options && echo "$mode $sni"; exit $?; fi
. "$ENODIA_DIR/label-lib.sh" || exit 1
. "$ENODIA_DIR/daemon-lib.sh" || exit 1
if [ "$1" = busy ]; then
    [ -d "$guard" ] && lbl_lock_live "$guard" 'masque[.]sh|cgi-bin/backup'
    exit $?
fi
. "$ENODIA_DIR/store-lib.sh" || exit 1
. "$ENODIA_DIR/clock-lib.sh" || exit 1
. "$ENODIA_DIR/dns-lib.sh" || exit 1
MQ=$(bin_path usque)
job_note() { lbl_commit_out "$job" printf '%s\n' "$1"; }
locked() {
    lbl_lock_take "$guard" 'masque[.]sh|cgi-bin/backup' || return 1
    trap 'lbl_lock_drop_owned "$guard"' EXIT
    trap 'exit 1' HUP TERM INT
    ! store_mode_alive
}
client() {
    mq_ca=$(curl_ca_opt)
    case "$mq_ca" in '--cacert '*) SSL_CERT_FILE=${mq_ca#--cacert }; export SSL_CERT_FILE ;; esac
    mq_cap=$(sh "$ENODIA_DIR/net-tune.sh" memlimit-env 2>/dev/null | grep -E '^GOMEMLIMIT=[0-9]+MiB$')
    env $mq_cap "$MQ" "$@" </dev/null >/dev/null 2>&1
}
clear_empty_stage() {
    [ ! -L "$stage" ] && { [ ! -e "$stage" ] || rmdir "$stage" 2>/dev/null; }
}
mq_private_store() {
    store_probe_private "$ENODIA_STATE" || {
        echo 'Для WARP · MASQUE нужен накопитель с правами 0600. Оставьте настройки на флеше роутера (режим bins).' >&2
        return 1
    }
}
register() {
    [ "$1" = consent ] && [ -x "$MQ" ] && [ ! -e "$profile" ] && [ ! -L "$profile" ] || return 1
    mq_private_store || return 1
    [ ! -e "$stage" ] && mkdir "$stage" || return 1
    if client register "$stage" --accept-tos && [ "$(stat -c %a "$stage/profile")" = 600 ] &&
        mv "$stage/profile" "$profile"; then
        rm -f "$stage/receipt"
        rmdir "$stage" 2>/dev/null || :
        [ "${2:-0}" = 1 ] || job_note ready
    else
        if [ -s "$stage/receipt" ]; then job_note pending
        else rmdir "$stage" 2>/dev/null || :; job_note registration_unconfirmed; fi
        return 1
    fi
}
main_selected() { [ "$(cat "$ENODIA_STATE/.transport" 2>/dev/null)" = masque ]; }
receipt_path() {
    [ ! -L "$stage" ] && [ ! -L "$profile" ] || return 1
    if [ -s "$profile" ]; then receipt=$profile; else receipt=$stage/receipt; fi
    [ -s "$receipt" ] && [ ! -L "$receipt" ]
}
revision() { receipt_path && lbl_sha256 < "$receipt"; }
revision_matches() { [ -n "$1" ] && [ "$(revision)" = "$1" ]; }
dial_trying() {
    { read -r proto owner started < "$1/trying"; } 2>/dev/null &&
        proc_ref_alive "$owner" "$started" || return 1
    case "$proto" in h2|h3) printf '%s\n' "$proto" ;; esac
}
retire() {
    ! main_selected && ! sh "$ENODIA_DIR/transport-masque.sh" owned || return 1
    # Under the registry lock. A disabled exit still references this identity.
    [ "$(cat /tmp/.enodia-slots.lock/pid 2>/dev/null)" = "$PPID" ] || return 1
    if [ -s "$ENODIA_STATE/.slots" ]; then
        awk -F '\t' '$3=="masque" {exit 1}' "$ENODIA_STATE/.slots" ||
            { echo 'Сначала удалите выход WARP · MASQUE.'; return 1; }
    fi
    owners=$(sh "$ENODIA_DIR/transport-masque.sh" owned-slots live) &&
        [ -z "$owners" ] && receipt_path || return 1
    if ! client delete /proc/self/fd/8 8< "$receipt"; then
        job_note delete_unconfirmed
        echo 'Cloudflare не подтвердил удаление устройства. Регистрация сохранена для повтора.'
        return 1
    fi
    rm -f "$profile" "$options" "$ENODIA_STATE/.failover-masque" "$stage/profile" "$stage/receipt" || return 1
    rmdir "$stage" 2>/dev/null || :
    job_note deleted
}
info() {
    get_options || return 1
    observed_revision=$(revision)
    enabled=false registered=false pending=false available=false
    [ ! -x "$MQ" ] || available=true
    [ ! -s "$profile" ] || registered=true
    [ ! -s "$stage/receipt" ] || pending=true
    rate=null switched=false binding=
    state=$(cat "$job" 2>/dev/null)
    case "$state" in
        registering) proc_alive /tmp/enodia-masque-register.pid || lbl_lock_live "$guard" 'masque[.]sh' || state=registration_unconfirmed ;;
        connecting) lbl_lock_live "$guard" 'masque[.]sh' || state=failed ;;
        ready|failed|no_memory|road_failed|pending|registration_unconfirmed|deleted|delete_unconfirmed) ;;
        *) state=idle ;;
    esac
    if [ "$registered:$pending" = false:false ] && [ -d "$stage" ] &&
        ! pid_runs "$(cat "$guard/pid" 2>/dev/null)" 'masque[.]sh'; then state=registration_unconfirmed; fi
    sid=$(sh "$ENODIA_DIR/slots.sh" holders masque WARP-MASQUE 2>/dev/null)
    proto= trying= city= age=null retry=0 main=false ram= check=slot-running
    case "$sid" in
        [2-9]|1[0-3])
            binding=$(sh "$ENODIA_DIR/road.sh" masque-binding "$sid" 2>/dev/null | tr -cd '0-9a-f')
            ram=/tmp/enodia-masque-s$sid ;;
        *) sid=null ;;
    esac
    if main_selected; then
        main=true
        if ! carrier_barred || [ -z "$ram" ] ||
            { ! sh "$ENODIA_DIR/transport-masque.sh" slot-owned "$sid" && [ -z "$(dial_trying "$ram")" ]; }; then
            ram=/tmp/enodia-masque-main; check=running
        fi
    fi
    if [ -n "$ram" ]; then
        if sh "$ENODIA_DIR/transport-masque.sh" "$check" "$sid" >/dev/null 2>&1; then
            [ ! -f "$ram/switched" ] || switched=true
            if { read -r rate && { read -r rate_source || :; }; } 2>/dev/null < "$ram/rate"; then
                printf '%s\n' "$rate" | grep -Eq '^(0|[1-9][0-9]*)[.][0-9]$' || rate=null
            else rate=null; fi
            enabled=true; { read -r proto _peer < "$ram/live"; } 2>/dev/null || proto=
        fi
        trying=$(dial_trying "$ram")
        if [ -s "$ram/check" ] && read -r at city < "$ram/check"; then age=$(up_age "$at"); fi
        if [ -s "$ram/retry" ] && read -r at pause < "$ram/retry"; then
            case "$pause" in ''|*[!0-9]*) ;; *) retry=$((pause-$(up_age "$at"))); [ "$retry" -gt 0 ] || retry=0 ;; esac
        fi
    fi
    case "$city" in [A-Z][A-Z][A-Z]) ;; *) city= ;; esac
    case "$proto" in h2|h3) ;; *) proto= ;; esac
    case "$rate_source:$rate" in cloudflare:null|google:null) rate_source= ;; cloudflare:*|google:*) ;; *) rate_source= ;; esac
    printf '{"ok":true,"installed":%s,"registered":%s,"pending":%s,"job":"%s","mode":"%s","sni":"%s","slot":%s,"main":%s,"running":%s,"protocol":"%s","trying":"%s","colo":"%s","check_age":%s,"retry_in":%s,"rate":%s,"switched":%s,"binding":"%s","revision":"%s"%s}\n' \
        "$available" "$registered" "$pending" "$state" "$mode" "$sni" "$sid" "$main" "$enabled" "$proto" "$trying" "$city" "$age" "$retry" "$rate" "$switched" "$binding" "$observed_revision" "${rate_source:+,\"speed_source\":\"$rate_source\"}"
}
check_request() {
    case "$1" in 0|1) ;; *) return 1 ;; esac
    validate "$2" "$3" || return 1
    [ -n "$4" ] || return 0
    [ "$1" = 1 ] && lbl_cfg_key "awg/$4" && lbl_cfg_matches "$ENODIA_STATE/configs/$4.conf" "$5"
}
apply_options() {
    if [ ! -e "$options" ] && [ "$1 $2" = 'auto example.com' ]; then return 0; fi
    [ "$(cat "$options" 2>/dev/null)" = "$1 $2" ] || lbl_commit_out "$options" printf '%s %s\n' "$1" "$2"
}
apply_rider() (
    switch_hold /tmp/enodia-switching.lock 5 0 || exit 1
    trap 'rm -f /tmp/enodia-switching.lock' EXIT
    _mq_route=$(sh "$ENODIA_DIR/slots.sh" holders masque WARP-MASQUE on) || exit 1
    case "$_mq_route" in [2-9]|1[0-3]) ;; *) exit 1 ;; esac
    sh "$ENODIA_DIR/transport-masque.sh" slot-running "$_mq_route" &&
        sh "$ENODIA_DIR/road.sh" set awg "$1" "$_mq_route" "$2"
)
connect() {
    job_note connecting || return 1
    if ! mq_said=$(sh "$ENODIA_DIR/slots.sh" masque-connect); then
        printf '%s\n' "$mq_said"
        # The owner's words of a memory refusal (daemon-lib.sh, net-tune.sh). The screen names the reason.
        case "$mq_said" in
            *'мало свободной памяти'*|*'бюджет Go-демонов'*) job_note no_memory ;;
            *) job_note failed ;;
        esac
        return 1
    fi
    sid=$(slot_rows admitted '' masque | cut -f1 | head -n1)
    if [ -z "$sid" ] || ! sh "$ENODIA_DIR/transport-masque.sh" slot-running "$sid"; then job_note failed; return 1; fi
    if [ -n "$1" ] && ! apply_rider "$1" "$2"; then job_note road_failed; return 1; fi
    job_note ready
}
case "$1" in
    info) info ;;
    check-backup)
        options=$2/.masque-options
        get_options || exit 1
        [ ! -f "$2/.masque-profile" ] ||
            { mq_private_store && "$MQ" prepare "$2/.masque-profile" "$2/.masque-checked" >/dev/null 2>&1; } ;;
    get)
        [ "$2" = consent ] && [ -x "$MQ" ] && [ ! -e "$profile" ] || exit 1
        check_request "$3" "$4" "$5" "$6" "$7" && locked || exit 1
        [ ! -e "$profile" ] && mq_private_store && clear_empty_stage && job_note registering || exit 1
        daemon_exec_nofile start-stop-daemon -S -b -m -p /tmp/enodia-masque-register.pid -x /bin/sh -- "$ENODIA_DIR/masque.sh" worker consent "$3" "$4" "$5" "$6" "$7" ||
            { job_note failed; exit 1; } ;;
    worker)
        [ "$2" = consent ] && check_request "$3" "$4" "$5" "$6" "$7" && locked &&
            apply_options "$4" "$5" && register "$2" "$3" || exit 1
        [ "$3" = 0 ] || connect "$6" "$7" ;;
    connect)
        ! main_selected && check_request 1 "$2" "$3" "$4" "$5" && locked && [ -s "$profile" ] && apply_options "$2" "$3" && connect "$4" "$5" ;;
    delete)
        locked || exit 1
        revision_matches "$5" ||
            { echo 'Регистрация WARP · MASQUE изменилась. Проверьте её и подтвердите удаление заново.'; exit 1; }
        if main_selected; then
            carrier_barred && ! sh "$ENODIA_DIR/transport-masque.sh" owned ||
                { echo 'Сначала выключите VPN или выберите другой основной канал.'; exit 1; }
        fi
        if [ -n "$2" ]; then
            sh "$ENODIA_DIR/slots.sh" masque-remove "$2" "$3" "$4" || exit 1
        fi
        [ -z "$(sh "$ENODIA_DIR/slots.sh" holders masque WARP-MASQUE)" ] || exit 1
        delete_revision=$5
        set --
        if main_selected; then set -- .transport -; fi
        if [ "$(cat "$ENODIA_STATE/.transport-home" 2>/dev/null)" = masque ]; then set -- "$@" .transport-home -; fi
        [ "$#" = 0 ] || sh "$ENODIA_DIR/transport.sh" select-edit "$@" || exit 1
        lbl_lock_drop_owned "$guard"
        sh "$ENODIA_DIR/slots.sh" masque-delete "$delete_revision" ;;
    retire) locked && revision_matches "$2" && retire ;;
    set)
        validate "$2" "$3" && locked && apply_options "$2" "$3" || exit 1
        if main_selected && ! carrier_barred; then
            if ENODIA_MASQUE_MANUAL=1 sh "$ENODIA_DIR/transport.sh" restart >/dev/null; then exit 0; fi
            echo 'Настройки сохранены, но WARP · MASQUE не подключился. Выберите другой режим и повторите.'
            exit 1
        fi
        sid=$(slot_rows admitted '' masque | cut -f1 | head -n1)
        [ -z "$sid" ] || sh "$ENODIA_DIR/transport.sh" slot-up "$sid" ;;
    *) exit 2 ;;
esac
