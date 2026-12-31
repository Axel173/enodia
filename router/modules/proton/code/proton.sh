#!/bin/sh
# Guided WireGuard import. Only this owner reads and replaces the private upload.
ENODIA_DIR=${ENODIA_DIR:-/data/usr/app/enodia}
ENODIA_STATE=${ENODIA_STATE:-/data/usr/app/enodia-state}
ENODIA_BIN=${ENODIA_BIN:-/data/usr/app/enodia-bin}
if [ -f "$ENODIA_DIR/store-lib.sh" ]; then . "$ENODIA_DIR/store-lib.sh"; fi
command -v bin_path >/dev/null 2>&1 || bin_path() { printf '%s\n' "$ENODIA_BIN/$1"; }
for _pr_lib in label-lib.sh daemon-lib.sh awg-probe-lib.sh json-lib.sh; do
    [ -f "$ENODIA_DIR/$_pr_lib" ] || exit 4
    . "$ENODIA_DIR/$_pr_lib"
done
if [ -f "$ENODIA_DIR/clock-lib.sh" ]; then . "$ENODIA_DIR/clock-lib.sh"; fi
command -v uptime_s >/dev/null 2>&1 || uptime_s() { _cl_u=; { read -r _cl_u _cl_r < /proc/uptime || :; } 2>/dev/null; _cl_u=${_cl_u%%.*}; case "$_cl_u" in ''|*[!0-9]*) _cl_u=999999999 ;; esac; echo "$_cl_u"; }

PR_RAM=${ENODIA_PROTON_RAM:-/tmp}
PR_STATE=$PR_RAM/enodia-proton.json
PR_RESULT=$PR_RAM/enodia-proton.result
PR_PID=$PR_RAM/enodia-proton.pid
PR_START=$PR_RAM/enodia-proton.start
PR_LOCK=$PR_RAM/enodia-proton-start.lock
PR_WORK=$PR_RAM/enodia-proton.work.
PR_INPUT=$PR_RAM/enodia-proton.input.
PR_SOURCE=$ENODIA_STATE/.proton-source.conf
PR_KEPT=$ENODIA_STATE/.proton-results
PR_TAB=$(printf '\t')
PR_MATCH='proton\.sh'
PR_HANDSHAKE_WAIT=2
PR_DATA_WAIT=8
PR_SPEED_ROOM=28 PR_EXIT_ROOM=8
PR_DAEMON_MSG='Проверка прервалась: не удалось прочитать состояние AmneziaWG. Повторите поиск.'
PR_CHECKED_AWK='function checked() {return $1~/^[HQSD]$/ && $14!="stale"}
'
PR_CATALOG_MAX=12288 # Match LIMIT in build-proton-list.py, including the MIT notice.
PR_SOURCE_MAX=12288 PR_RESULTS_MAX=24576 PR_ROWS_MAX=49152
umask 077

pr_job_id() { [ "${#1}" = 32 ] && case "$1" in *[!0-9a-f]*) return 1 ;; *) return 0 ;; esac; }
pr_row_id() { case "$1" in ''|*[!A-Za-z0-9]*) return 1 ;; esac; [ "${#1}" -le 12 ]; }
pr_path_ok() { case "$1" in fallback|direct) return 0 ;; *) return 1 ;; esac; }
pr_lock() {
    # An empty stale lock can be reclaimed after label-lib checks the publisher's fd.
    _pr_holders=$PR_MATCH
    [ -s "$PR_LOCK/pid" ] || _pr_holders=
    lbl_lock_take "$PR_LOCK" "$_pr_holders" "$$" '' "$1"
}
pr_unlock() { lbl_lock_drop "$PR_LOCK"; }
pr_owner() {
    { read -r PR_OWNER _pr_ref < "$PR_START"; } 2>/dev/null && proc_ref_alive "$PR_OWNER" "$_pr_ref"
}
pr_busy() {
    pr_owner && return 0
    # A worker launched just before a code update used plain PID files.
    [ -z "$_pr_ref" ] || return 1
    if probe_job_alive "$PR_PID" "$PR_MATCH" || probe_job_alive "$PR_START" "$PR_MATCH"; then
        PR_OWNER=$_pja_pid; return 0
    fi
    return 1
}
pr_clear_private() { rm -rf "$PR_WORK"* "$PR_INPUT"* && rm -f "$PR_START" "$PR_PID"; }
pr_source_present() { [ -s "$PR_SOURCE" ] && [ -f "$PR_SOURCE" ] && [ ! -L "$PR_SOURCE" ]; }
pr_source_replace() {
    pr_source_present && cmp -s "$1" "$PR_SOURCE" && return 0
    lbl_durable "$PR_SOURCE" 600 cat "$1" || return 4
    rm -f "$PR_KEPT" "$PR_STATE" "$PR_RESULT"
}
pr_keep() (
    pr_lock 1 || exit 5
    trap pr_unlock EXIT
    [ "$#" -lt 2 ] || pr_source_matches "$2" || exit 14
    pr_busy && exit 5
    trap 'pr_clear_private; pr_unlock' EXIT
    _pr_keep=$(mktemp -d "$PR_INPUT"XXXXXX) || exit 4
    head -c "$((PR_SOURCE_MAX+1))" > "$_pr_keep/upload" && [ "$(wc -c < "$_pr_keep/upload")" -le "$PR_SOURCE_MAX" ] &&
        lbl_commit_out "$_pr_keep/source" awg_probe_proton_normalize "$1" < "$_pr_keep/upload" &&
        [ "$(wc -c < "$_pr_keep/source")" -le "$PR_SOURCE_MAX" ] &&
        pr_source_replace "$_pr_keep/source"
)
# The component transaction holds the selection lease. Use the existing job lock
# to serialize with a status poll that is already reaping old work.
pr_retire() (
    pr_lock 1 || exit 5
    trap pr_unlock EXIT
    [ "$1" != remove ] || pr_source_matches "$2" || exit 14
    pr_busy && exit 5
    pr_clear_private && rm -f "$PR_STATE" "$PR_RESULT" "$PR_STATE".[0-9]* "$PR_RESULT".[0-9]* "$PR_START".[0-9]* || exit 4
    [ "$1" != remove ] || rm -f "$PR_SOURCE" "$PR_KEPT" "$PR_SOURCE.enodia-new" "$PR_KEPT.enodia-new"
)
pr_clean() (
    pr_lock 0 || exit 0
    trap pr_unlock EXIT
    pr_busy && exit 0
    rm -f "$PR_SOURCE.enodia-new" "$PR_KEPT.enodia-new"
)
# The launch lock fences the handoff from the input to the live worker.
pr_reap() {
    pr_busy && return 1
    pr_clear_private || return 1
    _pr_now=$(uptime_s)
    if pr_result_read && [ "$_pr_now" -ge "$_pr_expiry" ]; then rm -f "$PR_RESULT"; fi
    _pr_snapshot=$(cat "$PR_STATE" 2>/dev/null)
    case "$_pr_snapshot" in
        '{"state":"running",'*) pr_interrupted "$_pr_snapshot" ;;
        '') if pr_source_present; then pr_hydrate; fi ;;
        *) if [ -f "$PR_RESULT" ] && pr_source_present && [ "$ENODIA_DIR/proton-free.list" -nt "$PR_RESULT" ]; then pr_hydrate; fi ;;
    esac
}
pr_interrupted() (
    _pr_error=',"msg":"Проверка прервалась. Повторите попытку."'
    if pr_result_read; then
        # A resumed worker can die before committing its new job ID. Use the
        # same snapshot as Save, including hits committed just before a kill.
        _pr_lost_job=${1#*\"job\":\"}; _pr_lost_job=${_pr_lost_job%%\"*}
        if [ "$_pr_lost_job" != "$_pr_job" ] && pr_job_id "$_pr_lost_job"; then
            _pr_error="$_pr_error,\"interruptedJob\":\"$_pr_lost_job\""
        fi
        PR_JOB=$_pr_job PR_PATH=${_pr_job_path:-fallback}
        pr_put error "$_pr_error$(pr_top "$PR_RESULT"),\"found\":$(pr_found_json "$PR_RESULT" 0)"
    else
        _pr_interrupted=$(sed 's/^{"state":"running",/{"state":"error","msg":"Проверка прервалась. Повторите попытку.",/; s/,"phase":"[a-z]*"//' "$PR_STATE")
        lbl_commit "$PR_STATE" "$_pr_interrupted"
    fi
)
pr_reap_idle() {
    if ! pr_busy && pr_lock 0; then pr_reap; pr_unlock; fi
}
pr_status_rows() {   # status, replacement field (or empty); found is the only array
    _pr_after_rows=${1#*,\"found\":}
    printf '%s%s%s\n' "${1%%,\"found\":*}" "$2" "${_pr_after_rows##*]}"
}
pr_status() {
    pr_reap_idle
    if pr_source_present && { [ "$ENODIA_STATE/configs" -nt "$PR_STATE" ] || [ "$ENODIA_STATE/.cfg-via" -nt "$PR_STATE" ]; }; then pr_refresh_saved; fi
    # Read the attempt before the snapshot. Its removal publishes completion.
    _pr_poll_job=
    if pr_owner; then
        for _pr_poll_dir in "$PR_INPUT"* "$PR_WORK$PR_OWNER"; do
            pr_speed_read "$_pr_poll_dir" || continue
            _pr_poll_job=$(cat "$_pr_poll_dir/job" 2>/dev/null) && break
        done
    fi
    _pr_source_locked=
    if pr_source_present && ! pr_busy && pr_lock 0; then _pr_source_locked=1; fi
    _pr_status=$(probe_job_status "$PR_STATE" true '')
    _pr_now=$(uptime_s)
    if pr_result_read && [ "$_pr_now" -lt "$_pr_expiry" ]; then
        case "$_pr_status" in *"\"job\":\"$_pr_job\""*)
            if [ "$_pr_format" != PL3 ]; then _pr_status="${_pr_status%?},\"expiresIn\":$((_pr_expiry-_pr_now))}"; fi
            if [ "$_pr_poll_job" = "$_pr_job" ]; then
                _pr_status="${_pr_status%?},\"speed_running\":true,\"speed_id\":\"$_pr_measure_row\"}"
                [ "$_pr_speed_phase" != waiting ] || _pr_status="${_pr_status%?},\"speed_waiting\":true}"
                [ "$PR_JOB:$1" != "$_pr_job:$_pr_attempt" ] || _pr_status="${_pr_status%?},\"speed_owned\":true}"
            fi ;;
        esac
    else
        case "$_pr_status" in
            '{"state":"running",'*) ;;
            *)
                case "$_pr_status" in '{"state":"done",'*)
                    _pr_status='{"state":"expired",'${_pr_status#*,} ;; esac
                case "$_pr_status" in *',"found":['*) _pr_status=$(pr_status_rows "$_pr_status" '');; esac
                case "$_pr_status" in *',"more":true'*)
                    _pr_status=${_pr_status%%,\"more\":true*}${_pr_status#*,\"more\":true} ;; esac ;;
        esac
    fi
    if pr_source_present; then
        _pr_status="${_pr_status%?},\"hasSource\":true}"
        if [ -n "$_pr_source_locked" ]; then
            _pr_status="${_pr_status%?},\"sourceRev\":\"$(pr_source_sha "$PR_SOURCE")\"}"
        fi
        if IFS= read -r _pr_filename < "$PR_SOURCE"; then
            case "$_pr_filename" in '# enodia-proton-name: '*)
                _pr_filename=$(printf '%s' "${_pr_filename#*: }" | jtxt 1020)
                _pr_status="${_pr_status%?},\"sourceName\":\"$_pr_filename\"}" ;;
            esac
        fi
    fi
    [ -z "$_pr_source_locked" ] || pr_unlock
    printf '%s\n' "$_pr_status"
}
pr_put() {
    _pr_path_json=
    [ "$PR_PATH" != direct ] || _pr_path_json=',"pathMode":"direct"'
    lbl_commit "$PR_STATE" "{\"state\":\"$1\",\"job\":\"$PR_JOB\"$_pr_path_json${2:-}}"
}
pr_source_sha() { lbl_sha256 < "$1"; }
pr_source_matches() {
    [ -n "$1" ] && pr_source_present && [ "$(pr_source_sha "$PR_SOURCE")" = "$1" ]
}
# Keep only measurements and a mask recipe. The current catalogue supplies the
# row number and label, so renaming or moving a server preserves its measurement.
pr_kept_unpack() {
    {
        gzip -dc < "$PR_KEPT" 2>/dev/null
        printf '%s\n' "$?" > "$PR_DIR/kept-gzip-status"
    } | head -c "$((PR_ROWS_MAX+1))" &&
        read -r _pr_gzip_status < "$PR_DIR/kept-gzip-status" && [ "$_pr_gzip_status" = 0 ]
}
pr_kept_rows() {
    [ -s "$PR_KEPT" ] && [ -f "$PR_KEPT" ] && [ ! -L "$PR_KEPT" ] &&
        [ "$(wc -c < "$PR_KEPT")" -le "$PR_RESULTS_MAX" ] &&
        lbl_commit_out "$PR_DIR/kept-read" pr_kept_unpack && [ "$(wc -c < "$PR_DIR/kept-read")" -le "$PR_ROWS_MAX" ] &&
        [ "$(tail -c 1 "$PR_DIR/kept-read" | wc -l)" = 1 ] || return 1
    LC_ALL=C awk -v hash="$PR_SOURCE_HASH" -v country="${PR_FILE_COUNTRY:--}" '
        FILENAME==ARGV[1] {key=$2 SUBSEP $3; ids[key]=FNR; pair[key]=$1; next}
        FNR==1 {if((NF!=4 && NF!=5) || $1!="PK1" || $2!=hash || $3!~/^[0-9a-f]+$/ || length($3)!=32 || $4!~/^(direct|fallback)$/) bad=1; next}
        $1=="END" && NF==2 && $2==n {if(end++) bad=1; next}
        {
            key=$1 SUBSEP $2
            if(end || (NF!=13 && NF!=15) || ++n>171 || seen[key]++ || $1!~/^[0-9.]+$/ || $2!~/^[A-Za-z0-9+\/=.-]+$/ ||
               $3!~/^[HQSD]$/ || $4!~/^[0-9]+$/ || $5!~/^[0-9]+$/ || $5<1 || $5>65535 ||
               $6!~/^(0|[2-9]|1[0-3])$/ || $7!~/^(own|dns|stun|junk|quic@[a-z0-9.-]+)$/ ||
               $8!~/^(-|[0-9]+)$/ || $9!~/^(-|[0-9]+([.][0-9]+)?)$/ || $10!~/^(-|[a-z0-9_-]+)$/ ||
               $11!~/^[0-9]+$/ || $12!~/^[0-9]+$/ || $13!~/^(fresh|stale)$/ ||
               (NF==15 && ($14!~/^[a-z0-9-]+$/ || $15!~/^[a-zA-Z0-9_.:-]+$/))) {bad=1; next}
            if (key in ids) {
                cc=pair[key]=="file" ? country : substr(pair[key],1,2)
                rows[ids[key]]=sprintf("%s\tr%d\t%s\t%s\t%s\t%s\t-\t%s\t%s\t%s\t%s\t_\t%s\t%s\t%s\t%s\t%s\t%s\t0\t0\t%s\t0", $3,ids[key],pair[key],$4,$5,$7=="own"?"own":"mask",$6,($14?$14:"-"),$8,$9,cc,$13,$10,$11,$12,$7,($15?$15:"-"))
            }
        }
        END {if(bad || end!=1) exit 1; for(i=1;i<=171;i++) if(i in rows) print rows[i]}
    ' "$PR_DIR/pairs" "$PR_DIR/kept-read"
}

pr_store_results() {
    [ -s "$PR_DIR/pairs" ] && pr_source_present && cmp -s "$PR_DIR/source" "$PR_SOURCE" || return 0
    lbl_commit_out "$PR_DIR/kept" env LC_ALL=C awk -F '\t' -v hash="$PR_SOURCE_HASH" -v job="$PR_JOB" -v path="$PR_PATH" -v rev="$PR_CATALOG_REV" '
        FILENAME==ARGV[1] {split($0,p," "); address[FNR]=p[2] " " p[3]; next}
        $1~/^[HQSD]$/ {rows[substr($2,2)+0]=$0}
        END {
            print "PK1",hash,job,path,rev
            for(i=1;i<=171;i++) if(i in rows && i in address) {
                split(rows[i],r,"\t")
                mask=r[18]; if(mask=="") mask=r[6]=="own"?"own":"junk"
                rate=r[11]~/^[0-9]+([.][0-9]+)?$/ ? r[11] : "-"
                print address[i],r[1],r[4]+0,r[5]+0,r[8]+0,mask,r[10],rate,(r[15]?r[15]:"-"),sprintf("%.0f",r[16]+0),sprintf("%.0f",r[17]+0),(r[14]=="stale"?"stale":"fresh"),(r[9]?r[9]:"-"),(r[21]?r[21]:"-")
                n++
            }
            print "END",n+0
        }' "$PR_DIR/pairs" "$PR_DIR/previous" "$PR_DIR/found" &&
        lbl_commit_out "$PR_DIR/kept-zip" gzip -c < "$PR_DIR/kept" &&
        [ "$(wc -c < "$PR_DIR/kept-zip")" -le "$PR_RESULTS_MAX" ] || return 4
    [ ! -s "$PR_KEPT" ] || ! cmp -s "$PR_DIR/kept-zip" "$PR_KEPT" || return 0
    lbl_durable "$PR_KEPT" 600 cat "$PR_DIR/kept-zip"
}

