#!/bin/sh
# mark-core.sh — ТРАНСПОРТ-АГНОСТИЧНОЕ ядро PBR-маршрутизации.
#
# Часть плана «транспорт-агностичное ядро + плагины». Это бывшие
# ШАГИ 2-3 split-route.sh, вычищенные от всего, что привязано к КОНКРЕТНОЙ несущей:
# маркировка пакетов по ipset (mangle -m set -> MARK 0x1) + правило ip rule
# fwmark 0x1 -> table 1000. Больше НИЧЕГО.
#
# ПОЧЕМУ ОТДЕЛЬНО. Раньше split-route.sh мешал ядро и несущую в кучу и под set -e
# первой же строкой делал `ip route add default dev awg0` — без awg0 он аварийно
# падал, и маркировка (это ядро) не накладывалась ВООБЩЕ. Из-за этого нельзя было
# поднять VPN на одном лишь Xray (без awg). Теперь ядро не знает про несущую:
# `default dev <iface> table 1000` ставит активный transport-*.sh (awg0 / xtun / ...).
#
# ИДЕМПОТЕНТНО, БЕЗ set -e: сетов может ещё не быть (ipset живёт в RAM, на boot
# пуст до наполнения) — тогда соответствующую маркировку просто пропускаем, как
# делал split-route. Падать на отсутствии одного из сетов нельзя.
#
# БЕЗОПАСНОСТЬ. Само по себе ядро НЕ направляет трафик в туннель — оно лишь МЕТИТ
# и заводит ip rule на table 1000. Пока активный транспорт не положит туда default,
# With no route the kernel falls through to main unless killswitch blocks forwarding.
# killswitch on|off|apply|status|allow-direct|clear-direct shares the slot plan and its lock.

FWMARK=0x1
TABLE=1000

# `mark-core.sh unwire` — ТО ЖЕ САМОЕ, но без add: снять всё, что ставит ядро (деинсталляция,
# uninstall.sh). Второй копии списка правил быть не должно — она отстанет от этой при первой же
# правке (ровно так отставал инлайн-дубль в vpn-toggle.sh repair). Механика простая: каждый блок
# УЖЕ начинается с delete-петли ради идемпотентности, unwire просто пропускает вставку.
UNWIRE=0
[ "${1:-}" = unwire ] && UNWIRE=1

ENODIA_STATE=${ENODIA_STATE:-/data/usr/app/enodia-state}
# …И КАТАЛОГ КОДА — ТОЖЕ ПЕРЕМЕННОЙ. Раньше в этом файле переменных путей не было вовсе, и
# четыре места (ipt-lib, .panel-tls, server/port, slots.sh) читали ЛИТЕРАЛ ФЛЕША — «абсолютный,
# чтобы пустая переменная не превратилась в /ipt-lib.sh». Замер на живом BE7000 02.09.2026 в
# раскладке `full` (код и состояние на накопителе): литералов не существует, и ЯДРО МАРКИРОВКИ
# молча теряло разом слот-цикл (доп-выходы без марок и без своего `ip rule`), гард порта TLS
# панели, гард порта «доступа домой» и ОЖИДАНИЕ xtables-лока — при зелёном выводе «маркировка
# применена». Окружение к этому моменту УЖЕ правильное: единственные, кто нас зовёт, — cron
# через boot.sh и панель через cgi-paths.sh, а они экспортируют пути. Форма `${VAR:-литерал}`
# оставляет прежнее поведение там, где кода на накопителе нет (следит C60).
[ "${1:-}:${2:-}:${3:-}" != slot-wired:--list:--probe ] || exit 0
ENODIA_DIR=${ENODIA_DIR:-/data/usr/app/enodia}

# Ожидание xtables-лока: ipt-lib.sh подменяет команду `iptables` и добавляет `-w`. Лок занят чужим
# кроном ⇒ без ожидания правило МОЛЧА не встаёт, а ядро кладёт их десятками за один прогон. Путь
# ИЗ ПЕРЕМЕННОЙ (см. объявление выше): по литералу флеша в раскладке `full` файла нет, и
# ожидание лока пропадало молча — правило не встаёт, а stderr у половины вызовов заглушен.
if [ -f "$ENODIA_DIR/ip-lib.sh" ]; then . "$ENODIA_DIR/ip-lib.sh"; fi
if [ -f "$ENODIA_DIR/ipt-lib.sh" ]; then . "$ENODIA_DIR/ipt-lib.sh"; fi
# The packet mark saved into the ct mark (ct-lib.sh `ct_mark_save`, its own section says why): wired below with the marks it
# serves. No library (a partial update) — no rule, and every scoped flush falls back to the global one.
if [ -f "$ENODIA_DIR/ct-lib.sh" ]; then . "$ENODIA_DIR/ct-lib.sh"; fi
command -v slot_rules_show >/dev/null 2>&1 || slot_rules_show() { ip rule show 2>/dev/null; }
if [ -f "$ENODIA_DIR/daemon-lib.sh" ]; then . "$ENODIA_DIR/daemon-lib.sh"; fi
if [ -f "$ENODIA_DIR/label-lib.sh" ]; then . "$ENODIA_DIR/label-lib.sh"; fi
if [ -f "$ENODIA_DIR/set-lib.sh" ]; then . "$ENODIA_DIR/set-lib.sh"; fi   # set_slot_needed: which exit sets the builders require
command -v set_slot_needed >/dev/null 2>&1 || set_slot_needed() { :; }   # no library = the 10b7e50 behaviour (nothing required)
command -v ipt_top >/dev/null 2>&1 || ipt_top() { _itc=$1; shift; iptables -C "$_itc" "$@" 2>/dev/null || iptables -I "$_itc" 1 "$@"; }
command -v ipt_have >/dev/null 2>&1 || { IPT_LOOK=0; ipt_have() { _ih_t=$1; shift; iptables -t "$_ih_t" -C "$@" 2>/dev/null; }; ipt_look_end() { :; }; }
SLOTS_SH="$ENODIA_DIR/slots.sh"
# Registry rows of a mode into SLOT_ROWS: the owner's reader in this shell, slots.sh itself where the library is older.
slot_reg() {
    SLOT_ROWS=
    [ -f "$SLOTS_SH" ] || return 1
    if command -v slot_rows_v >/dev/null 2>&1; then slot_rows_v "$1"; else SLOT_ROWS=$(sh "$SLOTS_SH" "list-$1" 2>/dev/null); fi
}

# Watchdog tick -> settle -> rule/carrier owners. Off-settle waits for the tick before
# taking settle. A registry edit that already holds the slots lock must defer if busy.
case "${1:-}" in
    slot-repair|slot-replay)
        if command -v settle_lock_take >/dev/null 2>&1 &&
           { [ -z "$ENODIA_SETTLE_OWNER" ] || [ "$(cat "$SETTLE_LOCK" 2>/dev/null)" != "$ENODIA_SETTLE_OWNER" ]; }; then
            _settle_wait=60
            [ -z "$ENODIA_SLOTS_OWNER" ] || _settle_wait=0
            settle_lock_take "$_settle_wait" || exit 1
            trap 'settle_lock_drop' EXIT
            trap 'exit 1' HUP INT TERM PIPE
        fi ;;
esac
MAIN_ADMITTED=1
[ ! -f "$ENODIA_STATE/.vpn-off" ] || MAIN_ADMITTED=0
SLOT_RULE_LOCK=/tmp/enodia-slot-rules.lock

KS_FLAG="$ENODIA_STATE/.killswitch"
if [ -f "$ENODIA_DIR/ks-lib.sh" ]; then . "$ENODIA_DIR/ks-lib.sh"; fi

