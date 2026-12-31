#!/bin/sh
# Server selection state. All mutation and recovery run under the switch lock.
# A/B are private preimages and candidates. Crash recovery classifies live
# bytes by write row; a provisional WARP exit must revert even after reboot.
SEL_J="$ENODIA_STATE/.selection"
SEL_BOOT_DEFER=${SEL_BOOT_DEFER:-/tmp/enodia-selection-boot}
SEL_MEMBERS='awg.conf amnezia_for_awg.conf .active .failover-home .last.bak.conf .last.bak.name xray.json .xray-active hysteria.yaml .hy2-active .trusttunnel-active'

sel_paths() {
    case "$1" in
        awg) SEL_FILES='awg.conf amnezia_for_awg.conf .active'; SEL_POOL=configs; SEL_EXT=conf ;;
        xray) SEL_FILES='xray.json .xray-active'; SEL_POOL=xray-configs; SEL_EXT=json ;;
        hy2) SEL_FILES='hysteria.yaml .hy2-active'; SEL_POOL=hy2-configs; SEL_EXT=yaml ;;
        trusttunnel) SEL_FILES='.trusttunnel-active'; SEL_POOL=trusttunnel-configs; SEL_EXT=toml ;;
        *) return 1 ;;
    esac
}
sel_id() { case "$1" in *[!A-Za-z0-9]*) return 1 ;; esac; [ "${#1}" = 6 ]; }
sel_name() { case "$1" in ''|.|..|*[!A-Za-z0-9_.-]*) return 1 ;; esac; }
sel_op() { [ "$1" = - ] || sel_id "$1"; }
sel_edit_path() {
    case " $SEL_MEMBERS awg0.conf .transport .transport-home .failover-mode " in *" $1 "*) return 0 ;; esac
    case "$1" in
        .vpn-off) [ "${SEL_KIND:-}" = masque ] ;;
        .warp-reg|.cfg-via) return 0 ;;
        configs/*.conf|xray-configs/*.json|hy2-configs/*.yaml|trusttunnel-configs/*.toml)
            _sep_name=${1#*/}; sel_name "${_sep_name%.*}" ;;
        *) return 1 ;;
    esac
}
sel_off_token() (
    for _sot in .vpn-off .vpn-deactivated; do
        if sel_absent "$ENODIA_STATE/$_sot"; then
            printf '0'
        else
            _sot_hash=$(sel_hash "$ENODIA_STATE/$_sot") && [ "${#_sot_hash}" = 64 ] || return 1
            printf '%s' "$_sot_hash"
        fi
    done
)
sel_copy() { sel_file "$1" && sel_write "$2" cat "$1" && cmp -s "$1" "$2"; }
sel_working_set() {
    sel_paths "$SEL_KIND" || return 1
    case "$SEL_KIND:$SEL_MODE:$SEL_ID" in
        awg:*:-) ;;
        # The panel's pick is the person's pick, staged or live. The watchdog returned a staged one to the old home (31.12.2026).
        awg:stage:*) SEL_FILES="$SEL_FILES .failover-home" ;;
        awg:live:*) SEL_FILES="$SEL_FILES .failover-home .last.bak.conf .last.bak.name" ;;
    esac
}
sel_file() { [ -f "$1" ] && [ ! -L "$1" ]; }
sel_absent() { [ ! -e "$1" ] && [ ! -L "$1" ]; }
# A case-only rename on a case-insensitive store has two names but only one
# directory entry. Check the spelling before comparing or deleting a member.
sel_member_absent() {
    sel_absent "$1/$2" && return 0
    case "$2" in "${SEL_CASE_A:-}"|"${SEL_CASE_B:-}") ;; *) return 1 ;; esac
    _sma_dir="$1/${2%/*}"
    for _sma_entry in "$_sma_dir"/* "$_sma_dir"/.[!.]* "$_sma_dir"/..?*; do
        [ "${_sma_entry##*/}" != "${2##*/}" ] || return 1
    done
    return 0
}
sel_case_paths() {
    SEL_CASE_A=$1 SEL_CASE_B=$2
    [ "$1" != "$2" ] &&
        [ "$(printf '%s' "$1" | tr A-Z a-z)" = "$(printf '%s' "$2" | tr A-Z a-z)" ]
}
# Keep the fast check usable by callers without reading any working files.
sel_pending() {
    [ -L "$SEL_J" ] || { [ -e "$SEL_J" ] && ! [ -d "$SEL_J" ]; } ||
        ! sel_absent "$SEL_J/phase" || ! sel_absent "$SEL_J/manifest" || ! sel_absent "$SEL_J/A"
}
# These pair drafts predate the selection worker and exist on shipped builds.
sel_pair_pending() {
    [ -d "$ENODIA_STATE/.xray-active.restore" ] || [ -d "$ENODIA_STATE/.hy2-active.restore" ] ||
        [ -d "$ENODIA_STATE/.xray-active.pair" ] || [ -d "$ENODIA_STATE/.hy2-active.pair" ]
}
# Optimistic read snapshot. Inventory and archive generation sit between
# these checks, so ordinary watchdog lock ownership cannot reject an export.
sel_snapshot() {
    ! sel_pending && ! sel_pair_pending || return 1
    if ! sel_absent "$SEL_J/generation"; then
        sel_file "$SEL_J/generation" && cat "$SEL_J/generation" || return 1
    fi
    ! sel_pending && ! sel_pair_pending
}
sel_private() {
    [ -d "$1" ] && [ ! -L "$1" ] && [ "$(stat -c '%u:%a' "$1")" = "$(id -u):700" ];
}
sel_hash() {
    sel_file "$1" || return 1
    lbl_sha256 < "$1"
}
sel_tt_scope() {
    # The compact legacy scope is unambiguous: 1 alone is never an exit.
    case "$1" in [01]-*) ;; *) return 1 ;; esac
    SEL_TT_MAIN=${1%%-*}; SEL_TT_IDS=${1#*-}
    SEL_TT_LIST=; _st_rest=$SEL_TT_IDS
    while [ -n "$_st_rest" ]; do
        case "$_st_rest" in
            [2-9]*) _st_tail=${_st_rest#?} ;;
            1[0-3]*) _st_tail=${_st_rest#??} ;;
            *) return 1 ;;
        esac
        _st_id=${_st_rest%"$_st_tail"}; _st_rest=$_st_tail
        case " $SEL_TT_LIST " in *" $_st_id "*) return 1 ;; esac
        SEL_TT_LIST="${SEL_TT_LIST:+$SEL_TT_LIST }$_st_id"
    done
    [ "$SEL_TT_MAIN" = 1 ] || [ -n "$SEL_TT_IDS" ]
}
sel_live_barred() {
    if [ "$SEL_TT_MAIN" = 0 ] && [ "$(sel_off_token)" = "$SEL_OFF" ]; then return 1; fi
    sel_barred
}
# A dash records absence. A symlink or an unreadable file is an I/O failure.
sel_value() (
    case "$2" in */*) [ ! -L "$1/${2%/*}" ] || return 1 ;; esac
    if sel_member_absent "$1" "$2"; then printf '%s\n' -
    else sel_hash "$1/$2"; fi
)
sel_rows() (
    for _sr_path in $SEL_FILES; do
        _sr_a=$(sel_value "$SEL_J/A" "$_sr_path") &&
            _sr_b=$(sel_value "$SEL_J/B" "$_sr_path") || return 1
        printf '%s %s %s\n' "$_sr_path" "$_sr_a" "$_sr_b" || return 1
    done
)
sel_sum_valid() {
    [ "$1" = - ] && return 0
    case "$1" in *[!0-9a-f]*) return 1 ;; esac
    [ "${#1}" = 64 ]
}
# Read every row even when one member is already known to differ, so an I/O
# error cannot authorize network changes or retire the evidence.
sel_scan() {
    SEL_FOREIGN= SEL_ALL_BEFORE=1 SEL_ALL_AFTER=1
    _ss_paths=$SEL_FILES
    sel_file "$SEL_J/rows" || return 1
    while IFS=' ' read -r _ss_path _ss_before _ss_after _ss_extra || [ -n "$_ss_path" ]; do
        [ -n "$_ss_paths" ] && [ "$_ss_path" = "${_ss_paths%% *}" ] &&
            [ -z "$_ss_extra" ] && sel_sum_valid "$_ss_before" && sel_sum_valid "$_ss_after" || return 1
        case "$_ss_paths" in *' '*) _ss_paths=${_ss_paths#* } ;; *) _ss_paths= ;; esac
        _ss_live=$(sel_value "$ENODIA_STATE" "$_ss_path") || return 1
        [ "$_ss_live" = "$_ss_before" ] || SEL_ALL_BEFORE=0
        [ "$_ss_live" = "$_ss_after" ] || SEL_ALL_AFTER=0
        if [ "$_ss_live" != "$_ss_before" ] && [ "$_ss_live" != "$_ss_after" ]; then
            SEL_FOREIGN="${SEL_FOREIGN:+$SEL_FOREIGN, }$_ss_path"
        fi
    done < "$SEL_J/rows"
    [ -z "$_ss_paths" ]
}
# Bind inputs that aren't being published, such as the saved source and the
# registry. Compare them only during this transaction.
sel_inputs() (
    for _si in $1; do
        _si_value=$(sel_value "$ENODIA_STATE" "$_si") || return 1
        printf '%s %s\n' "$_si" "$_si_value" || return 1
    done
)
sel_copy_input() (
    sel_copy "$2" "$3" || return 1
    [ -n "$1" ] || return 0
    _sci_sum=$(sel_hash "$3") && grep -qxF "$1 $_sci_sum" "$SEL_J/inputs"
)
sel_inputs_same() (
    sel_file "$SEL_J/inputs" &&
        _sis_saved=$(cat "$SEL_J/inputs") && _sis_live=$(sel_inputs "$SEL_INPUTS") && [ "$_sis_live" = "$_sis_saved" ] || return 1
    _sis_off=$(sel_off_token) || return 1
    [ "$_sis_off" = "$SEL_OFF" ] ||
        [ "$_sis_off:$SEL_KIND:$SEL_FILES" = '00:masque:.transport .transport-home .vpn-off' ]
)
sel_verify_candidate() {
    sel_inputs_same && sel_scan && [ "$SEL_ALL_AFTER" = 1 ]
}
sel_start_ok() {
    sel_inputs_same && sel_scan && [ "$SEL_ALL_BEFORE" = 1 ] &&
        _sso_rows=$(sel_rows) && [ "$_sso_rows" = "$(cat "$SEL_J/rows")" ]
}
sel_write() ( umask 077; lbl_commit_out "$@" )
sel_flush() { sync; }
sel_phase() { sel_write "$SEL_J/phase" printf '%s\n' "$1" && sel_flush; }
sel_enter() { sel_phase "$1" && SEL_PHASE=$1; }
sel_load() {
    sel_private "$SEL_J" && sel_file "$SEL_J/manifest" && sel_file "$SEL_J/phase" || return 1
    {
        IFS=' ' read -r _sel_v SEL_ID SEL_KIND SEL_MODE SEL_OFF SEL_AWG _sel_scope _sel_extra &&
            IFS= read -r SEL_FILES && IFS= read -r SEL_INPUTS
    } < "$SEL_J/manifest" || return 1
    [ "$_sel_v" = 6 ] && sel_op "$SEL_ID" && [ -z "$_sel_extra" ] && [ -n "$SEL_FILES" ] || return 1
    case "$SEL_KIND:$SEL_MODE" in masque:live|files:stage|warp:stage|awg:stage|awg:live|xray:stage|xray:live|hy2:stage|hy2:live|trusttunnel:stage|trusttunnel:live) ;; *) return 1 ;; esac
    if [ "$SEL_KIND" = masque ]; then
        case "$SEL_FILES" in .transport|'.transport .transport-home'|'.transport .transport-home .vpn-off') ;; *) return 1 ;; esac
        [ "$SEL_INPUTS" = '.slots .masque-profile .masque-options' ] || return 1
    fi
    SEL_TOKEN=$(cat "$SEL_J/generation") && [ "${#SEL_TOKEN}" = 64 ] && sel_sum_valid "$SEL_TOKEN" || return 1
    case "$SEL_OFF" in ''|*[!0-9a-f]*) return 1 ;; esac
    case "$SEL_AWG" in -) SEL_AWG= ;; switch|refresh|rollback) [ "$SEL_KIND:$SEL_MODE" = awg:live ] || return 1 ;; *) return 1 ;; esac
    SEL_TT_MAIN= SEL_TT_IDS= SEL_TT_LIST= SEL_CASE_A= SEL_CASE_B=
    case "$_sel_scope" in
        -) ;;
        rename) set -- $SEL_FILES; [ "$#" -ge 2 ] && sel_case_paths "$1" "$2" || return 1 ;;
        *) [ "$SEL_KIND:$SEL_MODE" = trusttunnel:live ] && sel_tt_scope "$_sel_scope" || return 1 ;;
    esac
    for _sel_path in $SEL_FILES; do sel_edit_path "$_sel_path" || return 1; done
    for _sel_path in $SEL_INPUTS; do
        case "$_sel_path" in .transport|.slots|.masque-profile|.masque-options|.trusttunnel-active) ;; *) sel_edit_path "$_sel_path" || return 1 ;; esac
    done
    SEL_PHASE=$(cat "$SEL_J/phase") || return 1
    case "$SEL_PHASE" in prepared|publishing|intent|reverse|accepted|release|retired) return 0 ;; esac
    return 1
}
sel_retire() (
    sel_private "$SEL_J" || return 1
    # A missing manifest is safe only before intent or after durable retirement.
    if ! sel_absent "$SEL_J/manifest"; then
        sel_phase retired && rm -f "$SEL_J/manifest" && sel_flush || return 1
    fi
    for _sel_dir in A B; do
        _sel_sub="$SEL_J/$_sel_dir"
        sel_absent "$_sel_sub" && continue
        sel_private "$_sel_sub" || return 1
        # Only the private journal trees are retired, even for an incomplete preparation.
        rm -rf "$_sel_sub" || return 1
    done
    rm -f "$SEL_J/reserve" "$SEL_J/rows" "$SEL_J/inputs" "$SEL_J/source" "$SEL_J/cache" "$SEL_J/cache-rollback" \
        "$SEL_J"/trial-[02-9] "$SEL_J"/trial-1[0-3] "$SEL_J"/release-[02-9] "$SEL_J"/release-1[0-3] \
        "$SEL_J/manifest".*.new "$SEL_J/phase".*.new "$SEL_J/receipt".*.new "$SEL_J/generation".*.new &&
        rm -f "$SEL_J/phase"
)
sel_prepare() (
    umask 077
    SEL_TT_MAIN= SEL_TT_IDS= SEL_TT_LIST= SEL_CASE_A= SEL_CASE_B=
    SEL_ID=$1 SEL_KIND=$2 SEL_MODE=$3 SEL_AWG=${6:-} SEL_EDIT=0
    sel_op "$1" && sel_working_set && { sel_name "$4" || [ "$1:$2:$4" = -:awg: ]; } || return 1
    case "$3" in live|stage) ;; *) return 1 ;; esac
    case "$1:$2:$3:$SEL_AWG" in
        *:) ;;
        -:awg:live:switch) SEL_FILES="$SEL_FILES .transport .failover-home .last.bak.conf .last.bak.name" ;;
        -:awg:live:refresh) SEL_FILES="$SEL_FILES .last.bak.conf .last.bak.name" ;;
        -:awg:live:rollback) SEL_FILES="$SEL_FILES .transport" ;;
        *) return 1 ;;
    esac
    _sel_src=${5:-$ENODIA_STATE/$SEL_POOL/$4.$SEL_EXT}
    sel_file "$_sel_src" && [ -s "$_sel_src" ] || return 1
    if [ "$2" = xray ] && _sel_reason=$(
        [ -f "$ENODIA_DIR/xray-profile-lib.sh" ] && . "$ENODIA_DIR/xray-profile-lib.sh" &&
            command -v xp_file_unsupported_transport >/dev/null 2>&1 && xp_file_unsupported_transport "$_sel_src" && xp_h2_reason
    ); then printf '%s\n' "$_sel_reason"; return 1; fi
    SEL_OFF=${SEL_OFF_AT_ADMIT:-$(sel_off_token)}; [ -n "$SEL_OFF" ] || return 1
    SEL_INPUTS=${SEL_BINDINGS:-}
    _sel_input=
    if [ "$_sel_src" = "$ENODIA_STATE/$SEL_POOL/$4.$SEL_EXT" ]; then
        _sel_input="$SEL_POOL/$4.$SEL_EXT"
        SEL_INPUTS="${SEL_INPUTS:+$SEL_INPUTS }$_sel_input"
    fi
    if [ "$2" = trusttunnel ]; then
        _sel_saved="$SEL_POOL/$4.$SEL_EXT"
        SEL_FILES="$_sel_saved $SEL_FILES"
        _sel_prior=$(head -n1 "$ENODIA_STATE/.trusttunnel-active" 2>/dev/null)
        if [ "$SEL_MODE" = live ] && sel_name "$_sel_prior" && [ "$_sel_prior" != "$4" ]; then
            _sel_prior="$SEL_POOL/$_sel_prior.$SEL_EXT"
            SEL_INPUTS="${SEL_INPUTS:+$SEL_INPUTS }$_sel_prior"
        else _sel_prior=; fi
    fi
    [ "$2" != awg ] || SEL_FILES="$SEL_FILES awg0.conf"
    sel_begin && sel_copy_input "$_sel_input" "$_sel_src" "$SEL_J/source" || return 1
    _sel_src="$SEL_J/source"
    for _sel_f in $SEL_FILES; do
        _sel_path="$ENODIA_STATE/$_sel_f"
        case "$_sel_f" in
            */*) [ ! -L "${_sel_path%/*}" ] && mkdir -p "$SEL_J/A/${_sel_f%/*}" "$SEL_J/B/${_sel_f%/*}" || return 1 ;;
        esac
        if ! sel_absent "$_sel_path"; then sel_copy "$_sel_path" "$SEL_J/A/$_sel_f" || return 1; fi
        case "$_sel_f" in
            .last.bak.conf|.last.bak.name)
                # Manual rollback keeps the prior working AWG profile/name.
                _sel_back="$SEL_J/A/$_sel_f"
                if [ -s "$SEL_J/A/awg.conf" ]; then
                    case "$_sel_f" in *.conf) _sel_back="$SEL_J/A/awg.conf" ;; *) _sel_back="$SEL_J/A/.active" ;; esac
                fi
                if sel_absent "$_sel_back"; then continue; fi
                sel_write "$SEL_J/B/$_sel_f" cat "$_sel_back" || return 1
                continue ;;
            awg0.conf)
                if [ "$SEL_MODE" = live ] && sel_file "$SEL_J/A/$_sel_f"; then
                    sel_copy "$SEL_J/A/$_sel_f" "$SEL_J/B/$_sel_f" || return 1
                fi
                continue ;;
            .transport) sel_write "$SEL_J/B/$_sel_f" printf 'awg\n' ;;
            .*) sel_write "$SEL_J/B/$_sel_f" printf '%s' "$4${4:+$LBL_NL}" ;;
            awg.conf|amnezia_for_awg.conf)
                sel_write "$SEL_J/B/$_sel_f" sed '/^I[1-5][[:space:]]*=[[:space:]]*$/d' "$_sel_src" ;;
            xray.json)
                if command -v xp_runtime >/dev/null 2>&1; then sel_write "$SEL_J/B/$_sel_f" xp_runtime "$_sel_src" 10808
                else sel_write "$SEL_J/B/$_sel_f" cat "$_sel_src"; fi ;;
            *) sel_write "$SEL_J/B/$_sel_f" cat "$_sel_src" ;;
        esac && { [ -s "$SEL_J/B/$_sel_f" ] || [ "$_sel_f:$4" = .active: ]; } || return 1
    done
    if [ -n "${_sel_prior:-}" ] && ! sel_absent "$ENODIA_STATE/$_sel_prior"; then
        sel_copy_input "$_sel_prior" "$ENODIA_STATE/$_sel_prior" "$SEL_J/A/$_sel_prior" || return 1
    fi
    sel_prepared
)
sel_begin() {
    sel_absent "$SEL_J" && mkdir "$SEL_J"
    sel_private "$SEL_J" && ! sel_pending || return 1
    mkdir "$SEL_J/A" "$SEL_J/B" &&
        sel_write "$SEL_J/inputs" sel_inputs "$SEL_INPUTS"
}
sel_prepared() {
    _sel_scope=-
    if [ -n "${SEL_CASE_A:-}" ]; then _sel_scope=rename; fi
    if [ -n "${SEL_TT_MAIN:-}" ]; then _sel_scope="$SEL_TT_MAIN-$SEL_TT_IDS"; fi
    sel_write "$SEL_J/rows" sel_rows &&
        dd if=/dev/urandom of="$SEL_J/reserve" bs=4096 count=4 2>/dev/null &&
        _sel_gen=$(sel_hash "$SEL_J/reserve") && [ "${#_sel_gen}" = 64 ] &&
        sel_write "$SEL_J/generation" printf '%s\n' "$_sel_gen" && sel_flush &&
        sel_phase prepared && sel_write "$SEL_J/manifest" printf '6 %s %s %s %s %s %s\n%s\n%s\n' \
        "$SEL_ID" "$SEL_KIND" "$SEL_MODE" "$SEL_OFF" "${SEL_AWG:--}" "$_sel_scope" "$SEL_FILES" "$SEL_INPUTS" && sel_flush
}

