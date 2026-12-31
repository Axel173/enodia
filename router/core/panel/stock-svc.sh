#!/bin/sh
# Owns stock service intent, native flags, and start/stop transitions.
ENODIA_DIR=${ENODIA_DIR:-/data/usr/app/enodia}
ENODIA_STATE=${ENODIA_STATE:-/data/usr/app/enodia-state}
SS_STATE="$ENODIA_STATE/.stock-svc"
SS_LOCK=/tmp/enodia-stock-svc.lock
SS_KEY=xiaoqiang.common.skip_apimiwifi_dns
SS_CONFIG=/etc/config/xiaoqiang
SS_INIT_LIMIT=12
SS_INIT=/etc/init.d
SS_TAB='|'
SS_JOB_ID=
SS_JOB_VERB=
SS_JOB_PROGRESS=
set -f
SS_NL='
'

if [ -f "$ENODIA_DIR/stock-svc-lib.sh" ]; then . "$ENODIA_DIR/stock-svc-lib.sh"; fi
if [ -f "$ENODIA_DIR/label-lib.sh" ]; then . "$ENODIA_DIR/label-lib.sh"; fi
if [ -f "$ENODIA_DIR/daemon-lib.sh" ]; then . "$ENODIA_DIR/daemon-lib.sh"; fi
if [ -f "$ENODIA_DIR/json-lib.sh" ]; then . "$ENODIA_DIR/json-lib.sh"; fi
if [ -f "$ENODIA_DIR/panel-job-lib.sh" ]; then . "$ENODIA_DIR/panel-job-lib.sh"; fi
command -v pj_latest >/dev/null 2>&1 || pj_latest() { return 1; }
command -v pj_set_latest >/dev/null 2>&1 || pj_set_latest() { return 0; }
if [ -f "$ENODIA_DIR/clock-lib.sh" ]; then . "$ENODIA_DIR/clock-lib.sh"; fi
command -v uptime_s >/dev/null 2>&1 || uptime_s() { _cl_u=; { read -r _cl_u _cl_r < /proc/uptime || :; } 2>/dev/null; _cl_u=${_cl_u%%.*}; case "$_cl_u" in ''|*[!0-9]*) _cl_u=999999999 ;; esac; echo "$_cl_u"; }

