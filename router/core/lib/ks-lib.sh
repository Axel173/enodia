#!/bin/sh
# Shared killswitch state and selector readers. Only mark-core writes rules.
KS_DIRECT=/tmp/enodia-killswitch.direct
KS_HANDOFF=/tmp/enodia-killswitch.handoff
KS_HANDOFF_PID=

ks_rules_read() { if command -v slot_rules_show >/dev/null 2>&1; then slot_rules_show; else ip rule show 2>/dev/null; fi; }
# Keep the actual mask for transactional migration and rollback. Readers see raw IDs.
ks_own_rows() { awk -v suffix="$PBR_SUFFIX" -v mode="${1:-}" '$2=="from"&&$3=="all"&&$4=="fwmark"{
    m=$5;sub(/\/0xffffffff$/,"",m)
    if(m ~ ("^0x[1-9a-d]" suffix "$") || m ~ /^0x[1234567]\/0x7$/) {if(mode!="raw")sub(/\/.*/,"",m)}
    else if(m!~/^0x[1234567]$/)next
    if($1=="116:"&&NF==9&&$6=="iif"&&$7=="lo"&&($8=="lookup"||$8=="table")&&($9=="main"||$9=="254"))print 116,m
    else if($1=="117:"&&NF==6&&($6=="unreachable"||$6=="7"))print 117,m}'; }
# Upgrade and rollback gates can source this file directly.
if [ -z "${PBR_MASK:-}" ] && [ "${_pbr_only:-}" != 1 ] && [ -f "$ENODIA_DIR/ip-lib.sh" ]; then
    # An interrupted downgrade may already have the old ip-lib, which sources us unconditionally.
    _pbr_only=1; . "$ENODIA_DIR/ip-lib.sh"; unset _pbr_only
