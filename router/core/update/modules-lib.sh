#!/bin/sh
# The source catalog describes the development tree. The release builder
# substitutes the paths, sizes and digests of the final packaged bytes.
# BEGIN MODULE CATALOG
MOD_CODE=
MOD_TAG=
MOD_IDS='lang-en mod-usb-store mod-home-vpn mod-warp mod-proton mod-parental mod-tasks mod-wifi mod-monitoring mod-checks mod-dns-tools mod-routing-ext mod-subs mod-doh mod-exits shared-socks-tun proto-awg proto-xray proto-hy2 proto-trusttunnel proto-masque proto-zapret proto-byedpi'
MOD_META='lang-en|||0|
mod-usb-store|||0|
mod-home-vpn|proto-awg||0|
mod-warp|proto-awg mod-exits||0|
mod-proton|proto-awg||0|
mod-parental|||0|
mod-tasks|||0|
mod-wifi|||0|
mod-monitoring|||0|
mod-checks|||0|
mod-dns-tools|||0|
mod-routing-ext|||1|
mod-subs|||0|
mod-doh||doh|1|
mod-exits|||0|
shared-socks-tun|||0|
proto-awg||awg|0|
proto-xray|shared-socks-tun|xray|0|
proto-hy2|shared-socks-tun|hy2|0|
proto-trusttunnel||trusttunnel|0|
proto-masque|mod-exits mod-warp|masque|0|
proto-zapret||zapret|0|
proto-byedpi|shared-socks-tun|byedpi|0|'
MOD_CORE_FILES='VERSION
bin-manifest.txt
mark-core.sh
transport.sh
dns-lib.sh
http-fetch-lib.sh
ip-lib.sh
ks-lib.sh
clock-lib.sh
ct-lib.sh
conf-lib.sh
cron-lib.sh
port-lib.sh
ipt-lib.sh
daemon-lib.sh
awg-probe-lib.sh
json-lib.sh
store-lib.sh
mount-lib.sh
boot.sh
mod-recover.sh
cgi-paths.sh
router-lib.sh
nf-i18n.sh
heal.sh
watchdog.sh
switch-vpn.sh
vpn-toggle.sh
apply-bypass.sh
domain.sh
dns-merge.sh
iplist-update.sh
lists-lib.sh
set-lib.sh
ram-lib.sh
wifi-lib.sh
attention.sh
lease-lib.sh
dhcp-static.sh
dev-names.sh
net-names.sh
label-lib.sh
panel-job-lib.sh
selection-journal.sh
prog-lib.sh
cfg-names.sh
lists-update.sh
groups.sh
status.sh
dump.sh
clean.sh
stock-backup.sh
stock-svc-lib.sh
stock-svc.sh
events.sh
install.sh
xiaomi-bypass.sh
gh-update.sh
pkg-install.sh
proto-install.sh
packages.sh
uninstall.sh
totp.sh
web/cgi-bin/status
web/cgi-bin/sysinfo
web/cgi-bin/ip
web/cgi-bin/list
web/cgi-bin/dns-rules
web/cgi-bin/data
web/cgi-bin/action
web/cgi-bin/token
web/cgi-bin/2fa
web/cgi-bin/login
backup-lib.sh
web/cgi-bin/backup
web/cgi-bin/diag
web/cgi-bin/binup
web-ui.sh
support.sh
net-tune.sh
update-sched.sh
iplist.conf.example
web/assets/panel.css
web/assets/panel.js
web/assets/icons.css
web/index.html
web/stub/index.html
web/htmlwrap
web/gzwrap
web/assets/icons.woff2
web/assets/inter-latin.woff2
web/assets/inter-cyrillic.woff2'
MOD_FILES='lang-en|web/assets/lang-en.js||
mod-usb-store|usb-offload.sh||
mod-home-vpn|vpn-server.sh||
mod-home-vpn|web/assets/ui-home.js||
mod-warp|warp.sh||
mod-warp|web/assets/ui-warp.js||
mod-proton|proton.sh||
mod-proton|proton-free.list||
mod-proton|web/assets/ui-proton.js||
mod-parental|access-sched.sh||
mod-parental|speed-cap.sh||
mod-tasks|tasks.sh||
mod-tasks|notify.sh||
mod-tasks|notify-event.sh||
mod-tasks|notify.conf.example||
mod-tasks|web/assets/ui-tasks.js||
mod-wifi|wifi-control.sh||
mod-wifi|web/assets/ui-wifi.js||
mod-monitoring|traffic-acct.sh||
mod-monitoring|traffic-dev.sh||
mod-monitoring|web/cgi-bin/traffic||
mod-monitoring|devwatch.sh||
mod-monitoring|ipinfo.sh||
mod-monitoring|wifi-stats.sh||
mod-monitoring|lan-links.sh||
mod-monitoring|ram-usage.sh||
mod-checks|server-checks-lib.sh||
mod-checks|server-ranking.sh||
mod-checks|server-favs.sh||
mod-checks|web/cgi-bin/ping||
mod-checks|web/assets/ui-checks.js||
mod-dns-tools|dns-scan.sh||
mod-dns-tools|dns-probe-lib.sh||
mod-dns-tools|dns-intercept.sh||
mod-dns-tools|lan-dns.sh||
mod-dns-tools|dns-hosts.sh||
mod-dns-tools|dns-fwd.sh||
mod-dns-tools|dns-fwd-proxy.sh||
mod-dns-tools|dns-split.sh||
mod-dns-tools|udp-check.sh||
mod-dns-tools|web/assets/ui-dnsrules.js||
mod-routing-ext|geo.sh||
mod-routing-ext|geo-v2fly-catalog.txt||
mod-routing-ext|geo-rfip-catalog.txt||
mod-routing-ext|geo-rfgs-catalog.txt||
mod-routing-ext|rt-import.sh||
mod-subs|subs-import.sh||
mod-subs|free-vless.sh||
mod-subs|subs-update.sh||
mod-subs|subs-lib.sh||
mod-subs|premium.sh||
mod-subs|amnezia-gw.pem||
mod-subs|web/assets/ui-free.js||
mod-doh|doh-lib.sh||
mod-exits|slots.sh||
mod-exits|road.sh||
shared-socks-tun|slot-tun-lib.sh||
shared-socks-tun|hev.yaml||
proto-awg|transport-awg.sh||
proto-awg|awg_setup.sh||
proto-awg|awg.conf.example||
proto-xray|xray-transport.sh||
proto-xray|xray-profile-lib.sh||
proto-xray|xray-test.sh||
proto-xray|xray-batch.sh||
proto-hy2|transport-hy2.sh||
proto-trusttunnel|transport-trusttunnel.sh||
proto-trusttunnel|trusttunnel-profile.sh||
proto-masque|masque.sh||
proto-masque|transport-masque.sh||
proto-zapret|zapret.sh||
proto-zapret|nfq-platform.sh||
proto-zapret|nfq-kmods.txt||
proto-zapret|nfq-kmods/ax3600-stock-1.1.21.tar.gz||
proto-zapret|nfq-kmods/README.txt||
proto-zapret|nfq-kmods/enodia_noflow.c||
proto-byedpi|transport-byedpi.sh||
proto-byedpi|byedpi-test.sh||'
# END MODULE CATALOG
MOD_LIB_DIR=

_MOD_NL='
'
_MOD_TAB='	'

# One key of a key=value file. No process: the Components screen asks this for every module.
mod_field() {
    [ -f "$1" ] || return 0
    while IFS= read -r _mf_line || [ -n "$_mf_line" ]; do
        case "$_mf_line" in "$2="*) printf '%s\n' "${_mf_line#"$2="}"; return 0 ;; esac
    done 2>/dev/null < "$1"
    return 0
}

mod_known() {
    case " $MOD_IDS " in *" $1 "*) return 0 ;; esac
    return 1
}

# THE CATALOG IS WALKED BY THE SHELL ITSELF: an awk per question cost the Components screen hundreds of processes. The rows are read
# from the variables on every call and nothing is kept between calls, so a newer catalog sourced over this one, or files and a
# selection this same run has changed, are answered as they are. Rows hold no glob characters and no spaces outside the dependencies.
_mod_split() {   # one MOD_META row -> _mr_id _mr_deps _mr_unit _mr_lite
    _mr_id=${1%%|*}; _mr_rest=${1#*|}
    _mr_deps=${_mr_rest%%|*}; _mr_rest=${_mr_rest#*|}
    _mr_unit=${_mr_rest%%|*}; _mr_rest=${_mr_rest#*|}
    _mr_lite=${_mr_rest%%|*}
}

_mod_row() {   # the row of module $1, or 1 when the catalog has none
    _mr_ifs=$IFS; IFS=$_MOD_NL
    for _mr_line in $MOD_META; do
        case "$_mr_line" in "$1|"*) IFS=$_mr_ifs; _mod_split "$_mr_line"; return 0 ;; esac
    done
    IFS=$_mr_ifs; return 1
}

mod_code_packages() {
    _mcp_ids=; _mcp_ifs=$IFS; IFS=$_MOD_NL
    for _mcp_line in $MOD_META; do
        _mod_split "$_mcp_line"
        case "$_mr_unit:$_mr_id" in :shared-*) ;; :*) _mcp_ids="$_mcp_ids${_mcp_ids:+ }$_mr_id" ;; esac
    done
    IFS=$_mcp_ifs; printf '%s' "$_mcp_ids"
}