ss_records() {
    [ ! -f "$SS_STATE" ] || cat "$SS_STATE"
}
ss_catalog_row() {
    ss_row=$(stock_catalog | awk -F'|' -v id="$1" '$1==id && $2!="never" {print}')
    [ -n "$ss_row" ] || return 1
    IFS="$SS_TAB" read -r ss_id ss_class ss_init ss_paths ss_fallback ss_gate ss_impact ss_required <<EOF
$ss_row
EOF
}
ss_record() {
    ss_row=$(ss_records | awk -F'|' -v id="$1" '$1==id { print; exit }')
    ss_method= ss_prior= ss_saved=null ss_stamp=0 ss_phase= ss_live=0 ss_error= ss_source=
    [ -n "$ss_row" ] || return 0
    IFS="$SS_TAB" read -r ss_unused ss_method ss_prior ss_saved ss_stamp ss_phase ss_live ss_error ss_source <<EOF
$ss_row
EOF
    case "$ss_method:$ss_prior:$ss_phase:$ss_live" in
        runtime:-:waiting:0|runtime:-:stopping:[01]|runtime:-:stopped:[01]|runtime:-:returning:[01]|native:*:stopping:[01]|native:*:stopped:[01]|native:*:returning:[01]) ;;
        *) return 1 ;;
    esac
    case "$ss_prior" in -|absent|value:*) ;; *) return 1 ;; esac
    case "${ss_prior#value:}" in *[!A-Za-z0-9+/=:-]*) return 1 ;; esac
    # Older rows stored RSS in this field. Keep their stop intent and discard the sample.
    case "$ss_source:${ss_saved#-}" in
        memavailable:|memavailable:*[!0-9]*|memavailable:0?*) ss_source=; ss_saved=null ;;
        memavailable:*) ;;
        *) ss_source=; ss_saved=null ;;
    esac
    case "$ss_stamp" in ''|*[!0-9]*) return 1 ;; esac
    case "$ss_error" in ''|init-timeout) ;; *) return 1 ;; esac
    [ "$ss_method" != native ] || [ "$1" = cloud ]
}
ss_render_state() {
    [ -z "$2" ] || printf '%s\n' "$2" || return 1
    [ ! -f "$SS_STATE" ] || awk -F'|' -v id="$1" '$1!=id && NF {print}' "$SS_STATE"
}
ss_write() (
    umask 077
    mkdir -p "$ENODIA_STATE" || return 1
    lbl_commit_out "$SS_STATE" ss_render_state "$ss_id" "${1:-}"
)
ss_save() {
    ss_sample=${ss_saved#null}
    ss_extra=${ss_error:+|$ss_error}
    [ -z "$ss_source" ] || ss_extra="|$ss_error|$ss_source"
    ss_write "$ss_id|$ss_method|$ss_prior|${ss_sample:--1}|$ss_stamp|$ss_phase|$ss_live$ss_extra"
}
# Intent phases can survive a failed operation. Only the live panel job owns this receipt.
ss_job_phase() {
    [ -z "$SS_JOB_PROGRESS" ] || pj_write "$SS_JOB_PROGRESS" printf '%s %s\n' "$ss_id" "$ss_phase"
}
ss_native() {
    [ "$ss_gate" = messaging ] || return 1
    sed -n '/^start_service[[:space:]]*()/,/^}/p' "$SS_INIT/$ss_init" |
        grep -Eq '^[[:space:]]*\[[[:space:]]*"\$\(uci[[:space:]]+-q[[:space:]]+get[[:space:]]+xiaoqiang\.common\.skip_apimiwifi_dns\)"[[:space:]]*=[[:space:]]*"1"[[:space:]]*\][[:space:]]*&&[[:space:]]*return([[:space:]]*(;|#|$))'
}
ss_flag() {
    ss_flag_changes=$(uci -q changes xiaoqiang) || return 1
    # A pending edit of this gate or its section belongs to the person editing it.
    if printf '%s\n' "$ss_flag_changes" | grep -Eq '^-?xiaoqiang(\.common(\.skip_apimiwifi_dns)?|)(=|\+=|-=|$)'; then return 1; fi
    ss_read_flag "$SS_KEY"
}
ss_read_flag() {
    ss_read_key=$1; shift
    ss_cfg=$(uci -q "$@" show "${ss_read_key%.*}") || return 1
    ss_flag_value=absent
    if printf '%s\n' "$ss_cfg" | awk -F= -v key="$ss_read_key" '$1==key {found=1} END{exit !found}'; then
        ss_raw=$(uci -q "$@" get "$ss_read_key" && printf '.') || return 1
        ss_raw=${ss_raw%"${SS_NL}."}
        ss_flag_value="value:$(printf '%s' "$ss_raw" | base64 | tr -d '\n')"
    fi
}
ss_flag_body() {
    case "$ss_export" in "package $ss_alias""$SS_NL"*) ;; *) return 1 ;; esac
    printf '%s\n' "${ss_export#*"$SS_NL"}"
}
ss_set_flag() (
    ss_flag || return 1
    ss_config=$(readlink -f "$SS_CONFIG") && [ -f "$ss_config" ] || return 1
    umask 077
    ss_stage=$(mktemp -d "${SS_LOCK}.uci.XXXXXX") || return 1
    ss_publish=
    trap 'rm -rf "$ss_stage"; [ -z "$ss_publish" ] || rm -f "$ss_publish"' EXIT
    trap 'exit 1' INT TERM HUP PIPE
    # -P still reads the public delta path. Use a private package name, too.
    # The stopping/returning record precedes this atomic replacement, so retries
    # can accept either the old committed value or our completed change.
    ss_alias=enodia_stock_svc_${ss_stage##*.}
    ss_private_key="$ss_alias.${SS_KEY#*.}"
    cp -p "$ss_config" "$ss_stage/original" && cp "$ss_stage/original" "$ss_stage/$ss_alias" || return 1
    ss_read_flag "$ss_private_key" -c "$ss_stage" -P "$ss_stage/delta" || return 1
    [ "$ss_flag_value" != "$1" ] || return 0
    [ "$ss_flag_value" = "$2" ] || return 1
    case "$1" in
        absent) uci -q -c "$ss_stage" -P "$ss_stage/delta" delete "$ss_private_key" || return 1 ;;
        value:*)
            ss_decode=$(printf '%s' "${1#value:}" | base64 -d && printf '.') || return 1
            uci -q -c "$ss_stage" -P "$ss_stage/delta" set "$ss_private_key=${ss_decode%.}" || return 1 ;;
        *) return 1 ;;
    esac
    ss_read_flag "$ss_private_key" -c "$ss_stage" -P "$ss_stage/delta" && [ "$ss_flag_value" = "$1" ] || return 1
    ss_export=$(uci -q -N -c "$ss_stage" -P "$ss_stage/delta" export "$ss_alias") || return 1
    ss_flag && [ "$ss_flag_value" = "$2" ] || return 1
    ss_publish="$ss_config.enodia-stock-svc.new"
    [ ! -e "$ss_publish" ] && [ ! -L "$ss_publish" ] || { [ -f "$ss_publish" ] && [ ! -L "$ss_publish" ] || return 1; }
    exec 7<"$ss_config" || return 1
    flock -n 7 && cmp -s "$ss_config" "$ss_stage/original" && cp -p "$ss_stage/original" "$ss_publish" &&
        lbl_commit_out_as "$ss_publish" "$ss_config" ss_flag_body || return 1
    exec 7<&-
    ss_flag && [ "$ss_flag_value" = "$1" ]
)