pr_source_identity() {
    _pr_source_pair=$(awk '$1=="Endpoint" {ep=$3} $1=="PublicKey" {peer=$3} END {print ep,peer}' "$PR_DIR/source") || return 4
    read -r _pr_ep PR_OWN_KEY <<EOF
$_pr_source_pair
EOF
    PR_OWN_IP=${_pr_ep%:*}; PR_OWN_PORT=${_pr_ep##*:}
    printf 'file %s %s\n' "$PR_OWN_IP" "$PR_OWN_KEY" > "$PR_DIR/pairs"
}

pr_hydrate() (   # caller owns the job lock
    pr_source_present || exit 0
    PR_DIR=$(mktemp -d "$PR_INPUT"XXXXXX) || exit 0
    trap 'rm -rf "$PR_DIR"' EXIT
    PR_SOURCE_HASH=$(pr_source_sha "$PR_SOURCE") &&
        cat "$PR_SOURCE" > "$PR_DIR/source" && pr_source_identity || exit 0
    PR_REF=$(proc_start_id "$$") || exit 0
    PR_LIMIT=$(( $(uptime_s) + 10 )); daemon_step_init
    PR_CATALOG_REV=-; PR_CATALOG_STATE=psk; PR_CATALOG_DATE=0
    if ! grep -q '^PresharedKey = ' "$PR_DIR/source"; then pr_catalogue retained || :; fi
    [ ! -s "$PR_DIR/file-country" ] || read -r PR_FILE_COUNTRY < "$PR_DIR/file-country"
    PR_JOB= PR_PATH=fallback
    _pr_live_job= _pr_live_rev=
    if pr_result_read; then _pr_live_job=$_pr_job _pr_live_rev=$_pr_revision; fi
    if pr_kept_rows > "$PR_DIR/found" && [ -s "$PR_DIR/found" ]; then
        read -r _pr_header _pr_kept_hash PR_JOB PR_PATH _pr_kept_rev < "$PR_DIR/kept-read" || exit 0
        if [ -n "$_pr_live_job" ] && [ "$_pr_live_rev" = "$PR_CATALOG_REV" ]; then
            PR_JOB=$_pr_live_job
        elif [ -n "$_pr_live_job" ] || [ "$_pr_kept_rev" != "$PR_CATALOG_REV" ]; then
            PR_JOB=$(tr -d '-' < /proc/sys/kernel/random/uuid) && pr_job_id "$PR_JOB" || exit 0
        fi
    fi
    PR_TOTAL=$(wc -l < "$PR_DIR/pairs")
    PR_LIST_INFO=",\"catalogue\":\"$PR_CATALOG_STATE\",\"date\":$PR_CATALOG_DATE"
    PR_PERSIST=1 PR_EXPIRY=999999999 PR_MORE=0 PR_CYCLE=0 PR_REPATHS=0
    : > "$PR_DIR/path" && : > "$PR_DIR/previous" && pr_reset_ledger || exit 0
    if [ "$1:$2" = "rows:$PR_CATALOG_REV" ]; then pr_ui_rows; exit $?; fi
    if [ -n "$PR_JOB" ]; then pr_publish && pr_show done "$(pr_top)"; else pr_show idle; fi
)

pr_refresh_saved() (
    pr_lock 0 || exit 0
    trap pr_unlock EXIT
    pr_busy && exit 0
    _pr_cached=$(cat "$PR_STATE" 2>/dev/null) || exit 0
    case "$_pr_cached" in *',"persistError":true'*) exit 0 ;; *',"rows":['*',"found":['*) ;; *) exit 0 ;; esac
    pr_result_read || exit 0
    _pr_saved_rows=$(pr_hydrate rows "$_pr_revision") && [ -n "$_pr_saved_rows" ] || exit 0
    lbl_commit "$PR_STATE" "${_pr_cached%%,\"rows\":*},\"rows\":$_pr_saved_rows,\"found\":${_pr_cached#*,\"found\":}"
)
pr_result_read() {
    [ -f "${1:-$PR_RESULT}" ] && [ ! -L "${1:-$PR_RESULT}" ] &&
        read -r _pr_format _pr_job _pr_expiry _pr_hash _pr_revision _pr_cycle _pr_next _pr_repaths _pr_more _pr_job_path < "${1:-$PR_RESULT}" &&
        case "$_pr_format" in PL2|PL3) ;; *) return 1 ;; esac &&
        pr_job_id "$_pr_job" && pr_path_ok "${_pr_job_path:-fallback}" &&
        case "$_pr_expiry:$_pr_cycle:$_pr_next:$_pr_repaths:$_pr_more" in
            *[!0-9:]*|:*|*::*|*:) return 1 ;; *) return 0 ;;
        esac
}
pr_current_result() {
    pr_result_read || return 1
    [ "$_pr_format" = PL3 ] && [ "$_pr_revision" != - ] || return 0
    [ "$(pr_catalogue_digest "$ENODIA_DIR/proton-free.list")" = "$_pr_revision" ] && return 0
    if ! pr_busy; then pr_hydrate; fi
    return 14
}
pr_launch_failed() {
    pr_clear_private
    [ -n "$1" ] || rm -f "$PR_RESULT"
    pr_put error ',"msg":"Не удалось запустить проверку. Повторите попытку."'
    return 4
}
pr_ready() {
    if [ -n "$1" ]; then
        pr_owner || return 0
        [ "$(cat "$PR_WORK$PR_OWNER/job" 2>/dev/null)" = "$PR_JOB" ]
        return "$?"
    fi
    _pr_state=$(cat "$PR_STATE" 2>/dev/null)
    case "$_pr_state" in
        '{"state":"running",'*) pr_owner && [ "$(cat "$PR_WORK$PR_OWNER/job" 2>/dev/null)" = "$PR_JOB" ] ;;
        '{"state":'*'"job":"'"$PR_JOB"'"'*) return 0 ;;
        *) return 1 ;;
    esac
}
pr_launch_status() {
    [ -n "$1" ] || { pr_put running ',"phase":"path"'; return; }
    _pr_launch_phase=path
    if grep -q "^P$PR_TAB" "$PR_RESULT"; then _pr_launch_phase=list; fi
    _pr_launch_json=$(sed "s/^\({\"state\":\)\"[a-z]*\",\"job\":\"[a-f0-9]*\"/\1\"running\",\"job\":\"$PR_JOB\",\"phase\":\"$_pr_launch_phase\"/; s/,\"more\":true//" "$PR_STATE") &&
        [ -n "$_pr_launch_json" ] && lbl_commit "$PR_STATE" "$_pr_launch_json"
}
pr_start() {   # previous turn, speed row, attempt, source mode, re-walk scope and displayed job
    _pr_budget=90
    _pr_deadline=$(( $(uptime_s) + _pr_budget ))
    pr_lock 1 || return 5
    if ! pr_reap; then pr_unlock; return 5; fi
    if [ -n "$5" ]; then
        _pr_displayed= _pr_scope_rev=- _pr_scope_rc=0
        if pr_current_result; then _pr_displayed=$_pr_job _pr_scope_rev=$_pr_revision; else _pr_scope_rc=$?; fi
        if [ "$_pr_scope_rc" = 14 ]; then pr_unlock; return 14; fi
        if [ "${6:-}" != "$_pr_displayed" ]; then pr_unlock; return 14; fi
    fi
    if [ -n "$2" ]; then
        [ -z "$1" ] && pr_result_read && [ "$_pr_job" = "$PR_JOB" ] &&
            pr_speed_row "$2" || { pr_unlock; return 12; }
        if pr_fresh_rate; then pr_unlock; return 0; fi
    elif [ -n "$1" ]; then
        pr_job_id "$1" && pr_result_read && [ "$_pr_job" = "$1" ] && [ "$_pr_more" = 1 ] || { pr_unlock; return 12; }
    fi
    # A continuation or speed upload always uses the existing job's choice.
    [ -z "$1$2" ] || PR_PATH=${_pr_job_path:-fallback}
    _pr_input=$(mktemp -d "$PR_INPUT"XXXXXX) || { pr_unlock; return 4; }
    if ! { case "$4" in
        retained) pr_source_present && cat "$PR_SOURCE" ;;
        *) head -c 12289 ;;
    esac; } > "$_pr_input/source" || [ ! -s "$_pr_input/source" ] || [ "$(wc -c < "$_pr_input/source")" -gt 12288 ]; then
        pr_clear_private; pr_unlock; return 4
    fi
    if [ -n "$1$2" ] && [ "$(pr_source_sha "$_pr_input/source")" != "$_pr_hash" ]; then
        pr_clear_private; pr_unlock; return 12
    fi
    if [ -z "$1$2" ]; then
        if [ "$4" = upload ] && ! {
            lbl_commit_out "$_pr_input/normalized" awg_probe_proton_normalize < "$_pr_input/source" &&
                [ "$(wc -c < "$_pr_input/normalized")" -le "$PR_SOURCE_MAX" ] &&
                pr_source_replace "$_pr_input/normalized" && mv -f "$_pr_input/normalized" "$_pr_input/source"
        }; then
            pr_clear_private; pr_unlock; return 4
        fi
        rm -f "$PR_RESULT"
    fi
    if ! { [ -z "$2" ] || printf '%s %s\n' "$2" "$3" > "$_pr_input/speed"; } ||
        ! { [ -z "$5" ] || printf '%s %s\n' "$5" "$_pr_scope_rev" > "$_pr_input/rewalk"; } ||
        ! { [ -n "$2" ] || printf '%s\n' "$((_pr_deadline-PR_EXIT_ROOM))" > "$_pr_input/deadline"; } ||
        ! printf '%s\n' "$PR_JOB" > "$_pr_input/job" ||
        ! { [ -n "$2" ] || pr_launch_status "$1"; } ||
        ! daemon_fork_sh "$PR_PID" "$ENODIA_DIR/proton.sh" worker "$PR_JOB" "$_pr_input" "$_pr_deadline" "$1" "$2" "$PR_PATH" ||
        ! { read -r _pr_pid < "$PR_PID"; } 2>/dev/null || ! _pr_ref=$(proc_start_id "$_pr_pid") || [ -z "$_pr_ref" ] ||
        ! lbl_commit "$PR_START" "$_pr_pid $_pr_ref"; then
        if [ -n "$2" ]; then pr_clear_private; else pr_launch_failed "$1"; fi
        pr_unlock; return 4
    fi
    pr_unlock
    daemon_step_init
    _pr_wait=0
    while [ "$_pr_wait" -lt $((2 * DAEMON_STEP_Q)) ]; do
        pr_ready "$2" && return 0
        daemon_step; _pr_wait=$((_pr_wait+1))
    done
    pr_lock 2 || return 4
    if pr_ready "$2"; then pr_unlock; return 0; fi
    if [ "$(cat "$PR_PID" 2>/dev/null)" = "$_pr_pid" ]; then
        if [ -n "$2" ]; then pr_clear_private; else pr_launch_failed "$1"; fi
    fi
    pr_unlock
    return 4
}
pr_cancel_work() { ( set -C; printf '%s\n' "${2:-cancel}" > "$1/decision" ) 2>/dev/null; }
pr_cancel() {
    pr_lock 1 || return 1
    _pr_cancel_rc=1
    if pr_busy; then
        for _pr_dir in "$PR_WORK$PR_OWNER" "$PR_INPUT"*; do
            [ -d "$_pr_dir" ] && [ ! -L "$_pr_dir" ] && [ "$(cat "$_pr_dir/job" 2>/dev/null)" = "$PR_JOB" ] || continue
            if [ ! -f "$_pr_dir/deadline" ] && { [ -f "$_pr_dir/speed" ] || [ -n "$1" ]; }; then
                pr_speed_read "$_pr_dir" && [ "$_pr_attempt" = "$1" ] || { pr_unlock; return 1; }
            fi
            pr_cancel_work "$_pr_dir" || {
                [ "$(cat "$_pr_dir/decision" 2>/dev/null)" = yield ] && lbl_commit "$_pr_dir/decision" cancel
            }
            _pr_cancel_rc=$?; break
        done
    fi
    if [ "$_pr_cancel_rc" != 0 ] && [ -z "$1" ] && pr_result_read && [ "$_pr_job:$_pr_more" = "$PR_JOB:1" ]; then
        # Stop between two turns. Leave the published rows available to save.
        _pr_paused=$(sed -n '/,"more":true/ {s/^{"state":"[a-z]*"/{"state":"stopped"/; s/,"more":true//; p;}' "$PR_STATE" 2>/dev/null)
        case "$_pr_paused" in *"\"job\":\"$PR_JOB\""*)
            _pr_stop_exp=$(( $(uptime_s) + 600 ))
            lbl_commit_out "$PR_RESULT" awk -v end="$_pr_stop_exp" '
                NR==1 {if ($1!="PL3" && $3>end) $3=end; $9=0} {print}
            ' "$PR_RESULT" && lbl_commit "$PR_STATE" "$_pr_paused"
            _pr_cancel_rc=$? ;;
        esac
    fi
    pr_unlock
    return "$_pr_cancel_rc"
}
pr_carrier_yield() {   # deadline
    # Free probe memory before carrier admission. The worker can still take
    # its launch lock while moving from input to work.
    pr_busy || return 0
    _pr_yield_owner=$PR_OWNER
    daemon_step_init
    while pr_busy && [ "$PR_OWNER" = "$_pr_yield_owner" ]; do
        if [ -d "$PR_WORK$PR_OWNER" ] && [ ! -L "$PR_WORK$PR_OWNER" ] && [ ! -f "$PR_WORK$PR_OWNER/decision" ]; then
            pr_cancel_work "$PR_WORK$PR_OWNER" yield || :
        fi
        [ "$(uptime_s)" -lt "$1" ] || return 1
        daemon_step
    done
    sh "$ENODIA_DIR/transport-awg.sh" try-reap verify >/dev/null 2>&1
}
pr_carrier_setconf() (
    # Fence a newly launched job at key admission. The caller resumes with
    # address, link and handshake work after this process releases the lock.
    _pr_carrier_end=$(( $(uptime_s) + 5 ))
    if pr_lock 5; then
        trap 'lbl_lock_drop_owned "$PR_LOCK"' EXIT
        pr_carrier_yield "$_pr_carrier_end" || [ "$1" = awg0 ] || exit 5
    elif [ "$1" != awg0 ]; then
        exit 5
    fi
    awg_probe_guard_origin "${3:-$2}" "$1" "$ENODIA_BIN/awg" >/dev/null || exit 4
    "$ENODIA_BIN/awg" setconf "$1" "$2" || exit 1
)
# The ISP lets a QUIC hello through to Proton only for some sites (BE7000 30.12.2026: these two pass, 27 other names are cut,
# Apple, Google, VK and Yandex among them; so are DNS, STUN and no masking at all).
PR_SITES='apteka.ru static.rutube.ru'
pr_sites() {
    _pr_sites=$ENODIA_STATE/.proton-sites
    _pr_names=$PR_SITES
    if [ -f "$_pr_sites" ] && [ ! -L "$_pr_sites" ]; then
        _pr_names=$(head -c 384 "$_pr_sites" | awk '/^[a-z0-9][a-z0-9.-]*\.[a-z][a-z]+$/ && length($0)<=63 && !seen[$0]++ {print; if (++n==2) exit}')
        _pr_names=${_pr_names:-$PR_SITES}
    fi
    _pr_good_site=$(awk -F '\t' '$1=="H" && $8==0 && $18~/^quic@/ && $16>=best {best=$16; site=substr($18,6)} END {print site}' "$PR_DIR/previous")
    set -- $_pr_names
    PR_SNI=$1 PR_SNI2=${2:-$1}
    if [ "$PR_SNI2" = "$_pr_good_site" ]; then PR_SNI=$PR_SNI2 PR_SNI2=$1; fi
}
pr_i1() {
    [ -f "$ENODIA_DIR/warp.sh" ] || return 1
    case "$1" in
        quic) set -- quic "${PR_SNI:-${PR_SITES%% *}}" ;;
        quic2) set -- quic "${PR_SNI2:-${PR_SITES##* }}" ;;
        quic@*) set -- quic "${1#quic@}" ;;
    esac
    sh "$ENODIA_DIR/warp.sh" i1 "$@" 2>/dev/null
}
pr_recipe() {
    case "$1" in
        quic) printf '%s\n' "quic@${PR_SNI:-${PR_SITES%% *}}" ;;
        quic2) printf '%s\n' "quic@${PR_SNI2:-${PR_SITES##* }}" ;;
        *) printf '%s\n' "$1" ;;
    esac
}
pr_row_mask() {
    [ "$_pr_i" = - ] || return 0
    case "${_pr_recipe:-junk}" in dns|stun|quic@*)
        if [ "${PR_LAST_RECIPE:-}" != "$_pr_recipe" ]; then
            PR_LAST_I1=$(pr_i1 "$_pr_recipe") && [ -n "$PR_LAST_I1" ] || return 4
            PR_LAST_RECIPE=$_pr_recipe
        fi
        _pr_i=$PR_LAST_I1 ;;
    esac
}
pr_key_free() {
    # A probe under a live key would roam the peer away from its carrier.
    _pr_holder=$(pr_run "$PR_TURN" awg_probe_client_holder "$(bin_path awg)" "$_pr_pub" "${_pr_runner:+awgt0}" 2>/dev/null)
}

