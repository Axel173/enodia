#!/bin/sh
# cron-lib.sh — the ONLY lock around writing the crontab. Sourced; takes and drops one lock, nothing else.
#
# WHY. Six writers change /etc/crontabs/root by read-modify-write: install.sh (cron_put, the legacy line), update-sched.sh
# (write_cron), boot.sh (cron_to_boot), uninstall.sh (step_cron, cron-restore) and tasks.sh (every derivation). Each reads the
# file, changes its own lines and writes the whole back; two at once — the later write was built from a file without the earlier
# one's line, and that line is gone (review s.106, PLAUSIBLE: heal's line lost = a router that raises nothing after a reboot, the
# watchdog's — a dead VPS with nobody to fail open). Their logic stays theirs; what they share is this ONE lock, taken before the
# read and dropped after the write.
#
# THE LOCK is a directory (mkdir is atomic on every FS here) with the holder's pid inside. A holder that died (uhttpd SIGKILLs a
# CGI, a pulled drive) is judged by /proc/<pid>. «No pid file» is not «dead» by itself — the owner may be between its mkdir and
# its write — so only a pid file missing for CRON_LOCK_NOPID waits in a row is (counted in waits: no clock, it jumps at boot).
# NESTING: a holder runs another writer as its child (uninstall's step_cron hands the crontab to `tasks.sh apply`), and the child
# would wait for its own parent. The holder exports ENODIA_CRON_HOLDER=<its pid>; a writer that finds the lock held by exactly that
# pid goes on without taking it (and leaves it to its parent).
# SAFE UNDER `set -e` (install.sh runs with it, and cron_put is called at its top level): no bare `x=$(failing)` here — a missing
# pid file read that way exited the installer on every install and update (review s.153 r1, reproduced on BE7000's busybox).
# THE WAIT HAS A CEILING (CRON_LOCK_WAIT seconds): past it the writer goes on WITHOUT the lock and says so on stderr — the line a
# person or the installer needs is worth more than the race this lock closes; a pid reused by another process cannot wedge cron.
CRON_LOCK=${CRON_LOCK:-/tmp/enodia-cron.lock}
CRON_LOCK_WAIT=${CRON_LOCK_WAIT:-30}
CRON_LOCK_NOPID=3
CRON_HELD=0
CRON_DEPTH=0
CRON_LOCK_AT=""

# cron_lock_of <crontab> — the lock of THAT file: the real crontab's lives in /tmp (CRON_LOCK); any other path (a stand's world
# substitutes the file) gets its own beside it, so worlds side by side never wait for each other.
cron_lock_of() {
    _cl_table=${1:-/etc/crontabs/root}
    if [ "$_cl_table" = "${ENODIA_CRON_DRAFT:-}" ]; then _cl_table=$ENODIA_CRON_LIVE; fi
    case "$_cl_table" in /etc/crontabs/root) printf '%s' "$CRON_LOCK" ;; *) printf '%s' "$_cl_table.enodia-lock" ;; esac
}

# cron_pid_live <pid> — the holder still runs: its /proc entry exists and is not a ZOMBIE (a dead writer whose parent is busy
# keeps /proc/<pid> until it is reaped — read as alive, it wedged every other writer up to the ceiling).
cron_pid_live() {
	[ -d "/proc/$1" ] || return 1
	case "$(sed -n 's/^State:[[:space:]]*\(.\).*/\1/p' "/proc/$1/status" 2>/dev/null)" in Z) return 1 ;; esac
	return 0
}