# Any configured station can become the uplink, even when presently unassociated.
# CAP can use a wireless backhaul, so turning off the supplicant is barred there.
ss_protection() {
    ss_block=
    case "$1" in wifi|mesh|roam|discovery) ;; *) return 0 ;; esac
    ss_mode=$(uci -q get xiaoqiang.common.NETMODE) || ss_mode=
    case "$ss_mode" in
        whc_re|wifiapmode) ss_block=mesh-uplink; return 0 ;;
    esac
    case "$1" in
        wifi)
            case "$ss_mode" in whc_cap|lanapmode) ss_block=mesh-uplink; return 0 ;; esac
            ss_wireless=$(uci -q show wireless) || { ss_block=wifi-unknown; return 0; }
            if printf '%s\n' "$ss_wireless" | awk -F= '
                /\.mode=\047sta\047$/ { k=$1; sub(/\.mode$/,"",k); sta[k]=1 }
                /\.disabled=\0471\047$/ { k=$1; sub(/\.disabled$/,"",k); disabled[k]=1 }
                END { for (k in sta) if (!disabled[k]) exit 0; exit 1 }'; then
                ss_block=wifi-uplink
            fi ;;
        *)
            case "$ss_mode" in whc_cap|lanapmode)
                ss_topo=$(ubus call trafficd hw 2>/dev/null) || { ss_block=mesh-unknown; return 0; }
                if ! printf '%s' "$ss_topo" | jsonfilter -e '@' >/dev/null 2>&1; then ss_block=mesh-unknown; return 0; fi
                ss_block=$(printf '%s\n' "$ss_topo" | awk '
                    function value(line) { sub(/^[^:]*:[ \t]*/,"",line); sub(/[ ,\t]+$/,"",line); return line }
                    /^[ \t]*"is_ap"[ \t]*:/ { ap=value($0) }
                    /^[ \t]*"assoc"[ \t]*:/ { assoc=value($0) }
                    /^[ \t]*"ageing_timer"[ \t]*:/ { age=value($0) }
                    /^[ \t]+\},?[ \t]*$/ {
                        if (ap=="8" && assoc=="1") {
                            if (age !~ /^[0-9]+$/) invalid=1
                            else if (age+0<=60) found=1
                        }
                        ap=assoc=age=""
                    }
                    END { if (found) print "mesh-active"; else if (invalid) print "mesh-unknown" }') || ss_block=mesh-unknown ;;
            esac ;;
    esac
}
ss_scan_row() {
    ss_scan_line=$(printf '%s\n' "$ss_scan_data" | awk -F'|' -v id="$1" '$1=="S" && $2==id {print; exit}')
    [ -n "$ss_scan_line" ] || return 1
    IFS="$SS_TAB" read -r ss_unused ss_scan_id ss_scan_class ss_scan_init ss_scan_impact ss_present ss_reg ss_rss ss_count ss_start ss_ready <<EOF
$ss_scan_line
EOF
}
ss_avail_kib() {
    printf '%s\n' "$ss_scan_data" | awk -F'|' 'NR==1 && $1=="M" && $4=="memavailable" {print $3; exit}'
}
ss_probe() {
    ss_scan_data=$(stock_scan "$ss_id") && ss_scan_row "$ss_id"
}
ss_return_ready() {
    [ "$ss_ready" = 1 ] && return 0
    case "$ss_required" in *+*) return 1 ;; esac
    [ "$ss_live:$ss_count:$ss_reg" = 0:0:1 ]
}
ss_init_call() {
    [ -x "$SS_INIT/$ss_init" ] || return 1
    sh /etc/rc.common "$SS_INIT/$ss_init" "$1" >&2 &
    ss_hook=$!; ss_hook_ref=$(proc_start_id "$ss_hook"); ss_hook_wait=0
    while proc_ref_alive "$ss_hook" "$ss_hook_ref"; do
        if [ "$ss_hook_wait" -ge "$SS_INIT_LIMIT" ]; then
            proc_ref_tree_kill "$ss_hook" "$ss_hook_ref"
            ss_error=init-timeout
            ss_save || printf '%s\n' state-write-failed
            printf '%s\n' "$ss_error"
            return 1
        fi
        sleep 1
        ss_hook_wait=$((ss_hook_wait + 1))
    done
    wait "$ss_hook"
}
ss_term() {
    while IFS="$SS_TAB" read -r ss_pt ss_pid ss_ref ss_exe; do
        [ "$ss_pt" = P ] || continue
        [ "$(readlink "/proc/$ss_pid/exe" 2>/dev/null)" = "$ss_exe" ] &&
            proc_ref_alive "$ss_pid" "$ss_ref" && kill -TERM "$ss_pid" 2>/dev/null
    done <<EOF
$ss_scan_data
EOF
    return 0
}
ss_stop_live() {
    if [ "$ss_reg" = 1 ]; then
        ss_init_call stop || return 1
    fi
    ss_wait=0
    while :; do
        ss_probe || return 1
        [ "$ss_reg" = 0 ] && [ "$ss_count" = 0 ] && return 0
        case "$ss_fallback:$ss_reg" in term:0|boot:0) ss_term ;; esac
        [ "$ss_wait" -lt 8 ] || return 1
        sleep 1
        ss_wait=$((ss_wait + 1))
    done
}
ss_stop() {
    ss_catalog_row "$1" && ss_probe && ss_record "$1" || return 1
    [ "$ss_present" = 1 ] || return 2
    ss_protection "$ss_id"
    [ -z "$ss_block" ] || { printf '%s\n' "$ss_block"; return 3; }
    [ "$ss_phase" != returning ] || return 1
    if [ -z "$ss_method" ]; then
        [ "$ss_reg" = 1 ] || [ "$ss_count" -gt 0 ] || [ "${2:-}" = import ] || return 2
        ss_method=runtime; ss_prior=-
        if ss_native; then
            ss_flag || return 1
            ss_method=native; ss_prior=$ss_flag_value
        fi
        if [ "$ss_method:$ss_count:$ss_reg" = runtime:0:0 ]; then
            ss_phase=waiting
            ss_save
            return $?
        fi
    fi
    ss_was_live=0; [ "$ss_count" = 0 ] || ss_was_live=1
    ss_avail_before=$(ss_avail_kib)
    [ "$ss_count" = 0 ] || ss_live=1
    if [ "$ss_method" = native ] && ! ss_native; then
        ss_set_flag "$ss_prior" value:MQ== || return 1
        ss_method=runtime; ss_prior=-
    fi
    case "$ss_phase:$ss_count:$ss_reg" in waiting:0:0|stopped:0:0) return 2 ;; esac
    ss_phase=stopping; ss_error=
    ss_job_phase
    ss_save || return 1
    [ "$ss_method" != native ] || ss_set_flag value:MQ== "$ss_prior" || return 1
    ss_stop_live || return 1
    # Record the measured MemAvailable gain rather than VmRSS (which double-counts shared pages).
    if [ "$ss_was_live" = 1 ]; then
        ss_avail_after=$(ss_avail_kib)
        if [ -n "$ss_avail_before" ] && [ -n "$ss_avail_after" ]; then
            ss_saved=$((ss_avail_after - ss_avail_before))
            ss_source=memavailable
        else
            ss_saved=null; ss_source=
        fi
    fi
    ss_phase=stopped; ss_stamp=$(date +%s)
    ss_save
}
ss_return() {
    ss_catalog_row "$1" && ss_record "$1" || return 1
    [ -n "$ss_method" ] || return 2
    if [ "$ss_phase" = waiting ]; then ss_write; return $?; fi
    ss_phase=returning; ss_error=
    ss_job_phase
    ss_save || return 1
    [ "$ss_method" != native ] || ss_set_flag "$ss_prior" value:MQ== || return 1
    ss_probe || return 1
    if [ "$ss_present" = 0 ]; then
        ss_write
        return $?
    fi
    if ! ss_return_ready; then
        ss_start_action=start
        if [ "$ss_fallback" = boot ]; then
            # The stock boot hook signals the PID in this file before starting.
            # After a long stop the original PID may belong to another daemon.
            ss_boot_pid=$(cat /var/run/wpa_supplicant-global.pid 2>/dev/null)
            case "$ss_boot_pid" in '') ;; *[!0-9]*) return 1 ;;
                *) [ ! -d "/proc/$ss_boot_pid" ] || { printf '%s\n' return-unconfirmed; return 1; } ;;
            esac
            ss_start_action=boot
        fi
        ss_init_call "$ss_start_action" || return 1
        ss_wait=0
        while :; do
            ss_probe || return 1
            ss_return_ready && break
            [ "$ss_wait" -lt 8 ] || { printf '%s\n' return-unconfirmed; return 1; }
            sleep 1
            ss_wait=$((ss_wait + 1))
        done
    fi
    ss_write
}