pr_make_list() {
    _pr_port=$(sed -n 's/^Endpoint = .*://p' "$PR_DIR/source")
    [ -n "$_pr_port" ] || return 4
    _pr_q=$(pr_i1 quic); _pr_d=$(pr_i1 dns); _pr_s=$(pr_i1 stun)
    _pr_n=0; _pr_ports=' '; _pr_own=; _pr_dns=
    for _pr_phase in primary alternate exit-first exit-rest plans recipes; do
        : > "$PR_DIR/$_pr_phase" || return 4
    done
    for _pr_p in "$_pr_port" 443 88 1224 500 4500; do
        case "$_pr_ports" in *" $_pr_p "*) continue ;; esac
        _pr_ports="$_pr_ports$_pr_p "
        _pr_seencfg=
        # On BE7000, DNS passed on all measured alternate ports and QUIC on some.
        if [ "$_pr_p" = "$_pr_port" ]; then _pr_phase=primary; _pr_kinds='dns quic stun own'
        else _pr_phase=alternate; _pr_kinds='dns quic'; fi
        for _pr_kind in $_pr_kinds; do
            case "$_pr_kind" in
                own) _pr_plan=own; _pr_i= ;;
                quic) _pr_plan=mask; _pr_i=$_pr_q ;;
                dns) [ -n "$_pr_d" ] || continue; _pr_plan=mask; _pr_i=$_pr_d ;;
                stun) [ -n "$_pr_s" ] || continue; _pr_plan=mask; _pr_i=$_pr_s ;;
            esac
            awg_probe_render "$PR_DIR/source" "$_pr_p" "$_pr_plan" "${_pr_i:--}" > "$PR_DIR/sample" || return 4
            # A supplied I1 takes precedence. Do not spend the budget probing
            # identical masks, or test a template twice if the generator fell back.
            _pr_rendered=$(pr_source_sha "$PR_DIR/sample") || return 4
            _pr_c=
            while read -r _pr_seen_digest _pr_seen_candidate; do
                [ "$_pr_seen_digest" = "$_pr_rendered" ] || continue
                _pr_c=$_pr_seen_candidate
                break
            done <<EOF
$_pr_seencfg
EOF
            if [ -z "$_pr_c" ]; then
                _pr_n=$((_pr_n+1)); _pr_c="$PR_DIR/c$_pr_n"
                _pr_seencfg="$_pr_seencfg$_pr_rendered $_pr_c
"
                printf '%s\t%s\t%s\n' "$_pr_p" "$_pr_plan" "${_pr_i:--}" >> "$PR_DIR/plans" || return 4
                if [ "$_pr_plan" = mask ] && [ -z "$_pr_i" ]; then _pr_kind=junk; fi
                pr_recipe "$_pr_kind" >> "$PR_DIR/recipes" || return 4
                printf '%s\n' "$_pr_c" >> "$PR_DIR/$_pr_phase" || return 4
            fi
            case "$_pr_phase:$_pr_kind" in primary:own) _pr_own=$_pr_c ;; primary:dns) _pr_dns=$_pr_c ;; esac
        done
    done
    rm -f "$PR_DIR/sample"
    printf '%s\n' "$_pr_own" > "$PR_DIR/exit-first" || return 4
    if [ -n "$_pr_dns" ] && [ "$_pr_dns" != "$_pr_own" ]; then printf '%s\n' "$_pr_dns" >> "$PR_DIR/exit-first" || return 4; fi
    while IFS= read -r _pr_candidate; do
        case "$_pr_candidate" in "$_pr_own"|"$_pr_dns") ;; *) printf '%s\n' "$_pr_candidate" || return 4 ;; esac
    done < "$PR_DIR/primary" > "$PR_DIR/exit-rest"
    cat "$PR_DIR/alternate" >> "$PR_DIR/exit-rest" || return 4
}

pr_check() {
    if [ "${PR_DRAIN:-0}" != 1 ]; then
        [ ! -e "$PR_DIR/decision" ] && proc_ref_alive "$$" "$PR_REF" || return 125
    fi
    _pr_check_now=$(uptime_s)
    [ "$_pr_check_now" -lt "$1" ] || return 124
}
# BusyBox's timeout can signal the script and leave its current child running.
# Stop the owned tree so that a blocked CA check or request can release the probe.
pr_run() (
    _pr_until=$1; shift
    pr_check "$_pr_until" || exit "$?"
    "$@" <&3 3<&- &
    _pr_child=$!; _pr_child_ref=$(proc_start_id "$_pr_child")
    while proc_ref_alive "$_pr_child" "$_pr_child_ref"; do
        _pr_stop=0
        if [ -n "${_pr_clock:-}" ]; then
            read -r _pr_until < "$_pr_clock" || _pr_until=$PR_SWEEP_END
            wd_tick_alive && _pr_stop=8
        fi
        # A simultaneous full row timeout must not count a watchdog interruption.
        [ "$_pr_stop" = 8 ] || pr_check "$_pr_until" || _pr_stop=$?
        if [ "$_pr_stop" != 0 ]; then
            proc_ref_tree_kill "$_pr_child" "$_pr_child_ref"
            exit "$_pr_stop"
        fi
        daemon_step
    done
    wait "$_pr_child"
) 3<&0

pr_plan_read() {
    _pr_meta=$(awg_probe_plan "$PR_DIR/plans" "$1") || return 4
    IFS="$PR_TAB" read -r _pr_p _pr_mode _pr_i <<EOF
$_pr_meta
EOF
}

pr_probe_verdict() {   # candidate, handshake-only flag
    if [ -n "${PR_PAIR:-}" ]; then printf '%s\n' "$_pr_hs" > "$PR_DIR/handshake" || return 4
    else printf '%s\n' "$_pr_idx" > "$PR_DIR/last" || return 4; fi
    [ "$_pr_hs" = 1 ] || return 0
    printf '%s\n' "${_pr_ms:-0}" > "$PR_DIR/ms" || return 4
    [ "$2" = 1 ] || [ "$_pr_curl:$_pr_trace" = 0:1 ] || return 0
    printf '%s\n' "$1" > "$PR_DIR/hit" || return 4
}

pr_try() (   # exit id (0 is direct), MTU cap, display name
    [ "$PR_PATH" != direct ] || [ "$1" = 0 ] || exit 6
    export TRY_DATA_WAIT=$PR_DATA_WAIT
    TRY_CANCEL="$PR_DIR/decision" TRY_JOB_PID=$$ TRY_HS=$PR_HANDSHAKE_WAIT TRY_LOCK_WAIT=0 TRY_LOCK_RETRIES=0 TRY_SKIP=$_pr_skip
    TRY_REQUIRE_ROAD= TRY_DIRECT_ONLY=1 TRY_ROAD_CAP=$2 TRY_BUDGET=0
    [ "$1" = 0 ] || { TRY_REQUIRE_ROAD=$1; TRY_DIRECT_ONLY=0; }
    export TRY_CANCEL TRY_JOB_PID TRY_HS TRY_LOCK_WAIT TRY_LOCK_RETRIES TRY_SKIP TRY_BUDGET TRY_REQUIRE_ROAD TRY_DIRECT_ONLY TRY_ROAD_CAP
    TRY_PROTON_TRACE=1; TRY_PROTON_SOURCE=
    [ -n "${PR_PAIR:-}" ] || TRY_PROTON_SOURCE=$PR_DIR/source
    TRY_PROTON_PUB=$_pr_pub
    TRY_PROTON_PLANS=$PR_DIR/plans
    export TRY_PROTON_TRACE TRY_PROTON_SOURCE TRY_PROTON_PUB TRY_PROTON_PLANS TRY_PROTON_NUMERIC=${_pr_ip:+1}
    TRY_PROTON_SPEED=$PR_METER TRY_WARP_DEADLINE=$PR_TURN
    TRY_PROTON_BYTES_LEFT=${_pr_meter_left:-}
    export TRY_PROTON_SPEED TRY_WARP_DEADLINE TRY_PROTON_BYTES_LEFT
    pr_transport() {
        pr_run "$PR_TURN" sh "$ENODIA_DIR/transport-awg.sh" try-each https://1.1.1.1/cdn-cgi/trace 4 '^ip=' "$PR_LIST" 2>/dev/null
        _pr_probe_rc=$?
        [ "$_pr_probe_rc" != 8 ] || [ -n "$_pr_clock" ] || return 8
        case "$_pr_probe_rc" in
            8|124|125|137|143)
                # Leave time for the final signal grace if quick cleanup itself stalls.
                _pr_drain_end=$(( $(uptime_s) + 2 ))
                [ "$_pr_drain_end" -le $((PR_DEADLINE - 2)) ] || _pr_drain_end=$((PR_DEADLINE - 2))
                _pr_clock=; PR_DRAIN=1; export TRY_CLEAN_FAST=1
                pr_run "$_pr_drain_end" sh "$ENODIA_DIR/transport-awg.sh" try-reap >/dev/null 2>&1 ;;
        esac
        return "$_pr_probe_rc"
    }
    if [ "${4:-}" = run ]; then
        export TRY_ACK=1 TRY_PROTON_RUN=1 TRY_PROTON_LINK=$PR_LINK
        PR_LIST=$PR_DIR/rows; _pr_clock=$PR_DIR/until
        pr_transport; exit "$?"
    fi
    _pr_name=$(printf '%s' "$3" | jtxt 160)
    _pr_total=$(awk 'END {print NR}' "$PR_LIST")
    exec 4< "$PR_LIST"
    while [ "$_pr_skip" -gt 0 ]; do IFS= read -r _pr_c <&4 || exit 4; _pr_skip=$((_pr_skip-1)); done
    (
        exec 4<&-
        pr_transport
        printf '!%s\n' "$?"
    ) | while IFS="$PR_TAB" read -r _pr_line _pr_hs _pr_curl _pr_trace _pr_ms; do
        case "$_pr_line" in
            \#*)
                proc_ref_alive "$$" "$PR_REF" || exit 1
                _pr_idx=${_pr_line#?}
                case "$_pr_idx" in ''|*[!0-9]*) continue ;; esac
                IFS= read -r _pr_c <&4 || exit 4
                if [ "$PR_PHASE" = list ] || [ "$PR_PHASE" = save ] || [ -n "$PR_METER" ]; then continue
                elif [ -n "${PR_PAIR:-}" ]; then
                    pr_show running ",\"exit\":$1,\"name\":\"$_pr_name\",\"port\":$_pr_p,\"pair\":\"$PR_PAIR\""
                else
                    pr_plan_read "$_pr_c" || exit 4
                    pr_show running ",\"exit\":$1,\"name\":\"$_pr_name\",\"step\":$_pr_idx,\"total\":$_pr_total,\"port\":$_pr_p"
                fi ;;
            "=$_pr_idx") pr_probe_verdict "$_pr_c" 0 || exit 4 ;;
            '!'[0-9]*) exit "${_pr_line#?}" ;;
        esac
    done
)

pr_turn() {   # list, stop taking measurements at, exit id, MTU cap, name
    PR_LIST=$PR_DIR/$1; PR_TURN=$2; shift 2
    [ -s "$PR_LIST" ] || return 0
    : > "$PR_DIR/last" || return 4
    _pr_skip=0
    while :; do
        _pr_turn_rc=0; pr_key_free && pr_try "$@" || _pr_turn_rc=$?
        case "$_pr_turn_rc" in
            6) return 0 ;;
            8)   # The probe has released awgt0. Only its unfinished candidate is replayed.
                while wd_tick_alive; do pr_check "$PR_TURN" || break; daemon_step; done
                _pr_turn_rc=0; pr_check "$PR_TURN" || _pr_turn_rc=$?
                if [ "$_pr_turn_rc" = 0 ]; then
                    read -r _pr_skip < "$PR_DIR/last" || _pr_skip=0
                    continue
                fi ;;
        esac
        if [ "$_pr_turn_rc" = 124 ] && [ "$PR_TURN" -lt "$PR_LIMIT" ] && [ "$(uptime_s)" -ge "$PR_TURN" ]; then
            return 0
        fi
        return "$_pr_turn_rc"
    done
}

pr_roads() {   # first or rest
    [ -n "$_pr_roads" ] || return 0
    _pr_pending=$(printf '%s\n' "$_pr_roads" | awk 'END {print NR}')
    while IFS="$PR_TAB" read -r _pr_exit _pr_binding _pr_cap _pr_label; do
        _pr_end=$PR_LIMIT
        if [ "$1" = first ]; then
            # Share the remaining time among untried exits, allowing time to release each probe.
            _pr_now=$(uptime_s)
            _pr_share=$(((PR_LIMIT - _pr_now) / _pr_pending - 2))
            [ "$_pr_share" -ge 1 ] || _pr_share=1
            _pr_end=$((_pr_now + _pr_share))
            [ "$_pr_end" -le "$PR_LIMIT" ] || _pr_end=$PR_LIMIT
            _pr_pending=$((_pr_pending-1))
        fi
        pr_turn "exit-$1" "$_pr_end" "$_pr_exit" "$_pr_cap" "$_pr_label" || return "$?"
        [ ! -s "$PR_DIR/hit" ] || return 0
    done <<EOF
$_pr_roads
EOF
}

pr_pubkey() { awg_probe_client_public "$PR_DIR/source" "$(bin_path awg)" || return 4; }