ks_rule_op() {
    case "$2" in */*) ;; *) set -- "$1" "$2/0xffffffff" "$3" ;; esac
    case "$3" in 116) ip rule "$1" fwmark "$2" iif lo lookup main pref 116 ;; 117) ip rule "$1" fwmark "$2" unreachable pref 117 ;; *) return 1 ;; esac; }
ks_want_rows() { awk -v suffix="$PBR_SUFFIX" -v marks="$1" -v block="$2" 'BEGIN{n=split(marks,a," "); for(i=1;i<=n;i++){m=a[i]; sub(/\/.*/,"",m); if(m==""||s[m]++) continue; m=m suffix; print 116,m; if(block) print 117,m}}'; }
# In its awk program:
# - An exact old selector missed marks with the class bit: a masked one after it is a new block for them.
# - Replacement selectors overlap until the old rule is retired, even on rollback.
ks_snap_diff() {
    # Install every replacement before retiring old selectors. The inverse diff
    # restores exact rows too if either the kernel write or the flag commit fails.
    { printf '%s\n' "$1"; echo "---"; printf '%s\n' "$2"; } | awk -v suffix="$PBR_SUFFIX" '
        $0=="---"{p=1;next} NF==2{
            count[$1,$2]+=p ? -1 : 1
            if ($1==117) {n=split($2,a,"/"); if(!p || (n>1 && a[2]!="0xffffffff")) guarded[p+0,a[1]]=1}
        }
        function emit(op,pr,sign,  i,m,n) {
            for(i=1;i<=13;i++) for(m=0;m<=(suffix!=""?2:0);m++) {
                raw=sprintf("0x%x",i); mark=raw; if(m) mark=mark "" (m==1?suffix:"/0x7")
                keep=(pr==117 && guarded[0,raw] && guarded[1,raw] ? " keep" : "")
                for(n=count[pr,mark]*sign;n>0;n--) print op,mark,pr keep
            }
        }
        END{emit("add",116,1); emit("add",117,1); emit("del",117,-1); emit("del",116,-1)}'
}
ks_flush_117() (
    [ -n "$1" ] || exit 0; unset CT_SLOT_EDIT
    case " $1 " in *" $FWMARK "*)
        if command -v ct_flush_route >/dev/null 2>&1; then ct_flush_route "$FWMARK" "$TABLE"; elif command -v ct_flush >/dev/null 2>&1; then ct_flush; fi
        if command -v _ct_have_tool >/dev/null 2>&1 && _ct_have_tool && ct_mark_save check; then
            for _kf_m in $1; do [ "$_kf_m" = "$FWMARK" ] || printf '%s\n' "$_sr_before" | slot_rule_rows "$((_kf_m))" | grep -q " $TABLE$" || ct_flush_slot "$((_kf_m))" origin; done
        fi; exit 0 ;;
    esac
    for _kf_m in $1; do case "$_kf_m" in 0x[2-9a-d]) ! command -v ct_flush_slot >/dev/null 2>&1 || ct_flush_slot "$((_kf_m))" origin
        if command -v _ct_have_tool >/dev/null 2>&1 && ! _ct_have_tool; then break; fi ;; esac; done
)
ks_unlink() { [ ! -e "$1" ] || { rm -f "$1" 2>/dev/null && [ ! -e "$1" ]; }; }
ks_rb_ops() {
    while read -r _ks_rop _ks_rm _ks_rpref _ks_keep; do [ -n "$_ks_rop" ] || continue
        if ks_rule_op "$_ks_rop" "$_ks_rm" "$_ks_rpref" 2>/dev/null; then [ "$_ks_rop:$_ks_rpref:$_ks_keep" != add:117: ] || _ks_rb_add117="${_ks_rb_add117:+$_ks_rb_add117 }${_ks_rm%/*}"
        else _ks_rb_err=1; fi
    done <<EOF
$1
EOF
}
ks_rb_diff() { _ks_rba=$(slot_rules_show) && _ks_rbr=$(printf '%s\n' "$_ks_rba" | ks_own_rows raw) && _ks_rbd=$(ks_snap_diff "$_ks_rows" "$_ks_rbr"); }
ks_handoff_locked() {
    [ -f "$KS_HANDOFF" ] && read -r _ks_ref < "$KS_HANDOFF" &&
        [ "${_ks_ref%%.*}" != "$$" ] || return 1
    # An older installer may have already replaced daemon-lib.sh in the live tree: missing helpers keep admission closed.
    command -v proc_ref_alive >/dev/null 2>&1 && command -v pkg_install_alive >/dev/null 2>&1 || return 0
    # The handoff subshell may die while its installer still swaps files (REVIEW-8 B): both must be gone.
    proc_ref_alive "${_ks_ref%%.*}" "${_ks_ref#*.}" || pkg_install_alive
}
# Kernel first, file second: checked row snapshots, verified rollback + flush, prior file state preserved.
ks_apply() {
    # An already-sourced writer may reach this point after an incompatible commit dropped the token. ks-lib.sh alone proves
    # nothing (a retried rollback leaves it orphaned, REVIEW-8 A) ⇒ the LIVE mark-core must know the verb too; a failed read refuses.
    ! ks_handoff_locked && [ -f "$ENODIA_DIR/ks-lib.sh" ] && grep -q 'pbr_main_ensure' "$ENODIA_DIR/mark-core.sh" 2>/dev/null || return 1
    _ks_rows=$(printf '%s\n' "$_sr_before" | ks_own_rows raw) || return 1
    _ks_pok=${2:-1}; _ks_active=0; _ks_block=1; _ks_marks=''; _ks_fop=''; _ks_live_ok=0
    [ ! -f "$ENODIA_STATE/.vpn-off" ] && [ ! -f "$ENODIA_STATE/.vpn-deactivated" ] && [ "$UNWIRE" = 0 ] && _ks_live_ok=1
    case "$1" in
        off) _ks_block=0; _ks_fop=off ;;
        allow-direct)
            _ks_ab=0; ks_any_blocked "$_sr_before" || _ks_ab=$?
            case "$_ks_ab" in
                0) ;;
                1) [ -f "$KS_FLAG" ] && [ "$_ks_live_ok" = 1 ] || return 1
                   ! printf '%s\n' "$_sr_before" | grep -qE "$PBR_MAIN_RE" || ks_table_no_default "$TABLE" || return 1 ;;
                *) return 1 ;;
            esac
            _ks_marks=$(printf '%s\n' "$_ks_rows" | awk '$1==116 {print $2}') || return 1
            _ks_block=0; [ -f "$KS_FLAG" ] && [ "$_ks_live_ok" = 1 ] && _ks_fop=direct ;;
        clear-direct) [ -f "$KS_FLAG" ] && [ "$_ks_live_ok" = 1 ] || return 3; [ "$_ks_pok" = 1 ] || return 5; _ks_active=1; _ks_fop=clear-direct ;;
        on) [ "$_ks_pok" = 1 ] || return 1; _ks_active=$_ks_live_ok; _ks_block=$_ks_live_ok; _ks_fop=on ;;
        *)  if [ -f "$KS_FLAG" ] && [ "$_ks_live_ok" = 1 ]; then _ks_active=1; [ ! -f "$KS_DIRECT" ] || _ks_block=0
            else _ks_block=0; { [ -f "$KS_FLAG" ] && [ -f "$ENODIA_STATE/.vpn-off" ] && [ ! -f "$ENODIA_STATE/.vpn-deactivated" ] && [ "$UNWIRE" = 0 ]; } || _ks_fop=clear-direct; fi ;;
    esac
    if [ "$_ks_active" = 1 ]; then
        if [ "$_ks_pok" = 1 ]; then
            _ks_ex=''; [ -z "$_sr_plan" ] || { _ks_ex=$(printf '%s\n' "$_sr_plan" | awk -v t="$TABLE" '$3==t {printf "0x%x\n",$1}') || return 1; }
        else _ks_ex=$(printf '%s\n' "$_ks_rows" | awk '{print $2}') && _ks_lu=$(printf '%s\n' "$_sr_before" | awk -v t="$TABLE" -v suffix="$PBR_SUFFIX" '$2=="from"&&$3=="all"&&$4=="fwmark"&&NF==7&&($6=="lookup"||$6=="table")&&$7==t{m=$5;sub("/0xffffffff$|/0x7$|" suffix "$","",m);if(m~/^0x[2-9a-d]$/)print m}') || return 1; _ks_ex="$_ks_ex $_ks_lu"; fi
        _ks_marks="$FWMARK $_ks_ex"
    fi
    _ks_want=$(ks_want_rows "$_ks_marks" "$_ks_block") && _ks_delta=$(ks_snap_diff "$_ks_want" "$_ks_rows") || return 1
    _ks_done=''; _ks_add117=''; _ks_ok=1
    while read -r _ks_op _ks_m _ks_pref _ks_keep; do [ -n "$_ks_op" ] || continue
        if ks_rule_op "$_ks_op" "$_ks_m" "$_ks_pref"; then
            if [ "$_ks_op" = add ]; then _ks_inv="del $_ks_m $_ks_pref"; [ "$_ks_pref$_ks_keep" != 117 ] || _ks_add117="${_ks_add117:+$_ks_add117 }${_ks_m%/*}"
            else _ks_inv="add $_ks_m $_ks_pref"; fi
            _ks_done="$_ks_inv${_ks_keep:+ keep}
$_ks_done"
        else _ks_ok=0; break; fi
    done <<EOF