ss_scheduled() {
    while IFS="$SS_TAB" read -r ss_candidate ss_mode ss_ignore; do
        ss_catalog_row "$ss_candidate" && ss_record "$ss_candidate" || continue
        [ "$ss_phase" != returning ] || continue
        [ "$ss_phase" = stopping ] || [ "$ss_method" = runtime ] || ! ss_native || continue
        return 0
    done <<EOF
$(ss_records)
EOF
    return 1
}
ss_task() {
    if [ -f "$ENODIA_DIR/tasks.sh" ]; then sh "$ENODIA_DIR/tasks.sh" "$@"
    else [ "$1" = reconcile-stock ]; fi
}
ss_list() {
    ss_job_json=$(ss_job_active_json) || ss_job_json=
    ss_scan_data=$(stock_scan) || return 1
    IFS="$SS_TAB" read -r ss_unused ss_total ss_available ss_available_source <<EOF
$(printf '%s\n' "$ss_scan_data" | sed -n '1p')
EOF
    ss_now=$(date +%s)
    ss_uptime=$(uptime_s)
    printf '{"ok":true,"total_kib":%s,"available_kib":%s,"available_source":"%s","now":%s,"services":[' \
        "$ss_total" "$ss_available" "$ss_available_source" "$ss_now"
    ss_sep=; ss_safe=0; ss_off=0; ss_free=0; ss_measured=0; ss_saving=0; ss_has_native=0
    for ss_c in $(printf '%s\n' "$ss_scan_data" | awk -F'|' '$1=="S" {print $2}'); do
        ss_catalog_row "$ss_c" && ss_scan_row "$ss_c" && ss_record "$ss_c" || continue
        ss_protection "$ss_c"
        ss_native_supported=0; ss_native && ss_native_supported=1
        ss_has_native=$((ss_has_native + ss_native_supported))
        ss_native_active=0
        if [ "$ss_method:$ss_native_supported" = native:1 ] && ss_flag && [ "$ss_flag_value" = value:MQ== ]; then
            ss_native_active=1
        fi
        ss_age=0
        [ "$ss_start" = 0 ] || [ "$ss_uptime" = 999999999 ] || ss_age=$((ss_uptime - ss_start / 100))
        [ "$ss_age" -ge 0 ] || ss_age=0
        ss_process=${ss_paths%% *}; ss_process=${ss_process##*/}
        [ "$ss_id" != web ] || ss_process='nginx + API'
        if [ "$ss_class" = safe ] && [ "$ss_present" = 1 ]; then
            ss_safe=$((ss_safe + 1))
            [ -n "$ss_block" ] || ss_saving=$((ss_saving + ss_rss))
            if [ "$ss_phase" = stopped ] && [ "$ss_count" = 0 ] && [ "$ss_reg" = 0 ]; then
                ss_off=$((ss_off + 1))
                if [ "$ss_source" = memavailable ]; then
                    ss_measured=$((ss_measured + 1)); ss_free=$((ss_free + ss_saved))
                fi
            fi
        fi
        printf '%s{"id":"%s","class":"%s","process":"%s","impact":"%s","present":%s,"registered":%s,"rss_kib":%s,"count":%s,"last_kib":%s,"last_source":"%s","stopped_at":%s,"age":%s,"method":"%s","phase":"%s","native":%s,"blocked":"%s","error":"%s"}' \
            "$ss_sep" "$ss_id" "$ss_class" "$ss_process" "$ss_impact" "$ss_present" "$ss_reg" "$ss_rss" "$ss_count" \
            "$ss_saved" "$ss_source" "$ss_stamp" "$ss_age" "$ss_method" "$ss_phase" "$ss_native_active" "$ss_block" "$ss_error"
        ss_sep=,
    done
    printf '],"other":['; ss_sep=
    while IFS="$SS_TAB" read -r ss_type ss_name ss_kib; do
        [ "$ss_type" = O ] || continue
        printf '%s{"name":"%s","rss_kib":%s}' "$ss_sep" "$ss_name" "$ss_kib"; ss_sep=,
    done <<EOF
$(printf '%s\n' "$ss_scan_data" | sort)
EOF
    [ "$ss_measured" != 0 ] || ss_free=null
    printf '],"safe":%s,"stopped":%s,"measured":%s,"freed_kib":%s,"saving_kib":%s,"native":%s,"task":' \
        "$ss_safe" "$ss_off" "$ss_measured" "$ss_free" "$ss_saving" "$ss_has_native"
    ss_json=$(ss_task get-json stock-svc)
    case "$ss_json" in '{"ok":true,'*) printf '%s' "$ss_json" ;; *) printf 'null' ;; esac
    ss_job_after=$(ss_job_active_json) && ss_job_json=$ss_job_after
    [ -z "$ss_job_json" ] || printf ',"job":%s' "$ss_job_json"
    printf '}\n'
}