pr_catalogue_age() {   # A cheap preview reads only the installed header.
    PR_CATALOG_DATE=0; PR_CATALOG_STATE=missing
    [ -f "$1" ] && [ ! -L "$1" ] || return 0
    PR_CATALOG_STATE=invalid
    _pr_head=$(head -c 64 "$1" 2>/dev/null | sed -n '1p')
    printf '%s\n' "$_pr_head" | grep -Eq '^PF1 [1-9][0-9]{9} [1-9][0-9]{0,2} [1-9][0-9]{0,3}$' || return 0
    PR_CATALOG_DATE=${_pr_head#* }; PR_CATALOG_DATE=${PR_CATALOG_DATE%% *}
    PR_CATALOG_STATE=clock
    command -v clock_trusted >/dev/null 2>&1 && clock_trusted || return 0
    _pr_wall=$(date +%s) || return 0
    _pr_age=$((_pr_wall - PR_CATALOG_DATE)) # clock-raw: signed edition predates boot and a future date must stay negative
    if [ "$_pr_age" -lt 0 ]; then PR_CATALOG_STATE=future
    elif [ "$_pr_age" -gt 2592000 ]; then PR_CATALOG_STATE=stale
    elif [ "$_pr_age" -ge 1296000 ]; then PR_CATALOG_STATE=old
    else PR_CATALOG_STATE=ready; fi
}

pr_catalogue_rows() {  # bounded snapshot, original address and peer
    LC_ALL=C awk -v ownip="$2" -v ownkey="$3" '
        function byte(s) {return 16*(index("0123456789abcdef",substr(s,1,1))-1)+index("0123456789abcdef",substr(s,2,1))-1}
        NR==1 {rows=$3; notice=$4; next}
        /[^ -~]/ {bad=1; exit}
        NR<=rows+1 {
            if ($1 !~ /^[A-Z][A-Z][1-9][0-9]*$/ || length($1)>6 ||
                $2 !~ /^[0-9a-f]+$/ || length($2)!=8 ||
                $3 !~ /^[A-Za-z0-9+\/]+[AEIMQUYcgkosw048]=$/ || length($3)!=44 ||
                $3 ~ /^A+=$/ || NF!=3 || $0!=$1 " " $2 " " $3 || seen[$2]++ ||
                ($1 in keys && keys[$1]!=$3)) {bad=1; exit}
            a=byte(substr($2,1,2)); b=byte(substr($2,3,2)); c=byte(substr($2,5,2)); d=byte(substr($2,7,2))
            if (a==0 || a==10 || a==127 || a>=224 || (a==100 && b>=64 && b<=127) ||
                (a==169 && b==254) || (a==172 && b>=16 && b<=31) ||
                (a==192 && (b==168 || (b==0 && (c==2 || (c==0 && d!=9 && d!=10))))) ||
                (a==198 && (b==18 || b==19 || (b==51 && c==100))) ||
                (a==203 && b==0 && c==113)) {bad=1; exit}
            keys[$1]=$3
            ip=a "." b "." c "." d
            if (ip!=ownip || $3!=ownkey) print $1, ip, $3
            else if (!own++) print "file", ip, $3, substr($1,1,2)
            parsed++
            next
        }
        NR==rows+2 && $0!="MIT License" {bad=1; exit}
        {bytes+=length($0)+1}
        END {if (bad || !rows || parsed!=rows || !notice || bytes!=notice || $0!="SOFTWARE.") exit 1}
    ' "$1"
}

pr_catalogue_digest() {
    _pr_inventory="$ENODIA_DIR/.pkg-sums"
    [ -f "$1" ] && [ ! -L "$1" ] && [ -f "$_pr_inventory" ] && [ ! -L "$_pr_inventory" ] || return 1
    _pr_expected=$(awk '$2=="proton-free.list" || $2=="*proton-free.list" {n++; sum=$1}
        END {if(n!=1 || length(sum)!=64 || sum~/[^0-9a-f]/) exit 1; print sum}' "$_pr_inventory") || return 1
    _pr_actual=$(pr_source_sha "$1") && [ "$_pr_actual" = "$_pr_expected" ] || return 1
    printf '%s\n' "$_pr_actual"
}

pr_catalogue() {
    PR_CATALOG_REV=-
    PR_CATALOG_STATE=missing; PR_CATALOG_DATE=0
    _pr_list="$ENODIA_DIR/proton-free.list"
    [ -f "$_pr_list" ] && [ ! -L "$_pr_list" ] || return 1
    PR_CATALOG_STATE=invalid
    _pr_snapshot=$PR_DIR/catalogue
    pr_run "$PR_LIMIT" head -c "$((PR_CATALOG_MAX+1))" "$_pr_list" > "$_pr_snapshot" || return "$?"
    [ "$(wc -c < "$_pr_snapshot")" -le "$PR_CATALOG_MAX" ] && [ "$(tail -c 1 "$_pr_snapshot" | wc -l)" = 1 ] || return 1
    pr_catalogue_age "$_pr_snapshot"
    case "$PR_CATALOG_STATE:${1:-search}" in ready:*|old:*|stale:retained|clock:retained|future:retained) ;; *) return 1 ;; esac
    _pr_catalogue_age=$PR_CATALOG_STATE
    PR_CATALOG_STATE=invalid
    _pr_catsum=$(pr_run "$PR_LIMIT" pr_catalogue_digest "$_pr_snapshot") || return "$?"
    _pr_pairs=$(pr_run "$PR_LIMIT" pr_pairs "$_pr_snapshot") || return "$?"
    lbl_commit "$PR_DIR/pairs" "$_pr_pairs" || return 14
    PR_CATALOG_REV=$_pr_catsum
    PR_CATALOG_STATE=$_pr_catalogue_age
    return 0
}

pr_pairs() {
    _pr_parsed=$(pr_catalogue_rows "$1" "$PR_OWN_IP" "$PR_OWN_KEY") || return 1
    printf '%s\n' "$_pr_parsed" | awk -v ip="$PR_OWN_IP" -v peer="$PR_OWN_KEY" -v label="$PR_DIR/file-country" '
        $1=="file" {country=$4; next}
        NF {other=other $0 "\n"}
        END {print country > label; print "file",ip,peer; printf "%s",other}
    '
}

pr_catalogue_json() {
    pr_catalogue_age "$ENODIA_DIR/proton-free.list"
    printf '{"catalogue":"%s","date":%s}\n' "$PR_CATALOG_STATE" "$PR_CATALOG_DATE"
}

# Each address row in the cursor has 14 tuple positions per path. Space is
# unfinished, s is ineligible, x is completed, h had a handshake without data.
# The cursor body contains neither profile data nor credentials.
pr_mark() {  # row, variant (0 skips the path), path, verdict
    _pr_offset=$(( (${3:-0} > 0 ? $3 - 1 : 0) * 14 ))
    lbl_commit_out "$PR_DIR/ledger" awk -v row="$1" -v off="$_pr_offset" -v col="$2" -v mark="$4" '
        NR==row {
            while (length($0)<off+14) $0=$0 "              "
            if (col) $0=substr($0,1,off+col-1) mark substr($0,off+col+1)
            else {
                block=substr($0,off+1,14); gsub(/ /,"s",block)
                $0=substr($0,1,off) block substr($0,off+15)
            }
        }
        {print}
        END {if (NR<row) exit 1}
    ' "$PR_DIR/ledger" && PR_PROGRESS=1
}

pr_ledger_valid() {
    awk 'FILENAME==ARGV[1] {pairs++; next}
        /[^ sxh]/ || length($0)%14 || length($0)>13*14 {bad=1}
        {rows++}
        END {if (bad || !pairs || pairs!=rows) exit 1}' "$PR_DIR/pairs" "$PR_DIR/ledger"
}

pr_pick() {  # phase, exits (space-separated), country rotation, exit-first turn
    _pr_scope_file=/dev/null
    [ -z "${PR_REWALK:-}" ] || _pr_scope_file=$PR_DIR/order
    LC_ALL=C awk -v phase="$1" -v paths="$2" -v turn="$3" -v exits_first="${4:-0}" -v plans="$PR_PLAN_TABLE" -v dns="$PR_DNS_PLAN" -v scope="${PR_REWALK:-}" '
        FILENAME==ARGV[1] {seen[FNR]=$0; next}
        FILENAME==ARGV[3] { scan[++nn]=$1; wanted[$1]=1; next }
        {
            pairs=FNR
            row[FNR]=$0; addr[FNR]=$2
            if (FNR==1) next
            cc=substr($1,1,2)
            if (!size[cc]) countries[++nc]=cc
            group[cc,++size[cc]]=FNR
            if ($1=="US115" || $1=="RO25") control[++controls]=FNR
        }
        function done(n,path,variant,   off,s) {
            off=path ? (path-1)*14 : 0
            s=substr(seen[n],off+variant,1)
            return s!="" && s!=" "
        }
        function pick(n,path,variant) {
            if (chosen=="" && plan[variant] && (!scope || wanted[n]) && !done(n,path,variant)) chosen=n " " variant " " path " " row[n] " " plan[variant]
        }
        function variants(n,path,   i) {for(i=1;i<=np;i++) pick(n,path,order[i])}
        function exits(   i,j,k) {
            # Offer the DNS variant over an exit while direct queues are still unfinished.
            if(dns) for(k=1;k<=nx;k++) for(j=1;j<=nn;j++) pick(scan[j],ex[k],dns)
            for(i=1;i<=np;i++) for(j=1;j<=nn;j++) for(k=1;k<=nx;k++) pick(scan[j],ex[k],order[i])
        }
        END {
            nx=split(paths,ex," "); nplans=split(plans,lines,"\n")
            for(i=1;i<=nplans;i++) if(split(lines[i],parts," ")==3) {
                order[++np]=parts[1]; plan[parts[1]]=parts[2] " " parts[3]
            }
            if(!scope) scan[++nn]=1
            for(i=1;!scope && nn<pairs;i++) for(j=1;j<=nc;j++) {
                cc=countries[j]
                if(i<=size[cc]) scan[++nn]=group[cc,1+(i-1+turn)%size[cc]]
            }
            if(phase=="file") {
                pick(1,0,1)
                for(i=1;i<=np;i++) if(order[i]>=2 && order[i]<=4) pick(1,0,order[i])
            } else if(phase=="dns") {
                for(i=2;i<=nn;i++) pick(scan[i],0,dns)
            } else if(phase=="exit") {
                for(j=1;j<=nx;j++) pick(1,ex[j],1)
                for(i=1;i<=controls;i++) for(j=1;j<=nx;j++) pick(control[i],ex[j],1)
                for(i=2;i<=nn;i++) for(j=1;j<=nx;j++) pick(scan[i],ex[j],1)
            } else {
                if(phase!="remaining") for(i=1;i<=nn;i++) {
                    n=scan[i]
                    if(seen[n] !~ /h/) continue
                    variants(n,0)
                    for(j=1;j<=nx;j++) variants(n,ex[j])
                }
                if(exits_first) exits()
                for(i=2;i<=nn;i++) {
                    n=scan[i]
                    if(substr(seen[n],1,14) !~ /[hx]/)
                        pick(n,0,dns ? dns : order[1])
                }
                for(i=1;i<=np;i++) for(j=1;j<=nn;j++) pick(scan[j],0,order[i])
                if(!exits_first) exits()
            }
            if (chosen!="") print chosen
        }
    ' "$PR_DIR/ledger" "$PR_DIR/pairs" "$_pr_scope_file"
}

pr_sweep_templates() {
    for _pr_kind in dns quic stun quic2; do
        _pr_token=$(pr_i1 "$_pr_kind")
        printf '%s\n' "${_pr_token:--}" || return 4
    done
}

pr_sweep_plan_add() {   # id, port, mask kind
    PR_PLAN_TABLE="${PR_PLAN_TABLE:+$PR_PLAN_TABLE$LBL_NL}$1 $2 $3"
}

pr_sweep_plans() {
    _pr_templates=$(pr_run "$PR_LIMIT" pr_sweep_templates) || return "$?"
    { read -r PR_TEMPLATE_DNS && read -r PR_TEMPLATE_QUIC && read -r PR_TEMPLATE_STUN && read -r PR_TEMPLATE_QUIC2; } <<EOF || return 4
$_pr_templates
EOF
    PR_PLAN_TABLE=; PR_DNS_PLAN=0
    _pr_dns_plan=; _pr_quic_plan=
    pr_run "$PR_LIMIT" awg_probe_render "$PR_DIR/source" - own - > "$PR_DIR/sample" || return "$?"
    _pr_baseline=$(pr_source_sha "$PR_DIR/sample") || return 4
    _pr_masks=" $_pr_baseline "
    for _pr_kind in dns quic stun; do
        case "$_pr_kind" in
            dns) [ "$PR_TEMPLATE_DNS" != - ] || continue; _pr_token=$PR_TEMPLATE_DNS; _pr_m=2 ;;
            quic) _pr_token=$PR_TEMPLATE_QUIC; _pr_m=3 ;;
            stun) [ "$PR_TEMPLATE_STUN" != - ] || continue; _pr_token=$PR_TEMPLATE_STUN; _pr_m=4 ;;
        esac
        # Compare the effective profile. A supplied I1 can collapse generated variants.
        pr_run "$PR_LIMIT" awg_probe_render "$PR_DIR/source" - mask "${_pr_token:--}" > "$PR_DIR/sample" || return "$?"
        _pr_digest=$(pr_source_sha "$PR_DIR/sample") || return 4
        case "$_pr_masks" in *" $_pr_digest "*) continue ;; esac
        _pr_masks="$_pr_masks$_pr_digest "
        pr_sweep_plan_add "$_pr_m" "$PR_OWN_PORT" "$_pr_kind"
        case "$_pr_m" in
            2) _pr_dns_plan=1 ;;
            3) _pr_quic_plan=1 ;;
        esac
    done
    pr_sweep_plan_add 1 "$PR_OWN_PORT" own
    _pr_plan=5
    for _pr_port in 443 88 1224 500 4500; do
        if [ "$_pr_port" != "$PR_OWN_PORT" ]; then
            if [ -n "$_pr_dns_plan" ]; then
                pr_sweep_plan_add "$_pr_plan" "$_pr_port" dns
                [ "$_pr_port" != 1224 ] || PR_DNS_PLAN=$_pr_plan
            fi
            if [ -n "$_pr_quic_plan" ]; then
                pr_sweep_plan_add "$((_pr_plan+1))" "$_pr_port" quic2
            elif [ -z "$_pr_dns_plan" ]; then
                pr_sweep_plan_add "$_pr_plan" "$_pr_port" own
            fi
        elif [ "$_pr_port" = 1224 ] && [ -n "$_pr_dns_plan" ]; then
            PR_DNS_PLAN=2
        fi
        _pr_plan=$((_pr_plan+2))
    done
    [ -z "$_pr_quic_plan" ] || PR_DNS_PLAN=3   # the first question to every server
    rm -f "$PR_DIR/sample"
}

pr_sweep_prepare() {
    if grep -q '^PresharedKey = ' "$PR_DIR/source"; then
        PR_CATALOG_STATE=psk; PR_CATALOG_DATE=0
        return 1
    fi
    pr_catalogue "${PR_REWALK:+retained}" || return "$?"
    read -r PR_FILE_COUNTRY < "$PR_DIR/file-country" || PR_FILE_COUNTRY=
    rm -f "$PR_DIR/catalogue"
    PR_TOTAL=$(wc -l < "$PR_DIR/pairs")
    # Interleave countries in catalogue order. The uploaded file is first.
    awk 'NR==1 {print NR, $0; next}
        {cc=substr($1,1,2); if (!size[cc]) countries[++n]=cc; group[cc,++size[cc]]=NR " " $0}
        END {for(i=1; i<NR; i++) for(j=1;j<=n;j++) {
            cc=countries[j]; if(i<=size[cc]) print group[cc,i]
        }}' "$PR_DIR/pairs" > "$PR_DIR/order" || return 4
    if [ -n "$PR_PREVIOUS" ]; then
        pr_restore "$PR_PREVIOUS" || return 12
        PR_CYCLE=$((PR_CYCLE+1))
        pr_ledger_valid || return 12
    else
        pr_reset_ledger || return 4
    fi
}

pr_reset_ledger() { awk '{print ""}' "$PR_DIR/pairs" > "$PR_DIR/ledger"; }

pr_rewalk_order() {
    lbl_commit_out "$PR_DIR/order" awk -F '\t' -v scope="$PR_REWALK" '
        FILENAME==ARGV[1] {verdict[$2]=$1; ms[$2]=$4+0; next}
        {
            split($0,p," "); id="r" p[1]; v=verdict[id]
            if (scope=="answered" ? v!="H" : scope=="silent" ? v!="S" : scope!="all" && id!=scope) next
            rank=v=="H" ? 0 : v~/^[QD]$/ && ms[id]>0 ? 1 : 2
            delay=ms[id]>0 ? ms[id] : 10000000
            for(i=++n;i>1 && (rank<r[i-1] || (rank==r[i-1] && delay<d[i-1]));i--) {
                row[i]=row[i-1]; r[i]=r[i-1]; d[i]=d[i-1]
            }
            row[i]=$0; r[i]=rank; d[i]=delay
        }
        END {for(i=1;i<=n;i++) print row[i]}
    ' "$PR_DIR/previous" "$PR_DIR/order"
}

pr_sweep_roads() {
    [ "$PR_PATH" != direct ] && [ -f "$ENODIA_DIR/road.sh" ] || return 0
    # Admission and binding are still checked against each target. This is only
    # the pool to rotate, including exits ineligible for the uploaded address.
    _pr_pool=$(pr_run "$1" sh "$ENODIA_DIR/road.sh" probe-exits -) || return "$?"
    PR_ALL_EXITS=$(printf '%s\n' "$_pr_pool" | awk -v turn="$PR_CYCLE" '
        $1 ~ /^([2-9]|1[0-3])$/ {ids[++n]=$1}
        END {for(i=0;i<n;i++) printf "%s%s",(i?" ":""),ids[1+(i+2*turn)%n]}')
    set -- $PR_ALL_EXITS
    PR_EXITS="$1${2:+ $2}"
}

pr_sweep_road() {   # rendered profile, current exit
    [ "$PR_PATH" != direct ] || return 6
    _pr_observation=$(pr_run "$PR_TURN" sh "$ENODIA_DIR/road.sh" probe-exits "$1" "$2" 2>/dev/null) || {
        case "$?" in 124) return 124 ;; 125) return 125 ;; *) return 6 ;; esac
    }
    [ -n "$_pr_observation" ] || return 6
    IFS="$PR_TAB" read -r _pr_observed _pr_binding _pr_cap _pr_label <<EOF
$_pr_observation
EOF
    [ "$_pr_observed" = "$2" ] && [ -n "$_pr_binding" ] || return 6
}

pr_verify() {
    pr_run "$PR_LIMIT" sh "$ENODIA_DIR/transport-awg.sh" try-reap verify >/dev/null 2>&1 || {
        case "$?" in 124) return 124 ;; 125) return 125 ;; *) return 4 ;; esac
    }
}