mod_for_unit() {
    [ -n "$1" ] || return 1
    _mfu_ifs=$IFS; IFS=$_MOD_NL
    for _mfu_line in $MOD_META; do
        _mod_split "$_mfu_line"
        if [ "$_mr_unit" = "$1" ]; then printf '%s\n' "$_mr_id"; break; fi
    done
    IFS=$_mfu_ifs; return 0
}

mod_socks_installed() (
    for _msi_bin in xray hysteria byedpi; do
        if command -v bin_file >/dev/null 2>&1; then
            [ ! -f "$(bin_file "$_msi_bin")" ] || exit 0
        elif [ -n "${ENODIA_BIN:-}" ] && [ -f "$ENODIA_BIN/$_msi_bin" ]; then
            exit 0
        fi
    done
    exit 1
)

mod_program_owner() {
    case "$1" in
        amneziawg-go|awg) echo proto-awg ;; xray|byedpi) echo "proto-$1" ;; hysteria) echo proto-hy2 ;; nfqws) echo proto-zapret ;;
        usque) echo proto-masque ;; trusttunnel-client) echo proto-trusttunnel ;; https-dns-proxy) echo mod-doh ;; dns-filter) echo mod-parental ;;
    esac
}

# A protocol program that neither works nor stands by. Any protocol may take over
# from a failed one unless the owner has forbidden that.
mod_program_idle() (
    _mpi_id=$(mod_program_owner "$1") _mpi_main=$(mod_main_transport)
    case "$_mpi_id" in "proto-$_mpi_main"|"proto-$(cat "$ENODIA_STATE/.transport-home" 2>/dev/null)") exit 1 ;; proto-*) ;; *) exit 1 ;; esac
    [ -z "$_mpi_main" ] || [ "$(cat "$ENODIA_STATE/.failover-escalate" 2>/dev/null)" = direct ] || exit 1
    ! mod_active "$_mpi_id" && ! pidof "$1" >/dev/null
)

# Modules whose programs are on disk or parked for their return, idle ones included.
mod_program_owners() (
    for _mpo_bin in amneziawg-go xray hysteria trusttunnel-client usque nfqws byedpi https-dns-proxy dns-filter; do
        if [ -f "$(bin_file "$_mpo_bin")" ] ||
            grep -qsE "^restore ([^ ]+ ){2}$_mpo_bin([.]sqfs)? [0-9]+ [0-9a-f]" "$ENODIA_BOOT/.bin-parked"; then
            printf '%s ' "$(mod_program_owner "$_mpo_bin")"
        fi
    done
)

mod_unit() { if _mod_row "$1"; then printf '%s\n' "$_mr_unit"; fi; }

mod_deps() { if _mod_row "$1"; then printf '%s\n' "$_mr_deps"; fi; }

mod_rdeps() {
    _mrd_ifs=$IFS; IFS=$_MOD_NL
    for _mrd_line in $MOD_META; do
        _mod_split "$_mrd_line"
        case " $_mr_deps " in *" $1 "*) printf '%s\n' "$_mr_id" ;; esac
    done
    IFS=$_mrd_ifs
}

mod_default_lite() { _mod_row "$1" && [ "$_mr_lite" = 1 ]; }

mod_unit_of() {
    case "$1" in shared-*) return 0 ;; esac
    _mu_unit=$(mod_unit "$1")
    printf '%s\n' "${_mu_unit:-$1}"
}

mod_deps_units() (
    for _mu_id in $(mod_deps "$1"); do mod_unit_of "$_mu_id"; done
)

mod_rdeps_units() (
    for _mu_id in $(mod_rdeps "$1"); do mod_unit_of "$_mu_id"; done
)

mod_expand_deps() (
    _med_selection=" "
    _med_pending=$1
    while [ -n "$_med_pending" ]; do
        set -- $_med_pending
        [ "$#" -gt 0 ] || break
        _med_id=$1; shift
        _med_pending=$*
        case "$_med_selection" in *" $_med_id "*) continue ;; esac
        mod_known "$_med_id" || exit 1
        _med_selection="$_med_selection$_med_id "
        _med_deps=$(mod_deps "$_med_id") || exit 1
        _med_pending="${_med_pending}${_med_pending:+ }${_med_deps}"
    done
    mod_selection "$_med_selection"
)

mod_paths() {
    _mp_ifs=$IFS; IFS=$_MOD_NL
    for _mp_line in $MOD_FILES; do
        case "$_mp_line" in "$1|"*) _mp_line=${_mp_line#*|}; printf '%s\n' "${_mp_line%%|*}" ;; esac
    done
    IFS=$_mp_ifs
}

mod_size() {
    _ms_sum=0; _ms_ifs=$IFS; IFS=$_MOD_NL
    for _ms_line in $MOD_FILES; do
        case " $1 " in *" ${_ms_line%%|*} "*) ;; *) continue ;; esac
        _ms_line=${_ms_line#*|}; _ms_line=${_ms_line#*|}; _ms_line=${_ms_line%%|*}
        case "$_ms_line" in ''|*[!0-9]*) ;; *) _ms_sum=$((_ms_sum + _ms_line)) ;; esac
    done
    IFS=$_ms_ifs; printf '%s\n' "$_ms_sum"
}

mod_state_matches() (
    [ -s "$ENODIA_STATE/.code-modules" ] && [ -f "$ENODIA_DIR/modules-lib.sh" ] || exit 1
    _ml_live=$(mod_field "$ENODIA_DIR/VERSION" CODE)
    _ml_state_code=$(mod_field "$ENODIA_STATE/.code-modules" code)
    [ -n "$_ml_live" ] && [ "$_ml_state_code" = "$_ml_live" ]
)

mod_release_present() {
    [ -n "$MOD_CODE" ] || [ -e "$ENODIA_STATE/.pkg-release" ] ||
        [ -e "$ENODIA_STATE/.code-modules" ] || [ -e "$ENODIA_STATE/.pkg-sums.full" ]
}

mod_receipt_valid() (
    [ -f "$1" ] && [ ! -L "$1" ] || exit 1
    awk -v known=" $MOD_IDS " '
        { sub(/\r$/, "") }
        NF==0 { bad=1; next }
        {
            i = index($0, "=")
            if (i <= 1) { bad=1; next }
            k = substr($0, 1, i - 1)
            v = substr($0, i + 1)
            if (seen[k]++) { bad=1; next }
            val[k] = v
        }
        END {
            if (bad) exit 1
            if (!seen["code"] || val["code"] !~ /^[0-9]+$/) exit 1
            if (!seen["full_sums_sha"] || length(val["full_sums_sha"]) != 64 || val["full_sums_sha"] ~ /[^0-9a-f]/) exit 1
            if (!seen["preset"] || (val["preset"] != "full" && val["preset"] != "lite" && val["preset"] != "custom")) exit 1
            if (!seen["mods_gen"] || val["mods_gen"] !~ /^(0|[1-9][0-9]*)$/) exit 1
            if (!seen["lang_en"] || (val["lang_en"] != "0" && val["lang_en"] != "1")) exit 1
            if (seen["migrated"] && val["migrated"] !~ /^1$/) exit 1
            if (!seen["modules"]) exit 1
            n = split(val["modules"], arr, /[[:space:]]+/)
            has_en = 0
            for (j = 1; j <= n; j++) {
                if (arr[j] == "") continue
                if (index(known, " " arr[j] " ") == 0) exit 1
                if (arr[j] == "lang-en") has_en = 1
            }
            if ((val["lang_en"] == "1") != has_en) exit 1
        }' "$1"
)

mod_verify_baseline() (
    mod_state_matches && mod_receipt_valid "$ENODIA_STATE/.code-modules" &&
        [ ! -L "$ENODIA_STATE/.pkg-sums.full" ] && [ -f "$ENODIA_DIR/update-manifest.txt" ] &&
        [ ! -L "$ENODIA_DIR/update-manifest.txt" ] || exit 1
    command -v update_sha256 >/dev/null 2>&1 || . "$ENODIA_DIR/store-lib.sh" || exit 1
    _mvb_expected=$(mod_field "$ENODIA_STATE/.code-modules" full_sums_sha)
    [ -n "$_mvb_expected" ] && [ "$(update_sha256 "$ENODIA_STATE/.pkg-sums.full")" = "$_mvb_expected" ] || exit 1
    _mvb_mods=$(mod_field "$ENODIA_STATE/.code-modules" modules)
    _mvb_proj=$(mod_project_paths "$_mvb_mods" | LC_ALL=C sort) || exit 1
    _mvb_live=$(sed '/^[[:space:]]*#/d; /^[[:space:]]*$/d' "$ENODIA_DIR/update-manifest.txt" | LC_ALL=C sort) || exit 1
    [ "$_mvb_proj" = "$_mvb_live" ]
)