# A cold edit copies only the named members. The originals and candidates
# share the state volume with publication, including saved profile updates.
sel_prepare_edit() (
    umask 077
    SEL_ID=- SEL_KIND=$1 SEL_MODE=$2 SEL_FILES= SEL_INPUTS=${SEL_BINDINGS:-} SEL_AWG=
    shift 2
    SEL_CASE_A= SEL_CASE_B=
    if [ "${SEL_RENAME:-0}" = 1 ]; then
        [ "$#" -ge 4 ] && sel_edit_path "$1" && sel_edit_path "$3" && sel_case_paths "$1" "$3" &&
            sel_member_absent "$ENODIA_STATE" "$SEL_CASE_B" || return 1
    fi
    SEL_OFF=${SEL_OFF_AT_ADMIT:-$(sel_off_token)}
    [ -n "$SEL_OFF" ] && [ "$#" -gt 0 ] && [ "$(($# % 2))" = 0 ] && sel_begin || return 1
    if [ "${SEL_TT_MAIN:-}" = 1 ]; then
        sel_copy_input .trusttunnel-active "$ENODIA_STATE/.trusttunnel-active" "$SEL_J/A/.trusttunnel-active" &&
            sel_copy "$SEL_J/A/.trusttunnel-active" "$SEL_J/B/.trusttunnel-active" || return 1
    fi
    while [ "$#" -gt 0 ]; do
        _se_path=$1; _se_src=$2; shift 2
        sel_edit_path "$_se_path" || return 1
        case " $SEL_FILES " in *" $_se_path "*) return 1 ;; esac
        SEL_FILES="${SEL_FILES:+$SEL_FILES }$_se_path"
        if [ "${_se_path%/*}" != "$_se_path" ]; then
            _se_parent=${_se_path%/*}
            [ ! -L "$ENODIA_STATE/$_se_parent" ] || return 1
            for _se_dir in A B; do mkdir -p "$SEL_J/$_se_dir/$_se_parent" || return 1; done
        fi
        _se_old="$ENODIA_STATE/$_se_path"
        if ! sel_member_absent "$ENODIA_STATE" "$_se_path"; then
            sel_copy "$_se_old" "$SEL_J/A/$_se_path" || return 1
        fi
        if [ "$_se_src" = - ]; then continue
        elif [ "$_se_path:$_se_src" = .failover-mode:home ]; then
            sel_write "$SEL_J/B/$_se_path" printf '%s\n' home || return 1
        elif [ "$SEL_KIND" = masque ]; then
            sel_write "$SEL_J/B/$_se_path" printf '%s\n' masque || return 1
        else
            sel_copy "$_se_src" "$SEL_J/B/$_se_path" || return 1
        fi
    done
    sel_prepared
)
# A preparation that failed (a full volume) left copies and no manifest: nothing was published, so they only hold the room.
sel_prepare_failed() {
    ! sel_absent "$SEL_J/manifest" || sel_recover >/dev/null 2>&1
    return 1
}
# Both the profile and its registration revert on an interrupted trial.
sel_warp_edit() {
    case "$1" in configs/*.conf) ;; *) return 1 ;; esac
    [ "$#" = 2 ] || { [ "$#" = 4 ] && [ "$3" = .warp-reg ]; } || return 1
    SEL_BINDINGS=.slots
    { sel_prepare_edit warp stage "$@" || sel_prepare_failed; } && sel_worker - && return 0
    if sel_pending; then return 3; fi
    return 1
}
sel_warp_exits() {
    _swe_name=${SEL_FILES%% *}; _swe_name=${_swe_name#configs/}
    ENODIA_WARP_LIFT=1 sh "$ENODIA_DIR/warp.sh" trial-exits "${_swe_name%.conf}" "$1"
}
sel_edit() { { sel_prepare_edit files stage "$@" || sel_prepare_failed; } && sel_worker -; }
# Update a non-participating saved AWG config (e.g. a WARP road exit's Jc lift)
# while an outer selection transaction is running sel_apply under the same lock.
# Never opens a second journal and refuses any member or bound input of $SEL_J.
sel_edit_untracked() (
    [ "${ENODIA_SELECTION_CONTEXT:-0}" = 1 ] && [ "$#" = 2 ] && [ "$2" != - ] &&
        sel_file "$2" && sel_switch_owned && sel_load || return 1
    case "$SEL_PHASE" in intent|reverse) ;; *) return 1 ;; esac
    case "$1" in configs/*.conf) sel_edit_path "$1" ;; *) return 1 ;; esac || return 1
    case " $SEL_FILES $SEL_INPUTS " in *" $1 "*) return 1 ;; esac
    [ ! -L "$ENODIA_STATE/${1%/*}" ] && sel_file "$ENODIA_STATE/$1" || return 1
    sel_write "$ENODIA_STATE/$1" cat "$2" && sel_flush
)
sel_recover_pairs() (
    for _slr_kind in xray hy2; do
        sel_paths "$_slr_kind" || return 1
        _slr_live=${SEL_FILES%% *}; _slr_marker=${SEL_FILES#* }
        for _slr_phase in restore pair; do
            _slr_dir="$ENODIA_STATE/$_slr_marker.$_slr_phase"
            sel_absent "$_slr_dir" && continue
            sel_private "$_slr_dir" || return 1
            set --
            if [ "$_slr_phase" = restore ] || { [ ! -e "$_slr_dir/next-live" ] && [ -f "$_slr_dir/next-selection" ]; }; then
                if sel_file "$_slr_dir/live"; then set -- "$_slr_live" "$_slr_dir/live"
                elif sel_file "$_slr_dir/no-live"; then set -- "$_slr_live" -; fi
            fi
            if [ "$_slr_phase" = restore ]; then
                if sel_file "$_slr_dir/selection"; then set -- "$@" "$_slr_marker" "$_slr_dir/selection"
                elif sel_file "$_slr_dir/no-selection"; then set -- "$@" "$_slr_marker" -; fi
            fi
            { [ "$#" = 0 ] || sel_edit "$@"; } && lbl_pair_discard "$_slr_dir" || return 1
        done
    done
)
sel_awg_prepare() (
    _sap_main="$ENODIA_STATE/awg.conf"; _sap_vendor="$ENODIA_STATE/amnezia_for_awg.conf"
    _sap_empty='^I[1-5][[:space:]]*=[[:space:]]*$'
    [ -s "$_sap_main" ] || return 1
    if [ -s "$_sap_vendor" ] && ! grep -qE "$_sap_empty" "$_sap_main"; then return 0; fi
    umask 077
    _sap_tmp=$(mktemp /tmp/enodia-awg-source.XXXXXX) || return 1
    trap 'rm -f "$_sap_tmp"' EXIT
    sed "/$_sap_empty/d" "$_sap_main" > "$_sap_tmp" && [ -s "$_sap_tmp" ] || return 1
    set -- awg.conf "$_sap_tmp"
    [ -s "$_sap_vendor" ] || set -- "$@" amnezia_for_awg.conf "$_sap_tmp"
    sel_edit "$@"
)
sel_awg_seed() (
    _sas_main="$ENODIA_STATE/awg.conf"
    _sas_default="$ENODIA_STATE/configs/default.conf"
    _sas_active="$ENODIA_STATE/.active"
    umask 077
    _sas_tmp=$(mktemp /tmp/enodia-awg-seed.XXXXXX) || return 1
    trap 'rm -f "$_sas_tmp"' EXIT
    printf 'default\n' > "$_sas_tmp" || return 1
    set --
    if [ -f "$_sas_main" ] && [ ! -f "$_sas_default" ]; then set -- configs/default.conf "$_sas_main"; fi
    if [ ! -s "$_sas_active" ] && { [ "$#" -gt 0 ] || [ -s "$_sas_default" ]; }; then
        set -- "$@" .active "$_sas_tmp"
        _sas_active=$_sas_tmp
    fi
    if [ ! -f "$ENODIA_STATE/.failover-home" ] && [ -s "$_sas_active" ]; then
        set -- "$@" .failover-home "$_sas_active"
    fi
    [ "$#" = 0 ] || sel_edit "$@"
)
sel_import() (
    _sim_root=$1; _sim_check=${2:-}; set --
    [ -d "$_sim_root" ] && [ ! -L "$_sim_root" ] || return 1
    _sim_main="$_sim_root/awg.conf"; _sim_vendor="$_sim_root/amnezia_for_awg.conf"
    if ! sel_absent "$_sim_main" || ! sel_absent "$_sim_vendor" ||
       ! sel_absent "$_sim_root/.active" || ! sel_absent "$_sim_root/awg0.conf"; then
        [ -f "$_sim_main" ] || _sim_main=$_sim_vendor
        [ -f "$_sim_vendor" ] || _sim_vendor=$_sim_main
        [ -s "$_sim_main" ] && [ -s "$_sim_vendor" ] || return 2
        _sim_active="$_sim_root/.active"
        ! sel_absent "$_sim_active" || _sim_active=-
        set -- awg.conf "$_sim_main" amnezia_for_awg.conf "$_sim_vendor" .active "$_sim_active" awg0.conf -
    fi
    for _sim_rel in xray.json .xray-active hysteria.yaml .hy2-active .trusttunnel-active .failover-home; do
        sel_absent "$_sim_root/$_sim_rel" || set -- "$@" "$_sim_rel" "$_sim_root/$_sim_rel"
    done
    for _sim_pool in configs xray-configs hy2-configs trusttunnel-configs; do
        [ ! -L "$_sim_root/$_sim_pool" ] || return 2
        for _sim_file in "$_sim_root/$_sim_pool"/* "$_sim_root/$_sim_pool"/.[!.]* "$_sim_root/$_sim_pool"/..?*; do
            _sim_rel="$_sim_pool/${_sim_file##*/}"
            sel_edit_path "$_sim_rel" && ! sel_absent "$_sim_file" || continue
            set -- "$@" "$_sim_rel" "$_sim_file"
        done
    done
    if [ "$_sim_check" = members ]; then [ "$#" -gt 0 ]; return; fi
    # What already stands needs no journal: a copy of every saved server, twice, is what a small volume has no room for.
    _sim_n=$#
    while [ "$_sim_n" -gt 0 ]; do
        _sim_rel=$1; _sim_file=$2; shift 2; _sim_n=$((_sim_n - 2))
        if [ "$_sim_file" = - ]; then ! sel_absent "$ENODIA_STATE/$_sim_rel" || continue
        elif [ ! -L "$ENODIA_STATE/${_sim_rel%/*}" ] && sel_file "$_sim_file" && sel_file "$ENODIA_STATE/$_sim_rel" &&
            cmp -s "$_sim_file" "$ENODIA_STATE/$_sim_rel"; then continue; fi
        set -- "$@" "$_sim_rel" "$_sim_file"
    done
    [ "$#" = 0 ] || sel_edit "$@"
)
sel_publish() (
    case "$1" in A|B) ;; *) return 1 ;; esac
    sel_private "$SEL_J/$1" && sel_scan && [ -z "$SEL_FOREIGN" ] || return 1
    _sp_rows=$(cat "$SEL_J/rows") || return 1
    if [ "$1" = A ] && [ -n "$SEL_CASE_A" ]; then
        _sp_rows=$(awk 'NR==1 { a=$0; next } NR==2 { print; print a; next } { print }' "$SEL_J/rows") || return 1
    fi
    while IFS=' ' read -r _sp_path _sp_a _sp_b; do
        _sp_from="$SEL_J/$1/$_sp_path"; _sp_to="$ENODIA_STATE/$_sp_path"
        _sp_want=$_sp_b; [ "$1" != A ] || _sp_want=$_sp_a
        _sp_copy=$(sel_value "$SEL_J/$1" "$_sp_path") &&
            [ "$_sp_copy" = "$_sp_want" ] || return 1
        _sp_now=$(sel_value "$ENODIA_STATE" "$_sp_path") || return 1
        [ "$_sp_now" = "$_sp_want" ] && continue
        [ "$_sp_now" = "$_sp_a" ] || [ "$_sp_now" = "$_sp_b" ] || return 1
        if [ "$_sp_path" = .vpn-off ]; then
            # Only flag-clear may turn VPN on. A newer Off wins over rollback.
            [ "$1" = A ] && (set -C; cat "$_sp_from" > "$_sp_to") || return 1
            continue
        fi
        if [ "$_sp_want" = - ]; then
            rm -f "$_sp_to" || { printf 'Не снять %s\n' "$_sp_path" >&2; return 1; }
        else
            [ -d "${_sp_to%/*}" ] || mkdir -p "${_sp_to%/*}" || return 1
            sel_write "$_sp_to" cat "$_sp_from" || return 1
        fi
    done <<EOF