# Only the worker writes the next profile. The probe waits for its ACK before
# reading c1 again, so a speed request or control never queues behind a run.
pr_run_close() {
    [ -n "$_pr_runner" ] || return 0
    exec 6>&- 7<&-
    wait "$_pr_runner"; _pr_wait_rc=$?; _pr_runner=
    case "$_pr_wait_rc" in
        0|1) ;; # closing the ACK pipe ends try_each_verdict with 1
        8) [ "$1" = retry ] && return 8; return 5 ;;
        *) return "$_pr_wait_rc" ;;
    esac
    pr_verify
}

pr_run_row() {
    printf '%s\n' "$PR_TURN" > "$PR_DIR/until" || return 4
    if [ -z "$_pr_runner" ]; then
        # Open both ends before the fork. Only one writer survives on each pipe.
        exec 4<>"$PR_DIR/ack" 5<"$PR_DIR/ack" 6>"$PR_DIR/ack" 4>&-
        exec 4<>"$PR_DIR/out" 7<"$PR_DIR/out" 8>"$PR_DIR/out" 4>&-
        (exec 6>&- 7<&- >&8 8>&-; pr_try "$@" run) &
        _pr_runner=$!; _pr_seq=1
        exec 5<&- 8>&-
    else
        (printf '\n' >&6) 2>/dev/null || :
        _pr_seq=$((_pr_seq+1))
    fi
    while :; do
        if ! IFS="$PR_TAB" read -r -t 1 _pr_line _pr_hs _pr_curl _pr_trace _pr_ms <&7; then
            kill -0 "$_pr_runner" 2>/dev/null || break
            pr_check "$PR_TURN" && pr_list_tick || return "$?"
            continue
        fi
        [ "$_pr_line" = "=$_pr_seq" ] || continue
        : > "$PR_DIR/until"
        pr_check "$PR_TURN" || return "$?"
        pr_probe_verdict "$_pr_candidate" "$PR_LINK"; return "$?"
    done
    pr_run_close retry || return "$?"
    pr_check "$PR_TURN" || return "$?"
    return 4
}

pr_sweep_attempt() {  # candidate, path; read live ownership and road again after a yield
    while :; do
        _pr_binding=-; _pr_cap=; _pr_label=
        [ "$2" = 0 ] || pr_sweep_road "$1" "$2" || return "$?"
        [ -z "${3:-}" ] || [ "$_pr_binding:${_pr_cap:--}" = "$3:$4" ] || return 6
        _pr_initial_binding=$_pr_binding; _pr_initial_cap=$_pr_cap
        [ -n "$_pr_runner" ] || pr_key_free || return "$?"
        _pr_outcome=0
        if [ "${5:-}" = count ] && [ -n "$PR_LINK" ]; then
            pr_run_row "$2" "$_pr_cap" "$_pr_label" || _pr_outcome=$?
        else pr_try "$2" "$_pr_cap" "$_pr_label" || _pr_outcome=$?; fi
        [ "$_pr_outcome" = 8 ] || break
        [ -z "$PR_METER" ] || return 8
        [ "$6" != once ] || return 5
        while :; do
            pr_check "$PR_TURN" || { [ "$?" != 125 ] || return 125; return 5; }
            wd_tick_alive || break
            daemon_step
        done
    done
    case "$_pr_outcome" in
        0) ;;
        124|137|143)
            if [ "$PR_PHASE" = list ]; then [ -s "$PR_DIR/hit" ] || return "$_pr_outcome"
            else [ -s "$PR_DIR/handshake" ] || return "$_pr_outcome"; fi ;;
        *) return "$_pr_outcome" ;;
    esac
    if [ "$_pr_outcome" != 0 ] || [ -s "$PR_DIR/hit" ]; then
        [ -n "$_pr_runner" ] || pr_verify || return "$?"
    fi
    if [ "$2" != 0 ]; then
        # A replacement in the same slot must not inherit a pass or a miss.
        PR_TURN=$PR_LIMIT
        pr_sweep_road "$1" "$2" || return "$?"
        [ "$_pr_initial_binding:$_pr_initial_cap" = "$_pr_binding:$_pr_cap" ] || return 6
    fi
    if [ -s "$PR_DIR/hit" ]; then
        PR_TURN=$PR_LIMIT
        pr_key_free || return "$?"
    fi
    return 0
}

pr_sweep_phase() {  # phase, deadline to start a candidate, exit ids
    _pr_round=0
    while [ "$(uptime_s)" -lt "$2" ]; do
        pr_check "$2" || { [ "$?" = 124 ] && return 0; return 125; }
        _pr_item=$(pr_run "$2" pr_pick "$1" "$3" "$PR_CYCLE" "$((_pr_round % 2))") || {
            case "$?" in 124) return 0 ;; 125) return 125 ;; *) return 4 ;; esac
        }
        [ -n "$_pr_item" ] || return 0
        _pr_round=$((_pr_round+1))
        read -r _pr_row _pr_variant _pr_exit PR_PAIR _pr_ip _pr_peer _pr_p _pr_kind <<EOF
$_pr_item
EOF
        _pr_candidate=$PR_DIR/c1
        _pr_mode=mask
        case "$_pr_kind" in
            dns) _pr_i=$PR_TEMPLATE_DNS ;;
            quic) _pr_i=$PR_TEMPLATE_QUIC ;;
            quic2) _pr_i=$PR_TEMPLATE_QUIC2 ;;
            stun) _pr_i=$PR_TEMPLATE_STUN ;;
            own) _pr_mode=own; _pr_i=- ;;
            *) return 4 ;;
        esac
        _pr_recipe=$(pr_recipe "$_pr_kind")
        if [ "$_pr_mode:$_pr_i" = mask:- ]; then _pr_recipe=junk; fi
        pr_run "$2" awg_probe_render "$PR_DIR/source" "$_pr_p" "$_pr_mode" "$_pr_i" "$_pr_ip" "$_pr_peer" > "$_pr_candidate" || {
            case "$?" in 124) return 0 ;; 125) return 125 ;; *) return 4 ;; esac
        }
        PR_LIST=$PR_DIR/turn
        printf '%s\n' "$_pr_candidate" > "$PR_LIST" || return 4
        : > "$PR_DIR/handshake"; rm -f "$PR_DIR/hit"
        _pr_skip=0
        # A phase limits new candidates. Give a started turn room for setup, 2 s
        # to get a handshake and 8 s to carry on that same session.
        PR_TURN=$(( $(uptime_s) + 2 + PR_HANDSHAKE_WAIT + PR_DATA_WAIT ))
        [ "$PR_TURN" -le "$PR_SWEEP_END" ] || PR_TURN=$PR_SWEEP_END
        _pr_sweep_rc=0
        pr_sweep_attempt "$_pr_candidate" "$_pr_exit" || _pr_sweep_rc=$?
        case "$_pr_sweep_rc" in
            0)
                if [ -s "$PR_DIR/hit" ]; then return 0; fi
                read -r _pr_hs < "$PR_DIR/handshake" || _pr_hs=-
                _pr_mark=x; [ "$_pr_hs" != 1 ] || _pr_mark=h
                [ "$_pr_hs" != - ] || _pr_mark=s
                [ "$_pr_exit" = 0 ] || [ "$_pr_mark" = s ] || PR_ROAD_TRIED=1
                pr_mark "$_pr_row" "$_pr_variant" "$_pr_exit" "$_pr_mark" || return 14 ;;
            6)
                rm -f "$PR_DIR/hit"
                pr_mark "$_pr_row" 0 "$_pr_exit" s || return 14 ;;
            124) rm -f "$PR_DIR/hit"; return 0 ;;
            *) return "$_pr_sweep_rc" ;;
        esac
    done
}

pr_sweep_finish() {
    _pr_next=$(pr_run "$PR_LIMIT" pr_pick remaining "$PR_ALL_EXITS" "$PR_CYCLE") || return "$?"
    [ -z "$_pr_next" ] || return 124
}

pr_sweep() {
    _pr_start=$((PR_DEADLINE-90))
    PR_SWEEP_END=$((_pr_start+82))
    pr_sweep_plans || return "$?"
    PR_ROAD_TRIED=0; PR_EXITS=; PR_ALL_EXITS=
    pr_sweep_phase file "$((_pr_start+17))" '' || return "$?"
    [ ! -s "$PR_DIR/hit" ] || return 0
    pr_sweep_phase dns "$((_pr_start+30))" '' || return "$?"
    [ ! -s "$PR_DIR/hit" ] || return 0
    # Reserve the exit window even if direct attempts consumed their whole slice.
    _pr_roads_rc=0; pr_sweep_roads "$((_pr_start+44))" || _pr_roads_rc=$?
    case "$_pr_roads_rc" in 0|124) ;; *) return "$_pr_roads_rc" ;; esac
    if [ -n "$PR_EXITS" ]; then
        pr_sweep_phase exit "$((_pr_start+59))" "$PR_EXITS" || return "$?"
        [ ! -s "$PR_DIR/hit" ] || return 0
    fi
    pr_sweep_phase rest "$((_pr_start+72))" "$PR_EXITS" || return "$?"
    [ ! -s "$PR_DIR/hit" ] || return 0
    pr_sweep_finish
}

pr_direct_setting() {
    awk -F '\t' '$1=="H" && $8==0 && $16>=stamp {best=$0; stamp=$16}
        END {if(best) print best}' "$PR_DIR/previous" > "$PR_DIR/path" || return 4
    [ ! -s "$PR_DIR/path" ] || return 0
    printf 'P\tr1\tfile\t0\t51820\tmask\t-\t0\t-\t-\t-\t_\t-\tfresh\t-\t0\t0\tquic@%s\n' "$PR_SNI" > "$PR_DIR/path"
}

pr_rewalk_one() {
    _pr_exact=$(awk -F '\t' -v id="$PR_REWALK" '$2==id {print; exit}' "$PR_DIR/previous") || return 4
    if [ -n "$_pr_exact" ]; then pr_row_read "$_pr_exact"; fi
    if [ -z "$_pr_exact" ] || { [ "$PR_PATH" = direct ] && [ "${_pr_exit:-0}" != 0 ]; }; then
        pr_direct_setting || return "$?"
        pr_row_read "$(cat "$PR_DIR/path")"
    fi
    read -r _pr_row PR_PAIR _pr_ip _pr_peer < "$PR_DIR/order" || return 4
    pr_probe_row '' once && pr_list_verdict 0
}


pr_rewalk_path() {
    _pr_prior=$(awk -F '\t' '
        FILENAME==ARGV[1] {split($0,p," "); wanted["r" p[1]]=1; next}
        $1=="H" {
            if(wanted[$2] && (!hit || $16>stamp)) {hit=$0; stamp=$16}
            if(!control || $16>latest) {control=$0; latest=$16}
        }
        END {if(hit) print hit; else if(control) print "control\n" control}
    ' "$PR_DIR/order" "$PR_DIR/previous") || return 4
    [ -n "$_pr_prior" ] || return 6
    case "$_pr_prior" in control"$LBL_NL"*) printf '%s\n' "${_pr_prior#*"$LBL_NL"}" > "$PR_DIR/path"; return ;; esac
    pr_row_read "$_pr_prior"; _pr_row=${_pr_id#r}
    pr_pair_read "$PR_PAIR" "$_pr_id" && pr_probe_row || return "$?"
    if [ ! -s "$PR_DIR/hit" ]; then
        pr_list_verdict 0 && mv "$PR_DIR/found" "$PR_DIR/route-miss" && : > "$PR_DIR/found" || return 4
        return 6
    fi
}

pr_search() {
    _pr_roads=; _pr_exit=0; _pr_binding=-; _pr_label=; _pr_cap=
    pr_run "$PR_LIMIT" pr_make_list || return "$?"
    # Keep the original file's port first, even if a request on it hangs.
    _pr_primary_end=$(( $(uptime_s) + 24 ))
    [ "$_pr_primary_end" -le "$PR_LIMIT" ] || _pr_primary_end=$PR_LIMIT
    pr_turn primary "$_pr_primary_end" 0 '' '' || return "$?"
    [ ! -s "$PR_DIR/hit" ] || return 0
    if [ "$PR_PATH" != direct ] && [ -f "$ENODIA_DIR/road.sh" ]; then
        _pr_roads=$(pr_run "$PR_LIMIT" sh "$ENODIA_DIR/road.sh" probe-exits "$PR_DIR/source" 2>/dev/null) || {
            case "$?" in 124) return 124 ;; 125) return 125 ;; *) return 4 ;; esac
        }
    fi
    pr_roads first || return "$?"
    [ ! -s "$PR_DIR/hit" ] || return 0
    _pr_exit=0; _pr_binding=-; _pr_label=; _pr_cap=
    pr_turn alternate "$PR_LIMIT" 0 '' '' || return "$?"
    [ ! -s "$PR_DIR/hit" ] || return 0
    pr_roads rest
}

# Retained rows use PL3 so a reader predating retention cannot save them.
# Only H is proven. A 2.0 reader skips Q (handshake), S (silent), D (no data)
# and B (pick), so give it a scan from 1 and no C for unfinished proofs.
pr_restore() {
    pr_result_read && [ "$_pr_job" = "$1" ] && [ "$(uptime_s)" -lt "$_pr_expiry" ] &&
        [ "$_pr_hash" = "$PR_SOURCE_HASH" ] && [ "$_pr_revision" = "$PR_CATALOG_REV" ] || return 1
    PR_EXPIRY=$_pr_expiry PR_REPATHS=$_pr_repaths PR_CYCLE=$_pr_cycle PR_MORE=$_pr_more
    if [ "$_pr_format" = PL3 ]; then PR_STALL=$_pr_next; fi
    PR_PATH=${_pr_job_path:-fallback}
    awk -F '\t' -v dir="$PR_DIR" '
        $1~/^[HQSD]$/ {print > (dir "/found")}
        $1=="B" && $2~/^r[0-9]+$/ {print $2 > (dir "/pick")}
        $1=="L" {print substr($0,3) > (dir "/ledger")}
        $1=="P" {print "H" substr($0,2) > (dir "/path")}
        $1=="R" {print $2 > (dir "/rewalk")}
    ' "$PR_RESULT" && PR_CONTINUED=$1
}

pr_write_result() {
    _pr_format=PL2 _pr_cursor=1
    if [ "$PR_PERSIST" = 1 ]; then _pr_format=PL3 _pr_cursor=${PR_STALL:-0}; fi
    printf '%s %s %s %s %s %s %s %s %s%s\n' "$_pr_format" "$PR_JOB" "$PR_EXPIRY" "$PR_SOURCE_HASH" "$PR_CATALOG_REV" "$PR_CYCLE" "$_pr_cursor" "$PR_REPATHS" "$PR_MORE" "${PR_PATH:+ $PR_PATH}" &&
        { [ ! -s "$PR_DIR/pick" ] || sed "s/^/B$PR_TAB/" "$PR_DIR/pick"; } &&
        { [ -z "${PR_REWALK:-}" ] || printf 'R\t%s\n' "$PR_REWALK"; } &&
        cat "$PR_DIR/found" &&
        { [ ! -s "$PR_DIR/previous" ] || sed "s/^/O$PR_TAB/" "$PR_DIR/previous"; } &&
        sed 's/^./P/' "$PR_DIR/path" &&
        awk -F '\t' "$PR_CHECKED_AWK"'checked() && $1!="Q" {print "C\t" $2}' "$PR_DIR/found" &&
        sed "s/^/L$PR_TAB/" "$PR_DIR/ledger"
}

pr_publish() { lbl_commit_out_as "$PR_DIR/result" "$PR_RESULT" pr_write_result; }
pr_find_row() {   # empty id selects the first hit for the original panel
    awk -F '\t' -v id="$1" -v link="$3" -v active="$4" -v retained="$5" '
        function eligible(tag, row, state) {
            return (tag=="H" || (link=="link" && tag=="Q")) && (state!="stale" || ((retained=="PL3" || retained==1) && tag=="H" && id!="")) && (id=="" || row==id)
        }
        $1~/^[HQSD]$/ {replaced[$2]=1; if(eligible($1,$2,$14)) {print; found=1; exit}}
        $1=="O" && !active && !old && !replaced[$3] && eligible($2,$3,$15) {old=substr($0,3)}
        END {if(!found && old) {print old; found=1}; exit !found}
    ' "$2"
}
pr_row_read() {
    IFS="$PR_TAB" read -r _pr_tag _pr_id PR_PAIR _pr_ms _pr_p _pr_mode _pr_i _pr_exit _pr_binding _pr_cap _pr_rate _pr_row_name _pr_row_country _pr_proof _pr_rate_service _pr_measured _pr_metered _pr_recipe _pr_saved _pr_verified _pr_direct_path _pr_rate_uptime _pr_speed_error <<EOF
$1
EOF
}