ss_lock() {
    read -r ss_pid ss_unused < /proc/self/stat || return 1
    ss_ref=$(proc_start_id "$ss_pid") || return 1
    ss_token=$ss_pid.$ss_ref
    ss_retries=8
    until daemon_admit_try "$SS_LOCK" '' "$ss_token" nosleep proc-ref; do
        [ "$ss_retries" -gt 0 ] || return 1
        sleep 1
        ss_retries=$((ss_retries - 1))
    done
    trap 'daemon_admit_drop "$SS_LOCK" "$ss_token" >/dev/null 2>&1' EXIT
    trap 'exit 1' INT TERM HUP PIPE
}
ss_mutate() {
    ss_lock || { printf '%s\n' busy; return 1; }
    if [ -f "$ENODIA_STATE/.vpn-deactivated" ]; then
        case "$1" in stop|stop-safe|apply|replay|import) printf '%s\n' inactive; return 1 ;; esac
    fi
    if [ -n "$SS_JOB_ID" ]; then
        pj_write "$PJ_JOB/verb" printf '%s\n' "$SS_JOB_VERB"
        pj_set_latest stock-svc "$SS_JOB_ID"
    fi
    ss_failed=0; ss_changed=0; ss_skipped=0
    case "$1" in
        stop|return) ss_ids=$2 ;;
        stop-safe) ss_ids=$(stock_catalog | awk -F'|' '$2=="safe" {print $1}') ;;
        return-all|apply|replay|resume) ss_ids=$(ss_records | awk -F'|' 'NF {print $1}') ;;
        import) ss_ids=$(awk -F'|' 'NF && !seen[$1]++ {
            if (NF>=7 && NF<=9 && $1~/^[a-z]+$/ && $6~/^(waiting|stopped|stopping)$/) print $1
            else if ($6!="returning") print "-invalid-"
        }' "$2") || return 1 ;;
        *) return 1 ;;
    esac
    for ss_target in $ss_ids; do
        case "$1" in
            return|return-all) ss_return "$ss_target"; ss_rc=$? ;;
            apply|replay|resume)
                ss_record "$ss_target" || { ss_failed=$((ss_failed + 1)); continue; }
                case "$ss_phase:$1" in returning:apply) continue ;; returning:*) ss_return "$ss_target"; ss_rc=$? ;;
                    *:resume) continue ;;
                    *) ss_stop "$ss_target"; ss_rc=$? ;; esac ;;
            import) ss_stop "$ss_target" import; ss_rc=$? ;;
            *) ss_stop "$ss_target"; ss_rc=$? ;;
        esac
        [ -z "$SS_JOB_PROGRESS" ] || rm -f "$SS_JOB_PROGRESS"
        case "$ss_rc" in
            0) ss_changed=$((ss_changed + 1)) ;;
            2) ss_skipped=$((ss_skipped + 1)) ;;
            3) ss_skipped=$((ss_skipped + 1)); [ "$1" != stop ] || ss_failed=$((ss_failed + 1)) ;;
            *) ss_failed=$((ss_failed + 1)); printf '%s %s\n' "$ss_target" operation-failed ;;
        esac
    done
    ss_task reconcile-stock >&2 || ss_failed=$((ss_failed + 1))
    printf 'stock-svc %s %s %s\n' "$ss_changed" "$ss_skipped" "$ss_failed"
    [ "$ss_failed" = 0 ]
}