# cron_hold [crontab] [strict_rc] — take the lock or borrow an ancestor's. A strict caller supplies the refusal status.
# RE-ENTRANT within one
# process (a writer whose helper takes it too): a second hold only counts, and only the matching last drop gives it back — else
# the inner pair reset the flag and the outer drop left the lock behind.
cron_hold() {
	if [ "$CRON_HELD" = 1 ]; then CRON_DEPTH=$((CRON_DEPTH + 1)); return 0; fi
	CRON_HELD=0; CRON_LOCK_AT=$(cron_lock_of "${1:-}")
	_chp=$(cat "$CRON_LOCK_AT/pid" 2>/dev/null) || _chp=""
	if [ -n "${ENODIA_CRON_HOLDER:-}" ] && [ "$_chp" = "$ENODIA_CRON_HOLDER" ]; then return 0; fi
	_chw=0; _chn=0
	_ch_recovery="${ENODIA_BOOT:-/data/usr/app/enodia-boot}/.mod-recovery"
	# The lock beside a crontab whose directory is not made yet (a fresh router, a stand's world): make the directory — the writer
	# makes it anyway. A lock that CANNOT be made (mkdir fails and nothing is there: read-only, no space, a file in the way) is
	# nobody's to wait for — go on at once; waiting is only for a lock somebody holds (it cost every write the whole ceiling).
	[ -d "${CRON_LOCK_AT%/*}" ] || mkdir -p "${CRON_LOCK_AT%/*}" 2>/dev/null
	until mkdir "$CRON_LOCK_AT" 2>/dev/null; do
		if [ ! -e "$CRON_LOCK_AT" ]; then
			mkdir "$CRON_LOCK_AT" 2>/dev/null && break
			[ -e "$CRON_LOCK_AT" ] || {
				[ -z "${2:-}" ] || return "$2"
				echo "cron-lib: cannot make the crontab lock $CRON_LOCK_AT — writing without it" >&2; return 0
			}
		fi
		_chp=$(cat "$CRON_LOCK_AT/pid" 2>/dev/null) || _chp=""
		# A corpse is removed only while the lock still names it: two waiters that both saw it dead would otherwise race, and the
		# later `rm` take the lock the earlier one had just made (the window shrinks to the read below; the ceiling bounds the rest).
		if [ -n "$_chp" ]; then
			_chn=0
			if ! cron_pid_live "$_chp"; then
				# Undo owns the saved table after the transaction process dies.
				if [ "${CRON_RECOVERING:-0}" = 0 ] && [ -f "$_ch_recovery" ]; then return 1; fi
				if [ "$(cat "$CRON_LOCK_AT/pid" 2>/dev/null)" = "$_chp" ] && rm -rf "$CRON_LOCK_AT" 2>/dev/null; then continue; fi
			fi
		else
			_chn=$((_chn + 1))
			if [ "$_chn" -gt "$CRON_LOCK_NOPID" ] && [ ! -s "$CRON_LOCK_AT/pid" ] && rm -rf "$CRON_LOCK_AT" 2>/dev/null; then
				_chn=0; continue
			fi
		fi
		_chw=$((_chw + 1))
		if [ "$_chw" -gt "$CRON_LOCK_WAIT" ]; then
			[ -z "${2:-}" ] || return "$2"
			if [ ! -f "$CRON_LOCK_AT/transaction" ]; then
				echo "cron-lib: the crontab lock is held by ${_chp:-?} for over $CRON_LOCK_WAIT s — writing without it" >&2
				return 0
			fi
		fi
		sleep 1
	done
	# The pid must LAND (a full /tmp: `>` makes the file and the write fails — an empty pid its holder would not recognise to drop,
	# review s.153 r2): not written — the lock goes, the write goes on without it (and a `set -e` caller survives).
	if ! { echo "$$" > "$CRON_LOCK_AT/pid"; } 2>/dev/null || [ "$(cat "$CRON_LOCK_AT/pid" 2>/dev/null)" != "$$" ]; then
		rm -rf "$CRON_LOCK_AT" 2>/dev/null
		[ -z "${2:-}" ] || return "$2"
		echo "cron-lib: the crontab lock's pid did not land in $CRON_LOCK_AT — writing without it" >&2
		return 0
	fi
	CRON_HELD=1
	ENODIA_CRON_HOLDER=$$; export ENODIA_CRON_HOLDER
	return 0
}