$_ks_delta
EOF
    if [ "$_ks_ok" = 1 ] && [ -n "$_ks_delta" ]; then
        _ks_after=$(slot_rules_show) && _ks_arows=$(printf '%s\n' "$_ks_after" | ks_own_rows raw) &&
            _ks_rem=$(ks_snap_diff "$_ks_want" "$_ks_arows") && [ -z "$_ks_rem" ] || _ks_ok=0
    fi
    _ks_hf=0; [ ! -f "$KS_FLAG" ] || _ks_hf=1
    _ks_hd=0; _ks_od=''; if [ -f "$KS_DIRECT" ]; then _ks_hd=1; _ks_od=$(cat "$KS_DIRECT" 2>/dev/null); fi
    if [ "$_ks_ok" = 1 ]; then
        case "$_ks_fop" in
            on) touch "$KS_FLAG" 2>/dev/null && ks_unlink "$KS_DIRECT" || _ks_ok=0 ;;
            off) ks_unlink "$KS_FLAG" && ks_unlink "$KS_DIRECT" || _ks_ok=0 ;;
            direct) lbl_commit "$KS_DIRECT" direct || _ks_ok=0 ;;
            clear-direct) ks_unlink "$KS_DIRECT" || _ks_ok=0 ;;
        esac
    fi
    if [ "$_ks_ok" != 1 ]; then
        if [ "$_ks_hf" = 1 ]; then [ -f "$KS_FLAG" ] || touch "$KS_FLAG" 2>/dev/null || :; else [ ! -f "$KS_FLAG" ] || rm -f "$KS_FLAG" 2>/dev/null || :; fi
        if [ "$_ks_hd" = 1 ]; then [ -f "$KS_DIRECT" ] || lbl_commit "$KS_DIRECT" "${_ks_od:-direct}" 2>/dev/null || :; else [ ! -f "$KS_DIRECT" ] || rm -f "$KS_DIRECT" 2>/dev/null || :; fi
        _ks_rb_add117=''; _ks_rb_err=0
        if [ -n "$_ks_delta" ]; then
            [ -z "$_ks_done" ] || ks_rb_ops "$_ks_done"
            if ks_rb_diff && { [ -z "$_ks_rbd" ] || { ks_rb_ops "$_ks_rbd"; ks_rb_diff && [ -z "$_ks_rbd" ]; }; }; then _ks_rb_err=0; else _ks_rb_err=1; fi
            ks_flush_117 "$_ks_rb_add117"
            [ "$_ks_rb_err" = 0 ] || { echo "[mark-core] ВНИМАНИЕ: неполный откат правил защиты от выхода напрямую" >&2; return 4; }
        fi
        return 1
    fi
    ks_flush_117 "$_ks_add117"
}

# One writer. The lookup list comes from intent, and the kernel skips a table without a route.
slot_routes() (
    if ! command -v slot_rule_rows >/dev/null || ! command -v lbl_lock_take >/dev/null; then
        [ -z "$3" ] && [ ! -f "$KS_FLAG" ] || exit 1
        [ "$4" != existing ] || exit 1
        if [ "$4" = main ]; then
            pbr_main_ensure || exit 1
            command -v ct_mark_save >/dev/null && ct_mark_save on
        fi
        exit 0
    fi
    if [ -z "$3" ] && [ ! -s "$ENODIA_STATE/.slots" ]; then
        _sr_before=$(slot_rules_show) || exit 1
        if ! printf '%s\n' "$_sr_before" | grep -qE '^(9[2-8]|10[4-9]|11[0-5]):' &&
           [ ! -f "$KS_DIRECT" ] && ! { command -v ks_present >/dev/null 2>&1 && ks_present "$ENODIA_STATE" "$_sr_before"; }; then
            [ -n "$4" ] || exit 0
            if [ "$4" = main ] && [ "$(pbr_main_rows "$_sr_before")" = '1 0' ] && ct_mark_save ready; then exit 0; fi
        fi
    fi
    lbl_lock_take "$SLOT_RULE_LOCK" 'mark-core\.sh' || exit 1
    trap 'lbl_lock_drop "$SLOT_RULE_LOCK"' EXIT
    trap 'exit 1' HUP INT TERM PIPE
    if [ "$3" = handoff ]; then
        ks_downgrade_check "$5" "$6" || exit $?
        ! ks_handoff_locked || exit 1
        _sr_start=$(proc_start_id "$4") && [ -n "$_sr_start" ] || exit 1
        # Off can leave this save without any lookups. Keep the token's first
        # line readable by old writers and arm abort recovery BEFORE deletion.
        if ct_mark_save check; then
            lbl_commit "$KS_HANDOFF" "$4.$_sr_start
ctmark" && ct_mark_save retire
        else
            [ "$?" = 1 ] && lbl_commit "$KS_HANDOFF" "$4.$_sr_start"
        fi
        exit $?
    fi
    # A writer may have started before the installer took the lock. After
    # commit the token is gone, so also check the live writer's capability.
    if [ "$2" != legacy ] && [ -z "$3" ]; then
        ! ks_handoff_locked && grep -q 'pbr_main_ensure' "$ENODIA_DIR/mark-core.sh" 2>/dev/null || exit 1
    fi
    _sr_before=$(slot_rules_show) || exit 1
    # A failed slot migration must leave even the guard and exit plans untouched.
    if [ -z "$3" ] && [ "$4" = existing ]; then
        pbr_main_ensure "$_sr_before" existing || exit 1
    fi
    case "$3" in
        off|allow-direct) ks_apply "$3" 1; exit $? ;;
    esac
    _sr_plan=''; _sr_plan_ok=1
    if [ -z "$1" ] && [ -f "$SLOTS_SH" ] && [ -s "$ENODIA_STATE/.slots" ]; then
        if ! _sr_plan=$(sh "$SLOTS_SH" slot-plan "$2"); then _sr_plan=''; _sr_plan_ok=0; fi
    fi
    # A single exit retirement has no full plan. Its registry edit replays the plan.
    case "$1:$2" in
        [2-9]:*|1[0-3]:*|*:legacy) ;;
        *) if [ -n "$3" ] || [ -f "$KS_DIRECT" ] || { command -v ks_present >/dev/null 2>&1 && ks_present "$ENODIA_STATE" "$_sr_before"; }; then
               ks_apply "$3" "$_sr_plan_ok" || exit $?
           fi ;;
    esac
    [ -z "$3" ] || exit 0
    [ "$_sr_plan_ok" = 1 ] || exit 1
    [ "$4" != main ] || pbr_main_ensure "$_sr_before" || exit 1
    # A downgrade to the old slot writer must leave selectors it can delete.
    _sr_suffix=$PBR_SUFFIX
    [ "$2" != legacy ] || _sr_suffix=/0xffffffff
    _sr_rc=0
    for _sr_id in ${1:-2 3 4 5 6 7 8 9 10 11 12 13}; do
        slot_map "$_sr_id" || exit 1; _sr_mark=$SM_MARK
        case " $_sr_plan " in
            *" $_sr_id "*|*"
$_sr_id "*) ;;
            *) case "$_sr_before" in *"fwmark $_sr_mark/"*|*"fwmark $_sr_mark "*) ;; *) continue ;; esac ;;
        esac
        _sr_old=$(printf '%s\n' "$_sr_before" | slot_rule_rows "$_sr_id" "$_sr_suffix")
        _sr_new=$(printf '%s\n' "$_sr_plan" | awk -v id="$_sr_id" '$1==id {print $2,$3}')
        [ "$_sr_old" != "$_sr_new" ] || continue
        _sr_ok=1
        while read -r _sr_pref _sr_table; do
            [ -n "$_sr_table" ] || continue
            printf '%s\n' "$_sr_old" | grep -qxF "$_sr_pref $_sr_table" && continue
            ip rule add fwmark "$_sr_mark$_sr_suffix" table "$_sr_table" pref "$_sr_pref" || _sr_ok=0
        done <<EOF
$_sr_new
EOF
        _sr_kept=''
        if [ "$_sr_ok" = 1 ]; then
            while read -r _sr_pref _sr_table _sr_kind; do
                [ -n "$_sr_table" ] || continue
                if [ -n "$_sr_kind" ]; then
                    ip rule del fwmark "$_sr_mark$_sr_kind" table "$_sr_table" pref "$_sr_pref" || _sr_ok=0
                    continue
                fi
                _sr_row="$_sr_pref $_sr_table"
                if printf '%s\n' "$_sr_new" | grep -qxF "$_sr_row" && ! printf '%s\n' "$_sr_kept" | grep -qxF "$_sr_row"; then
                    _sr_kept="$_sr_kept
$_sr_row"
                    continue
                fi
                ip rule del fwmark "$_sr_mark$_sr_suffix" table "$_sr_table" pref "$_sr_pref" || _sr_ok=0
            done <<EOF
$_sr_old
EOF
        fi
        if [ "$_sr_ok" != 1 ]; then
            _sr_rc=1
            _sr_new=$(slot_rules_show | slot_rule_rows "$_sr_id")
        fi
        [ "$(printf '%s\n' "$_sr_old" | cut -d' ' -f1,2 | slot_rule_path)" = "$(printf '%s\n' "$_sr_new" | slot_rule_path)" ] ||
            ct_flush_slot "$_sr_id" origin
    done
    # Publish under the handoff lock too. A delayed writer must not put
    # the masked save back after the installer has verified its absence.
    if [ "$_sr_rc" = 0 ] && [ -n "$4" ]; then
        ct_mark_save on || [ "$5" != repair ] || exit 1
    fi
    exit "$_sr_rc"
)

# THE TICK'S LOOK AT WHAT slot_routes WOULD LEAVE ALONE: one read of the rules, the plan, the mark save — and nothing to write. Only the
# plain case is answered: no kill switch (its flag, its exception, its rows), no installer's handoff, one main lookup in today's form.
# Anything else, or a doubt, is slot_routes itself with its lock.
slot_routes_standing() {
    command -v slot_rules_v >/dev/null 2>&1 && command -v ct_mark_save_first >/dev/null 2>&1 && command -v pbr_main_rows >/dev/null 2>&1 &&
        [ "$IPT_LOOK" = 1 ] && [ -s "$ENODIA_STATE/.slots" ] || return 1
    [ ! -e "$KS_FLAG" ] && [ ! -e "$KS_DIRECT" ] && [ ! -e "$KS_HANDOFF" ] || return 1
    slot_rules_v && [ -n "$SLOT_RULES" ] || return 1
    case "
$SLOT_RULES" in *"
116:"*|*"
117:"*) return 1 ;; esac
    case "$(pbr_main_rows "$SLOT_RULES")" in '1 0'|'0 0') ;; *) return 1 ;; esac
    _rs_plan=$(sh "$SLOTS_SH" slot-plan) || return 1
    _rs_have=$(slot_rule_rows all "$PBR_SUFFIX" <<EOF
$SLOT_RULES
EOF
    ) || return 1
    [ "$_rs_have" = "$_rs_plan" ] || return 1
    ipt_snap mangle && ct_mark_save_first "$IPT_SNAP" && ipt_have mangle "$CT_SAVE_CHAIN" $CT_SAVE_SPEC
}