ss_job_running() {
    ! pj_regular "$PJ_JOB/result" || return 1
    ss_worker=$(pj_read "$PJ_JOB/pid")
    case "$ss_worker" in ''|*[!0-9]*) return 1 ;; esac
    pid_runs "$ss_worker" 'stock-svc\.sh job ' && pj_fresh "$PJ_JOB/pid"
}
ss_job_read_progress() {
    ss_job_id=; ss_job_phase=
    ss_progress=$(pj_read "$PJ_JOB/progress") || return 1
    read -r ss_job_id ss_job_phase <<EOF
$ss_progress
EOF
    case "$ss_job_id" in ''|*[!a-z]*) return 1 ;; esac
    case "$ss_job_phase" in stopping|returning) return 0 ;; esac
    return 1
}
ss_job_active_json() {
    pj_latest stock-svc && ss_job_running || return 1
    ss_job_verb=$(pj_read "$PJ_JOB/verb")
    case "$ss_job_verb" in stop|return|stop-safe|return-all) ;; *) ss_job_verb= ;; esac
    ss_job_read_progress; _sjp=$?
    ! pj_regular "$PJ_JOB/result" || return 1
    printf '{"id":"%s"' "$PJ_ID"
    [ -z "$ss_job_verb" ] || printf ',"verb":"%s"' "$ss_job_verb"
    if [ "$_sjp" = 0 ]; then
        printf ',"progress":{"id":"%s","phase":"%s"}' "$ss_job_id" "$ss_job_phase"
    fi
    printf '}'
}
ss_job() {
    pj_path stock-svc "$1" || return 1
    case "$2" in stop|return|stop-safe|return-all) ;; *) return 1 ;; esac
    SS_JOB_ID=$1
    SS_JOB_VERB=$2
    SS_JOB_PROGRESS="$PJ_JOB/progress"
    ss_log=$(ss_mutate "$2" "$3" 2>/dev/null); ss_code=$?
    ss_result=$(printf '%s' "$ss_log" | jtxt 512)
    pj_write "$PJ_JOB/result" printf '{"ok":%s,"done":true,"detail":"%s"}\n' \
        "$([ "$ss_code" = 0 ] && echo true || echo false)" "$ss_result"
}
ss_job_status() {
    if pj_path stock-svc "$1"; then
        pj_result && return 0
        if ss_job_running; then
            ss_job_read_progress; _sjp=$?
            pj_result && return 0
            if [ "$_sjp" = 0 ]; then
                printf '{"ok":true,"done":false,"progress":{"id":"%s","phase":"%s"}}\n' "$ss_job_id" "$ss_job_phase"
            else
                printf '{"ok":true,"done":false}\n'
            fi
            return 0
        fi
        pj_result && return 0
    fi
    printf '{"ok":false,"done":true,"detail":"job-unavailable"}\n'
}

case "${1:-}" in
    list) ss_list ;;
    scheduled) ss_scheduled ;;
    apply|replay|resume|stop-safe|return-all) ss_mutate "$1" ;;
    stop|return) ss_catalog_row "${2:-}" && ss_mutate "$1" "$2" ;;
    import) [ -f "${2:-}" ] && ss_mutate import "$2" ;;
    job) ss_job "$2" "$3" "${4:-}" ;;
    job-status) ss_job_status "$2" ;;
    *) exit 1 ;;
esac