# Take an exclusive publication lease for a journaled change.
cron_tx_hold() {
    cron_hold "$1" || return 1
    [ "$(cat "$(cron_lock_of "$1")/pid" 2>/dev/null)" = "${ENODIA_CRON_HOLDER:-x}" ] || return 1
    : > "$(cron_lock_of "$1")/transaction"
}

# cron_drop [all] — give back what cron_hold took (nothing when it took nothing: an ancestor's lock, the ceiling passed). `all` —
# whatever the nesting depth: an EXIT trap's word (a `jfail` inside a held section must not leave the lock to a pid that may be
# reused — review s.153 r1).
cron_drop() {
	[ "$CRON_HELD" = 1 ] || return 0
	[ "${1:-}" = all ] && CRON_DEPTH=0
	if [ "$CRON_DEPTH" -gt 0 ]; then CRON_DEPTH=$((CRON_DEPTH - 1)); return 0; fi
	[ "$(cat "$CRON_LOCK_AT/pid" 2>/dev/null)" = "$$" ] && rm -rf "$CRON_LOCK_AT"
	CRON_HELD=0
	unset ENODIA_CRON_HOLDER
	return 0
}

# The installer and reactivation use the same fallback schedule for core jobs.
cron_core_schedule() {
    case "$1" in
        heal.sh) printf '%s\n' '*/1 * * * *' ;;
        watchdog.sh) printf '%s\n' '*/2 * * * *' ;;
        *) return 1 ;;
    esac
}

# Replace or remove ONLY owned Enodia cron entries for <script> by command field
# (bootstrap, direct $ENODIA_DIR, or legacy .../enodia/ and .../awg/ paths).
# Foreign lines mentioning the script name in arguments are never touched.
cron_owned_replace() {   # <crontab> <boot_cmd> <code_dir> <script> [new_line] [read|schedule]
    _cor_src=$1
    [ -f "$_cor_src" ] || _cor_src=/dev/null
    awk -v boot="$2" -v dir="$3" -v target="$4" -v add="${5:-}" -v mode="${6:-}" '
        BEGIN {
            if (dir != "" && substr(dir, length(dir)) != "/") dir = dir "/"
            tail = "/" target
            tlen = length(tail)
            emitted = 0
        }
        /^[[:space:]]*#/ { if (mode!="read") print; next }
        {
            c = $6; a = $7; b = $8
            if (c == "sh" || c == "/bin/sh") { c = a; a = b }
            own = (boot != "" && c == boot && a == target) || (dir != "" && c == dir target)
            if (mode != "" && (c == "/data/usr/app/enodia/" target || c == "/data/usr/app/awg/" target)) own=1 # flash-lit: exact historical commands. legacy-name: old awg crontabs.
            if (mode == "" && !own && length(c) > tlen && substr(c, length(c) - tlen + 1) == tail) {
                p = substr(c, 1, length(c) - tlen)
                if (p ~ /\/(enodia|awg)$/) own = 1
            }
            if (mode=="read") { if (own) { print; exit }; next }
            if (own) {
                if (add != "" && !emitted) { print add; emitted = 1 }
                next
            }
            print
        }
        END { if (add != "" && !emitted) print add }' "$_cor_src"
}