pr_found_json() {   # rows, optional server count (0 reads it from the PL2 ledger)
    LC_ALL=C awk -F '\t' -v total="$2" -v dataset="$3" "$PR_CHECKED_AWK"'
    $1=="L" {servers++}
    $1~/^[HQSDN]$/ {
        fresh=checked(); count+=fresh
        printf "%s{\"id\":\"%s\",\"pair\":\"%s\",\"country\":\"%s\",\"ms\":%s", n++ ? "," : "[",$2,$3,$13=="-" ? "" : $13,$1=="N" ? "null" : $4+0
        speedError=$23!="" ? $23 : $11
        if (speedError=="busy" || speedError=="memory") printf ",\"speed_busy\":true"
        if ($11~/^[0-9]+([.][0-9]+)?$/) printf ",\"speed\":%s", $11
        if ($15!="" && $15!="-") printf ",\"speed_source\":\"%s\"", $15
        if (dataset) {
            if ($16>0) {
                printf ",\"measuredAt\":%.0f", $16
                if ($1~/^[HQD]$/) printf ",\"handshakeAt\":%.0f", $16
                if ($1=="H") printf ",\"httpsAt\":%.0f", $16
            }
            if ($17>0) printf ",\"speedAt\":%.0f", $17
            if ($18!="") printf ",\"maskRecipe\":\"%s\"", $18
            printf ",\"answered\":%s,\"https\":%s,\"saved\":%s,\"ip\":\"%s\"", $1=="N"?"null":$1=="S"?"false":"true", $1=="H"?"true":$1=="D"?"false":"null", $19+0?"true":"false", $24
        }
        if (speedError~/^(memory|inuse|daemon|limit|handshake|https|meter)$/) printf ",\"speed_error\":\"%s\"", speedError
        if (!fresh && $1!="N") printf ",\"stale\":true"
        if ($1!="H") printf ",\"probe\":\"%s\"", $1
        printf ",\"exit\":%d,\"name\":\"%s\",\"port\":%d,\"mask\":\"%s\"", $8,substr($12,2),$5,$6
        printf "}"
    } END {
        printf "%s", n ? "]" : "[]"
        if (total!="") printf ",\"checked\":%d,\"servers\":%d",count,total?total:servers?servers:1
        print ""
    }' "$1"
}

pr_saved_index() {
    set -- "$ENODIA_STATE"/configs/*.conf
    [ -f "$1" ] || set -- /dev/null
    _pr_via=$ENODIA_STATE/.cfg-via
    [ -f "$_pr_via" ] || _pr_via=/dev/null
    LC_ALL=C awk '
        FILENAME==ARGV[1] {if($1=="PrivateKey") client=$3; next}
        FILENAME==ARGV[2] && ARGV[2]!="/dev/null" {if(index($1,"awg/")==1) via[substr($1,5)]=$2; next}
        function profile() {
            if(origin && client!="" && private==client && endpoint!="" && peer!="" && recipe!="")
                print endpoint,peer,via[name]+0,recipe,binding
            origin=private=endpoint=peer=recipe=binding=""
        }
        FNR==1 {profile(); name=FILENAME; sub(/^.*\//,"",name); sub(/\.conf$/,"",name)}
        /^# enodia-origin: proton$/ {origin=1}
        /^# enodia-proton-path: / {recipe=$3; binding=$4}
        $1=="PrivateKey" {private=$3} $1=="PublicKey" {peer=$3} $1=="Endpoint" {endpoint=$3}
        END {profile()}
    ' "$PR_DIR/source" "$_pr_via" "$@"
}

pr_ui_rows() {
    if [ ! -f "$PR_DIR/saved" ] || [ "$ENODIA_STATE/configs" -nt "$PR_DIR/saved" ] || [ "$ENODIA_STATE/.cfg-via" -nt "$PR_DIR/saved" ]; then
        lbl_commit_out "$PR_DIR/saved" pr_saved_index || return 4
    fi
    LC_ALL=C awk -F '\t' '
        BEGIN {OFS=FS}
        FILENAME==ARGV[1] {split($0,p," "); name[FNR]=p[1]; endpoint[FNR]=p[2]; key[FNR]=p[3]; next}
        FILENAME==ARGV[2] || FILENAME==ARGV[3] {if($1~/^[HQSD]$/) rows[substr($2,2)+0]=$0; next}
        {split($0,p," "); saved[p[1],p[2],p[3],p[4],p[5]]=1}
        END {
            for(i=1;i in name;i++) {
                if(i in rows) $0=rows[i]
                else $0="N\tr" i "\t" name[i] "\t0\t0\t\t-\t0\t-\t-\t-\t_\t" (i==1?"-":substr(name[i],1,2))
                $19=((endpoint[i] ":" $5 SUBSEP key[i] SUBSEP $8 SUBSEP $18 SUBSEP $9) in saved)
                $24=endpoint[i]
                print
            }
        }' "$PR_DIR/pairs" "$PR_DIR/previous" "$PR_DIR/found" "$PR_DIR/saved" | pr_found_json - '' dataset
}

pr_top() (
    _pr_top_hit=$(pr_find_row '' "${1:-$PR_DIR/found}") || exit 0
    pr_row_read "$_pr_top_hit"
    printf ',"exit":%s,"name":"%s","port":%s,"mask":"%s","pair":"%s"' "$_pr_exit" "${_pr_row_name#_}" "$_pr_p" "$_pr_mode" "$PR_PAIR"
)

# While no path is known: how many servers this round has asked. Round 2 starts when every server was asked once.
pr_asked() {
    [ ! -s "$PR_DIR/path" ] && [ -s "$PR_DIR/ledger" ] || return 0
    awk '{skipped=/s/; c=gsub(/[hx]/,""); if (!c && skipped) c=1; if (NR==1 || c<low) low=c; n[c]++}
        END {printf ",\"asked\":%d,\"round\":%d", NR-n[low], low+1}' "$PR_DIR/ledger"
}

pr_show() {
    _pr_phase=; _pr_more_json=
    [ "$1" != running ] || _pr_phase=",\"phase\":\"$PR_PHASE\""
    [ "$1" = running ] || [ "$PR_MORE" != 1 ] || _pr_more_json=',"more":true'
    _pr_scope_total=$PR_TOTAL
    # A repeated check asks a part of the list. A resumed turn drops the servers already done from its order, so both count.
    if [ -n "$PR_REWALK" ] && [ -f "$PR_DIR/order" ]; then
        _pr_scope_total=$(awk -F '\t' "$PR_CHECKED_AWK"'
            FILENAME==ARGV[1] {split($0,p," "); id["r" p[1]]; next}
            checked() {id[$2]}
            END {for (k in id) n++; print n ? n : 1}' "$PR_DIR/order" "$PR_DIR/found") || return 4
    fi
    _pr_found=$(pr_found_json "$PR_DIR/found" "$_pr_scope_total") || return 4
    _pr_dataset=
    if [ "${PR_PERSIST:-0}" = 1 ]; then _pr_dataset=",\"rows\":$(pr_ui_rows)"; fi
    if [ "$PR_PERSIST" = 1 ] && [ -n "${PR_CONTINUED:-}" ] && [ "$PR_CONTINUED" != "$PR_JOB" ]; then
        _pr_more_json="$_pr_more_json,\"continued\":\"$PR_CONTINUED\""
    fi
    if [ "$PR_PATH:$PR_PERSIST" = direct:1 ] && awk -F '\t' '
        $1~/^[HQD]$/ {answered=1} FILENAME==ARGV[2] && $1=="S" {silent++}
        END {exit (answered || silent<40)}
    ' "$PR_DIR/previous" "$PR_DIR/found"; then
        _pr_more_json="$_pr_more_json,\"offerExits\":true"
        case "${2:-}" in *',"msg":'*) ;; *) _pr_more_json="$_pr_more_json,\"msg\":\"Напрямую пока нет ответа\"" ;; esac
    fi
    if [ "${PR_STORE_ERROR:-0}" = 1 ]; then _pr_dataset="$_pr_dataset,\"persistError\":true"; fi
    pr_put "$1" "${2:-}$_pr_phase$_pr_dataset,\"found\":$_pr_found$(pr_asked)$_pr_more_json$PR_LIST_INFO"
}

pr_live_direct() { sh "$ENODIA_DIR/transport-awg.sh" try-direct-path "${_pr_ip:-$PR_OWN_IP}" 2>/dev/null; }

pr_hit() {
    read -r _pr_delay < "$PR_DIR/ms" || _pr_delay=0
    case "$_pr_delay" in ''|*[!0-9]*) _pr_delay=0 ;; esac
    _pr_safe_name=$(printf '%s' "$_pr_label" | jtxt 160)
    _pr_country=${PR_PAIR%${PR_PAIR#??}}
    [ "$PR_PAIR" != file ] || _pr_country=${PR_FILE_COUNTRY:--}
    _pr_stamp=$(date +%s); _pr_proved=0; _pr_live_path=-
    if [ "${1:-H}" = H ]; then
        _pr_proved=$(uptime_s)
        [ "$_pr_exit" != 0 ] || _pr_live_path=$(pr_live_direct) || _pr_live_path=-
    elif [ "${1:-H}:$_pr_tag" = D:Q ] && [ "${_pr_hs:-}" = 0 ]; then
        _pr_delay=$_pr_ms _pr_stamp=$_pr_measured
    fi
    _pr_hit_line=$(printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t-\t_%s\t%s\tfresh\t-\t%s\t0\t%s\t0\t%s\t%s' "${1:-H}" \
        "r$_pr_row" "$PR_PAIR" "$_pr_delay" "$_pr_p" "$_pr_mode" "$_pr_i" "$_pr_exit" "$_pr_binding" "${_pr_cap:--}" "$_pr_safe_name" "$_pr_country" "$_pr_stamp" "${_pr_recipe:-$_pr_mode}" "$_pr_proved" "${_pr_live_path:--}")
    _pr_old_rows=/dev/null; [ ! -s "$PR_DIR/previous" ] || _pr_old_rows=$PR_DIR/previous
    printf '%s\n' "$_pr_hit_line" | lbl_commit_out "$PR_DIR/found" awk -F '\t' '
        BEGIN {OFS=FS}
        NR==1 {hit=$0; id=$2; split(hit,h,FS); next}
        FILENAME==ARGV[2] {
            if($2==id) keep_rate()
            next
        }
        function keep_rate() {
            if(h[1]~/^[HQ]$/ && $5==h[5] && $8==h[8] && $9==h[9] && $10==h[10] && $18==h[18] && $21==h[21] && $17+0>0) {
                rate=$11; source=$15; timestamp=$17; recent=$22+0
                $0=hit; $11=rate; $15=source; $17=timestamp; $22=recent; hit=$0
            }
        }
        $2==id {keep_rate(); $0=hit; replaced=1} {print} END {if(!replaced) print hit}
    ' - "$_pr_old_rows" "$PR_DIR/found" && _pr_dirty=1 PR_PROGRESS=1
}

pr_pair_read() {   # labels can repeat, so also match the row index
    _pr_lookup=$(awk -v pair="$1" -v row="${2#r}" '$1==pair && (!row || row==NR) {print $2,$3; found=1; exit} END {exit !found}' "$PR_DIR/pairs") || return 4
    read -r _pr_ip _pr_peer <<EOF
$_pr_lookup
EOF
}

pr_probe_row() {   # same port/mask/exit/binding as the proven row, one attempt
    _pr_expected_binding=$_pr_binding; _pr_expected_cap=${_pr_cap:--}
    if [ "$_pr_exit:$_pr_expected_binding" != 0:- ] && [ "$_pr_expected_binding" = - ]; then _pr_expected_binding=; fi
    pr_row_mask || return "$?"
    _pr_candidate=$PR_DIR/c1
    PR_TURN=$(( $(uptime_s) + 2 + PR_HANDSHAKE_WAIT + PR_DATA_WAIT ))
    [ -z "$PR_METER" ] || PR_TURN=$((PR_TURN+15))
    [ "$PR_TURN" -le "$PR_SWEEP_END" ] || PR_TURN=$PR_SWEEP_END
    PR_LIST=$PR_DIR/turn; _pr_skip=0
    printf '%s\n' "$_pr_candidate" > "$PR_LIST" || return 4
    : > "$PR_DIR/handshake" && rm -f "$PR_DIR/hit" "$_pr_candidate.rate" || return 4
    pr_run "$PR_TURN" awg_probe_render "$PR_DIR/source" "$_pr_p" "$_pr_mode" "$_pr_i" "$_pr_ip" "$_pr_peer" > "$_pr_candidate" || return "$?"
    pr_sweep_attempt "$_pr_candidate" "$_pr_exit" "$_pr_expected_binding" "$_pr_expected_cap" "$1" "$2" && return 0
    _pr_row_rc=$?
    if [ "$_pr_row_rc" = 9 ] && [ "$2" != once ]; then
        pr_verify || return "$?"
        pr_sweep_attempt "$_pr_candidate" "$_pr_exit" "$_pr_expected_binding" "$_pr_expected_cap" "$1"
        return "$?"
    fi
    return "$_pr_row_rc"
}

pr_list_verdict() {
    if [ -s "$PR_DIR/hit" ]; then
        if [ "$1" = 1 ]; then pr_hit Q; else pr_hit; fi
    else
        read -r _pr_hs < "$PR_DIR/handshake" || return 4
        case "$_pr_hs:$_pr_tag" in
            0:Q) pr_hit D ;;
            0:*) : > "$PR_DIR/ms" && pr_hit S ;;
            1:*) pr_hit D ;;
            *) return 4 ;;
        esac
    fi
}

pr_path_controls() {
    # Check up to three known endpoints on this path. If only one is known,
    # give it a second chance before spending another path-discovery turn.
    pr_row_read "$(cat "$PR_DIR/path")"
    _pr_controls=$(awk -F '\t' -v p="$_pr_p" -v mode="$_pr_mode" -v i="$_pr_i" -v e="$_pr_exit" -v b="$_pr_binding" '
        $1=="H" && $5==p && $6==mode && $7==i && $8==e && $9==b && $14!="stale" && !seen[$2]++ {
            print; if (++n==1) first=$0; if (n==3) exit
        }
        END {if(n==1) print first}
    ' "$PR_DIR/path" "$PR_DIR/found")
    while IFS= read -r _pr_control; do
        [ -n "$_pr_control" ] || continue
        pr_row_read "$_pr_control"
        pr_pair_read "$PR_PAIR" "$_pr_id" || return 4
        _pr_control_rc=0; pr_probe_row || _pr_control_rc=$?
        case "$_pr_control_rc" in
            0) [ ! -s "$PR_DIR/hit" ] || return 0 ;;
            6) ;; *) return "$_pr_control_rc" ;;
        esac
    done <<EOF
$_pr_controls
EOF
    return 6
}

pr_invalidate_path() {
    # Keep discovery order, but withdraw every proof from the failed path.
    # The next sweep checks those rows and earlier misses on the new path.
    lbl_commit_out "$PR_DIR/found" awk -F '\t' '
        BEGIN {OFS=FS}
        NR==1 {p=$5; mode=$6; i=$7; e=$8; b=$9; cap=$10; next}
        $5==p && $6==mode && $7==i && $8==e && $9==b && $10==cap {$14="stale"}
        {print}
    ' "$PR_DIR/path" "$PR_DIR/found" && : > "$PR_DIR/path"
}

pr_list() {
    PR_PHASE=list
    PR_LINK=1
    mkfifo "$PR_DIR/ack" "$PR_DIR/out" || return 4
    : > "$PR_DIR/pending" &&
        awk -F '\t' -v c="$PR_DIR/c1" -v pending="$PR_DIR/pending" "$PR_CHECKED_AWK"'
            FILENAME==ARGV[1] {if (checked()) seen[$2]=1; next}
            {print c; split($0,row," "); if (!seen["r" row[1]]) print > pending}
        ' "$PR_DIR/found" "$PR_DIR/order" > "$PR_DIR/rows" || return 4
    _pr_list_status=0; pr_list_rows 9< "$PR_DIR/pending" || _pr_list_status=$?
    pr_run_close || return "$?"
    return "$_pr_list_status"
}

pr_list_snapshot() {
    _pr_published=$_pr_check_now _pr_dirty=0
    pr_publish && pr_show running "$(pr_top)" || return 4
}

pr_list_tick() {
    [ "$_pr_dirty" != 1 ] || [ "$_pr_check_now" -le "$_pr_published" ] || pr_list_snapshot
}

pr_list_road() {
    pr_run_close || return "$?"
    _pr_control_result=0; pr_path_controls || _pr_control_result=$?
    [ "$_pr_control_result" = 6 ] || return "$_pr_control_result"
    pr_invalidate_path || return 4
    [ "$PR_REPATHS" -lt 2 ] || return 6
    PR_REPATHS=$((PR_REPATHS+1))
    pr_reset_ledger || return 4
    return 124
}

pr_walk_probe() {
    _pr_walk_link=1
    if [ -n "$PR_REWALK" ]; then
        _pr_walk_prior=$(awk -F '\t' -v row="r$_pr_row" '$2==row && $1~/^[HQD]$/ {print; exit}' "$PR_DIR/previous") || return 4
        if [ -n "$_pr_walk_prior" ]; then
            _pr_walk_setting="$_pr_exit:$_pr_p:$_pr_recipe"
            pr_row_read "$_pr_walk_prior"
            if [ "$_pr_exit:$_pr_p:$_pr_recipe" != "$_pr_walk_setting" ]; then
                pr_run_close || return "$?"
                # This setting can ride another exit. Keep the shared list
                # runner attached to the control path for the rest of the walk.
                _pr_walk_rc=0; pr_probe_row || _pr_walk_rc=$?
                case "$_pr_walk_rc" in
                    0) if [ -s "$PR_DIR/hit" ]; then _pr_walk_link=0; return 0; fi ;;
                    6) ;; *) return "$_pr_walk_rc" ;;
                esac
            fi
            pr_row_read "$1"
            PR_PAIR=$2
        fi
    fi
    pr_probe_row count
}

pr_list_rows() {
    _pr_streak=0; _pr_interval=3; _pr_refused=; _pr_published=-1; _pr_dirty=1
    IFS= read -r _pr_path < "$PR_DIR/path" || return 4
    while :; do
        pr_check "$PR_SWEEP_END" || return "$?"
        pr_list_tick || return 4
        pr_speed_pending || {
            _pr_list_rc=$?; [ "$_pr_list_rc" = 6 ] || return "$_pr_list_rc"
            pr_list_road || return "$?"
        }
        pr_row_read "$_pr_path"
        if ! read -r _pr_row PR_PAIR _pr_ip _pr_peer <&9; then
            if [ "$PR_LINK" = 1 ]; then pr_run_close || return "$?"; PR_LINK=0; pr_list_snapshot || return 4; fi
            _pr_pick=; [ ! -s "$PR_DIR/pick" ] || read -r _pr_pick < "$PR_DIR/pick"
            _pr_next_q=$(awk -F '\t' -v id="$_pr_pick" -v refused="$_pr_refused" '$1=="Q" && $14!="stale" && !index(refused," "$2" ") {
                if ($2==id) {best=$0; exit}
                if (!best || $4+0<ms) {best=$0; ms=$4+0}
            } END {print best}' "$PR_DIR/found") || return 4
            [ -n "$_pr_next_q" ] || break
            pr_row_read "$_pr_next_q"; _pr_row=${_pr_id#r}
            pr_pair_read "$PR_PAIR" "$_pr_id" || return 4
        fi
        _pr_list_rc=0; _pr_walk_link=$PR_LINK
        if [ "$PR_LINK" = 1 ]; then pr_walk_probe "$_pr_path" "$PR_PAIR" || _pr_list_rc=$?
        else pr_probe_row count || _pr_list_rc=$?; fi
        if [ "$_pr_list_rc:$_pr_tag" = 0:Q ] && [ ! -s "$PR_DIR/hit" ]; then
            pr_probe_row count || _pr_list_rc=$?
        fi
        case "$_pr_list_rc" in
            0) pr_list_verdict "$_pr_walk_link" || return "$?"
               if [ -s "$PR_DIR/hit" ]; then _pr_streak=0; _pr_interval=3; continue; fi
               _pr_streak=$((_pr_streak+1)); [ "$_pr_streak" -ge "$_pr_interval" ] || continue ;;
            6) _pr_refused="$_pr_refused r$_pr_row " ;;
            *) return "$_pr_list_rc" ;;
        esac
        [ "$PR_PATH:$PR_PERSIST" != direct:1 ] || continue
        pr_list_road || return "$?"
        _pr_streak=0; [ "$_pr_interval" -ge 12 ] || _pr_interval=$((_pr_interval*2))
    done
    pr_list_snapshot
}

pr_worker() {
    PR_DIR=$PR_WORK$$
    pr_lock 2 || return 1
    if ! pr_owner || [ "$PR_OWNER" != "$$" ] || [ "$(cat "$1/job" 2>/dev/null)" != "$PR_JOB" ] || ! mv "$1" "$PR_DIR"; then
        pr_unlock; return 1
    fi
    pr_unlock
    trap 'rm -rf "$PR_DIR"' EXIT
    trap 'exit 1' HUP INT TERM PIPE
    PR_DEADLINE=$2; PR_PREVIOUS=$3; PR_SPEED_ONLY=$4
    PR_REWALK= PR_REWALK_REV= PR_CONTINUED=
    [ ! -s "$PR_DIR/rewalk" ] || read -r PR_REWALK PR_REWALK_REV < "$PR_DIR/rewalk"
    PR_LIMIT=$((PR_DEADLINE - 4))
    PR_SWEEP_END=$((PR_DEADLINE - PR_EXIT_ROOM))
    PR_REF=$(proc_start_id "$$") || { pr_put error; return 1; }
    daemon_step_init
    PR_LIST_INFO= PR_CATALOG_REV=- PR_PAIR= PR_METER= PR_PHASE=path
    PR_MORE=0 PR_ROAD_TRIED=0 PR_TOTAL=1 PR_CYCLE=0 PR_REPATHS=0 _pr_roads=
    PR_STALL=0 PR_PROGRESS=0
    PR_CAN_RESUME=0 PR_FILE_ONLY=0 PR_FILE_COUNTRY=
    PR_EXPIRY=$(( $(uptime_s) + 1800 ))
    for _pr_empty in found path ledger previous; do : > "$PR_DIR/$_pr_empty" || return 4; done
    _pr_setup_rc=0
    pr_source_identity && PR_SOURCE_HASH=$(pr_run "$PR_LIMIT" pr_source_sha "$PR_DIR/source") &&
        _pr_pub=$(pr_run "$PR_LIMIT" pr_pubkey) || _pr_setup_rc=$?
    PR_PERSIST=0
    if pr_source_present && cmp -s "$PR_DIR/source" "$PR_SOURCE"; then PR_PERSIST=1 PR_EXPIRY=999999999; fi
    if [ "$_pr_setup_rc" = 0 ] && [ -z "$_pr_pub" ]; then _pr_setup_rc=4; fi
    if [ "$_pr_setup_rc" != 0 ]; then
        [ -n "$PR_SPEED_ONLY" ] || pr_finish "$_pr_setup_rc"
        return "$_pr_setup_rc"
    fi
    if [ -n "$PR_SPEED_ONLY" ]; then pr_speed_worker; return; fi
    _pr_rc=0; pr_discover || _pr_rc=$?
    pr_finish "$_pr_rc"
}

pr_discover() {
    _pr_prepare_rc=0; pr_sweep_prepare || _pr_prepare_rc=$?
    case "${PR_REWALK_REV:-}" in ''|-|"$PR_CATALOG_REV") ;; *) return 14 ;; esac
    PR_LIST_INFO=",\"catalogue\":\"$PR_CATALOG_STATE\",\"date\":$PR_CATALOG_DATE"
    case "$_pr_prepare_rc" in
        0)
            pr_kept_rows > "$PR_DIR/previous" || :; pr_sites
            [ -n "$PR_REWALK" ] || [ ! -s "$PR_DIR/rewalk" ] || read -r PR_REWALK < "$PR_DIR/rewalk"
            if [ -n "$PR_REWALK" ]; then
                pr_rewalk_order || return 4
                [ -s "$PR_DIR/order" ] || return 0
            fi ;;
        1)
            PR_PAIR=; PR_CATALOG_REV=-
            if [ "$PR_PERSIST" = 1 ] && [ "$PR_CATALOG_STATE" != psk ]; then
                if pr_catalogue retained; then PR_TOTAL=$(wc -l < "$PR_DIR/pairs"); fi
            fi
            pr_kept_rows > "$PR_DIR/previous" || :
            pr_sites
            if [ -n "$PR_REWALK" ]; then
                sed -n '1s/^/1 /p' "$PR_DIR/pairs" > "$PR_DIR/order" && pr_rewalk_order || return 4
                [ -s "$PR_DIR/order" ] || return 0
                case "$PR_REWALK" in r*) pr_rewalk_one; return "$?" ;; esac
            fi
            [ -z "$PR_PREVIOUS" ] || pr_restore "$PR_PREVIOUS" || return 12
            PR_MORE=0; PR_FILE_ONLY=1
            [ -z "$PR_PREVIOUS" ] || pr_publish || return 4
            pr_search || return "$?"
            [ -s "$PR_DIR/hit" ] || return 6
            read -r _pr_file_hit < "$PR_DIR/hit"
            pr_plan_read "$_pr_file_hit" || return 4
            _pr_recipe=$(sed -n "${_pr_file_hit##*/c}p" "$PR_DIR/recipes")
            PR_TURN=$PR_LIMIT; pr_key_free || return "$?"
            if [ "$_pr_exit" != 0 ]; then
                _pr_file_binding=$_pr_binding; _pr_file_cap=$_pr_cap
                awg_probe_render "$PR_DIR/source" "$_pr_p" "$_pr_mode" "$_pr_i" > "$PR_DIR/c1" || return 4
                pr_sweep_road "$PR_DIR/c1" "$_pr_exit" || return "$?"
                [ "$_pr_file_binding:$_pr_file_cap" = "$_pr_binding:$_pr_cap" ] || return 6
            fi
            _pr_row=1; PR_PAIR=file
            pr_hit; return "$?" ;;
        *) return "$_pr_prepare_rc" ;;
    esac
    case "$PR_REWALK" in r*) pr_rewalk_one; return "$?" ;; esac
    PR_CAN_RESUME=1; PR_MORE=0
    [ -z "$PR_PREVIOUS" ] || pr_publish || return 4
    if [ ! -s "$PR_DIR/path" ]; then
        if [ "$PR_PATH:$PR_PERSIST" = direct:1 ]; then pr_direct_setting || return "$?"
        else
            _pr_walk_rc=6
            if [ -n "$PR_REWALK" ]; then _pr_walk_rc=0; pr_rewalk_path || _pr_walk_rc=$?; fi
            case "$_pr_walk_rc" in 0) ;; 6) pr_sweep || return "$?" ;; *) return "$_pr_walk_rc" ;; esac
        fi
        if [ ! -s "$PR_DIR/path" ]; then
            [ -s "$PR_DIR/hit" ] || return 6
            pr_hit || return 4
            printf '%s\n' "$_pr_hit_line" > "$PR_DIR/path" || return 4
            pr_publish || return 4
        fi
    fi
    pr_list
}