# …and at the firewall of the WireGuard exits (transport-awg.sh awg_firewall writes these four rules; dev/opt-ticks-parity-test.sh holds
# the two together): the ids whose rules all stand, each FORWARD permit where ipt_top would leave it, go to FW_STANDING. The other transports
# have more to look after — their own scripts are asked.
slot_firewall_standing() {   # $1 = admitted rows
    FW_STANDING=' '
    command -v ipt_top_plan >/dev/null 2>&1 && [ "$IPT_LOOK" = 1 ] || return 0
    _fs_ids=''; _fs_rules=''
    _fs_left=$1
    while [ -n "$_fs_left" ]; do   # by the shell: a here-document with a variable in it costs busybox a process
        _fs_id=${_fs_left%%'	'*}; _fs_type=${_fs_left#*'	'}; _fs_type=${_fs_type%%'	'*}
        case "$_fs_left" in *"
"*) _fs_left=${_fs_left#*"
"} ;; *) _fs_left='' ;; esac
        [ "$_fs_type" = awg ] && ipt_have nat POSTROUTING -o "awg$_fs_id" -j MASQUERADE &&
            ipt_have mangle POSTROUTING -o "awg$_fs_id" -p tcp -m tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu || continue
        _fs_ids="$_fs_ids$_fs_id "
        _fs_rules="${_fs_rules:+$_fs_rules|}-A FORWARD -o awg$_fs_id -j ACCEPT|-A FORWARD -i awg$_fs_id -j ACCEPT"
    done
    [ -n "$_fs_ids" ] && ipt_snap filter || return 0
    _fs_plan=$(ipt_top_plan FORWARD "$_fs_rules" <<EOF
$IPT_SNAP
EOF
    ) || return 0
    _fs_plan="$_fs_plan
"
    for _fs_id in $_fs_ids; do   # two verdicts an exit, in the order asked
        case "$_fs_plan" in 'ok
ok
'*) FW_STANDING="$FW_STANDING$_fs_id " ;; esac
        _fs_plan=${_fs_plan#*"
"}; _fs_plan=${_fs_plan#*"
"}
    done
}

slot_firewall_repair() {
    [ -f "$SLOTS_SH" ] || return 0
    slot_reg admitted || return 1
    _rp_rows=$SLOT_ROWS
    slot_firewall_standing "$_rp_rows"
    _rp_rc=0
    while IFS='	' read -r _rp_id _rp_type _rp_cfg _rp_fb; do
        case "$FW_STANDING" in *" $_rp_id "*) continue ;; esac
        ipt_look_end   # from here on a rule may be written
        case "$_rp_type" in awg|trusttunnel|masque) ;; xray|hy2|byedpi) _rp_if=xtun$_rp_id ;; *) continue ;; esac
        slot_owned_default "$_rp_id" "$_rp_type" || continue
        case "$_rp_type" in xray|hy2|byedpi)
            ipt_top FORWARD -o "$_rp_if" -j ACCEPT || _rp_rc=1
            ipt_top FORWARD -i "$_rp_if" -j ACCEPT || _rp_rc=1
            ;;
        esac
        case "$_rp_type" in awg|xray|trusttunnel|masque|byedpi) sh "$ENODIA_DIR/transport.sh" slot-firewall "$_rp_id" || _rp_rc=1 ;; esac
    done <<EOF
$_rp_rows
EOF
    return "$_rp_rc"
}

# A late writer must not leave a lookup forbidden by the current off plan.
slot_off_clean() {
    _oc_rules=$(slot_rules_show) || return 1
    _oc_plan=''
    if [ -f "$SLOTS_SH" ] && [ -s "$ENODIA_STATE/.slots" ]; then _oc_plan=$(sh "$SLOTS_SH" slot-plan) || return 1; fi
    ! printf '%s\n' "$_oc_rules" | grep -qE 'fwmark 0x1(/[^ ]+)? .*lookup 1000( |$)' || return 1
    for _oc_id in 2 3 4 5 6 7 8 9 10 11 12 13; do
        slot_map "$_oc_id" || return 1
        case "$_oc_rules" in *"fwmark $SM_MARK/"*|*"fwmark $SM_MARK "*) ;; *) continue ;; esac
        _oc_have=$(printf '%s\n' "$_oc_rules" | slot_rule_rows "$_oc_id")
        while read -r _oc_pref _oc_table; do
            [ -n "$_oc_pref" ] || continue
            printf '%s\n' "$_oc_plan" | grep -qxF "$_oc_id $_oc_pref $_oc_table" || return 1
        done <<EOF
$_oc_have
EOF
    done
}

SLOT_OUTPUT=ENODIA_SLOT_OUT
MAIN_SETS='enodia_list iplist_set grp_vpn enodia_ip_vpn geo_vpn'
# Use the snapshot only to spare existing rules. The writers still own repairs.
mark_standing() {
    awk -v sets="$MAIN_SETS" -v mark="$FWMARK$PBR_SUFFIX" -v mask="$PBR_SUFFIX" \
        -v tls="$_ptls_port" -v vpn="$_vsrv_port" -v slot="$SLOT_OUTPUT" '
    BEGIN {split(sets,a); for(i in a) main[a[i]]=1; split("VPN_PORTS VPN_DEV VPN_KEEP VPN_EXCLUDE VPN_FORCE ENODIA_ZAPRET",a); for(i in a) jump[a[i]]=i}
    $1=="-P" {policy[$2]=1}
    $1!="-A" || ($2!="PREROUTING" && $2!="OUTPUT") {next}
    {
        c=$2; p=++pos[c]; row[c,p]=$0; s=kind=target=""
        spec=$0; gsub(/"([^"\\]|\\.)*"/,"",spec); n=split(spec,field)
        for(i=3;i<n;i++) {
            if(field[i]=="--match-set") s=field[i+1]
            if(field[i]=="-j" || field[i]=="-g") target=field[i+1]
        }
        if(c=="PREROUTING") {
            if(target~/miwifi|ipt_compiler|NFQUEUE/ && !inspect) inspect=p
            if($0=="-A PREROUTING -m addrtype --dst-type LOCAL -j ACCEPT") {if(p!=1) bad=1; kind="reply"}
            else if(target in jump) {if(p!=++prefix || jump[target]<=last || $0!="-A PREROUTING -j " target) bad=1; last=jump[target]}
            else if(main[s] && !base) base=p
            if(kind=="reply") prefix++
        } else {
            if($0=="-A OUTPUT -j VPN_EXCLUDE") {if(output_body || exclude++) bad=1}
            else if($0~/^-A OUTPUT -p tcp -m tcp --dport (25|465|587) -j ACCEPT$/) kind="smtp" $8
            else if(tls!="" && $0=="-A OUTPUT -p tcp -m tcp --sport " tls " -j ACCEPT") kind="panel"
            else if(vpn!="" && $0=="-A OUTPUT -p udp -m udp --sport " vpn " -j ACCEPT") kind="server"
            else {output_body=1; if(main[s]) output_main=1; if(target==slot) {if(output_main || slot_jump++ || $0!="-A OUTPUT -j " slot) bad=1}}
            if(kind!="" && output_body) bad=1
        }
        if(kind!="" && guard[kind]++) bad=1
        if(s!="" && (target=="MARK" || target=="ACCEPT")) {count[c,s]++; if(target=="MARK") at[c,s]=p}
    }
    function pair(c,s,value,accept,  p,w) {
        p=at[c,s]; w="-A " c " -m set --match-set " s " dst -j "
        return count[c,s]==1+accept && row[c,p]==w "MARK --set-xmark " value && (!accept || row[c,p+1]==w "ACCEPT")
    }
    END {
        if(!policy["PREROUTING"] || !policy["OUTPUT"] || bad) exit 1
        for(s in main) if(pair("PREROUTING",s,mark,!!inspect) && (!inspect || at["PREROUTING",s]<inspect) && pair("OUTPUT",s,mark,0)) keep[s]=1
        for(k in at) {
            split(k,a,SUBSEP); s=a[2]; if(a[1]!="PREROUTING" || s!~/^(grp|geo)_vpn_s([2-9]|1[0-3])$/) continue
            p=at[k]; if(base && p>base) exit 1
            id=s; sub(/^.*_s/,"",id)
            if((!inspect || p<inspect) && !count["OUTPUT",s] && pair("PREROUTING",s,sprintf("0x%x",id) mask,1)) ordered[p]=s
        }
        printf " valid "; if(slot_jump) printf "slot-jump "
        for(k in guard) printf "%s ",k
        for(s in keep) printf "%s ",s
        for(p=1;p<=pos["PREROUTING"];p++) if(p in ordered) printf "%s ",ordered[p]
    }'
}
mark_position() {   # The live position can change after deleting a pair.
    _mp_rows=$(iptables -t mangle -S "$1" 2>/dev/null) || return 1
    printf '%s\n' "$_mp_rows" | awk -v chain="$1" -v sets="$MAIN_SETS" '
        BEGIN {split(sets,a); for(i in a) main[a[i]]=1}
        $1=="-P" && $2==chain && NF==3 {policy=1}
        $1=="-A" {n++; gsub(/"([^"\\]|\\.)*"/,""); for(i=3;i<NF;i++) if(($i=="--match-set" && $(i+1) in main) || ($2=="PREROUTING" && $i~/^-[jg]$/ && $(i+1)~/miwifi|ipt_compiler|NFQUEUE/)) {print n; exit}}
        END {if(!policy) exit 1}'
}
mark_snapshot() {   # a lost read costs a full relay of standing rules, up to a second without marks (AX3600, 28.12.2026): ask twice
    ipt_report_read mangle || ipt_report_read mangle || return 1
    MARK_SNAPSHOT=$IPT_SNAP
    IPT_REPORT_TABLE=
    MARK_STANDING=$(printf '%s' "$MARK_SNAPSHOT" | mark_standing)
}