# The projection owns only bootstrap or direct Enodia jobs. A user's command
# may mention any of these scripts in its arguments.
cron_module_lines() {
    awk -v boot="$ENODIA_BOOT/boot.sh" -v dir="$ENODIA_DIR/" -v drop="$2" -v plain="$3" -v add="$4" '
        BEGIN {n=split(drop, names); for(i=1;i<=n;i++) omit[names[i]]=1}
        /^[[:space:]]*#/ {
            if(plain) sub(/[[:space:]]+#enodia-task:[0-9a-f]+[[:space:]]*$/, "")
            print; next
        }
        {
            script=($6==boot ? $7 : (index($6,dir)==1 ? substr($6,length(dir)+1) : ""))
            if(script=="heal.sh") heal=1
            if(script!="") seen[script]=1
            if(omit[script]) next
            if(plain) sub(/[[:space:]]+#enodia-task:[0-9a-f]+[[:space:]]*$/, "")
            print
        }
        END {
            if(!heal || !add) exit
            if(!omit["traffic-acct.sh"] && !seen["traffic-acct.sh"])
                print "*/5 * * * * " boot " traffic-acct.sh >/dev/null 2>&1"
            if(!omit["access-sched.sh"] && !seen["access-sched.sh"])
                print "*/1 * * * * " boot " access-sched.sh tick >/dev/null 2>&1"
        }' "$1"
}

cron_module_reload() {
    [ -z "${ENODIA_CRON_DRAFT:-}" ] || return 0
    /etc/init.d/cron restart >/dev/null 2>&1 ||
        /etc/init.d/crond restart >/dev/null 2>&1 || killall -HUP crond 2>/dev/null || :
}

# Before unlinking, derive plain adopted tasks while their owner still exists.
# After publishing, drop stale jobs and restore periodic jobs only under heal.
cron_module_project() (
    _cmp_file=${4:-${ENODIA_CRONTAB:-/etc/crontabs/root}}
    [ -f "$_cmp_file" ] || exit 0
    [ ! -L "$_cmp_file" ] || exit 1
    _cmp_drop=$1 _cmp_work=$2 _cmp_add=$3 _cmp_plain=0 _cmp_src=$_cmp_file
    case " $_cmp_drop " in
        *" tasks.sh "*)
            if [ -f "$ENODIA_DIR/tasks.sh" ] && [ -d "$ENODIA_STATE/tasks" ]; then
                _cmp_tasks="$ENODIA_DIR/tasks.sh"
                if ! grep -qsF "release-cron)" "$_cmp_tasks"; then
                    _cmp_tasks="${5:-$ENODIA_DIR}/tasks.sh"
                fi
                ENODIA_DIR="${_cmp_tasks%/*}" ENODIA_STATE="$ENODIA_STATE" ENODIA_BOOT="$ENODIA_BOOT" \
                    ENODIA_CRONTAB="$_cmp_file" sh "$_cmp_tasks" release-cron "$_cmp_file" "$_cmp_work/cron-released" || exit 1
                _cmp_src="$_cmp_work/cron-released"
            fi
            _cmp_plain=1 ;;
    esac
    lbl_commit_out "$_cmp_work/cron-projected" cron_module_lines "$_cmp_src" "$_cmp_drop" "$_cmp_plain" "$_cmp_add" || exit 1
    cmp -s "$_cmp_file" "$_cmp_work/cron-projected" && exit 0
    lbl_durable "$_cmp_file" 600 cat "$_cmp_work/cron-projected" && cron_module_reload
)

cron_module_missing() {
    for _cmm_script in traffic-acct.sh access-sched.sh tasks.sh server-ranking.sh subs-update.sh; do
        [ -f "$ENODIA_DIR/$_cmm_script" ] || printf '%s\n' "$_cmm_script"
    done
}

# Repair an orphaned line on boot/replay, even after an interrupted deployment.
cron_module_prune() (
    _cmr_table=${ENODIA_CRONTAB:-/etc/crontabs/root}
    [ -f "$_cmr_table" ] || exit 0
    _cmr_world=$(mktemp -d "${TMPDIR:-/tmp}/enodia-cron-project.XXXXXX") || exit 1
    trap 'cron_drop; rm -f "$_cmr_world/cron-projected"; rmdir "$_cmr_world"' EXIT
    cron_hold "$_cmr_table" || exit 1
    [ -n "${ENODIA_CRON_HOLDER:-}" ] && [ "$(cat "$(cron_lock_of "$_cmr_table")/pid" 2>/dev/null)" = "$ENODIA_CRON_HOLDER" ] || exit 1
    _cmr_missing=$(cron_module_missing | tr '\n' ' ')
    cron_module_project "$_cmr_missing" "$_cmr_world" 1
)
