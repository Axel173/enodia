#!/bin/sh
# One small atomic record file per saved config. A digest ties both verdicts to the measured bytes.
SC_STATE=${ENODIA_STATE:-/data/usr/app/enodia-state}
SC_STORE="$SC_STATE/.srv-checks.d"
SC_LOCK=/tmp/enodia-srv-check.lock
SC_ROAD_LOCK=/tmp/enodia-road.lock  # road.sh store lock, checked by xray-batch-test
SC_HOLDERS='cgi-bin/(ping|action)|subs-import\.sh|xray-batch\.sh'
SC_MAX_KIB=2048
# A single atomic record is at most 1.5 KiB. It needs 1 MiB of headroom. Binary installs need 1 MiB.
SC_RESERVE_B=1048576
SC_TAB='	'
SC_PROBE_WAIT=/tmp/enodia-ranking-wait.lock
SC_PROBE_WAITER='server-ranking\.sh run( |$)'
# Manual checks can share ports from the pool. Ranking needs the entire
# pool. The kernel drops the lock even if uhttpd kills the request.
sc_probe_take() {
    # Once cron is queued, let the current readers drain without admitting more.
    if [ "$1" = -s ] && [ -f "$SC_PROBE_WAIT/pid" ] &&
        pid_runs "$(cat "$SC_PROBE_WAIT/pid" 2>/dev/null)" "$SC_PROBE_WAITER"; then
        return 1
    fi
    exec 6>>/tmp/enodia-probes.lock || return 1
    if [ -n "${2:-}" ]; then flock "$1" -w "$2" 6 || return 1
    else flock "$1" -n 6 || return 1; fi
    if command -v mod_sweep_busy >/dev/null 2>&1 && mod_sweep_busy; then
        exec 6>&-
        return 1
    fi
}
sc_probe_busy() {
    printf '{"ok":false,"busy":true,"configs":[],"msg":"идёт групповая проверка — дождитесь окончания"}\n'
}
if [ -f "$ENODIA_DIR/label-lib.sh" ]; then . "$ENODIA_DIR/label-lib.sh"; fi
if ! command -v pid_runs >/dev/null 2>&1 && [ -f "$ENODIA_DIR/daemon-lib.sh" ]; then . "$ENODIA_DIR/daemon-lib.sh"; fi
if ! command -v fs_free_b >/dev/null 2>&1 && [ -f "$ENODIA_DIR/store-lib.sh" ]; then . "$ENODIA_DIR/store-lib.sh"; fi