slot_output_unwire() {
    iptables -t mangle -S "$SLOT_OUTPUT" >/dev/null 2>&1
    case "$?" in 1) return 0 ;; 0) ;; *) return 1 ;; esac
    ipt_delete_all mangle OUTPUT -j "$SLOT_OUTPUT" &&
        iptables -t mangle -F "$SLOT_OUTPUT" && iptables -t mangle -X "$SLOT_OUTPUT"
}
# Keep resolver traffic on the path chosen by the DNS owner. RETURN skips only exit marking.
slot_output_rule() {   # -C | -A, the rule
    if [ "$1" = ensure ]; then shift; ipt_have mangle "$SLOT_OUTPUT" "$@" || iptables -t mangle -I "$SLOT_OUTPUT" "$@"
    elif [ "$1" = -C ]; then shift; ipt_have mangle "$SLOT_OUTPUT" "$@"
    elif [ "$1" = list ]; then
        shift; _sor_dst=; if [ "$1" = -d ]; then _sor_dst="-d $2/32 "; shift 2; fi
        printf '%s\n' "$_sor_dst-p $2 -m $2 $3 $4 -j RETURN"
    else _sor_op=$1; shift; iptables -t mangle "$_sor_op" "$SLOT_OUTPUT" "$@"; fi
}
slot_output_guards() (
    _sog_op=$1
    for _sog_proto in udp tcp; do
        slot_output_rule "$_sog_op" -p "$_sog_proto" --dport 53 -j RETURN || exit 1
    done
    if [ -s /tmp/.enodia-dns-fwd.rules ]; then
        while read -r _sog_ip _sog_proto _sog_port _sog_way; do
            [ "$_sog_port" != 53 ] || continue
            slot_output_rule "$_sog_op" -d "$_sog_ip" -p "$_sog_proto" --dport "$_sog_port" -j RETURN || exit 1
        done < /tmp/.enodia-dns-fwd.rules
    fi
    [ -f "$ENODIA_DIR/doh-lib.sh" ] || exit 0
    . "$ENODIA_DIR/dns-lib.sh" || exit 1
    . "$ENODIA_DIR/doh-lib.sh"
    _sog_proto=$(doh_wire_l4); _sog_port=$(doh_wire_port)
    for _sog_ip in $(dns_now anchors | tr ' ' '\n' | grep -E '^([0-9]{1,3}\.){3}[0-9]{1,3}$' | sort -u); do
        slot_output_rule "$_sog_op" -d "$_sog_ip" -p "$_sog_proto" --dport "$_sog_port" -j RETURN || exit 1
    done
)

# Decide before any exit unwire. A failed dump (even one with output) says nothing about missing sets.
mark_inventory() {
    _sw_sets=$(ipset list -n 2>/dev/null) || _sw_sets=$(ipset list -n 2>/dev/null) || return 1
    _sw_sets="
$_sw_sets
"
}
mark_set_present() {
    case "$_sw_sets" in *"
$1
"*) return 0 ;; *) return 1 ;; esac
}
slot_wiring() {
    [ -f "$SLOTS_SH" ] || return 0
    slot_reg admitted || :
    _sw_rows=''; _sw_left=$SLOT_ROWS
    while [ -n "$_sw_left" ]; do
        _sw_id=${_sw_left%%'	'*}; _sw_rows="$_sw_rows$_sw_id "
        case "$_sw_left" in *"
"*) _sw_left=${_sw_left#*"
"} ;; *) _sw_left='' ;; esac
    done
    case "$1:$UNWIRE" in
        check:0)
            ipt_have mangle OUTPUT -j "$SLOT_OUTPUT" &&
                slot_output_guards -C 2>/dev/null || return 1 ;;
        *) _sw_want= ;;
    esac
    slot_reg enabled || :
    if [ "$1:$UNWIRE:$MAIN_ADMITTED" = full:0:0 ]; then
        SLOT_ROWS=$(printf '%s\n' "$SLOT_ROWS" | awk -v ids=" $_sw_rows" '
            index(ids," " $1 " ") {keep=keep $0 "\n"; next} NF {barred=1; print}
            END {if(barred) print "!"; printf "%s",keep}') || return 1
    fi
    _sw_keep=1
    _sw_order=$MARK_STANDING
    while IFS='	' read -r sid stransport _scfg _sfb; do
        if [ "$sid" = '!' ]; then slot_output_unwire || return 1; continue; fi
        slot_map "$sid" || continue; _sw_mark=$SM_MARK
        case "$sid" in [2-9]|1[0-3]) ;; *) continue ;; esac
        [ -z "$2" ] || [ "$sid" = "$2" ] || continue
        _sw_admitted=0
        case " $_sw_rows" in *" $sid "*) _sw_admitted=1 ;; esac
        for sset in "grp_vpn_s$sid" "geo_vpn_s$sid"; do
            mark_set_present "$sset" || continue
            if [ "$1" = check ]; then
                [ "$_sw_admitted" = 1 ] && [ "$stransport" != zapret ] || continue
                for chain in PREROUTING "$SLOT_OUTPUT"; do
                    ipt_have mangle "$chain" -m set --match-set "$sset" dst -j MARK --set-mark "$_sw_mark$PBR_SUFFIX" &&
                    ipt_have mangle "$chain" -m set --match-set "$sset" dst -j ACCEPT || return 1
                done
                continue
            fi
            # чистка прежних копий (идемпотентность, зеркало базового цикла)
            if [ "$UNWIRE:$_sw_admitted" = 0:1 ] && [ "$stransport" != zapret ]; then
                _sw_want="${_sw_want:+$_sw_want
}-m set --match-set $sset dst -j MARK --set-mark $_sw_mark$PBR_SUFFIX
-m set --match-set $sset dst -j ACCEPT"
                MARK_WANTED="$MARK_WANTED $sset"
                case "$_sw_keep: $_sw_order" in
                    1:*" $sset "*) _sw_order=${_sw_order#*"$sset "}; MARK_SKIPPED=1; continue ;;
                esac
                _sw_keep=0
            fi
            for chain in PREROUTING OUTPUT; do
                if command -v ipt_slot_pair_delete >/dev/null; then
                    ipt_slot_pair_delete "$chain" "$sset" "$_sw_mark" '' || return 1
                    continue
                fi
                while iptables -t mangle -D "$chain" -m set --match-set "$sset" dst -j ACCEPT 2>/dev/null; do :; done
                while iptables -t mangle -D "$chain" -m set --match-set "$sset" dst -j MARK --set-mark "$_sw_mark" 2>/dev/null; do :; done
                while iptables -t mangle -D "$chain" -m set --match-set "$sset" dst -j MARK --set-mark "$_sw_mark/0x7" 2>/dev/null; do :; done
                while iptables -t mangle -D "$chain" -m set --match-set "$sset" dst -j MARK --set-mark "$_sw_mark$PBR_SUFFIX" 2>/dev/null; do :; done
            done
            [ "$UNWIRE:$_sw_admitted" = 0:1 ] || continue
            [ "$stransport" != zapret ] || continue
            mpos=$(mark_position PREROUTING) || return 1
            if [ -n "$mpos" ]; then
                iptables -t mangle -I PREROUTING "$mpos" -m set --match-set "$sset" dst -j ACCEPT &&
                iptables -t mangle -I PREROUTING "$mpos" -m set --match-set "$sset" dst -j MARK --set-mark "$_sw_mark$PBR_SUFFIX" || return 1
            else
                iptables -t mangle -A PREROUTING -m set --match-set "$sset" dst -j MARK --set-mark "$_sw_mark$PBR_SUFFIX" &&
                iptables -t mangle -A PREROUTING -m set --match-set "$sset" dst -j ACCEPT || return 1
            fi
        done
    done <<EOF
$SLOT_ROWS
EOF
    [ "$1" != check ] || return 0
    _sw_build=0; if [ "$UNWIRE" = 0 ] && [ -n "$_sw_rows" ]; then _sw_build=1; fi
    if [ "$_sw_build" = 1 ]; then _sw_expected=$(slot_output_guards list && printf '%s\n' "$_sw_want" | sed '/^$/d; s/ --set-mark / --set-xmark /') || return 1; fi
    if slot_output_standing; then MARK_SKIPPED=1; return 0; fi
    slot_output_unwire || return 1
    [ "$_sw_build" = 1 ] || return 0
    iptables -t mangle -N "$SLOT_OUTPUT" && slot_output_guards -A || return 1
    while IFS= read -r _sw_line; do [ -z "$_sw_line" ] || iptables -t mangle -A "$SLOT_OUTPUT" $_sw_line || return 1; done <<EOF
$_sw_want
EOF
    mpos=$(mark_position OUTPUT) || return 1
    if [ -n "$mpos" ]; then iptables -t mangle -I OUTPUT "$mpos" -j "$SLOT_OUTPUT"
    else iptables -t mangle -A OUTPUT -j "$SLOT_OUTPUT"; fi
}
slot_output_standing() {
    case "$_sw_build:$MARK_STANDING" in
        1:*' slot-jump '*) [ "$_sw_expected" = "$(printf '%s' "$MARK_SNAPSHOT" | sed -n "s/^-A $SLOT_OUTPUT //p")" ] ;;
        0:*' valid '*) ! printf '%s' "$MARK_SNAPSHOT" | grep -qE "^(-N|-A) $SLOT_OUTPUT( |$)" ;;
        *) return 1 ;;
    esac
}