mod_code_installed() (
    mod_known "$1" || exit 1
    if mod_state_matches; then
        case " $(mod_field "$ENODIA_STATE/.code-modules" modules) " in
            *" $1 "*) ;;
            *) exit 1 ;;
        esac
    elif mod_release_present; then
        exit 1
    fi
    mod_code_files_present "$1"
)

mod_code_files_present() (
    _ml_seen=; IFS=$_MOD_NL
    for _ml_path in $MOD_FILES; do
        case "$_ml_path" in "$1|"*) ;; *) continue ;; esac
        _ml_path=${_ml_path#*|}; _ml_seen=1
        [ -f "$ENODIA_DIR/${_ml_path%%|*}" ] || exit 1
    done
    [ -n "$_ml_seen" ]
)

# An exit of transport $1 (any when empty) is on: slots.sh's row, field 1 the id, 3 the transport, 6 the switch. Fields are cut by
# hand, `read` with a tab in IFS would swallow an empty one.
mod_slots_active() {
    [ -s "$ENODIA_STATE/.slots" ] || return 1
    while IFS= read -r _msl || [ -n "$_msl" ]; do
        case "$_msl" in [0-9]*"$_MOD_TAB"*"$_MOD_TAB"*"$_MOD_TAB"*"$_MOD_TAB"*"$_MOD_TAB"*) ;; *) continue ;; esac
        case "${_msl%%"$_MOD_TAB"*}" in *[!0-9]*) continue ;; esac
        _msl=${_msl#*"$_MOD_TAB"}; _msl=${_msl#*"$_MOD_TAB"}; _msl_kind=${_msl%%"$_MOD_TAB"*}
        _msl=${_msl#*"$_MOD_TAB"}; _msl=${_msl#*"$_MOD_TAB"}; _msl=${_msl#*"$_MOD_TAB"}
        [ "${_msl%%"$_MOD_TAB"*}" = on ] && { [ -z "$1" ] || [ "$_msl_kind" = "$1" ]; } && return 0
    done 2>/dev/null < "$ENODIA_STATE/.slots"
    return 1
}

# Match the registry's interface public key or an older name-keyed row.
mod_warp_registered() (
    case "$1" in ''|*[!A-Za-z0-9._-]*) exit 1 ;; esac
    _mwr_conf="$ENODIA_STATE/configs/$1.conf"
    _mwr_reg="$ENODIA_STATE/.warp-reg"
    [ -f "$_mwr_conf" ] || exit 1
    awk -v n="$1" '{ sub(/\r$/, "") } ($1 "") == (n "") || ($1 "") == (n ".conf") {found=1} END {exit !found}' "$_mwr_reg" && exit 0
    . "${MOD_LIB_DIR:-$ENODIA_DIR}/backup-lib.sh"
    _mwr_key=$(cfg_pub "$_mwr_conf")
    [ -n "$_mwr_key" ] &&
        awk -v k="$_mwr_key" '{ sub(/\r$/, "") } ($1 "") == (k "") {found=1} END {exit !found}' "$_mwr_reg"
)

mod_warp_job() {
    # Read the launcher first. It can disappear as soon as the worker publishes its PID.
    mod_pid_files 'warp\.sh' /tmp/enodia-warp.start /tmp/enodia-warp.pid
}
mod_warp_admit() {
    # 1.7.0 reaps a holder without warp.sh in its command line.
    pid_runs "$$" 'warp\.sh' || return 1
    MOD_WARP_LOCK=/tmp/enodia-warp-start.lock
    lbl_lock_take "$MOD_WARP_LOCK" 'warp\.sh' || { MOD_WARP_LOCK=; return 1; }
    if mod_warp_job; then lbl_lock_drop_owned "$MOD_WARP_LOCK"; MOD_WARP_LOCK=; return 1; fi
    return 0
}
mod_warp_active() (
    mod_warp_job && exit 0
    [ -s "$ENODIA_STATE/.warp-reg" ] || exit 1
    if [ -f "${MOD_LIB_DIR:-$ENODIA_DIR}/label-lib.sh" ]; then . "${MOD_LIB_DIR:-$ENODIA_DIR}/label-lib.sh"; fi
    if mod_main_active awg; then
        if command -v lbl_active_cfg >/dev/null 2>&1; then
            _mwa_active=$(lbl_active_cfg "$ENODIA_STATE")
        else
            _mwa_active=$(head -n 1 "$ENODIA_STATE/.active" 2>/dev/null | tr -d '\r\n')
        fi
        mod_warp_registered "$_mwa_active" && exit 0
    fi
    _mwa_roads="$ENODIA_STATE/.cfg-via"
    [ -f "$_mwa_roads" ] || _mwa_roads=/dev/null
    set -f
    for _mwa_cfg in $(awk -F '\t' '
        FILENAME==ARGV[1] {road[$2]=1; next}
        $1 ~ /^[0-9]+$/ && $3=="awg" && ($6=="on" || road[$1]) {print $4}
    ' "$_mwa_roads" "$ENODIA_STATE/.slots" 2>/dev/null); do
        mod_warp_registered "$_mwa_cfg" && exit 0
    done
    exit 1
)

mod_notify_active() (
    [ ! -f "$ENODIA_STATE/.notify-off" ] && [ -s "$ENODIA_STATE/notify.conf" ] || exit 1
    . "${MOD_LIB_DIR:-$ENODIA_DIR}/conf-lib.sh"
    SMTP_HOST= MAIL_TO=
    conf_load "$ENODIA_STATE/notify.conf" SMTP_HOST MAIL_TO
    [ -n "$SMTP_HOST" ] && [ -n "$MAIL_TO" ]
)

mod_pid_runs() (
    [ -f "$1" ] || exit 1
    command -v pid_runs >/dev/null 2>&1 || . "${MOD_LIB_DIR:-$ENODIA_DIR}/daemon-lib.sh"
    pid_runs "$(cat "$1" 2>/dev/null)" "$2"
)

mod_dns_scan_active() (
    _mds_root=${ENODIA_DNS_SCAN_ROOT:-/tmp/enodia-dns-scan}
    [ -f "$_mds_root/active" ] || exit 1
    _mds_id=$(cat "$_mds_root/active" 2>/dev/null)
    case "$_mds_id" in ''|*[!a-f0-9]*) exit 1 ;; esac
    [ "${#_mds_id}" = 16 ] || exit 1
    command -v proc_ref_alive >/dev/null 2>&1 || . "${MOD_LIB_DIR:-$ENODIA_DIR}/daemon-lib.sh"
    for _mds_ref in launcher guard worker; do
        IFS='|' read -r _mds_pid _mds_start _mds_until 2>/dev/null < "$_mds_root/jobs/$_mds_id/$_mds_ref.ref" || continue
        case "$_mds_pid" in ''|*[!0-9]*|0|1) continue ;; esac
        proc_ref_alive "$_mds_pid" "$_mds_start" && exit 0
    done
    exit 1
)

mod_tasks_reason() {
    awk -v boot="$ENODIA_BOOT/boot.sh" -v script="$ENODIA_DIR/heal.sh" '
        $0 !~ /^[[:space:]]*#/ && ($6==script || ($6==boot && $7=="heal.sh")) {found=1}
        END {exit !found}' "${ENODIA_CRONTAB:-/etc/crontabs/root}" 2>/dev/null || return 1
    if [ -f "$ENODIA_DIR/tasks.sh" ] && [ -s "$ENODIA_STATE/.stock-svc" ] &&
       [ -f "$ENODIA_DIR/stock-svc.sh" ] &&
       sh "$ENODIA_DIR/stock-svc.sh" scheduled >/dev/null 2>&1; then
        echo stock; return 0
    fi
    [ -d "$ENODIA_STATE/tasks" ] && [ -f "${MOD_LIB_DIR:-$ENODIA_DIR}/backup-lib.sh" ] || return 1
    for _mta_task in "$ENODIA_STATE"/tasks/t*.task; do
        [ -f "$_mta_task" ] || continue
        command -v bk_task_read >/dev/null 2>&1 || . "${MOD_LIB_DIR:-$ENODIA_DIR}/backup-lib.sh" || return 1
        _mta_id=${_mta_task##*/}
        bk_id_ok t "${_mta_id%.task}" || continue
        bk_task_read "$_mta_task" && [ "$T_ENABLED" = 1 ] && { echo tasks; return 0; }
    done
    return 1
}

# Hold the same kernel locks as probe and scan launchers until code is retired.
mod_leaf_admit() {
    # Neither the probe nor the DNS scan launcher can enter without flock.
    command -v flock >/dev/null 2>&1 || return 0
    case " $1 " in *" mod-checks "*|*" proto-xray "*)
        exec 6>>/tmp/enodia-probes.lock || return 1
        flock -nx 6 || return 1
        MOD_CHECKS_ADMITTED=1 ;;
    esac
    case " $1 " in *" mod-dns-tools "*|*" mod-doh "*)
        _mla_dns=${ENODIA_DNS_SCAN_ROOT:-/tmp/enodia-dns-scan}
        [ ! -e "$_mla_dns" ] && (umask 077; mkdir "$_mla_dns")
        [ "$(readlink -f "$_mla_dns")" = "$_mla_dns" ] && [ -d "$_mla_dns" ] || return 1
        _mla_mode=$(stat -c '%u:%a' "$_mla_dns") || return 1
        case "$_mla_mode" in "$(id -u)":7[015][015]) ;; *) return 1 ;; esac
        [ ! -L "$_mla_dns/admission.lock" ] || return 1
        exec 7>>"$_mla_dns/admission.lock" || return 1
        flock -nx 7 || return 1 ;;
    esac
}