$_sp_rows
EOF
    sel_scan && { [ "$1:$SEL_ALL_BEFORE" = A:1 ] || [ "$1:$SEL_ALL_AFTER" = B:1 ]; } && sel_flush
)
# AWG builds and resolves the cache privately. Extend the planned after
# digest before exposing the generated file, including on a second compile.
sel_cache() (
    sel_switch_owned && sel_load && [ "$SEL_TOKEN:$SEL_KIND:$SEL_PHASE" = "$1:awg:intent" ] &&
        sel_inputs_same && sel_scan && [ "$SEL_ALL_AFTER" = 1 ] || return 1
    _sc_before=$(sel_value "$ENODIA_STATE" awg0.conf) && _sc_after=$(sel_hash "$SEL_J/cache") || return 1
    [ "$_sc_before" = "$_sc_after" ] && return 0
    [ "$_sc_before" = "$(sel_value "$SEL_J/A" awg0.conf)" ] || return 1
    sel_write "$SEL_J/rows" awk -v after="$_sc_after" '$1=="awg0.conf" {$3=after} {print}' "$SEL_J/rows" &&
        sel_flush && [ "$(sel_value "$ENODIA_STATE" awg0.conf)" = "$_sc_before" ] &&
        sel_write "$ENODIA_STATE/awg0.conf" cat "$SEL_J/cache" && sel_flush
)
sel_track() (
    sel_switch_owned && sel_load && [ "$SEL_TOKEN:$SEL_MODE" = "$1:live" ] || return 1
    case "$SEL_PHASE:$2" in intent:0|reverse:0|intent:[2-9]|intent:1[0-3]|reverse:[2-9]|reverse:1[0-3]) ;; *) return 1 ;; esac
    _st_slot=$2; shift 2
    sel_write "$SEL_J/trial-$_st_slot" printf '%s\n' "$SEL_TOKEN $*" && sel_flush
)
sel_receipt() {
    rm -f "$SEL_J/reserve" || return 1
    [ "$SEL_ID" != - ] || return 0
    sel_write "$SEL_J/receipt" printf '%s %s %s%s\n' "$SEL_ID" "$SEL_KIND" "$1" "${2:+ $2}" && sel_flush
}
sel_finish() { sel_receipt "$1" && sel_retire; }
sel_status() (
    sel_private "$SEL_J" && sel_id "$1" || return 1
    if sel_file "$SEL_J/receipt" && IFS=' ' read -r _sel_id _sel_kind _sel_out _sel_detail < "$SEL_J/receipt" && [ "$_sel_id" = "$1" ]; then
        case "$_sel_out" in
            active|staged) _sel_ok=true ;;
            interrupted|restored|restored_off|restored_direct|recovery_required|foreign_change) _sel_ok=false ;;
            *) return 1 ;;
        esac
        _sel_detail=$(printf '%s' "${_sel_detail:-}" | tr -cd 'A-Za-z0-9_., /-' | cut -c1-160)
        if [ -n "$_sel_detail" ]; then
            printf '{"ok":%s,"outcome":"%s","detail":"%s"}\n' "$_sel_ok" "$_sel_out" "$_sel_detail"
        else
            printf '{"ok":%s,"outcome":"%s"}\n' "$_sel_ok" "$_sel_out"
        fi
    elif [ -e "$SEL_J/manifest" ] && ! sel_load; then
        printf '{"ok":false,"outcome":"recovery_required"}\n'
    else return 1
    fi
)