# Match the first normalized mapping used by road.sh. A name's
# road can change without altering a single byte of its profile.
sc_road() {
    if [ ! -s "$SC_STATE/.cfg-via" ]; then echo direct; return; fi
    lbl_list "$SC_STATE/.cfg-via" "$LBL_CFG_KEY_RE" |
        awk -F "$SC_TAB" -v key="xray/$1" '$1==key && $2~/^([2-9]|1[0-3])$/ { via=$2 } END { print via ? via : "direct" }'
}
sc_rev() { lbl_cfg_digest "$1"; }
SC_RANK="$SC_STATE/.srv-ranking"
# Calendar dates, including missed nights and year boundaries. The router's
# local date matters here, even across a reboot or a change of UTC offset.
sc_day() {
    date '+%Y %j' | awk '$1>=2020 && $2>0 { y=$1-1; print y*365+int(y/4)-int(y/100)+int(y/400)+$2 }'
}
sc_inventory() (
    for k in awg xray hy2 trusttunnel; do
        mask=$(lbl_cfg_path "$k" probe) || exit 1
        set --
        for f in "$SC_STATE/${mask%/*}"/*."${mask##*.}"; do
            [ -f "$f" ] && [ ! -L "$f" ] || continue
            n=${f##*/}; sub_premium_parts "${n%.*}" && continue
            set -- "$@" "$f"
        done
        [ "$#" -gt 0 ] || continue
        lbl_live_sums "$@" | awk -F "\t" -v k="$k" '{
            n=$2; sub(/^.*\//,"",n); sub(/\.[^.]+$/,"",n)
            if(n~/^[a-zA-Z0-9._-]+$/ && length($1)==32) print k,n,$1
        }'
    done
)
# kind name revision road verdict ms Mbps dots. A repeat on the same
# date replaces one dot. Stale bytes and changed roads start a new history.
sc_rank_save() (
    _rs_prev=$SC_RANK; [ -f "$_rs_prev" ] || _rs_prev=/dev/null
    _rs_free=$(fs_free_b "$SC_STATE") && [ "$_rs_free" -ge "$((SC_RESERVE_B+147456))" ] || exit 1
    lbl_commit_out "$6" awk -v day="$1" -v ts="$2" -v dur="$3" -v result="$4" '
        BEGIN {print day,ts,dur,result}
        FILENAME==ARGV[1] {
            if(FNR==1) gap=day-$1
            else if($8~/^[01-]+$/ && length($8)==7) prev[$1 FS $2 FS $3 FS $4]=$8
            next
        }
        {
            v=prev[$1 FS $2 FS $3 FS $4]
            if(length(v)!=7 || gap<0 || gap>6) v="-------"
            else if(gap>0) v=substr(v,gap+1) substr("-------",1,gap)
            # Keep the leaders on oversized subscriptions. Rows are ASCII,
            # plus one space, seven dots and LF. Leave room for both headers.
            if(omitted || (bytes+=length($0)+9)>130944) {omitted++; next}
            print $0,substr(v,1,6) ($5=="ok"?"1":($5=="dead"?"0":"-"))
        }
        END {if(omitted) print "omitted",omitted}' "$_rs_prev" "$5" || exit 1
    [ "$(wc -c < "$6")" -le 131072 ] && lbl_commit_out "$SC_RANK" cat "$6"
)
sc_file() { printf '%s/%s/%s' "$SC_STORE" "$1" "${2##*/}"; }
# $$ can name an outer job or CGI. Publish the actual writer in either case.
sc_take() {
    read -r _sc_pid _sc_stat < /proc/self/stat &&
        lbl_lock_take "${1:-$SC_LOCK}" "${2:-$SC_HOLDERS}" "$_sc_pid"
}
sc_mutate() (
    sc_take || exit 1
    trap 'lbl_lock_drop "$SC_LOCK"' EXIT
    trap 'exit 1' HUP INT TERM PIPE
    "$@"
)
sc_drop() { [ ! -d "$SC_STORE/$1" ] || sc_mutate rm -f "$(sc_file "$1" "$2")"; }
sc_move() {
    _sc_src=$(sc_file "$1" "$2")
    _sc_dst=$(sc_file "$1" "$3")
    [ ! -d "$SC_STORE/$1" ] || sc_mutate sc_move_locked "$_sc_src" "$_sc_dst"
}
sc_move_locked() { [ ! -f "$1" ] || mv -f "$1" "$2"; }