mod_leaf_release() {
    exec 6>&- 7>&-
    MOD_CHECKS_ADMITTED=0
}

mod_geo_active() (
    if [ -f "${MOD_LIB_DIR:-$ENODIA_DIR}/lists-lib.sh" ]; then . "${MOD_LIB_DIR:-$ENODIA_DIR}/lists-lib.sh"; fi
    _mga_reg="$ENODIA_STATE/geo/actions.tsv"
    if awk -F '\t' '$1!="" && $1 !~ /^#/ && $2 ~ /^(vpn|bypass|block|desync)$/ {found=1}
        END {exit !found}' "$_mga_reg" 2>/dev/null; then
        [ ! -s "$ENODIA_STATE/geo/.snap-out" ] &&
            awk -F '\t' 'NR==1 && $1=="cn" && $2=="bypass" && ($3=="" || $3=="0") && ($5=="" || $5=="0") {p=1}
                END {exit !(NR==1 && p)}' "$_mga_reg" || exit 0
    fi
    [ -f /tmp/dnsmasq.d/11-geo.conf ] || [ -f /tmp/dnsmasq.d/12-geo-block.conf ] ||
        { command -v ls_lock_live >/dev/null && ls_lock_live /tmp/enodia-geo/.build.lock; } ||
        iptables -nL ENODIA_GEOBLK >/dev/null 2>&1 ||
        [ -f /tmp/dnsmasq.d/06-adblock.conf ] || iptables -nL ENODIA_BLK >/dev/null 2>&1 && exit 0
    for _mga_pid in /tmp/enodia-geo.pid /tmp/enodia-geo-update.pid /tmp/enodia-geo-fresh.pid /tmp/enodia-sched/wanted.pid; do
        mod_pid_runs "$_mga_pid" 'geo\.sh' && exit 0
    done
    mod_pid_runs /tmp/enodia-zapret-migrate.pid 'geo\.sh|zapret\.sh|iplist-update\.sh' && exit 0
    for _mga_cat in adblock ipblock; do
        [ -f "$ENODIA_STATE/lists/$_mga_cat/.enabled" ] ||
            { command -v ls_lock_live >/dev/null && ls_lock_live "$(ram_dir "$_mga_cat")/.update.lock"; } ||
            mod_pid_runs "/tmp/enodia-lists-$_mga_cat.pid" 'lists-update\.sh' && exit 0
    done
    command -v guard_live >/dev/null && guard_live ipblock && exit 0
    [ -s "$ENODIA_STATE/geo/want/sched" ] && exit 0
    [ -s "$ENODIA_STATE/geo/want/devices" ] && exit 0
    [ -f "$ENODIA_DIR/access-sched.sh" ] || exit 1
    for _mga_sched in "$ENODIA_STATE"/sched/s*.sch; do
        awk '{sub(/\r$/, "")}
            $0=="enabled=1" {enabled=1}
            /^(cat|cats|geo)=.+/ {geo=1}
            END {exit !(enabled && geo)}' "$_mga_sched" 2>/dev/null && exit 0
    done
    exit 1
)

mod_premium_active() (
    [ -f "$ENODIA_DIR/premium.sh" ] && [ -s "$ENODIA_STATE/.subs" ] || exit 1
    if [ ! -f "$ENODIA_STATE/.vpn-off" ]; then
        _mpa_kind=$(go_implied_transport)
        case "$_mpa_kind" in
            awg)
                sub_premium_parts "$(cat "$ENODIA_STATE/.active" 2>/dev/null | tr -d ' \r\n"\\')" ||
                    sub_premium_parts "$(cat "$ENODIA_STATE/.failover-home" 2>/dev/null | tr -d ' \r\n"\\')" && exit 0 ;;
            xray)
                sub_premium_parts "$(cat "$ENODIA_STATE/.xray-active" 2>/dev/null | tr -d ' \r\n"\\')" && exit 0 ;;
        esac
    fi
    set -f
    for _mpa_cfg in $(awk -F '\t' '$1 ~ /^([2-9]|1[0-3])$/ && ($3=="awg" || $3=="xray") && $6=="on" {print $4}' "$ENODIA_STATE/.slots" 2>/dev/null) \
                    $(awk -F '[\t/]' '$1=="awg" || $1=="xray" {print $2}' "$ENODIA_STATE/.cfg-via" 2>/dev/null); do
        sub_premium_parts "$_mpa_cfg" && exit 0
    done
    exit 1
)

mod_free_active() {
    mod_pid_files 'free-vless\.sh worker' "${PJ_ROOT:-/tmp/enodia-panel-jobs}"/free.*/pid
}

mod_proton_active() (
    _mpr_ram=${ENODIA_PROTON_RAM:-/tmp}
    mod_pid_files 'proton\.sh (start|worker)( |$)' "$_mpr_ram/enodia-proton-start.lock/pid" "$_mpr_ram/enodia-proton.pid" "$_mpr_ram/enodia-proton.start" && exit 0
    { read -r _mpr_pid _mpr_ref < "$_mpr_ram/enodia-proton.start"; } 2>/dev/null || exit 1
    command -v proc_ref_alive >/dev/null 2>&1 || . "${MOD_LIB_DIR:-$ENODIA_DIR}/daemon-lib.sh"
    proc_ref_alive "$_mpr_pid" "$_mpr_ref"
)

mod_subs_active() (
    mod_free_active && exit 0
    [ -f "${MOD_LIB_DIR:-$ENODIA_DIR}/label-lib.sh" ] && . "${MOD_LIB_DIR:-$ENODIA_DIR}/label-lib.sh" || exit 1
    command -v go_implied_transport >/dev/null 2>&1 || . "${MOD_LIB_DIR:-$ENODIA_DIR}/daemon-lib.sh"
    cfg_subs_job_live || cfg_subs_lock_live "$CFG_SUBS_LOCK" && exit 0
    for _msa_pid in /tmp/enodia-subs-relay.*/launch /tmp/enodia-subs-relay.*/pid; do
        mod_pid_runs "$_msa_pid" 'subs-import\.sh|cgi-bin/action' && exit 0
    done
    if [ -f "${MOD_LIB_DIR:-$ENODIA_DIR}/panel-job-lib.sh" ]; then
        . "${MOD_LIB_DIR:-$ENODIA_DIR}/panel-job-lib.sh"
        command -v pj_subs_any_live >/dev/null 2>&1 && pj_subs_any_live && exit 0
    fi
    for _msa_pid in /tmp/enodia-premium.pid /tmp/enodia-premium.start /tmp/enodia-premium-give.*.pid; do
        mod_pid_runs "$_msa_pid" 'premium\.sh' && exit 0
    done
    [ -d /tmp/enodia-premium-start.lock ] && lbl_lock_live /tmp/enodia-premium-start.lock 'premium\.sh' 2 && exit 0
    if [ -s "$ENODIA_STATE/.subs" ]; then
        case "$(cat "$ENODIA_STATE/.subs-interval" 2>/dev/null)" in ''|off) ;; *) exit 0 ;; esac
    fi
    mod_premium_active
)

# Claims and firewall journals can survive a dead usque and a removed exit row.
mod_masque_pending() (
    _mmp_found=0
    for _mmp_dir in /tmp/enodia-masque-main /tmp/enodia-masque-s[2-9] /tmp/enodia-masque-s1[0-3]; do
        if [ -e "$_mmp_dir/claim" ] || [ -L "$_mmp_dir/claim" ] || [ -e "$_mmp_dir/live" ] || [ -L "$_mmp_dir/live" ]; then
            printf '%s\n' "${_mmp_dir##*-}"
            _mmp_found=1
        fi
    done
    [ "$_mmp_found" = 1 ]
)
mod_masque_retry() {
    [ -f "$ENODIA_DIR/transport-masque.sh" ] || return 0
    for _mmr_role in $(mod_masque_pending); do
        # The plugin only retries detached owners, under its session lock.
        if [ "$_mmr_role" = main ]; then
            sh "$ENODIA_DIR/transport-masque.sh" pending-down
        else
            sh "$ENODIA_DIR/transport-masque.sh" slot-pending-down "${_mmr_role#s}"
        fi
    done >/dev/null 2>&1
}
mod_masque_cleanup_reason() {
    echo "Не удалось завершить очистку правил WARP · MASQUE. Повторите отключение VPN или выхода."
}
mod_masque_remove_ready() {
    mod_masque_retry || :
    if mod_masque_pending >/dev/null; then mod_masque_cleanup_reason; return 1; fi
}