# Share the classifier verdict between status and the watchdog's fast path.
slot_classifiers_wired() {
    ipt_reply_guard check &&
        slot_wiring check "$1" &&
        sh "$ENODIA_DIR/apply-bypass.sh" slot-check "$1"
}

mark_report_inventory() {
    _mr_sets=$(ipset list -n 2>/dev/null && printf .) || return 3
    case "$_mr_sets" in .|*'
'.) _mr_sets=${_mr_sets%.} ;; *) return 3 ;; esac
    # A set still referenced by a live rule cannot be absent from a complete inventory.
    awk '$0=="." {rules=1; next} !rules {sets[$0]=1; next}
        {gsub(/"[^"]*"/, ""); for(i=1;i<NF;i++) if($i=="--match-set" && !($(i+1) in sets)) exit 3}' <<EOF
$_mr_sets
.
$IPT_SNAP
EOF
}
slot_wired_report() {   # route defaults, then the candidate IDs and their transports
    command -v ipt_report_input >/dev/null && ipt_report_input mangle || return 3
    mark_report_inventory || mark_report_inventory || return 3
    _mr_routes=$1; shift
    _mr_needed="
$(set_slot_needed '[0-9]+')
"
    _sw_sets="
$_mr_sets
"
    _mr_ids=; _mr_good=
    _mr_guards=0
    case "${IPT_SNAP#*"
-A PREROUTING "}" in "-m addrtype --dst-type LOCAL -j ACCEPT
"*) if ipt_have mangle OUTPUT -j "$SLOT_OUTPUT" && slot_output_guards -C; then _mr_guards=1; fi ;; esac
    while [ "$#" -ge 2 ]; do
        _mr_id=$1; _mr_type=$2; shift 2
        case "$_mr_id" in [2-9]|1[0-3]) ;; *) continue ;; esac
        _mr_ids="$_mr_ids $_mr_id"
        [ "$_mr_guards" = 1 ] && slot_default_in "$_mr_routes" "$_mr_id" "$_mr_type" || continue
        _mr_ok=1
        for _mr_set in "grp_vpn_s$_mr_id" "geo_vpn_s$_mr_id"; do
            case "$_mr_needed" in *"
$_mr_set
"*) mark_set_present "$_mr_set" || { _mr_ok=0; break; } ;; esac
            mark_set_present "$_mr_set" || continue
            for _mr_chain in PREROUTING "$SLOT_OUTPUT"; do
                ipt_have mangle "$_mr_chain" -m set --match-set "$_mr_set" dst -j MARK --set-mark "$SM_MARK$PBR_SUFFIX" &&
                    ipt_have mangle "$_mr_chain" -m set --match-set "$_mr_set" dst -j ACCEPT || _mr_ok=0
            done
        done
        [ "$_mr_ok" != 1 ] || _mr_good="$_mr_good $_mr_id"
    done
    _mr_policy=
    if [ -n "$_mr_good" ]; then
        _mr_policy=$(sh "$ENODIA_DIR/apply-bypass.sh" slot-check-list "$_mr_ids " $_mr_good 3<<SETS <<RULES
$_mr_sets
SETS
$IPT_SNAP
RULES
        ) || _mr_policy=
    fi
    for _mr_id in $_mr_ids; do
        case "$_mr_good " in *" $_mr_id "*) ;; *) printf '%s 1\n' "$_mr_id" ;; esac
    done
    [ -z "$_mr_policy" ] || printf '%s\n' "$_mr_policy"
}

case "${1:-}" in
    killswitch)
        command -v ks_own_rows >/dev/null || exit 1
        case "$2" in
            status)
                if [ -f "$KS_FLAG" ]; then echo enabled=1; else echo enabled=0; fi
                if [ -f "$KS_DIRECT" ]; then echo direct_override=1; else echo direct_override=0; fi
                slot_rules_show | ks_own_rows || : ;;
            on|off|apply|allow-direct|clear-direct|handoff) slot_routes '' '' "$2" "$3" "$4" "$5" ;;
            *) exit 2 ;;
        esac
        exit $? ;;
    slot-dns)
        [ -f "$SLOTS_SH" ] || exit 0
        iptables -t mangle -S "$SLOT_OUTPUT" >/dev/null 2>&1 || exit 0
        # Drop only the retired tuples. Recheck the union, since a
        # general anchor can still need one of the same exceptions.
        while read -r _sg_ip _sg_proto _sg_port _sg_way; do
            [ "$_sg_port" != 53 ] || continue
            set -- -d "$_sg_ip" -p "$_sg_proto" --dport "$_sg_port" -j RETURN
            if slot_output_rule -C "$@"; then slot_output_rule -D "$@" || exit 1; fi
        done
        slot_output_guards ensure; exit $? ;;
    slot-rules) slot_routes ''; exit $? ;;
    slot-off-clean) slot_off_clean; exit $? ;;
    slot-wired)
        if [ "$2" = --list ]; then shift 2; slot_wired_report "$@"; exit $?; fi
        case "$2" in [2-9]|1[0-3]) ;; *) exit 1 ;; esac
        slot_admitted "$2" "$3" && slot_owned_default "$2" "$3" || exit 1
        # No required set = nothing to mark (an exit with no groups/geo: after a deactivation the replay recreates only the sets of exits
        # that have groups — AX3600 walk 23.11.2026); only its classifiers (device and port rules) are asked, else the status read
        # «правил нет» and sent people to a repair that cannot change it. The BUILDERS answer which sets are required (set-lib.sh
        # set_slot_needed), not «does a set exist»: a bound exit whose set is gone carries nothing and must read unwired (review 9/10).
        mark_inventory || exit 1
        _swn=$(set_slot_needed "$2")
        [ -n "$_swn" ] || { slot_classifiers_wired "$2"; exit $?; }
        for _sws in $_swn; do mark_set_present "$_sws" || exit 1; done
        slot_map "$2" || exit 1
        iptables -t mangle -S 2>/dev/null | grep -qE -- "-j MARK --set-(x)?mark $SM_MARK(/[^ ]+)?( |$)" &&
            slot_classifiers_wired "$2"
        exit $? ;;
    slot-downgrade) slot_routes '' legacy; exit $? ;;
    slot-unrule) case "$2" in [2-9]|1[0-3]) slot_routes "$2"; exit $? ;; *) exit 2 ;; esac ;;
    slot-unrules) slot_routes '2 3 4 5 6 7 8 9 10 11 12 13'; exit $? ;;
esac

[ "$UNWIRE" = 1 ] || [ ! -f "$ENODIA_STATE/.vpn-deactivated" ] || exit 0
# Lite has no exit classifiers. Their inventory must not gate the main lookup or kill switch.
if [ -f "$SLOTS_SH" ]; then mark_inventory || exit 1; fi
if [ "$UNWIRE" = 0 ]; then
    if { [ "$MAIN_ADMITTED" = 0 ] || [ "$1" = slot-repair ]; } &&
       { ! slot_reg admitted || [ -z "$SLOT_ROWS" ]; }; then
        slot_routes '' && slot_output_unwire || exit 1
        [ "$1" != slot-replay ] || { sh "$ENODIA_DIR/apply-bypass.sh" apply; exit $?; }
        exit 0
    fi
    if [ "$1" = slot-repair ]; then
        # One read of each table answers «everything stands»; what it does not find is asked of the kernel, and from the first thing
        # this run may write on the snapshot is gone (ipt_look_end).
        IPT_LOOK=1
        if ipt_have mangle OUTPUT -j VPN_EXCLUDE &&
           ipt_have mangle VPN_EXCLUDE -j VPN_ENDPOINT &&
           slot_classifiers_wired ''; then
            slot_routes_standing || { ipt_look_end; slot_routes '' '' '' existing repair; } || exit 1
            slot_firewall_repair
            exit $?
        fi
        ipt_look_end
    fi