pr_finish() {
    _pr_end_rc=$1
    if ! pr_cancel_work "$PR_DIR" done; then
        case "$(cat "$PR_DIR/decision" 2>/dev/null)" in
            yield) _pr_end_rc=5; [ "${PR_FILE_ONLY:-0}" != 1 ] || PR_CAN_RESUME=1 ;;
            *) _pr_end_rc=stop ;;
        esac
    fi
    if [ "$_pr_end_rc" = 6 ] && [ ! -s "$PR_DIR/path" ] && [ ! -s "$PR_DIR/found" ] && [ -s "$PR_DIR/route-miss" ]; then
        mv -f "$PR_DIR/route-miss" "$PR_DIR/found" || return 4
    fi
    # A carrier can take the probe before a resumed turn has read the
    # catalogue. Transfer the previous snapshot, which start matched to
    # this upload. The next probing turn still has to verify its revision.
    case "$_pr_end_rc:$PR_CAN_RESUME" in
        stop:0|5:0|124:0|137:0|143:0)
            if [ -n "$PR_PREVIOUS" ] && pr_result_read && [ "$_pr_job" = "$PR_PREVIOUS" ]; then
                PR_SOURCE_HASH=${PR_SOURCE_HASH:-$_pr_hash}; PR_CATALOG_REV=$_pr_revision
                if pr_restore "$PR_PREVIOUS"; then
                    PR_TOTAL=$(wc -l < "$PR_DIR/ledger")
                    [ "$PR_TOTAL" -gt 0 ] || PR_TOTAL=1
                    PR_CAN_RESUME=1
                fi
            fi ;;
    esac
    _pr_extra=$(pr_top)
    case "$_pr_end_rc" in
        0) _pr_end=done ;;
        stop) _pr_end=stopped ;;
        5|10) _pr_end=busy ;;
        7) _pr_end=memory ;;
        9) _pr_end=error; _pr_extra="$_pr_extra,\"msg\":\"$PR_DAEMON_MSG\"" ;;
        11) _pr_end=inuse; _pr_extra=$(pr_inuse) ;;
        12) _pr_end=expired ;;
        14) _pr_end=error; _pr_extra="$_pr_extra,\"msg\":\"Список обновился. Выберите сервер снова.\"" ;;
        124|137|143) _pr_end=timeout ;;
        6) if [ "$PR_PATH" = direct ] || [ -n "$_pr_roads" ] || [ "$PR_ROAD_TRIED" = 1 ] || [ -s "$PR_DIR/found" ]; then
               _pr_end=noanswer; else _pr_end=noexit; fi ;;
        *) _pr_end=error ;;
    esac
    case "$_pr_end:${PR_CAN_RESUME:-0}" in
        busy:1|memory:1|timeout:1) PR_MORE=1 ;;
        *) PR_MORE=0; _pr_finish_exp=$(( $(uptime_s) + 600 ))
           [ "${PR_PERSIST:-0}" != 1 ] || _pr_finish_exp=999999999
           [ "$PR_EXPIRY" -le "$_pr_finish_exp" ] || PR_EXPIRY=$_pr_finish_exp ;;
    esac
    if [ "${PR_PROGRESS:-0}" = 1 ]; then PR_STALL=0; else PR_STALL=$((PR_STALL+1)); fi
    if [ "$PR_STALL" -ge 3 ] || [ "$PR_CYCLE" -ge 80 ]; then PR_MORE=0; fi
    if [ "$_pr_end_rc" != stop ] && pr_speed_read "$PR_DIR"; then
        pr_speed_record "$_pr_measure_row" busy || :
    fi
    if [ "$_pr_end:$PR_PERSIST" = stopped:1 ] && [ -z "$PR_SOURCE_HASH" ]; then
        PR_SOURCE_HASH=$(pr_source_sha "$PR_DIR/source") || return 4
    fi
    if [ "$PR_MORE" = 1 ] || [ "$_pr_end:$PR_PERSIST" = stopped:1 ] ||
        [ -s "$PR_DIR/found" ] || [ -s "$PR_DIR/previous" ]; then pr_publish || { pr_put error; return 4; }; fi
    if [ "${PR_PERSIST:-0}" = 1 ] && [ -s "$PR_DIR/found" ]; then
        pr_store_results || _pr_extra="$_pr_extra,\"persistError\":true"
    fi
    pr_show "$_pr_end" "$_pr_extra" && rm -f "$PR_DIR/speed"
}

pr_inuse() {
    case "$_pr_holder" in
        awg0) printf ',"holder":"main"' ;;
        awg[2-9]|awg1[0-3])
            _pr_slot=${_pr_holder#awg}
            _pr_held_label=
            if [ -f "$ENODIA_DIR/slots.sh" ]; then
                _pr_held_label=$(pr_run "$PR_LIMIT" sh "$ENODIA_DIR/slots.sh" show "$_pr_slot" 2>/dev/null |
                    cut -f2 | base64 -d 2>/dev/null | jtxt 160)
            fi
            printf ',"holder":"exit","exit":%s,"name":"%s"' "$_pr_slot" "$_pr_held_label" ;;
    esac
}

pr_speed_row() {
    _pr_hit_row=$(pr_find_row "$1" "$PR_RESULT" link "$2" "$_pr_format") || return 1
    pr_row_read "$_pr_hit_row"
}
pr_fresh_rate() {
    case "$_pr_tag:$_pr_proof:$_pr_rate" in H:stale:*) return 1 ;; H:*:*[1-9]*) ;; *) return 1 ;; esac
    [ "${_pr_rate_uptime:-0}" -gt 0 ] || return 1
    _pr_rate_age=$(( $(uptime_s) - _pr_rate_uptime ))
    [ "$_pr_rate_age" -ge 0 ] && [ "$_pr_rate_age" -le 600 ]
}
pr_speed_read() {
    read -r _pr_measure_row _pr_attempt _pr_speed_phase 2>/dev/null < "$1/speed" && pr_row_id "$_pr_measure_row" && probe_speed_key "$_pr_attempt"
}
pr_speed() (
    pr_lock 0 || exit 5
    trap pr_unlock EXIT
    if ! pr_busy; then pr_reap; fi
    pr_current_result || { [ "$?" = 14 ] && exit 14; exit 4; }
    [ "$_pr_job" = "$PR_JOB" ] || exit 14
    _pr_active=; if pr_busy; then _pr_active=1; fi
    [ "$(uptime_s)" -lt "$_pr_expiry" ] &&
        pr_speed_row "${1#p}" "$_pr_active" || exit 4
    pr_fresh_rate && exit 0
    pr_busy || exit 12
    _pr_speed_dir=$PR_WORK$PR_OWNER
    [ "$(cat "$_pr_speed_dir/job" 2>/dev/null)" = "$PR_JOB" ] && [ ! -e "$_pr_speed_dir/decision" ] || exit 5
    # A pick uses the speed request's job fence but never authorizes a download.
    case "$1" in p*) lbl_commit "$_pr_speed_dir/pick" "$_pr_id"; exit "$?" ;; esac
    read -r _pr_end 2>/dev/null < "$_pr_speed_dir/deadline" || exit 5
    [ $((_pr_end-$(uptime_s))) -ge $((PR_SPEED_ROOM+2+PR_HANDSHAKE_WAIT+PR_DATA_WAIT)) ] || exit 13
    ( set -C; printf '%s %s\n' "$1" "$2" > "$_pr_speed_dir/speed" ) 2>/dev/null || exit 5
)