# Inactive module caches can be retired only after the new tree is committed.
mod_batch_cleanup() (
    for _mbc_id in $1; do
        case "$_mbc_id" in
            proto-awg) rm -f /tmp/enodia-awg-try.d/*.pid /tmp/enodia-awg*.log ;;
            proto-xray) rm -f /tmp/enodia-xray*.pid /tmp/enodia-xray*.log ;;
            proto-hy2) rm -f /tmp/enodia-hysteria*.pid /tmp/enodia-hysteria*.log ;;
            proto-masque)
                rm -f /tmp/enodia-masque-job /tmp/enodia-masque-register.pid
                for _mq_dir in /tmp/enodia-masque-main /tmp/enodia-masque-s[2-9] /tmp/enodia-masque-s1[0-3]; do
                    [ -d "$_mq_dir" ] && [ ! -L "$_mq_dir" ] && [ ! -e "$_mq_dir/claim" ] &&
                        [ ! -e "$_mq_dir/live" ] && [ ! -d "$_mq_dir/lock" ] || continue
                    rm -f "$_mq_dir/rate" "$_mq_dir/switched" "$_mq_dir/check" "$_mq_dir/options" "$_mq_dir/prefer" "$_mq_dir/retry" "$_mq_dir/trying"
                    rmdir "$_mq_dir" 2>/dev/null || :
                done ;;
            proto-trusttunnel) rm -f /tmp/enodia-trusttunnel*.pid /tmp/enodia-trusttunnel*.log ;;
            proto-zapret) rm -f /tmp/enodia-zapret*.pid /tmp/enodia-zapret*.log /tmp/enodia-zapret-sweep.lock ;;
            proto-byedpi) rm -f /tmp/enodia-byedpi*.pid /tmp/enodia-byedpi*.log \
                /tmp/enodia-byedpi-sweep.lock &&
                rm -rf /tmp/enodia-byedpi-fetch.users ;;
        esac || exit 1
    done
    case " $1 " in *" mod-doh "*)
        rm -f /tmp/enodia-doh.pid /tmp/enodia-doh.log /tmp/enodia-doh.log.bin /tmp/enodia-doh-retry.pid /tmp/enodia-doh-event.pid \
            /tmp/enodia-doh-retunnel.stamp /tmp/.enodia-doh-* /tmp/.enodia-dot-fallback.stamp \
            /tmp/.enodia-odoh-* /tmp/.enodia-quic-fallback.stamp || exit 1 ;;
    esac
    case " $1 " in *" mod-dns-tools "*|*" mod-doh "*)
        rm -f /tmp/enodia-dnsfwd-505[456].pid /tmp/enodia-dnsfwd-505[456].log /tmp/enodia-dnsfwd-505[456].log.bin || exit 1
        # Removing encryption alone leaves the plain rules and their route journal live.
        if [ ! -s /tmp/.enodia-dns-fwd.active ] || [ "${1#*mod-dns-tools}" != "$1" ]; then
            for _mbc_f in /tmp/.enodia-dns-fwd.*; do
                [ ! -f "$_mbc_f" ] || rm -f "$_mbc_f" || exit 1
            done
        fi ;;
    esac
    case " $1 " in *" mod-exits "*)
        rm -f /tmp/enodia-road-failopen /tmp/enodia-road-silent /tmp/enodia-road-repick \
            /tmp/enodia-slot-down.* /tmp/enodia-slot-retry.* /tmp/enodia-slot-ka.* /tmp/enodia-slot-sets || exit 1 ;;
    esac
    case " $1 " in *" mod-routing-ext "*)
        _mbc_reload=0
        if [ -f /tmp/dnsmasq.d/11-geo.conf ] || [ -f /tmp/dnsmasq.d/12-geo-block.conf ]; then _mbc_reload=1; fi
        rm -f /tmp/dnsmasq.d/11-geo.conf /tmp/dnsmasq.d/12-geo-block.conf /tmp/enodia-set.need.geo \
            /tmp/enodia-geo.pid /tmp/enodia-geo-update.pid /tmp/enodia-geo-fresh.pid /tmp/enodia-geo.log
        rm -rf /tmp/enodia-geo
        if [ "$_mbc_reload" = 1 ] && [ -f "$ENODIA_DIR/dns-merge.sh" ]; then
            sh "$ENODIA_DIR/dns-merge.sh" reload
        fi ;;
    esac
    case " $1 " in *" mod-subs "*)
        rm -f /tmp/enodia-premium.json /tmp/enodia-premium-gw /tmp/enodia-premium-next.* \
            /tmp/enodia-premium-wd.* /tmp/enodia-subs-awg-tried /tmp/enodia-subs-update.log ;;
    esac
)

mod_slot_pid_active() (
    for _msp_owner do
        _msp_cmd=$_msp_owner
        [ "$_msp_owner" != byedpi ] || _msp_cmd='ciadpi|byedpi'
        for _msp_pid in /tmp/enodia-"$_msp_owner"-s[2-9].pid /tmp/enodia-"$_msp_owner"-s1[0-3].pid; do
            [ -f "$_msp_pid" ] && mod_pid_runs "$_msp_pid" "$_msp_cmd" && exit 0
        done
    done
    exit 1
)

mod_main_transport() (
    _mmt=
    while IFS= read -r _mmt_line || [ -n "$_mmt_line" ]; do _mmt=$_mmt$_mmt_line; done 2>/dev/null < "$ENODIA_STATE/.transport"
    # A hand edit may leave blanks or a CR; only then is tr worth a process.
    case "$_mmt" in *[[:space:]]*) _mmt=$(printf '%s' "$_mmt" | tr -d ' \t\r\n') ;; esac
    if [ -z "$_mmt" ] && [ -s "$ENODIA_STATE/awg.conf" ]; then _mmt=awg; fi
    printf '%s\n' "$_mmt"
)

mod_main_active() {
    [ ! -f "$ENODIA_STATE/.vpn-off" ] && [ "$(mod_main_transport)" = "$1" ]
}

mod_pid_files() (
    _mpf_pattern=$1; shift
    for _mpf_path do
        [ -f "$_mpf_path" ] && mod_pid_runs "$_mpf_path" "$_mpf_pattern" && exit 0
    done
    exit 1
)

mod_probe_active() ( [ "${MOD_CHECKS_ADMITTED:-0}" = 0 ] && [ -f /tmp/enodia-probes.lock ] && command -v flock >/dev/null 2>&1 && exec 6</tmp/enodia-probes.lock && ! flock -n -x 6 )

mod_sweep_active() (
    [ -f "$1" ] || exit 1
    _msa_time=$(cat "$1" 2>/dev/null)
    case "$_msa_time" in ''|*[!0-9]*) exit 1 ;; esac
    . "${MOD_LIB_DIR:-$ENODIA_DIR}/clock-lib.sh" || exit 1
    [ "$(age_since "$_msa_time")" -lt 150 ]
)

mod_xray_admit_active() (
    _mxa=/tmp/enodia-xray-test.admit
    [ -d "$_mxa" ] || exit 1
    command -v daemon_admit_child_alive >/dev/null 2>&1 || . "${MOD_LIB_DIR:-$ENODIA_DIR}/daemon-lib.sh"
    _mxa_pattern='xray-test|packages\.sh|subs-import|subs-update|cgi-bin/action'
    daemon_admit_child_alive "$_mxa" "$_mxa_pattern" && exit 0
    _mxa_pid=$(cat "$_mxa/pid" 2>/dev/null)
    # Only the reimage worker holding this exact admission may skip its PID.
    if [ -n "$1" ] && [ "$_mxa_pid" = "$$" ] && [ "$(cat "$_mxa/tok" 2>/dev/null)" = "$1" ]; then
        exit 1
    fi
    pid_runs "$_mxa_pid" "$_mxa_pattern"
)

mod_caps_active() {
    awk 'NF && $0 !~ /^#/ && $0 !~ /^v[12]$/ {seen=1} END {exit !seen}' "$ENODIA_STATE/.speed-caps" 2>/dev/null
}
mod_intercept_active() {
    [ -f "$ENODIA_STATE/.dns-intercept" ] ||
        iptables -t nat -S 2>/dev/null | grep -qE '(^| )ENODIA_DNS_INT( |$)'
}
mod_ranking_active() {
    if grep -qsE '^1 ' "$ENODIA_STATE/.ranking-sched" ||
        awk -v boot="$ENODIA_BOOT/boot.sh" -v script="$ENODIA_DIR/server-ranking.sh" '
            $0 !~ /^[[:space:]]*#/ && ($6==script || ($6==boot && $7=="server-ranking.sh")) {found=1}
            END {exit !found}' "${ENODIA_CRONTAB:-/etc/crontabs/root}" 2>/dev/null; then
        MOD_ACTIVE_REASON=ranking
    else
        mod_pid_runs /tmp/enodia-ranking.lock/pid 'server-ranking\.sh (run|now)' && MOD_ACTIVE_REASON=probe
    fi
}

# Verdicts « id=1 id=0 » a caller already has. Only packages.sh fills it, for a read-only answer that asks about every module several
# times; whoever acts on the answer asks live, and so does a caller that holds an admission ($2).
MOD_ACTIVE_SEEN=
mod_active() {
    MOD_ACTIVE_REASON=
    if [ -z "${2:-}" ]; then
        case "$MOD_ACTIVE_SEEN" in
            *" $1=1:"*) MOD_ACTIVE_REASON=${MOD_ACTIVE_SEEN#*" $1=1:"}; MOD_ACTIVE_REASON=${MOD_ACTIVE_REASON%% *}; return 0 ;;
            *" $1=1 "*) return 0 ;;
            *" $1=0 "*) return 1 ;;
        esac
    fi
    case "$1" in
        lang-en) grep -qx 'lang=en' "$ENODIA_STATE/.prefs" 2>/dev/null ;;
        proto-awg)
            mod_main_active awg || mod_slots_active awg || mod_active mod-home-vpn || mod_warp_active ||
                ip link show 2>/dev/null | grep -qE ': (awg([02-9]|1[0-3])|awgs0)[:@]' || # not-wan: live AWG interfaces
                mod_pid_files 'transport-awg\.sh|awg_setup\.sh|amneziawg' /tmp/enodia-awg-try.d/*.pid /tmp/enodia-awg-try.lock/pid || mod_active mod-proton ;;
        proto-xray)
            mod_main_active xray || mod_slots_active xray || mod_probe_active || mod_free_active ||
                mod_pid_files 'xray' /tmp/enodia-xray*.pid /tmp/enodia-xray-test.1081[2-9].lock/pid \
                    /tmp/enodia-xray-meta-warm.lock/pid "${PJ_ROOT:-/tmp/enodia-panel-jobs}"/xcheck.*/pid ||
                mod_xray_admit_active "${2:-}" ;;
        proto-hy2)
            mod_main_active hy2 || mod_slots_active hy2 || mod_free_active ||
                mod_pid_files 'hysteria' /tmp/enodia-hysteria*.pid ;;
        proto-masque) mod_main_active masque || mod_pid_runs /tmp/enodia-masque-session.lock/pid 'transport-masque[.]sh' || mod_slots_active masque || mod_pid_files usque /tmp/enodia-masque*.pid ||
            mod_pid_runs /tmp/enodia-masque.lock/pid 'masque[.]sh' ||
            { mod_masque_pending >/dev/null && MOD_ACTIVE_REASON=masque-cleanup; } ;;
        proto-trusttunnel)
            mod_main_active trusttunnel || mod_slots_active trusttunnel ||
                mod_pid_files 'trusttunnel' /tmp/enodia-trusttunnel*.pid ||
                { [ -f /tmp/enodia-tt-downgrade.lock/pid ] && [ "$(cat /tmp/enodia-tt-downgrade.lock/pid 2>/dev/null)" != "$$" ] &&
                    mod_pid_runs /tmp/enodia-tt-downgrade.lock/pid '(gh-update|pkg-install)\.sh'; } ||
                ip link show 2>/dev/null | grep -qE ': tt([02-9]|1[0-3])[:@]' ;; # not-wan: live TrustTunnel interfaces
        proto-zapret)
            mod_main_active zapret || [ -f "$ENODIA_STATE/.zapret-on" ] ||
                mod_slots_active zapret || [ -s "$ENODIA_STATE/.desync-ips" ] ||
                mod_pid_files 'nfqws|zapret\.sh|nfq-platform\.sh' /tmp/enodia-zapret-nfqws.pid \
                    /tmp/enodia-zapret-daemon.lock/pid /tmp/enodia-zapret-source.lock/pid /tmp/enodia-nfq-platform.lock/pid ||
                mod_sweep_active /tmp/enodia-zapret-sweep.lock ||
                [ -d /tmp/enodia-nfq-platform/xt ] || [ -f /tmp/enodia-nfq-platform/active ] ||
                [ -s /tmp/enodia-nfq-platform/owned.modules ] ;;
        proto-byedpi)
            mod_main_active byedpi || mod_slots_active byedpi ||
                mod_pid_files 'ciadpi|byedpi' /tmp/enodia-byedpi*.pid ||
                mod_sweep_active /tmp/enodia-byedpi-sweep.lock ;;
        mod-exits)
            # Rollback owns the registry lock while it checks whether exits can be retired.
            mod_slots_active '' || [ -s "$ENODIA_STATE/.cfg-via" ] ||
                ip rule show 2>/dev/null | grep -qE '^([78][2-7]|9[2-8]|10[4-9]|11[0-5]):' ||
                { [ -f /tmp/.enodia-slots.lock/pid ] && [ "$(cat /tmp/.enodia-slots.lock/pid 2>/dev/null)" != "$$" ] &&
                    mod_pid_runs /tmp/.enodia-slots.lock/pid 'slots\.sh|road\.sh|cgi-bin/(action|backup)|subs-import\.sh|pkg-install\.sh'; } ||
                mod_pid_runs /tmp/enodia-road.lock/pid 'road\.sh|cgi-bin/(action|backup)|warp\.sh' ||
                mod_pid_runs /tmp/enodia-road-wire.lock/pid 'road\.sh' ||
                mod_slot_pid_active xray hysteria trusttunnel masque byedpi hev ||
                ip link show 2>/dev/null | grep -qE ': (awg|xtun|tt|mq)([2-9]|1[0-3])[:@]' ;; # not-wan: live exit interfaces
        mod-doh)
            mod_fwd_active encrypted ||
            [ "$(cat "$ENODIA_STATE/.doh-on" 2>/dev/null)" = on ] ||
                [ -f /tmp/.enodia-doh-auto-on ] ||
                mod_pid_runs /tmp/enodia-doh.pid 'https-dns-proxy|dot-proxy|quic-dns-proxy' ||
                mod_pid_runs /tmp/enodia-doh-retry.pid 'doh-retry|transport\.sh dns' ||
                grep -qs 'server=127\.0\.0\.1#5053' /tmp/dnsmasq.d/00-upstream.conf /etc/dnsmasq.d/00-upstream.conf ||
                mod_dns_scan_active ;;
        shared-socks-tun)
            mod_active proto-xray || mod_active proto-hy2 || mod_active proto-byedpi ||
                mod_pid_runs /tmp/enodia-hev.pid 'hev' || mod_slot_pid_active hev ||
                ip link show 2>/dev/null | grep -qE ': xtun([2-9]|1[0-3])?[:@]' ;; # not-wan: live SOCKS tunnel interfaces
        mod-home-vpn) [ -f "$ENODIA_STATE/server/.on" ] || ip link show dev awgs0 >/dev/null 2>&1 ;;
        mod-usb-store)
            [ -f "$ENODIA_STATE/.bin-store" ] || [ -f "$ENODIA_BOOT/.full-store" ] ||
                ( command -v store_mode_alive >/dev/null 2>&1 || . "${MOD_LIB_DIR:-$ENODIA_DIR}/daemon-lib.sh"; store_mode_alive ) ;;
        mod-warp) mod_warp_active ;;
        mod-proton) mod_proton_active ;;
        mod-routing-ext) mod_geo_active ;;
        mod-subs) mod_subs_active ;;
        mod-parental)
            if [ -s "$ENODIA_STATE/sched/.pauses" ]; then MOD_ACTIVE_REASON=pause
            elif grep -qEs '^[[:space:]]*[^#]*access-sched\.sh tick' "${ENODIA_CRONTAB:-/etc/crontabs/root}" &&
                awk '{gsub(/\r/, ""); if ($0=="enabled=1") active=1} END {exit !active}' "$ENODIA_STATE"/sched/s*.sch 2>/dev/null; then
                MOD_ACTIVE_REASON=schedule
            elif mod_caps_active; then MOD_ACTIVE_REASON=speed
            else return 1; fi ;;
        mod-tasks)
            if MOD_ACTIVE_REASON=$(mod_tasks_reason); then return 0
            elif mod_notify_active; then MOD_ACTIVE_REASON=mail
            else return 1; fi ;;
        mod-checks)
            if mod_ranking_active; then return 0
            elif mod_probe_active || mod_pid_runs /tmp/enodia-srv-check.lock/pid 'cgi-bin/(ping|action)|xray-batch\.sh'; then MOD_ACTIVE_REASON=probe
            else return 1; fi ;;
        mod-dns-tools)
            if mod_fwd_active any; then return 0
            elif grep -qsE '^[[:space:]]*[^#[:space:]]' "$ENODIA_STATE/.dns-hosts" ||
                [ -f /tmp/dnsmasq.d/08-dns-hosts.conf ] || [ -f /tmp/dnsmasq.d/enodia-hosts.conf ]; then MOD_ACTIVE_REASON=hosts
            elif [ -f "$ENODIA_STATE/.split-runet" ] || [ -f "$ENODIA_STATE/.dns-split" ] ||
                [ -f /tmp/dnsmasq.d/09-split-runet.conf ] || [ -f /tmp/dnsmasq.d/enodia-split.conf ]; then MOD_ACTIVE_REASON=split
            elif mod_intercept_active; then MOD_ACTIVE_REASON=intercept
            elif mod_dns_scan_active; then MOD_ACTIVE_REASON=scan
            else return 1; fi ;;
        *) return 1 ;;
    esac
}