fi
ks_has_own() {
    case "
$1" in *"
116:"*|*"
117:"*) [ -n "$(printf '%s\n' "$1" | ks_own_rows)" ] ;; *) return 1 ;; esac
}
ks_present() { [ -f "$1/.killswitch" ] || ks_has_own "$2"; }
ks_has_reject() { _kr_r=${2:-$(ks_rules_read)}; ks_has_own "$_kr_r" && printf '%s\n' "$_kr_r" | ks_own_rows | grep -qE "^117 ${1:-0x[1-9a-d]}$"; }
ks_table_no_default() {
    _ktn_rc=0; _ktn_o=$(LC_ALL=C ip route show table "$1" 2>&1) || _ktn_rc=$?   # not-wan: owned table
    case "$_ktn_rc:$_ktn_o" in
        *:*'Dump was interrupted'*) return 2 ;;
        0:*) _ktn_d=$(printf '%s\n' "$_ktn_o" | awk '$1=="default"||$1=="0.0.0.0/0"{print "Y"; exit}') || return 2; [ -z "$_ktn_d" ] && return 0 || return 1 ;;
        [1-9]*:*'FIB table does not exist'*) return 0 ;;
        [1-9]*:*'Dump terminated'*) command -v ip_routes_absent >/dev/null 2>&1 || { [ -n "${ENODIA_DIR:-}" ] && [ -f "$ENODIA_DIR/ip-lib.sh" ] && . "$ENODIA_DIR/ip-lib.sh"; }
            command -v ip_routes_absent >/dev/null 2>&1 && ip_routes_absent "$1" && return 0 || return 2 ;;
        *) return 2 ;;
    esac
}
ks_mark_blocked() {
    if [ -n "${2:-}" ]; then _kmb_r=$2; else _kmb_r=$(ks_rules_read) || return 2; fi
    _kmb_own=$(printf '%s\n' "$_kmb_r" | ks_own_rows) || return 2
    printf '%s\n' "$_kmb_own" | grep -qx "117 $1" || return 1
    _kmb_ts=$(printf '%s\n' "$_kmb_r" | awk -v m="$1" -v suffix="$PBR_SUFFIX" '($1+0)<117&&$2=="from"&&$3=="all"&&$4=="fwmark"&&NF==7&&($6=="lookup"||$6=="table"){fm=$5;sub(/\/0xffffffff$/,"",fm);if(fm==m || fm==m suffix || fm==m "/0x7")print $7}') || return 2
    for _kmb_t in $_kmb_ts; do _kmb_rc=0; ks_table_no_default "$_kmb_t" || _kmb_rc=$?; case "$_kmb_rc" in 0) ;; 1) return 1 ;; *) return 2 ;; esac; done; return 0
}
ks_any_blocked() {
    if [ -n "${1:-}" ]; then _kab_r=$1; else _kab_r=$(ks_rules_read) || return 2; fi
    _kab_own=$(printf '%s\n' "$_kab_r" | ks_own_rows) || return 2; _kab_ms=$(printf '%s\n' "$_kab_own" | awk '$1==117 {print $2}') || return 2; _kab_unk=0
    for _kab_m in $_kab_ms; do _kab_rc=0; ks_mark_blocked "$_kab_m" "$_kab_r" || _kab_rc=$?; case "$_kab_rc" in 0) return 0 ;; 2) _kab_unk=1 ;; esac; done
    [ "$_kab_unk" = 0 ] && return 1 || return 2
}
ks_guarded() { ks_has_reject 0x1; }
ks_blocked() { ks_mark_blocked 0x1; }
ks_notice() {
    KS_RU= KS_EN= KS_MODE_RU= KS_MODE_EN=; _kn_r=$(ks_rules_read) || return 0
    if ks_has_reject 0x1 "$_kn_r"; then
        KS_RU="Сайты через VPN не открываются, пока он не вернётся. Остальные сайты работают как обычно."; KS_EN="VPN-routed sites are blocked until the VPN returns. Other sites are unaffected."
        KS_MODE_RU="прямой выход закрыт"; KS_MODE_EN="direct fallback blocked"
    elif ks_has_reject '0x[2-9a-d]' "$_kn_r"; then
        KS_RU="Основной VPN перешёл в прямой режим, но отдельные выходы заблокированы защитой от выхода напрямую."; KS_EN="The main VPN fell back to direct mode, while individual exits remain blocked by killswitch."
        KS_MODE_RU="прямой режим (отдельные выходы закрыты)"; KS_MODE_EN="direct mode (some exits blocked)"
    fi
}
# A deleted exit can still be named in the port file. Check the saved rows,
# including disabled ones, before changing any state and again under the rule lock.
ks_legacy_exits() {
    if [ "$1" = history ]; then
        [ -s "$ENODIA_STATE/.traffic-daily" ] || return 0
        awk '{for(i=19;i<=NF && i<=30;i++) if($i+0>0) {
            print "После отката трафик выходов №8–13 в истории будет показан как прямой. Данные сохранятся."; exit
        }}' "$ENODIA_STATE/.traffic-daily"
        return
    fi
    _kle_slots=$ENODIA_STATE/.slots _kle_ports=$ENODIA_STATE/.port-rules
    [ -s "$_kle_slots" ] || _kle_slots=/dev/null
    [ -s "$_kle_ports" ] || _kle_ports=/dev/null
    [ "$_kle_slots:$_kle_ports" != /dev/null:/dev/null ] || return 0
    slot_map 3 || return 1
    awk -F '\t' -v three="$SM_TABLE" -v version="${1:-?}" '
        FILENAME==ARGV[1] {
            if ($1==3 && three!=1003) print "На этом роутере выход №3 займёт таблицу DNS второго канала. Перенесите его настройки и правила на другой выход и удалите №3."
            if (!high && ($1~/^([89]|1[0-3])$/ || $5~/^([89]|1[0-3])$/)) {
                print "Версия " version " не поддерживает выходы №8–13. Сначала выберите другие выходы в правилах и запасных путях, затем удалите выходы №8–13."
                high=1
            }
            next
        }
        $4~/^s([89]|1[0-3])\r?$/ {
            sub(/\r$/,"",$4)
            print "Переназначьте правило по портам " $1 " (" $2 " " $3 ") с выхода №" substr($4,2) "."
        }' "$_kle_slots" "$_kle_ports"
}
# Only the check under mark-core's rule lock can admit a handoff.
ks_downgrade_check() {
    _kdc_notes=$(ks_legacy_exits "${2:-}") || return 1
    [ -z "$_kdc_notes" ] || { printf '%s\n' "$_kdc_notes"; return 8; }
    [ "$1" = marks ] || { [ ! -e "$ENODIA_STATE/.killswitch" ] && [ ! -e "$KS_DIRECT" ] || return 6; }
    _kdc_r=$(ks_rules_read) || return 1
    _kdc_own=$(printf '%s\n' "$_kdc_r" | ks_own_rows raw) || return 1
    [ "$1" = marks ] || [ -z "$_kdc_own" ] || return 6
    [ -n "$PBR_SUFFIX" ] || return 1
    case "$_kdc_own" in *"$PBR_SUFFIX"*) return 7 ;; esac
    _kdc_match=$(printf '%s\n' "$_kdc_r" | awk -v suffix="$PBR_SUFFIX" '
        NF==7 && $2=="from" && $3=="all" && $4=="fwmark" && ($6=="lookup" || $6=="table") {
            if ($1=="99:" && $5=="0x1" suffix && $7=="1000") print 1
            if ($5 ~ ("^0x[2-9a-d]" suffix "$") && $1~/^(9[2-8]|10[4-9]|11[0-5]):$/ && $7~/^(100[02-9]|101[0-3]|1103)$/) print 1
        }') || return 1
    [ -z "$_kdc_match" ] || return 7
}
ks_downgrade_gate() {
    # The first MASQUE package could run exits only.
    if [ -n "$4" ] && grep -qx masque "$ENODIA_STATE/.transport" 2>/dev/null &&
        ! grep -q '^cmd_up()' "$4/transport-masque.sh" 2>/dev/null; then
        log "${2:-}Версия ${1:-?} не поддерживает основной канал WARP · MASQUE. Сначала выберите другой транспорт."
        return 1
    fi
    if [ -n "$4" ] && [ ! -f "$4/transport-masque.sh" ] && [ -s "$ENODIA_STATE/.slots" ] &&
        grep -q '	masque	' "$ENODIA_STATE/.slots"; then
        log "${2:-}Версия ${1:-?} не поддерживает WARP · MASQUE. Сначала удалите его выход."
        return 1
    fi
    _kd_mode=all
    if [ -n "$4" ] && [ -f "$4/ks-lib.sh" ]; then
        # A target can support the killswitch and still predate masked lookups.
        grep -q 'pbr_main_ensure' "$4/mark-core.sh" 2>/dev/null && grep -q '^slot_map()' "$4/ip-lib.sh" 2>/dev/null && return 0
        _kd_mode=marks
    fi
    _kd_rc=0
    if [ "${3:-}" = handoff ]; then
        # The updater's handoff runs in a subshell, where $$ still refers to its parent.
        read -r KS_HANDOFF_PID _ < /proc/self/stat &&
            _kd_notes=$(sh "$ENODIA_DIR/mark-core.sh" killswitch handoff "$KS_HANDOFF_PID" "$_kd_mode" "$1") || _kd_rc=$?
    else
        _kd_warn=$(ks_legacy_exits history)
        [ -z "$_kd_warn" ] || log "${2:-}$_kd_warn"
        _kd_notes=$(ks_downgrade_check "$_kd_mode" "$1") || _kd_rc=$?
    fi
    case "$_kd_rc" in
        0) return 0 ;;
        8) while IFS= read -r _kd_note; do log "${2:-}СТОП: $_kd_note"; done <<EOF