sel_job() (
	sel_private "$SEL_J" || return 1
	if sel_load && sel_id "$SEL_ID" && { [ -z "$1" ] || [ "$SEL_ID" = "$1" ]; } &&
		{ ! sel_file "$SEL_J/receipt" || ! IFS=' ' read -r _pj_id _pj_kind _pj_out < "$SEL_J/receipt" || [ "$_pj_id" != "$SEL_ID" ]; }; then
		_pj_id=$SEL_ID _pj_kind=$SEL_KIND _pj_result=null _pj_stamp=null _pj_phase=running
	elif sel_file "$SEL_J/receipt" && IFS=' ' read -r _pj_id _pj_kind _pj_out < "$SEL_J/receipt" &&
		{ [ -z "$1" ] || [ "$_pj_id" = "$1" ]; }; then
		_pj_result=$(sel_status "$_pj_id") || return 1
		_pj_stamp=$(stat -c %Y "$SEL_J/receipt") || return 1
		_pj_phase=done
	else return 1
	fi
	sel_paths "$_pj_kind" || return 1
	case "$_pj_kind" in awg) _pj_action=set_server ;; *) _pj_action=set_${_pj_kind}_server ;; esac
	printf '{"id":"%s","kind":"%s","phase":"%s","verdict":%s,"finished_at":%s}' \
		"$_pj_id" "$_pj_action" "$_pj_phase" "$_pj_result" "$_pj_stamp"
)