mod_fwd_active() {
    if [ -e /tmp/.enodia-dns-fwd.pending ]; then MOD_ACTIVE_REASON=pending; return 0; fi
    # Derived listeners have no user registry entry, even during backoff.
    if [ -s /tmp/.enodia-dns-fwd.ports ]; then
        while read -r _mlfp _mlfk _mlfr; do
            case "$1:$_mlfk" in
                any:desync\|*|encrypted:desync\|*|quic:desync\|doh3\|*|quic:desync\|doq\|*) MOD_ACTIVE_REASON=fwd; return 0 ;;
            esac
        done < /tmp/.enodia-dns-fwd.ports
    fi
    if [ "$1" = any ]; then
        [ -f /tmp/dnsmasq.d/enodia-dns-fwd.conf ] || grep -qs '^[0-9][0-9]*	1	' "$ENODIA_STATE/.dns-fwd" || return 1
        MOD_ACTIVE_REASON=fwd
    else
        awk -F '\t' -v kind="$1" '$2==1 && $4!="plain" && (kind!="quic" || $4=="doq" || $4=="doh3"){yes=1} END{exit !yes}' "$ENODIA_STATE/.dns-fwd" 2>/dev/null
    fi
}
# Normalize a selection, optionally excluding one ID. A failed sort must not
# be mistaken for an empty selection.
mod_selection() (
    set -f
    _ml_sorted=$(printf '%s\n' $1 | LC_ALL=C sort -u) || exit 1
    _ml_joined=
    for _ml_word in $_ml_sorted; do
        [ "$_ml_word" = "${2:-}" ] || _ml_joined="$_ml_joined${_ml_joined:+ }$_ml_word"
    done
    printf '%s' "$_ml_joined"
)