sc_save() {
    # A nightly pass publishes one bounded file, never hundreds of flash rewrites.
    if [ -n "${_sc_night_file:-}" ]; then
        _sc_night_name=${2##*/}; _sc_night_name=${_sc_night_name%.*}
        lbl_cfg_matches "$2" "$3" || return 1
        _sc_night_road=${17:--}
        [ "$4" != endpoint ] || _sc_night_road=${12:--}
        printf '%s %s %s %s %s %s %s\n' "$1" "$_sc_night_name" "$3" "$_sc_night_road" "$5" "$6" "$9" >> "$_sc_night_file"
        return
    fi
    sc_mutate sc_save_locked "$@"
}
sc_save_locked() ( # family, config path, digest, endpoint|egress, then the fields of one result
    _sc_kind=$1; _sc_cfg=$2; _sc_rev=$3; _sc_scope=$4; shift 4
    case "$_sc_kind" in awg|hy2|trusttunnel|xray) ;; *) exit 1 ;; esac
    _sc_road=${13:-}
    _sc_name=${_sc_cfg##*/}; _sc_name=${_sc_name%.*}
    case "$_sc_name" in ''|*[!A-Za-z0-9_.-]*) exit 1 ;; esac
    [ -n "$_sc_rev" ] && [ "$(sc_rev "$_sc_cfg")" = "$_sc_rev" ] || exit 1
    # Leave room for the temp record and directory entries even on replacement.
    _sc_free=$(fs_free_b "$SC_STATE") || exit 1
    [ "$_sc_free" -ge "$((SC_RESERVE_B+16384))" ] || exit 1
    umask 077
    [ ! -L "$SC_STORE" ] && [ ! -L "$SC_STORE/$_sc_kind" ] || exit 1
    mkdir -p "$SC_STORE/$_sc_kind" || exit 1
    _sc_dest=$(sc_file "$_sc_kind" "$_sc_cfg")
    _sc_stage="$SC_STORE/.check.new"
    trap 'rm -f "$_sc_stage" "$_sc_stage.tmp"' EXIT
    trap 'exit 1' HUP INT TERM PIPE
    rm -f "$_sc_stage" "$_sc_stage.tmp" || exit 1
    _sc_old=$_sc_dest; [ -f "$_sc_old" ] || _sc_old=/dev/null
    _sc_time=$(date +%s) || exit 1
    case "$_sc_time" in ''|*[!0-9]*|0*) exit 1 ;; esac
    _sc_row=$(printf '%s\t' "$_sc_rev" "$1" "$2" "$3" "$4" "$5" "$6" "$_sc_time" "$7" "$8" "$9" "${10}" "${11}" "${12}")
    _sc_body=$(awk -F "$SC_TAB" -v OFS="$SC_TAB" -v rev="$_sc_rev" -v scope="$_sc_scope" -v row="$_sc_row$_sc_scope" '
        BEGIN { split(row, nextRow, FS) }
        $1==rev && $15!=scope && ($15=="endpoint" || $15=="egress") {
            if (other=="") other=$0
            next
        }
        $1==rev && $15=="egress" && $2=="ok" && nextRow[2]=="ok" {
            if (nextRow[3]=="-") { nextRow[3]=$3; nextRow[4]=$4 }
            if (nextRow[6]=="-") { nextRow[6]=$6; nextRow[7]=$7; nextRow[12]=$12; nextRow[14]=$14 }
        }
        function joined(a,   i,s) {s=a[1]; for(i=2;i<=15;i++) s=s OFS a[i]; return s}
        END {
            current=joined(nextRow)
            if (length(current)+length(other)+(other!="")>1536) {
                if (scope=="egress") { nextRow[14]="-"; current=joined(nextRow) }
                else if (other!="") { split(other,a,FS); a[14]="-"; other=joined(a) }
            }
            if (other!="") print other
            print current
        }
    ' "$_sc_old") || exit 1
    [ "${#_sc_body}" -le 1536 ] &&
        lbl_commit_out_as "$_sc_stage.tmp" "$_sc_stage" printf '%s\n' "$_sc_body" || exit 1
    # Include all three families and the staged allocation. Deduct only
    # the record this rename actually replaces.
    _sc_size=$(du -sk "$SC_STORE") && { set -- $_sc_size; _sc_size=$1; } || exit 1
    _sc_prev=0
    if [ -f "$_sc_dest" ]; then
        _sc_prev=$(du -sk "$_sc_dest") && { set -- $_sc_prev; _sc_prev=$1; } || exit 1
    fi
    case "$_sc_size:$_sc_prev" in *[!0-9:]*) exit 1 ;; esac
    [ "$((_sc_size-_sc_prev))" -le "$SC_MAX_KIB" ] || exit 1
    if [ "$_sc_scope" = egress ]; then
        # A contended road lock may wait. Validate the digest after it too.
        sc_take "$SC_ROAD_LOCK" "$ROAD_HOLDERS" || exit 1
        trap 'lbl_lock_drop "$SC_ROAD_LOCK"; rm -f "$_sc_stage" "$_sc_stage.tmp"' EXIT
    fi
    [ "$(sc_rev "$_sc_cfg")" = "$_sc_rev" ] &&
        { [ "$_sc_scope" != egress ] || [ "$(sc_road "$_sc_name")" = "$_sc_road" ]; } &&
        mv -f "$_sc_stage" "$_sc_dest" && printf '%s\n' "$_sc_time"
)

sc_egress() {
    _sce_st=dead; _sce_ms=-; _sce_mbps=-; _sce_kind=ping; _sce_service=-
    case "$3" in
        *'"busy":true'*|*'"nobin":true'*|*'"stale":true'*) return 1 ;;
        '{"ok":true,'*'}') _sce_st=ok ;;
        '{"ok":false,'*'}') ;;
        *) return 1 ;;
    esac
    if [ "$_sce_st" = ok ]; then
        _sce_ms=$(printf '%s\n' "$3" | jsonfilter -e '@.ms' 2>/dev/null)
        _sce_mbps=$(printf '%s\n' "$3" | jsonfilter -e '@.mbps' 2>/dev/null)
        if [ -n "$_sce_mbps" ]; then
            _sce_kind=speed
            _sce_service=$(printf '%s\n' "$3" | jsonfilter -e '@.speed_source' 2>/dev/null)
            case "$_sce_service" in cloudflare|google|cloudflare,google) ;; *) _sce_service=- ;; esac
        fi
    elif [ "${4:-}" = speed ]; then
        return 0  # a failed throughput sample carries no egress verdict
    fi
    # Field 14 is the inapplicability reason on endpoint rows, unused on egress rows.
    sc_save xray "$1" "$2" egress "$_sce_st" "${_sce_ms:--}" tun 0 "${_sce_mbps:--}" "$_sce_kind" - - - "$5" 0 "$_sce_service" "$5"
}