sel_incomplete() {
    sel_receipt recovery_required
    return 1
}
# One deterministic record per transaction. Keep it through retirement and
# reuse it if cleanup or the panel receipt must be retried.
sel_conflict_read() {
    sel_file "$SEL_J/conflict" &&
        IFS=' ' read -r _scr_token _scr_kind _scr_detail < "$SEL_J/conflict" &&
        [ "$_scr_token:$_scr_kind" = "$SEL_TOKEN:foreign_change" ] && [ -n "$_scr_detail" ]
}
sel_conflict() {
    _sc_record_ok=1
    if ! sel_conflict_read; then
        rm -f "$SEL_J/reserve" &&
            sel_write "$SEL_J/conflict" printf '%s foreign_change %.160s\n' "$SEL_TOKEN" "$SEL_FOREIGN" &&
            sel_flush && sel_conflict_read || _sc_record_ok=0
    fi
    { [ "$SEL_PHASE" = publishing ] || sel_trial_release; } && [ "$_sc_record_ok" = 1 ] || { sel_incomplete; return 1; }
    sel_receipt foreign_change "$_scr_detail" && sel_retire
}
sel_rollback() {
    sel_scan || { sel_incomplete; return 1; }
    if [ -n "$SEL_FOREIGN" ]; then sel_conflict; return 1; fi
    if ! { [ "$SEL_PHASE" = publishing ] || sel_phase reverse; } || ! sel_publish A; then
        sel_scan && [ -n "$SEL_FOREIGN" ] && { sel_conflict; return 1; }
        [ "$SEL_MODE" = stage ] || [ "$SEL_PHASE" = publishing ] || sel_direct "$SEL_KIND"
        sel_incomplete; return 1
    fi
    if [ "$SEL_PHASE" = publishing ]; then
        sel_finish interrupted
    elif [ "$SEL_MODE" = stage ]; then
        case "$SEL_KIND:${1:-}" in warp:files|warp:boot) ;; warp:*) sel_warp_exits restore || { sel_incomplete; return 1; } ;; esac
        sel_finish restored
    elif [ "$SEL_KIND" = masque ]; then
        sel_trial_release || { sel_incomplete; return 1; }
        if sel_live_barred; then sel_finish restored_off; else sel_finish restored; fi
    elif sel_live_barred; then
        sel_direct "$SEL_KIND" && sel_finish restored_off || sel_incomplete
    # Inside a walk over the reserves the prior server is the one that died: its files are back, its carrier stays down.
    elif ! reserve_walking && sel_apply "$SEL_KIND" restore && ! sel_live_barred && sel_scan && [ "$SEL_ALL_BEFORE" = 1 ]; then
        sel_finish restored
    elif sel_scan && [ -n "$SEL_FOREIGN" ]; then
        sel_conflict; return 1
    else
        sel_phase release; _sr_phase=$?
        sel_direct "$SEL_KIND"; _sr_direct=$?
        if [ "$_sr_direct:$_sr_phase" = 0:0 ]; then
            if sel_live_barred; then sel_finish restored_off; return; fi
            if sel_finish restored_direct; then SEL_VERIFIED_DIRECT=1; fi
        else sel_incomplete; fi
        return 1
    fi
}
sel_recover() (
    sel_absent "$SEL_J" && return 0
    sel_private "$SEL_J" || return 1
    if sel_absent "$SEL_J/manifest"; then
        case "$(cat "$SEL_J/phase" 2>/dev/null)" in ''|prepared|retired) sel_retire; return ;; esac
        echo 'Server selection recovery incomplete' >&2
        return 1
    fi
    sel_load || { echo 'Server selection recovery incomplete' >&2; return 1; }
    case "$SEL_PHASE" in
        prepared) sel_finish interrupted ; return ;;
        publishing) sel_rollback && [ "${1:-}" != accept ]; return ;;
        retired) sel_retire; return ;;
    esac
    sel_scan || { sel_incomplete; return 1; }
    if [ "$SEL_PHASE:$SEL_ALL_AFTER" = accepted:1 ] && ! sel_conflict_read; then
        if [ "$SEL_MODE" = stage ]; then sel_finish staged; else sel_finish active; fi
        return
    fi
    # Heal needs the pre-trial files before deciding what to raise.
    case "$SEL_KIND:${1:-}: $SEL_FILES " in
        masque:*|awg:files:*" .warp-reg "*|awg:boot:*" .warp-reg "*)
            if [ -n "$SEL_FOREIGN" ] || sel_conflict_read; then sel_conflict || return 1
            else
                sel_trial_release && sel_phase reverse && sel_publish A && sel_finish interrupted ||
                    { sel_incomplete; return 1; }
            fi
            [ "${1:-}" != accept ]
            return ;;
    esac
    # A saved profile and its registration or road roll back together until acceptance.
    if [ -z "$SEL_FOREIGN" ]; then
        # So do a staged server and the home it becomes.
        case "$SEL_KIND: $SEL_FILES $SEL_MODE " in
            warp:*|files:*" .warp-reg "*|files:*" .cfg-via "*|awg:*" .warp-reg "*|awg:*" .failover-home "*" stage ")
                sel_rollback "${1:-}" && [ "${1:-}" != accept ]
                return ;;
        esac
    fi
    case "${1:-}:$SEL_MODE" in files:live|boot:live) printf '%s\n' "${SEL_TT_MAIN:-1}:${SEL_TT_LIST:-}" ;; esac
    [ "${1:-}:$SEL_MODE" != files:live ] || return 0
    if [ -n "$SEL_FOREIGN" ] || sel_conflict_read; then sel_conflict || return 1
    else
        sel_trial_release || { sel_incomplete; return 1; }
        sel_finish interrupted || return 1
    fi
    [ "${1:-}" != accept ]
)
sel_worker() (
    sel_load && [ "$SEL_PHASE" = prepared ] || return 1
    [ -z "${1:-}" ] || [ "$1" = "$SEL_ID" ] || return 1
    if [ "$SEL_MODE" = live ] && [ -z "${SEL_MASQUE_OFF_ID:-}" ] && sel_live_barred; then
        sel_finish restored_off
        [ -z "$SEL_TT_MAIN" ] || return 4
        return 1
    fi
    sel_start_ok || { sel_finish interrupted; return 1; }
    # A WARP edit must finish publishing its files before it can touch a carrier.
    case "$SEL_KIND:$SEL_MODE: $SEL_FILES " in
        warp:stage:*|awg:live:*" .warp-reg "*) sel_enter publishing || return 1 ;;
        *) sel_phase intent || return 1 ;;
    esac
    # A CLI switch can leave a different carrier. Its relinquish must
    # succeed under durable intent before any B member becomes visible.
    case "$SEL_AWG" in switch|rollback)
        if ! sel_leave_prior; then
            sel_scan && [ "$SEL_ALL_BEFORE" = 1 ] && sel_finish restored
            return 1
        fi ;;
    esac
    _sel_published=0; _sel_applied=1
    if { [ -z "${SEL_MASQUE_OFF_ID:-}" ] ||
         sh "$ENODIA_DIR/vpn-toggle.sh" flag-clear "$SEL_MASQUE_OFF_ID"; } && sel_publish B; then
        _sel_published=1
        if [ "$SEL_PHASE" = publishing ]; then
            if [ "$SEL_KIND" = warp ]; then
                if sel_enter intent; then _sel_trial=$(sel_warp_exits trial); _sel_applied=$?; fi
            elif ! sel_live_barred && sel_verify_candidate && sel_enter intent; then
                _sel_applied=0; sel_apply "$SEL_KIND" trial || _sel_applied=$?
            fi
        elif [ "$SEL_MODE" = stage ]; then
            _sel_applied=0
        elif ! sel_live_barred && sel_verify_candidate; then
            _sel_applied=0; sel_apply "$SEL_KIND" trial || _sel_applied=$?
        fi
        if [ "$_sel_applied" = 0 ] && sel_accept; then
            sel_recover accept || return 1
            [ "$SEL_KIND" != warp ] || printf '%s' "$_sel_trial"
            return 0
        fi
    elif [ -n "$SEL_AWG" ]; then
        printf 'AmneziaWG: не удалось разложить конфиг.\n' >&2
    fi
    [ "$(cat "$SEL_J/phase")" != accepted ] || return 1
    SEL_VERIFIED_DIRECT=0
    sel_rollback; _sel_rolled_back=$?
    if [ "$SEL_KIND:$_sel_rolled_back" = warp:0 ] && [ "$_sel_applied" != 0 ]; then printf '%s' "$_sel_trial"; fi
    case "$SEL_KIND:$SEL_VERIFIED_DIRECT: $SEL_FILES " in awg:1:*" .warp-reg "*) return 5 ;; esac
    if [ -n "$SEL_TT_MAIN" ]; then
        [ "$_sel_rolled_back" = 0 ] || return 3
        sel_live_barred && return 4
    elif [ -n "$SEL_AWG" ]; then
        if sel_live_barred; then return 1; fi
        if [ "$SEL_VERIFIED_DIRECT" = 1 ]; then
            printf 'Прежнее подключение не восстановилось. Интернет работает напрямую.\n' >&2
            # Internal CLI outcomes carry the reason for the verified direct-mode notice.
            [ "$_sel_published" = 1 ] || return 6
            return 5
        fi
        if [ "$_sel_rolled_back" = 0 ]; then
            # Only a verified silent home gets a key refresh. Even a refusal
            # here already cost a teardown, so it takes the normal retry interval.
            [ "${SEL_HOME_PROBE:-0}:$_sel_applied" != 1:8 ] || return 8
            if [ "$_sel_published" = 1 ]; then printf 'Не удалось подтвердить новое подключение.\n' >&2; fi
            printf 'Прежнее подключение восстановлено.\n' >&2
            return 4
        elif sel_pending; then
            printf 'Восстановление конфигурации не завершено.\n' >&2
        fi
    fi
    return 1
)
sel_accept() {
    sh "$ENODIA_DIR/vpn-toggle.sh" select-accept "$SEL_ID"
}
sel_replace() { # kind, selected name, prepared source (the writer holds the switch lock)
    { sel_prepare - "$1" stage "$2" "$3" || sel_prepare_failed; } && sel_worker - && return 0
    sel_absent "$SEL_J/manifest" && return 1
    return 2
}
sel_switch_owned() {
    [ -n "${ENODIA_SWITCH_HOLDER:-}" ] &&
        [ "$(cat "$SWITCH_LOCK" 2>/dev/null)" = "$ENODIA_SWITCH_HOLDER" ]
}
sel_prepare_trial() { # a reserve remains provisional until its owner verifies egress and DNS
    sel_switch_owned || return 1
    SEL_BINDINGS=.transport
    sel_prepare - "$1" live "$2" "$3" || { sel_recover >&2; return 1; }
    sel_load || return 1
    sel_start_ok || { sel_finish interrupted; return 1; }
    sel_phase intent || return 1
    if ! sel_publish B; then
        sel_rollback >&2
        if sel_pending; then return 2; fi
        return 1
    fi
    printf '%s\n' "$SEL_TOKEN"
}