# Arguments: preset, previous selection, EN preference. Output sorted IDs.
mod_closure() (
    # Before swap, read live configuration and processes using the incoming catalog libraries.
    MOD_LIB_DIR=${4:-$ENODIA_DIR}
    case "$1:$3" in full:[01]|lite:[01]|custom:[01]) ;; *) exit 1 ;; esac
    _ml_active=
    for _ml_id in $MOD_IDS; do
        if mod_active "$_ml_id"; then _ml_active="$_ml_active $_ml_id"; fi
    done
    # Keep the payload for installed transports even while they are idle.
    if mod_socks_installed; then _ml_active="$_ml_active shared-socks-tun"; fi
    _ml_selected=$(printf '%s\n' "$MOD_META" | LC_ALL=C awk -F '|' -v preset="$1" -v prior="$2" -v en="$3" -v active="$_ml_active" '
        BEGIN {
            n=split(prior,v," "); for(i=1;i<=n;i++) old[v[i]]=1
            n=split(active,v," "); for(i=1;i<=n;i++) want[v[i]]=1
        }
        NF==5 {
            id=$1; deps[id]=$2
            if (id=="lang-en") {if(en==1) want[id]=1}
            else if (preset=="full" || (preset=="lite" && $4==1) ||
                     (preset=="custom" && (old[id] || ($5!="" && old[$5])))) want[id]=1
        }
        END {
            changed=1
            while(changed) {
                changed=0
                for(id in deps) if(want[id]) {
                    n=split(deps[id],v," ")
                    for(i=1;i<=n;i++) if(v[i]!="" && !want[v[i]]) {want[v[i]]=1; changed=1}
                }
            }
            for(id in deps) if(want[id]) print id
        }') || exit 1
    mod_selection "$_ml_selected"
)

# Modules that a preset includes and the installed release did not know by name.
# One it did know was left out by its owner. The installed catalog is read as
# data: file names prove nothing, a new module can take over an older path.
mod_new_ids() (   # preset, catalog of the installed release, installed IDs
    _mni_old=$(sed -n "s/^MOD_IDS='\(.*\)'$/\1/p" "$2")
    for _mni_id in $MOD_IDS; do
        case " $_mni_old lang-en " in *" $_mni_id "*) continue ;; esac
        if [ "$_mni_id" = mod-proton ]; then
            # Before this split every AmneziaWG owner had Proton. An unreadable
            # previous catalog cannot prove that the owner removed it separately.
            case " ${3:-} " in *" proto-awg "*) ;; *) continue ;; esac
        else
            [ -n "$_mni_old" ] || continue
            [ "$1" = full ] || { [ "$1" = lite ] && mod_default_lite "$_mni_id"; } || continue
        fi
        printf '%s ' "$_mni_id"
    done
)

mod_project_paths() (
    printf '%s\n' "$MOD_CORE_FILES" modules-lib.sh update-manifest.txt
    for _ml_id in $1; do mod_paths "$_ml_id"; done
)

mod_core_size() (
    cd "$ENODIA_DIR" || { echo 0; exit 0; }
    # Use the deployed files because the builder's Core list carries paths only.
    stat -c %s $(mod_project_paths "") 2>/dev/null | awk '{n+=$1} END {printf "%.0f\n", n}'
)

# JSON and shell arithmetic both need an unambiguous decimal value.
mod_gen_read() {
    MOD_GEN=$1
    case "$MOD_GEN" in ''|*[!0-9]*|0?*) MOD_GEN=0 ;; esac
}

mod_generation() (
    _ml_gen=0
    if mod_state_matches; then _ml_gen=$(mod_field "$ENODIA_STATE/.code-modules" mods_gen); fi
    mod_gen_read "$_ml_gen"
    printf '%s\n' "$MOD_GEN"
)

# Read .code-modules + VERSION once without forks or subshells (shared by mod_snapshot_read).
_mod_snap_meta() {
    _msm_code=""; _msm_gen=""; _msm_mods=""
    _msm_cs=0; _msm_gs=0; _msm_ms=0
    if [ -s "$ENODIA_STATE/.code-modules" ] && [ -f "$ENODIA_DIR/modules-lib.sh" ]; then
        while IFS= read -r _msm_l || [ -n "$_msm_l" ]; do
            case "$_msm_l" in
                code=*)     [ "$_msm_cs" = 1 ] || { _msm_code=${_msm_l#code=}; _msm_cs=1; } ;;
                mods_gen=*) [ "$_msm_gs" = 1 ] || { _msm_gen=${_msm_l#mods_gen=}; _msm_gs=1; } ;;
                modules=*)  [ "$_msm_ms" = 1 ] || { _msm_mods=${_msm_l#modules=}; _msm_ms=1; } ;;
            esac
        done 2>/dev/null < "$ENODIA_STATE/.code-modules"
    fi
    _msm_live=""
    if [ -r "$ENODIA_DIR/VERSION" ]; then
        while IFS= read -r _msm_v || [ -n "$_msm_v" ]; do
            case "$_msm_v" in CODE=*) _msm_live=${_msm_v#CODE=}; break ;; esac
        done 2>/dev/null < "$ENODIA_DIR/VERSION"
    fi
    _msm_match=0
    [ -n "$_msm_live" ] && [ "$_msm_code" = "$_msm_live" ] && _msm_match=1
}

# Read a consistent generation and its installed module IDs into MOD_SNAP_GEN / MOD_SNAP_IDS (0 forks, 0 subshells).
# Probes [ -f ] only for modules present in the wanted set, avoiding 84 probes on Lite.
mod_snapshot_read() {
    MOD_SNAP_GEN=null; MOD_SNAP_IDS=""
    for _ml_attempt in 1 2 3; do
        _mod_snap_meta
        if [ "$_msm_match" = 1 ]; then _ml_before=$_msm_gen; else _ml_before=0; fi
        mod_gen_read "$_ml_before"; _ml_before=$MOD_GEN
        _ml_wanted=$MOD_IDS
        if [ "$_msm_match" = 1 ]; then
            _ml_wanted=$_msm_mods
        elif mod_release_present; then
            _ml_wanted=""
        fi
        _ml_have=" "; _ml_miss=" "
        if [ -n "$_ml_wanted" ]; then
            _ml_ifs=$IFS; IFS=$_MOD_NL
            for _ml_row in $MOD_FILES; do
                _ml_id=${_ml_row%%|*}
                case " $_ml_wanted " in *" $_ml_id "*) ;; *) continue ;; esac
                _ml_path=${_ml_row#*|}; _ml_path=${_ml_path%%|*}
                [ -n "$_ml_path" ] || continue
                _ml_have="$_ml_have$_ml_id "
                [ -f "$ENODIA_DIR/$_ml_path" ] || _ml_miss="$_ml_miss$_ml_id "
            done
            IFS=$_ml_ifs
        fi
        _ml_ids=""
        for _ml_module in $MOD_IDS; do
            case " $_ml_wanted " in
                *" $_ml_module "*)
                    case "$_ml_have" in *" $_ml_module "*)
                        case "$_ml_miss" in *" $_ml_module "*) ;; *) _ml_ids="$_ml_ids${_ml_ids:+ }$_ml_module" ;; esac ;;
                    esac ;;
            esac
        done
        _mod_snap_meta
        if [ "$_msm_match" = 1 ]; then _ml_after=$_msm_gen; else _ml_after=0; fi
        mod_gen_read "$_ml_after"; _ml_after=$MOD_GEN
        if [ "$_ml_before" = "$_ml_after" ] && [ ! -f "$ENODIA_BOOT/.mod-recovery" ]; then
            MOD_SNAP_GEN=$_ml_before
            MOD_SNAP_IDS=$_ml_ids
            return 0
        fi
    done
    MOD_SNAP_GEN=null; MOD_SNAP_IDS=""
    return 0
}