fi

# Slot-only replay must preserve FAILOPEN. Plain apply admits pref 99 under
# the same lock as the exit lookups, before changing any packet writer.
_main=existing
case "$1:$MAIN_ADMITTED" in slot-*:*) ;; *:1) _main=main ;; esac
[ "$UNWIRE" = 1 ] || slot_routes '' '' '' "$_main" || exit 1

# Protect reverse NAT replies before installing any destination marks.
_ptls_port=$(cat "$ENODIA_STATE/.panel-tls" 2>/dev/null | tr -cd '0-9' | sed 's/^0*//')
_vsrv_port=$(cat "$ENODIA_STATE/server/port" 2>/dev/null | tr -cd '0-9')
MARK_STANDING= MARK_SNAPSHOT=
if [ "$UNWIRE:$MAIN_ADMITTED" = 0:1 ] && command -v ipt_report_read >/dev/null; then mark_snapshot || MARK_STANDING=; fi

mark_lay() {
MARK_SKIPPED=0 MARK_WANTED=

case "$MARK_STANDING" in
    *' reply '*) MARK_SKIPPED=1; MARK_WANTED="$MARK_WANTED reply" ;;
    *) if command -v ipt_reply_guard >/dev/null 2>&1; then
           ipt_reply_guard "$UNWIRE" || echo "[mark-core] ВНИМАНИЕ: reply-guard не поставлен"
       fi ;;
esac

# --- notify-guard: письма-уведомления с САМОГО роутера ВСЕГДА мимо туннеля -------
# ГРАБЛЯ/ЗАЧЕМ. notify.sh шлёт письмо ИМЕННО когда VPN упал (его зовёт watchdog).
# Раньше «мимо awg0» держалось лишь на том, что Яндекс-SMTP — российский IP и не попадал
# в iplist_set. Но пользователь вправе взять ЛЮБОЙ SMTP (Gmail/Outlook/свой домен), а IP
# Gmail (=Google) ЛЕЖИТ в opencck-листе (iplist_set) → router-локальный пакет к нему метится
# 0x1 в mangle OUTPUT → уходит в table $TABLE → в ДОХЛЫЙ awg0 → письмо не уходит РОВНО когда
# нужно (а при живом VPN — светит SMTP-логин/пароль через VPS). Выводим router-локальный
# SMTP-submission из mangle OUTPUT РАНЬШЕ MARK → он остаётся немаркированным → main-таблица →
# напрямую через провайдера. Гарантия «100% мимо VPN» для ЛЮБОГО SMTP-хоста, не завися от его IP.
#   * -j ACCEPT, НЕ RETURN — в mangle RETURN не спасает от последующего MARK (та же грабля,
#     что у VPN_EXCLUDE / reply-guard); ACCEPT завершает обход ТОЛЬКО mangle → routing штатный;
#   * только OUTPUT + submission-порты (465/587/25) → затрагивает лишь трафик САМОГО роутера
#     (=notify.sh; клиенты идут PREROUTING/FORWARD, их SMTP это НЕ трогает);
#   * per-port `--dport` (без multiport-модуля) → работает на любом стоковом iptables;
#   * идемпотентно (-I 1 поверх MARK; delete-loop чистит дубли). Реплеится heal/repair —
#     значит переживает ребут и fw3-reload наравне с самой маркировкой, которую обгоняет.
for p in 465 587 25; do
    case "$MARK_STANDING" in *" smtp$p "*) MARK_SKIPPED=1; MARK_WANTED="$MARK_WANTED smtp$p"; continue ;; esac
    while iptables -t mangle -D OUTPUT -p tcp --dport "$p" -j ACCEPT 2>/dev/null; do :; done
    [ "$UNWIRE" = 0 ] && iptables -t mangle -I OUTPUT 1 -p tcp --dport "$p" -j ACCEPT 2>/dev/null
done
[ "$UNWIRE" = 0 ] && echo "[mark-core] notify-guard: router SMTP (465/587/25) мимо туннеля (письма-уведомления всегда напрямую)"

# --- panel-guard: ОТВЕТЫ веб-панели наружу ВСЕГДА мимо туннеля --------------------
# ТА ЖЕ грабля с другого конца. При включённом «входе снаружи» (web-ui.sh wan-on) клиент приходит
# на TLS-порт панели, а ОТВЕТ рождается локально на роутере и идёт через mangle OUTPUT. Если IP
# пришедшего клиента лежит в iplist_set (это тысячи ЧУЖИХ подсетей — мобильный роуминг, зарубежный
# провайдер, сам под VPN), ответ пометится 0x1 и уедет В ТУННЕЛЬ: клиент не увидит ответа вовсе,
# соединение молча повиснет, и выглядеть это будет как «порт закрыт». Отсюда — вывод по SPORT
# (наш ответ узнаётся по ИСХОДНОМУ порту, адрес клиента заранее неизвестен). Порт читаем из
# персиста; HTTPS выключен — гарда нет, лишних правил не держим.
# Путь АБСОЛЮТНЫЙ (как SLOTS_SH ниже): переменных путей в этом скрипте нет вовсе, и подстановка
# пустой переменной молча читала бы /.panel-tls — гард не встал бы вовсе, а сообщение молчит.
# Каталог — СОСТОЯНИЯ (enodia-state), не кода: персист пережил обновление и уехал туда.
# Ведущие нули срезаем (форма порта — у web-ui.sh::port_norm): флаг прежней формы «08443» iptables читает как восьмеричное и отвергает.
case "$_ptls_port:$MARK_STANDING" in :*) ;; *' panel '*) MARK_SKIPPED=1; MARK_WANTED="$MARK_WANTED panel" ;; *)
    while iptables -t mangle -D OUTPUT -p tcp --sport "$_ptls_port" -j ACCEPT 2>/dev/null; do :; done
    if [ "$UNWIRE" = 0 ]; then
        iptables -t mangle -I OUTPUT 1 -p tcp --sport "$_ptls_port" -j ACCEPT 2>/dev/null
        echo "[mark-core] panel-guard: ответы панели с :$_ptls_port мимо туннеля"
    fi ;;
esac

# --- vpnsrv-guard: ОТВЕТЫ VPN-СЕРВЕРА («доступ домой») пиру ВСЕГДА мимо туннеля --------------
# Ровно та же логика, что у panel-guard, но по UDP: клиент приходит снаружи на порт vpn-server.sh,
# а ОТВЕТ рождается локально и идёт через mangle OUTPUT. Адрес пришедшего телефона заранее
# неизвестен и запросто лежит в iplist_set (мобильный оператор, роуминг, чужой Wi-Fi) ⇒ ответ
# пометился бы 0x1 и уехал В ТУННЕЛЬ: рукопожатие не завершается никогда, а выглядит это как
# «сервер не отвечает» при идеальном на вид файрволе. Узнаём свой ответ по ИСХОДНОМУ порту.
# Гард живёт ЗДЕСЬ, а не в vpn-server.sh: mark-core пересобирает OUTPUT целиком, и гард,
# поставленный снаружи, был бы смыт первым же переигрышем ядра.
case "$_vsrv_port:$MARK_STANDING" in :*) ;; *' server '*) MARK_SKIPPED=1; MARK_WANTED="$MARK_WANTED server" ;; *)
    while iptables -t mangle -D OUTPUT -p udp --sport "$_vsrv_port" -j ACCEPT 2>/dev/null; do :; done
    if [ "$UNWIRE" = 0 ]; then
        iptables -t mangle -I OUTPUT 1 -p udp --sport "$_vsrv_port" -j ACCEPT 2>/dev/null
        echo "[mark-core] vpnsrv-guard: ответы VPN-сервера с :$_vsrv_port мимо туннеля"
    fi ;;
esac

# Exit set MARK+ACCEPT precedes main split routing and the stock NFQUEUE inspection.
slot_wiring full || return 1

