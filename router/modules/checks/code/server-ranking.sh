#!/bin/sh
# A scheduled check has no browser to keep it alive. One RAM workspace per
# pass, one compact snapshot on flash. Never infer a loss from a busy router.
umask 077
ENODIA_DIR=${ENODIA_DIR:-/data/usr/app/enodia}
ENODIA_STATE=${ENODIA_STATE:-/data/usr/app/enodia-state}
export ENODIA_DIR ENODIA_STATE
. "$ENODIA_DIR/server-checks-lib.sh"
. "$ENODIA_DIR/panel-job-lib.sh"
. "$ENODIA_DIR/ks-lib.sh"
if [ -f "$ENODIA_DIR/clock-lib.sh" ]; then . "$ENODIA_DIR/clock-lib.sh"; fi
command -v uptime_s >/dev/null 2>&1 || uptime_s() { _cl_u=; { read -r _cl_u _cl_r < /proc/uptime || :; } 2>/dev/null; _cl_u=${_cl_u%%.*}; case "$_cl_u" in ''|*[!0-9]*) _cl_u=999999999 ;; esac; echo "$_cl_u"; }
. "$ENODIA_DIR/web/cgi-bin/ping"
R=/tmp/enodia-ranking.lock
owner='server-ranking\.sh (run|now)'
rank_skip() {
    rmdir "$R.mem" "$R.empty" 2>/dev/null || :
    mkdir "$R.$1" 2>/dev/null || :
}
settings() { sh "$ENODIA_DIR/update-sched.sh" get ranking; }
running() { pid_runs "$(cat "$R/pid" 2>/dev/null)" "$owner"; }
active_name() {
    case "$1" in awg) cat "$SC_STATE/.active" ;; xray|hy2|trusttunnel) cat "$SC_STATE/.$1-active" ;; esac
}
rank_status() {
    set -- $(settings)
    [ "$#" = 6 ] || exit 1
    busy=false; probing=false
    if running; then busy=true
    elif ! (sc_probe_take -x); then probing=true; fi
    printf '{"probing":%s,' "$probing"
    if [ -d "$R.mem" ]; then printf '"skipped":"mem",'
    elif [ -d "$R.empty" ]; then printf '"skipped":"empty",'; fi
    printf '"enabled":%s,"days":"%s","time":"%s","top":%s,"mode":"%s","home":%s,"running":%s,' "$@" "$busy"
    file=$SC_RANK; [ -f "$file" ] || file=/dev/null
    awk '
        function num(v){return v~/^(0|[1-9][0-9]*)(\.[0-9]+)?$/ ? v : "null"}
        NR==1 && $4~/^(rank|active|home|reserve|skip|failed)$/ {
            printf "\"ts\":%s,\"duration\":%s,\"result\":\"%s\",",num($2),num($3),$4
        }
        NR==1 {printf "\"rows\":["; next}
        NF==8 && $1~/^(awg|xray|hy2|trusttunnel)$/ && $2~/^[A-Za-z0-9_.-]+$/ && length($3)==32 && $3~/^[0-9a-f]+$/ &&
        $5~/^(ok|dead|unknown)$/ && length($8)==7 && $8~/^[01-]+$/ {
            printf "%s{\"kind\":\"%s\",\"name\":\"%s\",\"rev\":\"%s\",\"st\":\"%s\",\"ms\":%s,\"mbps\":%s,\"dots\":\"%s\"}",sep,$1,$2,$3,$5,num($6),num($7),$8
            sep=","
        }
        $1=="omitted" {omitted=num($2)}
        END {if(!NR) printf "\"rows\":["; printf "],\"omitted\":%s}\n",omitted+0}
    ' "$file"
}