pr_speed_record() {
    lbl_commit_out "$PR_DIR/found" awk -F '\t' -v id="$1" -v rate="$2" -v source="${3:--}" -v now="$(date +%s)" -v tick="$(uptime_s)" '
        BEGIN {OFS=FS}
        $2==id {
            if(rate+0>0) {$11=rate; $15=source; $17=now; $22=tick; $23=""}
            else {
                $23=rate; $20=$22=0
                if($11!~/[1-9]/ && rate~/^(handshake|https|meter)$/) $11=0
            }
        }
        {print}
    ' "$PR_DIR/found"
}

pr_speed_pause() {
    lbl_commit "$PR_DIR/speed" "$_pr_measure_row $_pr_attempt waiting" || return 4
    _pr_pause_until=$(( $(uptime_s) + $1 ))
    while [ "$(uptime_s)" -lt "$_pr_pause_until" ]; do
        pr_check "$PR_SWEEP_END" || return "$?"
        sleep 1
    done
}

pr_speed_pending() {
    pr_speed_read "$PR_DIR" || return 0
    _pr_speed_hit=$(pr_find_row "$_pr_measure_row" "$PR_DIR/found" link 1 "$PR_PERSIST") || { rm -f "$PR_DIR/speed"; return 0; }
    pr_row_read "$_pr_speed_hit"
    [ "$_pr_proof" != stale ] || _pr_binding=-
    if pr_fresh_rate; then rm -f "$PR_DIR/speed"; return "$?"; fi
    pr_run_close || return "$?"
    _pr_speed_rate=busy _pr_speed_source= _pr_speed_rc=0
    if [ $((PR_SWEEP_END-$(uptime_s))) -ge "$PR_SPEED_ROOM" ]; then
        if [ "$PR_PAIR" = file ]; then _pr_ip=; _pr_peer=; else pr_pair_read "$PR_PAIR" "$_pr_id" || return 4; fi
        mkdir -p "$PR_DIR/measure" || return 4
        PR_METER=$PR_DIR/measure/probe
        _pr_meter_left=$((WARP_ATTEMPT_MB*1000000)); _pr_speed_retry=0
        while [ $((PR_SWEEP_END-$(uptime_s))) -ge "$PR_SPEED_ROOM" ]; do
            pr_check "$PR_SWEEP_END" || { _pr_speed_rc=$?; break; }
            awg_probe_tick_lead
            if [ "$_wtlead" -gt 0 ] || wd_tick_alive; then
                pr_speed_pause "$((_wtlead > 0 ? _wtlead : 1))" || { _pr_speed_rc=$?; break; }
                continue
            fi
            lbl_commit "$PR_DIR/speed" "$_pr_measure_row $_pr_attempt" || return 4
            rm -f "$PR_METER.rate" "$PR_METER.count"
            _pr_speed_rc=0
            pr_probe_row || _pr_speed_rc=$?
            case "$_pr_speed_rc" in
                5|8) pr_speed_pause 1 || { _pr_speed_rc=$?; break; }; continue ;;
                7) _pr_speed_rate=memory ;;
                9) _pr_speed_rate=daemon ;;
                11) _pr_speed_rate=inuse ;;
                16) _pr_speed_rate=limit ;;
                125) pr_speed_record "$_pr_measure_row" '' && pr_publish || return 4
                     return 125 ;;
                0) _pr_speed_rate=handshake
                   if [ -s "$PR_DIR/hit" ]; then
                       _pr_speed_rate=meter
                       read -r _pr_speed_value _pr_speed_source 2>/dev/null < "$PR_METER.rate" || _pr_speed_value=0
                       case "$_pr_speed_value" in *[1-9]*) _pr_speed_rate=$_pr_speed_value; break ;; esac
                   elif [ "$(cat "$PR_DIR/handshake")" = 1 ]; then _pr_speed_rate=https; fi
                   if read -r _pr_speed_used 2>/dev/null < "$PR_METER.count"; then
                       _pr_meter_left=$((_pr_meter_left-_pr_speed_used))
                   fi
                   [ "$_pr_speed_retry" = 0 ] && [ $((PR_SWEEP_END-$(uptime_s))) -ge $((PR_SPEED_ROOM+20)) ] || break
                    pr_speed_record "$_pr_measure_row" "$_pr_speed_rate" && pr_publish || return 4
                   _pr_speed_retry=1
                   pr_speed_pause 20 || { _pr_speed_rc=$?; break; }
                   continue ;;
                *) _pr_speed_rate=handshake ;;
            esac
            break
        done
        PR_METER=
        [ "$_pr_speed_rc" != 125 ] || return 125
        case "$_pr_speed_rate" in [0-9]*) _pr_row=${_pr_measure_row#r}; pr_hit || return "$?" ;; esac
    fi
    pr_speed_record "$_pr_measure_row" "$_pr_speed_rate" "$_pr_speed_source" || return 4
    case "${PR_PERSIST:-0}:$_pr_speed_rate" in 1:[0-9]*) pr_store_results || PR_STORE_ERROR=1 ;; esac
    if [ -n "$PR_SPEED_ONLY" ]; then pr_publish
    else
        pr_list_snapshot && rm -f "$PR_DIR/speed" || return 4
        [ "$_pr_speed_rc" != 6 ] || return 6
    fi
}

pr_speed_worker() {
    pr_result_read || return 4
    PR_CATALOG_REV=$_pr_revision
    if [ "$PR_CATALOG_REV" != - ]; then
        _pr_meter_rev=$PR_CATALOG_REV
        if [ "${PR_PERSIST:-0}" = 1 ]; then pr_catalogue retained || return 4; else pr_catalogue || return 4; fi
        [ "$_pr_meter_rev" = "$PR_CATALOG_REV" ] || return 4
    fi
    pr_restore "$PR_JOB" || return 4
    if [ "${PR_PERSIST:-0}" = 1 ]; then
        PR_TOTAL=$(wc -l < "$PR_DIR/pairs")
        PR_LIST_INFO=",\"catalogue\":\"${PR_CATALOG_STATE:-missing}\",\"date\":${PR_CATALOG_DATE:-0}"
        pr_kept_rows > "$PR_DIR/previous" || :
        pr_speed_read "$PR_DIR" || return 0
        if ! pr_find_row "$_pr_measure_row" "$PR_DIR/found" link 1 1 >/dev/null; then
            pr_find_row "$_pr_measure_row" "$PR_RESULT" link '' 1 >> "$PR_DIR/found" || return 4
        fi
    fi
    pr_speed_pending || return "$?"
    if [ "${PR_PERSIST:-0}" = 1 ]; then pr_show done "$(pr_top)" && rm -f "$PR_DIR/speed"; return; fi
    _pr_speed_rows=$(pr_found_json "$PR_DIR/found") &&
        _pr_speed_json=$(pr_status_rows "$(cat "$PR_STATE")" ",\"found\":$_pr_speed_rows") || return 4
    lbl_commit "$PR_STATE" "$_pr_speed_json" && rm -f "$PR_DIR/speed"
}

# Stage the selected row or the default masking. Saving still takes the existing
# journaled path; the source and catalogue have to match the measured row.
pr_stage_proof() {
    # Reserve the job while leaving the launch lock free for the AWG key fence.
    pr_busy && return 5
    PR_DIR=$PR_WORK$$
    mkdir "$PR_DIR" || return 4
    trap 'rm -rf "$PR_DIR"; pr_unlock' EXIT
    lbl_commit_out "$PR_DIR/source" cat "$1/source" && lbl_commit "$PR_START" "$$ $PR_REF" || return 4
    pr_unlock
    trap 'rm -f "$PR_START"; rm -rf "$PR_DIR"' EXIT
    PR_PHASE=save PR_LINK= PR_METER=
    PR_LIMIT=$(( $(uptime_s) + 15 )); PR_SWEEP_END=$PR_LIMIT; PR_DEADLINE=$((PR_LIMIT+4))
    _pr_prove_rc=0; pr_probe_row '' once || _pr_prove_rc=$?
    case "$_pr_prove_rc" in 0) [ -s "$PR_DIR/hit" ] || return 6 ;; 5|7|125) return 5 ;; 11) return 11 ;; *) return 6 ;; esac
}

pr_stage() (   # saved job token or empty, upload directory, row (optional for old tabs)
    pr_lock 1 || return 5
    trap pr_unlock EXIT
    if ! pr_busy; then pr_reap; fi
    if [ ! -s "$2/source" ]; then
        pr_source_present && cat "$PR_SOURCE" > "$2/source" || return 1
    fi
    if [ -z "$1" ]; then
        [ -z "$3" ] || return 1
        if [ "$4" = upload ]; then
            pr_busy && return 5
            lbl_commit_out "$2/normalized" awg_probe_proton_normalize < "$2/source" &&
                [ "$(wc -c < "$2/normalized")" -le "$PR_SOURCE_MAX" ] &&
                pr_source_replace "$2/normalized" && mv -f "$2/normalized" "$2/source" || return 4
        fi
        _pr_i=$(pr_i1 dns)
        awg_probe_render "$2/source" - mask "${_pr_i:--}"
        return
    fi
    pr_job_id "$1" && [ -f "$PR_RESULT" ] && [ ! -L "$PR_RESULT" ] && cat "$PR_RESULT" > "$2/result" &&
        pr_result_read "$2/result" || return 1
    [ "$_pr_job" = "$1" ] || return 14
    [ "$_pr_format" != PL3 ] || [ -n "$3" ] || return 1
    [ "$(uptime_s)" -lt "$_pr_expiry" ] &&
        [ "$(pr_source_sha "$2/source")" = "$_pr_hash" ] || return 1
    [ -z "$3" ] || pr_row_id "$3" || return 1
    _pr_stage_hit=$(pr_find_row "$3" "$2/result" '' '' "$_pr_format") || return 1
    pr_row_read "$_pr_stage_hit"
    PR_DIR=$2; PR_TURN=$(( $(uptime_s) + 4 ))
    PR_REF=$(proc_start_id "$$") || return 1
    daemon_step_init
    if [ "$_pr_revision" != - ]; then
        [ -f "$ENODIA_DIR/proton-free.list" ] && [ ! -L "$ENODIA_DIR/proton-free.list" ] || return 1
        pr_run "$PR_TURN" head -c "$((PR_CATALOG_MAX+1))" "$ENODIA_DIR/proton-free.list" > "$2/catalogue" || return 1
        pr_catalogue_age "$2/catalogue"
        case "$PR_CATALOG_STATE" in
            ready|old) ;;
            stale|future|clock) pr_source_present && cmp -s "$2/source" "$PR_SOURCE" || return 1 ;;
            *) return 1 ;;
        esac
        _pr_current=$(pr_run "$PR_TURN" pr_catalogue_digest "$2/catalogue") &&
            [ "$_pr_current" = "$_pr_revision" ] || return 14
    fi
    _pr_pub=$(pr_run "$PR_TURN" pr_pubkey) || return 1
    [ -n "$_pr_pub" ] || return 1
    # Saving writes a profile and does not raise an interface. The live-key
    # fence still applies to every real carrier, including another Proton row.
    pr_run "$PR_TURN" awg_probe_client_holder "$(bin_path awg)" "$_pr_pub" awgt0 >/dev/null || return "$?"
    _pr_ip= _pr_peer=
    pr_source_identity || return 1
    if [ "$PR_PAIR" != file ]; then pr_pairs "$2/catalogue" > "$2/pairs" && pr_pair_read "$PR_PAIR" "$_pr_id" || return 1; fi
    PR_PATH=${_pr_job_path:-fallback}
    PR_TURN=$(( $(uptime_s) + 4 ))
    pr_row_mask && awg_probe_render "$2/source" "$_pr_p" "$_pr_mode" "$_pr_i" "$_pr_ip" "$_pr_peer" > "$2/profile" || return 4
    _pr_live=0
    _pr_now=$(uptime_s)
    if [ "$_pr_proof" != stale ] && ! pr_busy && [ "${_pr_verified:-0}" -gt 0 ] && [ "$_pr_now" -lt 999999999 ] &&
        [ "$_pr_now" -ge "$_pr_verified" ] && [ "$((_pr_now-_pr_verified))" -le 600 ]; then
        if [ "$_pr_exit" = 0 ]; then
            _pr_current=$(pr_live_direct) && [ -n "$_pr_current" ] && [ "$_pr_current" = "$_pr_direct_path" ] && _pr_live=1
        else
            _pr_expected="$_pr_binding:$_pr_cap"
            pr_sweep_road "$2/profile" "$_pr_exit" && [ "$_pr_expected" = "$_pr_binding:$_pr_cap" ] && _pr_live=1
        fi
    fi
    if [ "$_pr_live" != 1 ]; then
        _pr_binding=-
        pr_stage_proof "$2" || return "$?"
    fi
    if [ "$PR_PATH" != direct ] && [ "$_pr_exit" != 0 ]; then
        printf '%s\t%s\n' "$_pr_exit" "$_pr_binding" > "$2/road" || return 1
    fi
    if [ -n "$4" ]; then printf '# enodia-proton-path: %s %s\n' "${_pr_recipe:-$_pr_mode}" "$_pr_binding"; fi
    cat "$2/profile"
)

pr_same_mask() {   # random generated I1 changes on every upload
    [ -f "$ENODIA_DIR/warp.sh" ] && [ -n "$(sed -n 's/^I1 = //p' "$1")" ] &&
        [ "$(sed '/^I1 = /d' "$1")" = "$(sed '/^I1 = /d' "$2")" ] || return 1
    sed -n 's/^I1 = //p' "$2" | sh "$ENODIA_DIR/warp.sh" i1-generated 2>/dev/null
}

PR_JOB=$2 PR_PATH=fallback
case "$1" in
    start)
        pr_job_id "$PR_JOB" || exit 4
        case "${3:-0}" in 0|1) ;; *) exit 4 ;; esac
        PR_PATH=${7:-fallback}; pr_path_ok "$PR_PATH" || exit 4
        [ -z "$5" ] || { pr_row_id "$5" && probe_speed_key "$6"; } || exit 4
        case "$8" in ''|upload|retained) ;; *) exit 4 ;; esac
        pr_start "$4" "$5" "$6" "$8" ;;
    rewalk)
        pr_job_id "$PR_JOB" || exit 4
        PR_PATH=${4:-fallback}; pr_path_ok "$PR_PATH" || exit 4
        case "$3" in all|answered|silent|r[1-9]|r[1-9][0-9]|r1[0-6][0-9]|r17[01]) ;; *) exit 4 ;; esac
        if [ -n "$5" ]; then pr_job_id "$5" || exit 4; elif [ "$3" != all ]; then exit 14; fi
        pr_start '' '' '' retained "$3" "$5" ;;
    worker) PR_PATH=${7:-fallback}; pr_job_id "$PR_JOB" && pr_path_ok "$PR_PATH" && pr_worker "$3" "$4" "$5" "$6" ;;
    cancel) pr_job_id "$PR_JOB" && { [ -z "$3" ] || probe_speed_key "$3"; } && pr_cancel "$3" ;;
    speed)
        pr_job_id "$PR_JOB" && pr_row_id "$3" && probe_speed_key "$4" || exit 4
        pr_speed "$3" "$4"; _pr_speed_status=$?
        if [ "$_pr_speed_status" = 12 ] && pr_source_present; then
            case "$3" in p*) exit 0 ;; esac
            pr_start '' "$3" "$4" retained
        else exit "$_pr_speed_status"; fi ;;
    status) pr_status "$3" ;;
    reap) pr_reap_idle ;;
    catalogue) pr_catalogue_json ;;
    carrier-yield) pr_carrier_yield "$(( $(uptime_s) + 5 ))" ;;
    carrier-setconf)
        case "$2" in awg0|awg[2-9]|awg1[0-3]) pr_carrier_setconf "$2" "$3" "$4" ;; *) exit 4 ;; esac ;;
    stage) pr_stage "$2" "$3" "$4" "$5" ;;
    same-mask) pr_same_mask "$2" "$3" ;;
    keep) shift; pr_keep "$@" ;;
    saved) if pr_source_present; then pr_refresh_saved; fi ;;
    clean) pr_clean ;;
    remove|retire) pr_retire "$1" "$2" ;;
    *) exit 2 ;;
esac