# Маркируем пакеты к IP из ipset: enodia_list — IP резолвленных доменов (dnsmasq),
# iplist_set — CIDR от opencck. Несущей это не касается — кто несёт (awg0/xtun),
# решает активный транспорт через default в table $TABLE.
#
# ГРАБЛЯ (найдено 12.07.2026 на железе тестера — [[mipctld-nfqueue-fwmark-split]]).
# Стоковый Xiaomi-демон mipctld (родконтроль/QoS/антивирус Antiy) инспектирует ФОРВАРДНЫЙ
# клиентский трафик через свои цепочки `ipt_compiler_*` (miwifi-connantiy --check-url /
# miwifi-xthostset / `-j NFQUEUE --queue-balance 0:3 --queue-bypass`) в mangle PREROUTING.
# NFQUEUE — ТЕРМИНИРУЮЩАЯ цель: демон принимает пакет и реинъектит его уже с fwmark=0. Наш
# MARK, если он стоит НИЖЕ этих цепочек (как делал прежний `-A PREROUTING` — аппенд в конец),
# до пакета ПРОСТО НЕ ДОХОДИТ → метка 0x1 не ставится → `ip rule fwmark 0x1 -> table $TABLE`
# не срабатывает → заблок-сайт уходит НАПРЯМУЮ в WAN. У клиента сплит молча не работает, хотя
# роутер сам ходит в туннель (его OUTPUT под инспекцию не подпадает — «роутер ходит, клиент нет»).
# Дев-роутеры без этой фичи Xiaomi работали, поэтому баг всплыл лишь у части пользователей.
# ЛЕЧИМ: если в mangle PREROUTING есть miwifi/ipt_compiler/NFQUEUE-инспекция — ставим MARK и
# СРАЗУ ACCEPT ВЫШЕ неё. ACCEPT завершает обход mangle PREROUTING ДО NFQUEUE → метка выживает →
# routing → туннель. Не-VPN трафик инспекцию Xiaomi проходит по-прежнему (наши правила бьют
# только по dst из iplist_set/enodia_list). Где фичи нет (дев-роутер) — прежний аппенд MARK.
# Проверено на живом роутере тестера 12.07.2026: MARK+ACCEPT выше miwifi → YouTube/api.ipify
# в туннель, egress = сервер; было direct=30/TUN=0, стало direct=18/TUN=41. Идемпотентно
# (delete-loop снимает и старый аппенд-MARK, и MARK+ACCEPT). ВНИМАНИЕ при отладке: после
# правки нужен conntrack -F/-D (NSS/ECM-offload держит старый путь).
# grp_vpn — сет ИМЕНОВАННЫХ ГРУПП «в VPN» (groups.sh): статика из членов-CIDR + адреса, которые
# dnsmasq кладёт туда сам по мере резолва доменов-членов. Для ядра это просто третий сет с той же
# семантикой «dst в сете → в туннель»; его может ещё не быть (создаётся при первой группе) —
# цикл это уже учитывает (правило ставится только для существующего сета).
# enodia_ip_vpn — одиночные IP/подсети «в VPN» (apply-bypass.sh add-vpn-dst, хранилище .vpn-dst).
# Ровно та же семантика, поэтому это ЧЕТВЁРТОЕ слово в списке, а не свой MARK-хук: логика
# «выше miwifi/NFQUEUE» (грабля mipctld) обязана жить в одном месте — здесь. Сет тоже
# появляется в рантайме (первое правило по адресу) → apply-bypass переспрашивает нас, если
# правила ещё нет (ensure_vpn_dst_mark), как это делает groups.sh для grp_vpn.
# geo_vpn — гео-категории «в VPN» (geo.sh: страны/сервисы из фетч-CIDR). ПЯТОЕ слово с той же
# семантикой «dst в сете → в туннель»; сет появляется при первом гео-элементе (geo.sh wire_rules
# переспрашивает нас, как groups.sh). Пуст/нет — цикл пропускает (fail-open, безвредно).
for set in $MAIN_SETS; do
    if ipset list -n 2>/dev/null | grep -qx "$set"; then
        MARK_WANTED="$MARK_WANTED $set"
        case "$MARK_STANDING" in *" $set "*) MARK_SKIPPED=1; continue ;; esac
        # чистим прежние копии (и старый аппенд-MARK, и MARK+ACCEPT) — идемпотентность
        while iptables -t mangle -D PREROUTING -m set --match-set "$set" dst -j ACCEPT 2>/dev/null; do :; done
        while iptables -t mangle -D PREROUTING -m set --match-set "$set" dst -j MARK --set-mark $FWMARK 2>/dev/null; do :; done
        while iptables -t mangle -D PREROUTING -m set --match-set "$set" dst -j MARK --set-mark $FWMARK/0x7 2>/dev/null; do :; done
        while iptables -t mangle -D PREROUTING -m set --match-set "$set" dst -j MARK --set-mark $FWMARK$PBR_SUFFIX 2>/dev/null; do :; done
        # Циклом, как в PREROUTING выше: одиночный `-D` снял бы РОВНО ОДИН дубль, а накопиться их
        # может сколько угодно (каждый прогон ядра до появления этой чистки добавлял свой).
        while iptables -t mangle -D OUTPUT -m set --match-set "$set" dst -j MARK --set-mark $FWMARK 2>/dev/null; do :; done
        while iptables -t mangle -D OUTPUT -m set --match-set "$set" dst -j MARK --set-mark $FWMARK/0x7 2>/dev/null; do :; done
        while iptables -t mangle -D OUTPUT -m set --match-set "$set" dst -j MARK --set-mark $FWMARK$PBR_SUFFIX 2>/dev/null; do :; done
        [ "$UNWIRE:$MAIN_ADMITTED" = 0:1 ] || continue
        # позиция первой miwifi/ipt_compiler-инспекции (её NFQUEUE стирает fwmark)
        _mp_rows=$(iptables -t mangle -nL PREROUTING --line-numbers 2>/dev/null) || return 1
        mpos=$(printf '%s\n' "$_mp_rows" | awk '/miwifi|ipt_compiler|NFQUEUE/{print $1; exit}')
        if [ -n "$mpos" ]; then
            # ВЫШЕ miwifi: сперва ACCEPT на позицию mpos, затем MARK перед ним
            # (итог: MARK(mpos), ACCEPT(mpos+1) — оба выше инспекции Xiaomi)
            iptables -t mangle -I PREROUTING "$mpos" -m set --match-set "$set" dst -j ACCEPT || return 1
            iptables -t mangle -I PREROUTING "$mpos" -m set --match-set "$set" dst -j MARK --set-mark $FWMARK$PBR_SUFFIX || return 1
        else
            iptables -t mangle -A PREROUTING -m set --match-set "$set" dst -j MARK --set-mark $FWMARK$PBR_SUFFIX || return 1
        fi
        iptables -t mangle -A OUTPUT -m set --match-set "$set" dst -j MARK --set-mark $FWMARK$PBR_SUFFIX || return 1
    fi
done
}
mark_laid() {
    [ "$MARK_SKIPPED" = 1 ] || return 0
    mark_snapshot || return 1
    for _mw in $MARK_WANTED; do case "$MARK_STANDING" in *" $_mw "*) ;; *) return 1 ;; esac; done
    # All standing marks survived. If only the exit layout changed, keep the main pairs on repair.
    _ml_keep=1
    _ml_order=$MARK_STANDING
    for _mw in $MARK_WANTED; do
        case "$_mw" in grp_vpn_s*|geo_vpn_s*)
            case " $_ml_order" in *" $_mw "*) _ml_order=${_ml_order#*"$_mw "} ;; *) return 1 ;; esac ;;
        esac
    done
    [ ! -f "$SLOTS_SH" ] || slot_output_standing
}
_ml_keep=0
if ! { mark_lay && mark_laid; }; then
    [ "$MARK_SKIPPED" = 1 ] || exit 1
    [ "$_ml_keep" = 1 ] || MARK_STANDING=
    mark_lay || exit 1
fi
if [ "$UNWIRE" = 1 ]; then
    if command -v ct_mark_save >/dev/null 2>&1; then ct_mark_save off; fi
    slot_routes '2 3 4 5 6 7 8 9 10 11 12 13'
fi

# Slot replay keeps the main transport's current lookup, including during FAILOPEN.
case "$1:$UNWIRE:$MAIN_ADMITTED" in slot-*:*) ;; *:1:*|*:0:0) ip rule del fwmark $FWMARK/0x7 table $TABLE 2>/dev/null; ip rule del fwmark $FWMARK/0xffffffff table $TABLE 2>/dev/null; ip rule del fwmark $FWMARK$PBR_SUFFIX table $TABLE 2>/dev/null ;; esac
if [ "$UNWIRE" = 1 ]; then
    # Саму table $TABLE не чистим: default в ней — собственность несущей, её снимает
    # transport.sh down (uninstall.sh зовёт его ПЕРЕД нами). Здесь только правила ядра.
    echo "[mark-core] маркировка СНЯТА (правила ядра и ip rule убраны; сеты и default в table $TABLE — не наша забота)"
    exit 0
fi

# Plain main apply can race Off. Exit replay holds the settle lock throughout.
if [ "${1#slot-}" = "${1:-}" ] && [ "$MAIN_ADMITTED" = 1 ] && [ -f "$ENODIA_STATE/.vpn-off" ]; then
    ip rule del fwmark $FWMARK/0x7 table $TABLE 2>/dev/null; ip rule del fwmark $FWMARK/0xffffffff table $TABLE 2>/dev/null; ip rule del fwmark $FWMARK$PBR_SUFFIX table $TABLE 2>/dev/null
    { [ ! -f "$SLOTS_SH" ] || [ -z "$(sh "$SLOTS_SH" list-admitted 2>/dev/null)" ]; } || exec sh "$ENODIA_DIR/mark-core.sh" slot-replay
    exec sh "$ENODIA_DIR/mark-core.sh" unwire
fi
case "$1" in
    slot-repair|slot-replay)
        sh "$ENODIA_DIR/apply-bypass.sh" apply || exit 1
        [ ! -f "$ENODIA_DIR/road.sh" ] || sh "$ENODIA_DIR/road.sh" wire || exit 1
        [ "$1" != slot-repair ] || slot_firewall_repair || exit 1 ;;
esac

echo "[mark-core] маркировка применена (table $TABLE, fwmark $FWMARK; default ставит транспорт)"