# Endpoint tests reuse the same Premium/road/ICMP logic as a full panel pass.
endpoints() (
    _sc_night_file=$1; QUERY_STRING=$2; _rank_endpoints=1
    ping_measure </dev/null >/dev/null
)
single() (
    [ -f "$ENODIA_DIR/xray-test.sh" ] || return 0
    sub_premium_parts "$2" && return 0
    _sc_night_file=$1
    cfg="$SC_STATE/xray-configs/$2.json"
    road=$(sc_road "$2") || return
    reply=$(XRAY_TEST_ROAD="$road" XRAY_TEST_EXPECTED="$3" sh "$ENODIA_DIR/xray-test.sh" "$4" "$2" 10812 4 12 </dev/null) || return
    case "$reply" in *'"mem":true'*) : > "$R/mem"; return 1 ;; esac
    [ "$(sc_road "$2")" = "$road" ] && sc_egress "$cfg" "$3" "$reply" "$4" "$road"
)
batch() (
    [ -f "$ENODIA_DIR/xray-batch.sh" ] || exit 0
    pj_root && job=$(pj_new xcheck) || exit 1
    trap 'rm -f "$job/items" "$job/result" "$job/stop"; rmdir "$job" 2>/dev/null || :' EXIT
    cat "$1" > "$job/items" && sh "$ENODIA_DIR/xray-batch.sh" job "${job##*.}" ranking </dev/null || exit 1
    while read -r n rev st ms; do
        case "$st" in
            ok) [ "$(sc_road "$n")" = direct ] && printf 'xray %s %s direct ok %s -\n' "$n" "$rev" "$ms" >> "$2" ;;
            dead) [ "$(sc_road "$n")" = direct ] && printf 'xray %s %s direct dead - -\n' "$n" "$rev" >> "$2" ;;
            single|mem) single "$2" "$n" "$rev" egress ;;
        esac
    done < "$job/result"
)
# Only current, successful exits enter the serial speed queue. A throughput
# failure cannot invalidate egress or borrow a speed from a previous night.
measure() {
    : > "$R/base"; : > "$R/speed"
    sc_inventory > "$R/list" || return 1
    endpoints "$R/base" all=1 || return 1
    if [ -f "$ENODIA_DIR/xray-profile-lib.sh" ] && [ -f "$ENODIA_DIR/xray-batch.sh" ] && [ -f "$ENODIA_DIR/xray-test.sh" ]; then
        awk '$1=="xray" {print $2,$3}' "$R/list" > "$R/x"
        while [ -s "$R/x" ]; do
            head -n 30 "$R/x" > "$R/items"
            batch "$R/items" "$R/base"
            sed '1,30d' "$R/x" > "$R/tail" && mv "$R/tail" "$R/x" || return 1
        done
        awk '$1=="xray" && $5=="ok" && $6~/^[0-9]+$/ {print $6,$2,$3}' "$R/base" |
            sort -n | head -n "$top" > "$R/fast"
        while read -r ms n rev; do
            [ "$(settings)" = "$policy" ] || return 1
            single "$R/speed" "$n" "$rev" speed
        done < "$R/fast"
    fi
    sc_inventory > "$R/live" || return 1
    # Resolve unknown rows in bulk. A skipped probe leaves one blank day
    # on the current road, without resetting the previous six days.
    lbl_list "$SC_STATE/.cfg-via" "$LBL_CFG_KEY_RE" > "$R/roads" || return 1
    # AX3600 sort ignores -k. Encode the ordering in one fixed-width key
    # (speed in tenths of a Mbps, descending, then latency ascending).
    awk '
        FILENAME==ARGV[1] {speed[$1 FS $2 FS $3 FS $4]=$7; next}
        FILENAME==ARGV[2] {
            key=$1 FS $2 FS $3
            if($5=="ok" && $6~/^[0-9]+$/) {
                mb=speed[key FS $4]
                if(mb!~/^[0-9]+(\.[0-9]+)?$/) mb="-"
                order=sprintf("0%09d%09d",999999999-int(mb*10+0.5),$6)
                rows[key]=order " " key " " $4 " ok " $6 " " mb
            } else if($5=="dead" || $5=="blk") rows[key]="2 " key " " $4 " dead - -"
            next
        }
        FILENAME==ARGV[3] {if($2~/^([2-9]|1[0-3])$/) via[$1]=$2; next}
        {
            road=via[$1 "/" $2]
            if(!road) road=($1=="xray"?"direct":"-")
            print ($0 in rows ? rows[$0] : "1 " $0 " " road " unknown - -")
        }
    ' "$R/speed" "$R/base" "$R/roads" "$R/live" > "$R/keys" || return 1
    LC_ALL=C sort "$R/keys" | cut -d' ' -f2- > "$R/rows"
}
gain() {
    awk -v metric="$1" -v old="$2" -v best="$3" -v protocol="$kind" '
        $1!=protocol {next}
        FILENAME==ARGV[1] {digest[$2]=$3; via[$2]=$4; next}
        $5=="ok" && $3==digest[$2] && $4==via[$2] && ($2==old || $2==best) {
            v=(metric=="speed"?$7:$6)
            if(v~/^[0-9]+(\.[0-9]+)?$/) sample[$2]=v+0
        }
        END {exit !(old in sample && best in sample &&
            (metric=="speed" ? sample[old]>0 && int(sample[best]*10+0.5)*5>=int(sample[old]*10+0.5)*6 : sample[old]-sample[best]>=60))}
    ' "$R/pair" "$4"
}
promote() {
    [ -n "$current" ] && [ ! -e "$SC_STATE/.vpn-off" ] && [ ! -e "$SC_STATE/.vpn-deactivated" ] &&
        [ ! -e "$KS_DIRECT" ] && [ ! -e /tmp/enodia-switching.lock ] &&
        [ "$(cat "$SC_STATE/.ranking-night" 2>/dev/null)" != "$day" ] || return
    awk -v k="$kind" -v old="$current" '$1==k && $5=="ok" && (!first++ || $2==old) {print}' "$R/rows" > "$R/pair"
    [ "$(wc -l < "$R/pair")" = 2 ] || return
    {
        read -r k best rev road st ping speed
        read -r k old oldrev oldroad st ping oldspeed
    } < "$R/pair"
    [ "$current" = "$old" ] && [ "$best" != "$old" ] || return
    metric=egress
    if [ "$speed" != - ] && [ "$oldspeed" != - ]; then metric=speed; fi
    gain "$metric" "$old" "$best" "$R/rows" || return
    : > "$R/again"
    while read -r k n digest via rest; do
        if [ "$kind" = xray ]; then
            [ "$via" = "$(sc_road "$n")" ] || return
            single "$R/again" "$n" "$digest" "$metric" || return
        else
            endpoints "$R/again" "one=$n&tpt=$kind" || return
        fi
    done < "$R/pair"
    gain "$metric" "$old" "$best" "$R/again" || return
    # A newly started permanent carrier must not inherit the probe lock.
    sh "$ENODIA_DIR/transport.sh" select-ranked "$kind" "$old" "$oldrev" "$oldroad" "$best" "$rev" "$road" "$day" "$policy" 6>&- || {
        [ "$?" = 4 ] || outcome=failed; return
    }
    outcome=active
    [ "$kind:$home" != awg:1 ] || outcome=home
}