sc_rows() (
    [ -d "$SC_STORE" ] || exit 0
    for _scr_kind in awg xray hy2 trusttunnel; do
        case "$_scr_kind" in awg) _scr_dir=configs; _scr_ext=conf ;; xray) _scr_dir=xray-configs; _scr_ext=json ;; hy2) _scr_dir=hy2-configs; _scr_ext=yaml ;; trusttunnel) _scr_dir=trusttunnel-configs; _scr_ext=toml ;; esac
        [ -d "$SC_STORE/$_scr_kind" ] || continue
        set --
        for _scr_cfg in "$SC_STATE/$_scr_dir"/*."$_scr_ext"; do
            [ ! -f "$_scr_cfg" ] || [ ! -f "$SC_STORE/$_scr_kind/${_scr_cfg##*/}" ] || set -- "$@" "$_scr_cfg"
        done
        [ "$#" -gt 0 ] || continue
        lbl_live_sums "$@" | awk -F "$SC_TAB" -v dir="$SC_STORE/$_scr_kind/" -v kind="$_scr_kind" '
            { name=$2; sub(/^.*\//,"",name); file=dir name; sub(/\.[^.]*$/,"",name)
              while ((getline row < file)>0)
                  if (substr(row,1,33)==$1 FS) print kind "|" name FS substr(row,34) FS $1
              close(file) }
        '
    done
)

# One acquisition per batch, no lock during network I/O. Reuse the same
# atomic, quota-checked merge for each measured digest.
sc_batch() (
    _scb_lock=0
    if [ "$4" != ranking ] && sc_take; then
        _scb_lock=1
        trap 'lbl_lock_drop "$SC_LOCK"' EXIT
        trap 'exit 1' HUP INT TERM PIPE
    fi
    [ "$4" = ranking ] || printf '{"ok":true,"lanes":%s,"rows":[' "${3:-1}"
    _scb_i=0; _scb_sep=
    while read -r _scb_name _scb_rev; do
        _scb_i=$((_scb_i+1))
        [ "$4" = ranking ] || printf '%s{"name":"%s","rev":"%s",' "$_scb_sep" "$_scb_name" "$_scb_rev"
        _scb_sep=,
        _scb_cfg="$SC_STATE/xray-configs/$_scb_name.json"
        _scb_st=; _scb_ms=
        _scb_key=$_scb_i
        if [ -s "$2/alias.$_scb_i" ]; then read -r _scb_key < "$2/alias.$_scb_i"; fi
        if [ -s "$2/v.$_scb_key" ]; then read -r _scb_st _scb_ms < "$2/v.$_scb_key"; fi
        if [ "$4" = ranking ]; then
            printf '%s %s %s %s\n' "$_scb_name" "$_scb_rev" "${_scb_st:-busy}" "${_scb_ms:--}"
            continue
        fi
        case "$_scb_st" in
            ok)
                case "$_scb_ms" in ''|*[!0-9]*) printf '"single":true}'; continue ;; esac
                printf '"ok":true,"ms":%s' "$_scb_ms"
                if [ "$_scb_lock" = 1 ] && _scb_ts=$(sc_save_locked xray "$_scb_cfg" "$_scb_rev" egress \
                    "$_scb_st" "${_scb_ms:--}" tun 0 - ping - - - - 0 - direct); then
                    printf ',"ts":%s}' "$_scb_ts"
                else printf ',"saved":false}'; fi ;;
            single|dead)
                [ "$_scb_st" != dead ] || printf '"measured":true,'
                [ ! -s "$2/src.$_scb_key" ] || printf '"share":true,'
                printf '"single":true}' ;;
            manual) printf '"busy":true,"premium_manual":true}' ;;
            geo) printf '"busy":true,"geo":true,"msg":"%s"}' "$(if command -v xp_geo_reason >/dev/null 2>&1; then xp_geo_reason; fi)" ;;
            mem) printf '"busy":true,"mem":true}' ;;
            queue) printf '"busy":true,"queue":true}' ;;
            *) printf '"busy":true}' ;;
        esac
    done < "$1"
    [ "$4" = ranking ] || printf ']}\n'
)