# Read a consistent generation and its installed module IDs.
mod_snapshot() {
    mod_snapshot_read
    printf '%s%s\n' "$MOD_SNAP_GEN" "${MOD_SNAP_IDS:+ $MOD_SNAP_IDS}"
}

mod_ids_json() {
    case $- in *f*) _mij_glob= ;; *) _mij_glob=1; set -f ;; esac
    _mij_sep=
    for _mij_id in $*; do printf '%s"%s"' "$_mij_sep" "$_mij_id"; _mij_sep=,; done
    [ -z "$_mij_glob" ] || set +f
}

mod_next_generation() (
    _ml_stategen=$(mod_generation)
    _ml_bootgen=
    if [ -f "$ENODIA_BOOT/.mods-gen" ]; then IFS= read -r _ml_bootgen < "$ENODIA_BOOT/.mods-gen"; fi
    mod_gen_read "$_ml_bootgen"; _ml_bootgen=$MOD_GEN
    # Leave room for the increment even on a shell with 32-bit arithmetic.
    [ "${#_ml_bootgen}" -lt 10 ] || _ml_bootgen=0
    [ "${#_ml_stategen}" -lt 10 ] || _ml_stategen=0
    if [ "$_ml_bootgen" -gt "$_ml_stategen" ]; then _ml_stategen=$_ml_bootgen; fi
    printf '%s\n' "$((_ml_stategen + 1))"
)

mod_state_write() {
    _ml_notice=
    if [ "$5" = 1 ]; then _ml_notice="
migrated=1"; fi
    _ml_full_sha=$(update_sha256 "$ENODIA_STATE/.pkg-sums.full") || return 1
    lbl_durable "$ENODIA_BOOT/.mods-gen" 600 text "$2" &&
        lbl_durable "$ENODIA_STATE/.code-modules" 600 text "code=$(mod_field "$ENODIA_DIR/VERSION" CODE)
full_sums_sha=$_ml_full_sha
preset=$1
mods_gen=$2
modules=$3
lang_en=$4$_ml_notice" && sync
}

# The selection and the generated manifest have different lifetimes from the
# full package. All ordinary file hashes still come from the full receipts.
mod_project_sums() (
    _ml_manifest_sum=$(update_sha256 "$3") || exit 1
    awk -v manifest="$_ml_manifest_sum" '
        NR==FNR {
            if (NF!=2 || length($1)!=64 || $1 ~ /[^0-9a-f]/ || $2 in digests) bad=1
            digests[$2]=$1; next
        }
        {
            if (!($0 in digests) || seen[$0]++) {bad=1; next}
            hash=($0=="update-manifest.txt") ? manifest : digests[$0]
            print hash "  " $0
        }
        END {if (!seen["modules-lib.sh"] || !seen["update-manifest.txt"] || bad) exit 1}
    ' "$2" "$1"
)

mod_verify_tree() (
    cd -P -- "$1" || exit 1
    _ml_expected=$(LC_ALL=C sort "$2") || exit 1
    [ "$_ml_expected" = "$(sed '/^[[:space:]]*#/d; /^[[:space:]]*$/d' update-manifest.txt | LC_ALL=C sort)" ] &&
        [ "$_ml_expected" = "$(awk '{print $2}' .pkg-sums | LC_ALL=C sort)" ] &&
        cmp -s .pkg-sums "$3" && update_verify_sums . .pkg-sums || exit 1
    while IFS= read -r _ml_path; do
        [ ! -L "$_ml_path" ] || exit 1
        if update_ws_exec_rel "$_ml_path"; then [ -x "$_ml_path" ] || exit 1; fi
    done < "$2"
)

# An empty target denotes a pre-module release for the panel's preview.
mod_policy_rollback() (
    _mpr_target=${1:-/dev/null}
    _mpr_groups="$ENODIA_STATE/groups/groups.tsv"
    if [ -f "$_mpr_groups" ] && ! grep -qs '^dev_geo_commit()' "$_mpr_target/groups.sh" &&
        awk -F '\t' 'NF==6 && $1~/^g[0-9]+$/ && $2==1 && $5~/^@geo:/ && $6!="" {found=1; exit} END{exit !found}' "$_mpr_groups"; then
        echo 'Прежняя версия не поддерживает включённые категории для устройств. Отключите эти правила перед откатом.'
        exit 1
    fi
    if [ -d "$ENODIA_STATE/sched" ] && [ -f "$ENODIA_DIR/access-sched.sh" ] &&
        { ! grep -qs '^sc_pause_read()' "$_mpr_target/access-sched.sh" ||
          { [ -n "${2:-}" ] && ! grep -qxF access-sched.sh "$2"; }; }; then
        sh "$ENODIA_DIR/access-sched.sh" rollback-restrictions >/dev/null
        [ "$?" = 1 ] || {
            echo 'Прежняя версия не поддерживает обязательные перерывы и паузы. Они перестанут действовать и могут вернуться после обновления. Отключите их перед откатом.'
            exit 1
        }
    fi
)

mod_guard_rollback() (
    [ "$#" -lt 3 ] || mod_policy_rollback "$3" "$1" || exit 1
    _ml_active=
    for _ml_id in $MOD_IDS; do
        mod_active "$_ml_id" || continue
        if [ "$_ml_id:$2" = lang-en:legacy ] && grep -qxF 'web/assets/panel.js' "$1"; then continue; fi
        _ml_active="$_ml_active $_ml_id"
    done
    _ml_required=$(mod_expand_deps "$_ml_active") || exit 1
    for _ml_id in $_ml_required; do
        for _ml_path in $(mod_paths "$_ml_id"); do
            # Versioned assets use a different pathname in the older release. A screen chunk proves nothing either way:
            # the older release may keep that screen inside panel.js.
            case "$_ml_id:$_ml_path" in
                *:web/assets/ui-*.js|*:web/assets/ui-*.js.gz) ;;
                lang-en:web/assets/lang-en-*.js.gz)
                    grep -qE '^web/assets/lang-en(-[0-9]+\.js\.gz|\.js)$' "$1" || exit 1 ;;
                *)
                    grep -qxF "$_ml_path" "$1" && continue
                    [ "$?" = 1 ] || exit 1
                    # The subscription owner can be active without its search helper.
                    # Proton's whole owner is active only during its search.
                    if [ "$_ml_id:$_ml_path" = mod-subs:free-vless.sh ]; then
                        mod_free_active && exit 1
                        continue
                    fi
                    # The installed installer retires site DNS before the swap.
                    # Allow an older tools module, never half a listener owner.
                    case "$_ml_path" in dns-fwd.sh|dns-fwd-proxy.sh)
                        grep -qxE 'dns-fwd(-proxy)?\.sh' "$1" && exit 1
                        [ "$?" = 1 ] && continue
                        exit 1 ;;
                    esac
                    # Only a verified pre-module inventory may predate these tools.
                    [ "$2" = legacy ] || exit 1
                    case "$_ml_path" in
                        xray-batch.sh|udp-check.sh|rt-import.sh|wifi-control.sh) continue ;;
                        speed-cap.sh) mod_caps_active || continue; echo 'в снимке нет ограничения скорости' ;;
                        dns-intercept.sh) mod_intercept_active || continue; echo 'в снимке нет перехвата DNS' ;;
                        server-ranking.sh) mod_ranking_active || continue; echo 'в снимке нет проверки серверов по расписанию' ;;
                    esac
                    exit 1 ;;
            esac
        done
    done
)