case "$1" in
    status) rank_status; exit ;;
    reserve)
        case "$(settings)" in *' reserve '*) ;; *) exit 0 ;; esac
        pick=$(awk -v k="$2" -v cur="$(active_name "$2")" '
            NR==1 && $4!="reserve" {exit}
            $1==k && $2!=cur && $5=="ok" {print $2,$3,$4; exit}' "$SC_RANK") || exit 1
        [ -n "$pick" ] || exit 0
        read -r n rev via <<EOF
$pick
EOF
        sub_premium_parts "$n" && exit 0
        path=$(lbl_cfg_path "$2" "$n") || exit 1
        [ "$2" != xray ] || [ "$via" = "$(sc_road "$n")" ] || exit 0
        lbl_cfg_matches "$SC_STATE/$path" "$rev" && echo "$2/$n"
        exit ;;
    now|run) ;;
    *) exit 1 ;;
esac
cmd=$1
ticket=
if [ "$cmd" = now ] && [ -n "$2" ]; then
    pj_path ranking "$2" || exit 1
    ticket="$PJ_JOB/result"
fi
policy=$(settings) || exit 1
set -- $policy
[ "$#" = 6 ] && { [ "$cmd" = now ] || [ "$1" = 1 ]; } || exit 1
if [ "$cmd" = run ]; then
    if command -v daemon_bg_room >/dev/null 2>&1 && ! daemon_bg_room; then
        rank_skip mem
        exit 0
    fi
    lbl_lock_take "$SC_PROBE_WAIT" "$SC_PROBE_WAITER" || exit 1
    trap 'lbl_lock_drop "$SC_PROBE_WAIT"' EXIT
    trap 'exit 1' INT TERM HUP PIPE
    if ! sc_probe_take -x 60; then
        sh "$ENODIA_DIR/events.sh" add ranking-skip-busy 0 "Рейтинг по расписанию пропущен" \
            "Роутер не дождался окончания других проверок серверов за 60 секунд." >/dev/null
        exit 1
    fi
    lbl_lock_drop "$SC_PROBE_WAIT"
    trap - EXIT
    policy=$(settings) || exit 1
    set -- $policy
    [ "$#" = 6 ] || exit 1
    [ "$1" = 1 ] || exit 0
elif ! sc_probe_take -x || running; then
    [ -z "$ticket" ] || pj_write "$ticket" echo busy
    exit 1
fi
top=$4 mode=$5 home=$6
lbl_lock_take "$R" "$owner" || exit 1
trap 'lbl_lock_drop "$R"' EXIT
trap 'exit 1' INT TERM HUP PIPE
day=$(sc_day); [ -n "$day" ] || exit 1
[ -z "$ticket" ] || pj_write "$ticket" echo started || exit 1
start=$(date +%s)
started=$(uptime_s)
kind=$(sh "$ENODIA_DIR/transport.sh" active)
current=$(active_name "$kind" 2>/dev/null)
measure || exit 1
# Only verdicts for revisions still in the inventory count. Keep the
# last measured reserve (and its timestamp) even after a manual attempt.
if ! awk '$5=="ok" || $5=="dead" {found=1; exit} END{exit !found}' "$R/rows"; then
    if [ -f "$R/mem" ]; then rank_skip mem; else rank_skip empty; fi
    exit 0
fi
outcome=rank
if [ "$policy" = "$(settings)" ]; then
    case "$mode" in
        reserve) outcome=reserve ;;
        active) outcome=skip; promote ;;
    esac
fi
sc_rank_save "$day" "$start" "$(( $(uptime_s)-started ))" "$outcome" "$R/rows" "$R/snapshot" || exit 1
rmdir "$R.mem" "$R.empty" 2>/dev/null || :