$_kd_notes
EOF
           ;;
        6) log "${2:-}Сначала выключите защиту от выхода напрямую — в версии ${1:-?} её нет" ;;
        7) log "${2:-}СТОП: Версия ${1:-?} не поддерживает текущие правила VPN. Сначала выключите VPN и дополнительные выходы." ;;
        *) log "${2:-}СТОП: не удалось проверить защиту от выхода напрямую" ;;
    esac
    return 1
}
ks_handoff_drop() {
    read -r _khd_ref 2>/dev/null < "$KS_HANDOFF" && [ "${_khd_ref%%.*}" = "$KS_HANDOFF_PID" ] || return 0
    # Both installers drop admission after restoring a failed swap. A nonzero
    # installer status alone is ambiguous: replay can fail AFTER commit.
    if grep -qx ctmark "$KS_HANDOFF" && [ -f "$ENODIA_DIR/ks-lib.sh" ] &&
       grep -q 'pbr_main_ensure' "$ENODIA_DIR/mark-core.sh" 2>/dev/null; then
        # The installer's functions and mask can belong to the other side of the swap.
        ENODIA_DIR="$ENODIA_DIR" sh -c '
            unset PBR_MASK PBR_SUFFIX PBR_LAYOUT
            [ -f "$ENODIA_DIR/ct-lib.sh" ] && . "$ENODIA_DIR/ct-lib.sh" &&
                ct_mark_save on && ct_mark_save check' ||
            log "ВНИМАНИЕ: не удалось восстановить правило отслеживания соединений VPN"
    fi
    rm -f "$KS_HANDOFF"
}
