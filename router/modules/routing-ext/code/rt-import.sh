#!/bin/sh
# rt-import.sh — BATCH-ЖУРНАЛ «ИМПОРТА ПРАВИЛ» И ОДНОКЛИКОВАЯ ОТМЕНА (GEOCAT-2).
#
# ЗАЧЕМ. «Импорт правил…» включает сразу десяток гео-категорий и заводит группы правил из чужого
# конфига/подписки; отменять это поштучно значит выискивать строки по двум экранам. Каждый импорт
# записывается роутером одной атомарной пачкой (id, время, безопасная подпись источника без URL и
# секретов, гео-категории с действием ДО и ПОСЛЕ, созданные группы с их отпечатком).
#
# ВЛАДЕНИЕ. Своих парсеров реестров гео/групп здесь НЕТ: гео-часть читает/откатывает geo.sh
# (`set-diff`, `slot-diff`, `batch-undo`), группы — groups.sh (`sig`, `batch-undo`). Этот скрипт
# владеет только журналом пачек ($ENODIA_STATE/.import-batches, 0600) и оркестрацией отмены.
#
# ПРИВАТНОСТЬ И АТОМАРНОСТЬ. Все записи идут под umask 077 (0600 на файле, 0700 на /tmp-черновике).
# Любая подпись, похожая на URL или кред, заменяется на «Импорт» — ссылка подписки и токены в
# журнал не попадают никогда. Запись файла — целиком либо никак (label-lib.sh::lbl_commit /
# lbl_commit_out) под локом IMP_LOCK.

ENODIA_DIR=${ENODIA_DIR:-/data/usr/app/enodia}
ENODIA_STATE=${ENODIA_STATE:-/data/usr/app/enodia-state}
if [ -f "$ENODIA_DIR/daemon-lib.sh" ]; then . "$ENODIA_DIR/daemon-lib.sh"; fi
command -v pid_runs >/dev/null 2>&1 || pid_runs() { [ -n "$1" ] && kill -0 "$1" 2>/dev/null; }
if [ -f "$ENODIA_DIR/label-lib.sh" ]; then . "$ENODIA_DIR/label-lib.sh"; fi
command -v lbl_san >/dev/null 2>&1 || lbl_san() { printf '%s' "$1" | tr '\t\r\n' '   ' | tr -d '\000-\037"\\' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//; s/[[:space:]][[:space:]]*/ /g'; }
command -v lbl_commit_out_as >/dev/null 2>&1 || { lbl_commit_out_as() { _lct=$1; _lcf=$2; shift 2; "$@" > "$_lct" && mv -f "$_lct" "$_lcf" && return 0; rm -f "$_lct"; return 1; }; lbl_commit_out() { _lcf=$1; shift; lbl_commit_out_as "$_lcf.$$.new" "$_lcf" "$@"; }; lbl_commit() { if [ -z "$2" ]; then rm -f "$1"; return $?; fi; _lblt="$1.$$"; if printf '%s\n' "$2" > "$_lblt" && [ "$(cat "$_lblt" 2>/dev/null)" = "$2" ]; then mv -f "$_lblt" "$1" && return 0; fi; rm -f "$_lblt"; return 1; }; lbl_lock_take() { mkdir "$1" 2>/dev/null && echo "$$" > "$1/pid"; }; lbl_lock_drop() { rm -rf "$1" 2>/dev/null; }; }   # write-blind: the shim of a missing library is the old line
if [ -f "$ENODIA_DIR/clock-lib.sh" ]; then . "$ENODIA_DIR/clock-lib.sh"; fi
command -v uptime_s >/dev/null 2>&1 || uptime_s() { _cl_u=; { read -r _cl_u _cl_r < /proc/uptime || :; } 2>/dev/null; _cl_u=${_cl_u%%.*}; case "$_cl_u" in ''|*[!0-9]*) _cl_u=999999999 ;; esac; echo "$_cl_u"; }

IMP_STORE="$ENODIA_STATE/.import-batches"
IMP_RAM="/tmp/enodia-rt-import"
IMP_LOCK="/tmp/enodia-rt-import.lock"
IMP_UNDO_LOCK="$IMP_RAM/.undo.lock"
IMP_MAX=30
IMP_ORPHAN_SEC=1800
IMP_TAB=$(printf '\t')
IMP_UTF8_TAIL=$(printf 's/[\300-\337]$//;s/[\340-\357]$//;s/[\340-\357][\200-\277]$//;s/[\360-\367]$//;s/[\360-\367][\200-\277]$//;s/[\360-\367][\200-\277][\200-\277]$//')

valid_tok()  { line_fits "$1" '^[a-z0-9_-]{4,40}$'; }
valid_key()  { line_fits "$1" '^[a-z0-9._!-]{1,80}$'; }
valid_act()  { case "$1" in off|vpn|bypass|block|desync) return 0 ;; *) return 1 ;; esac; }
valid_slot() { case "$1" in 0|[2-9]|1[0-3]) return 0 ;; *) return 1 ;; esac; }
valid_gid()  { line_fits "$1" '^g[0-9]+$'; }
valid_sig()  { line_fits "$1" '^[0-9a-f]{32}$'; }

# Safe private source label/name reusing label-lib.sh::lbl_san; never store URLs, credentials, or broken UTF-8 tails.
imp_cut_utf8() {
	_ic=$(lbl_san "$1" | tr -d '\177' | cut -c1-"$2")
	_ic2=$(printf '%s' "$_ic" | LC_ALL=C sed "$IMP_UTF8_TAIL" 2>/dev/null)
	[ -n "$_ic2" ] || _ic2="$_ic"
	printf '%s' "$_ic2"
}
imp_san_label() {
	_sl=$(lbl_san "$1" | tr -d '\177')
	case "$_sl" in
		*://*) printf '%s' "Импорт"; return 0 ;;
		*@*/*|*\?*=*) printf '%s' "Импорт"; return 0 ;;
	esac
	_sl=$(imp_cut_utf8 "$_sl" 48)
	[ -n "$_sl" ] || _sl="Импорт"
	printf '%s' "$_sl"
}
imp_san_name() { imp_cut_utf8 "$1" 40; }

imp_ram_init() {
	umask 077
	mkdir -p "$IMP_RAM" 2>/dev/null && chmod 700 "$IMP_RAM" 2>/dev/null
}

_imp_h_main=0; _imp_h_undo=0
imp_locks_cleanup() {
	[ "$_imp_h_main" = 1 ] && lbl_lock_drop "$IMP_LOCK"
	[ "$_imp_h_undo" = 1 ] && lbl_lock_drop "$IMP_UNDO_LOCK"
}
imp_lock_hold() {
	lbl_lock_take "$IMP_LOCK" 'rt-import\.sh' || { echo "роутер занят — повторите через несколько секунд" >&2; exit 1; }
	_imp_h_main=1
	trap 'imp_locks_cleanup' EXIT
	trap 'exit 1' INT TERM HUP PIPE
}

imp_lock_free() {
	_imp_h_main=0
	lbl_lock_drop "$IMP_LOCK"
	if [ "$_imp_h_undo" = 0 ]; then trap - EXIT INT TERM HUP PIPE; fi
}

imp_undo_hold() {
	lbl_lock_take "$IMP_UNDO_LOCK" 'rt-import\.sh' || { echo "отмена импорта уже идёт — подождите" >&2; exit 1; }
	_imp_h_undo=1
	trap 'imp_locks_cleanup' EXIT
	trap 'exit 1' INT TERM HUP PIPE
}

imp_undo_free() {
	_imp_h_undo=0
	lbl_lock_drop "$IMP_UNDO_LOCK"
	if [ "$_imp_h_main" = 0 ]; then trap - EXIT INT TERM HUP PIPE; fi
}

imp_stage_out() {
	printf 'U\t%s\n' "$(uptime_s)" && "$@"
}
imp_stage_rows() { sed "/^U$IMP_TAB/d" "$1"; }

stage_geo_out() {   # $1=file $2=key $3=new_a $4=new_s $5=prev_a $6=prev_s
	if [ -s "$1" ]; then
		awk -F"$IMP_TAB" -v OFS="$IMP_TAB" -v k="$2" -v na="$3" -v ns="$4" -v pa="$5" -v ps="$6" '
			$1=="U" { next }
			$1=="G" && ($2 "")==(k "") { print "G", k, na, ns, $5, $6; found=1; next }
			{ print }
			END { if (!found) print "G", k, na, ns, pa, ps }
		' "$1"
	else
		printf 'G\t%s\t%s\t%s\t%s\t%s\n' "$2" "$3" "$4" "$5" "$6"
	fi
}

stage_geo_slot_out() {   # $1=file $2=key $3=new_s
	awk -F"$IMP_TAB" -v OFS="$IMP_TAB" -v k="$2" -v sl="$3" '
		$1=="U" { next }
		$1=="G" && ($2 "")==(k "") { $4=sl }
		{ print }
	' "$1"
}

stage_grp_out() {   # $1=file $2=gid $3=sig $4=name
	if [ -s "$1" ]; then
		awk -F"$IMP_TAB" -v OFS="$IMP_TAB" -v id="$2" '$1=="U" || ($1=="R" && ($2 "")==(id "")) { next } { print }' "$1" || return 1
	fi
	printf 'R\t%s\t%s\t%s\n' "$2" "$3" "$4"
}

# Build updated store keeping up to (IMP_MAX - 1) newest previous batches + the new batch.
store_append_out() {   # $1=bid $2=ts $3=label $4=stage_file
	if [ -s "$IMP_STORE" ]; then
		awk -F"$IMP_TAB" -v max="$((IMP_MAX - 1))" '
			$1=="B" && NF>=4 { ord[++n]=$2; hdr[$2]=$0; next }
			($1=="G" || $1=="R") && NF>=4 { cnt[$2]++; body[$2, cnt[$2]]=$0 }
			END {
				start=(n > max) ? (n - max + 1) : 1
				for (i=start; i<=n; i++) {
					id=ord[i]
					print hdr[id]
					for (j=1; j<=cnt[id]; j++) print body[id, j]
				}
			}
		' "$IMP_STORE"
	fi
	printf 'B\t%s\t%s\t%s\n' "$1" "$2" "$3"
	awk -F"$IMP_TAB" -v OFS="$IMP_TAB" -v id="$1" '
		$1=="G" && NF>=6 && ($3 != $5 || ($3 == "vpn" && $4 != $6)) { print "G", id, $2, $3, $4, $5, $6; next }
		$1=="R" && NF>=4 { print "R", id, $2, $3, $4; next }
	' "$4"
}

store_without_out() {   # $1=bid
	[ -s "$IMP_STORE" ] || return 0
	awk -F"$IMP_TAB" -v id="$1" '($2 "") != (id "")' "$IMP_STORE"
}

store_drop_batch() {   # $1=bid — remove batch atomically; remove file if no batches remain
	umask 077
	lbl_commit_out "$IMP_STORE" store_without_out "$1" || return 1
	if [ ! -s "$IMP_STORE" ]; then
		lbl_commit "$IMP_STORE" "" || rm -f "$IMP_STORE" 2>/dev/null
	fi
}

emit_list_json() {
	_ln=$(date +%s)
	case "$_ln" in ''|*[!0-9]*) _ln=0 ;; esac
	printf '{"now":%s,"batches":[' "$_ln"
	if [ -s "$IMP_STORE" ]; then
		tr -d '\000-\010\013-\037\177' < "$IMP_STORE" 2>/dev/null | awk -F"$IMP_TAB" '
			function esc(s) { gsub(/\\/, "\\\\", s); gsub(/"/, "\\\"", s); return s }
			function glbl(k) { sub(/^(v2fly|rfip|rfgs|rf)-/, "", k); return k }
			$1=="B" && NF>=4 {
				if (!($2 in seen)) { ord[++nb]=$2; seen[$2]=1 }
				ts[$2]=($3 ~ /^[0-9]+$/ ? $3 : "0")
				lbl[$2]=$4
				next
			}
			$1=="G" && NF>=7 && ($2 in seen) {
				id=$2; k=++gn[id]
				gk[id,k]=$3; ga[id,k]=$4; gs[id,k]=($5 ~ /^([2-9]|1[0-3])$/ ? $5 : "0")
				gpa[id,k]=$6; gps[id,k]=($7 ~ /^([2-9]|1[0-3])$/ ? $7 : "0")
				next
			}
			$1=="R" && NF>=5 && ($2 in seen) {
				id=$2; k=++rn[id]
				rid[id,k]=$3; rnm[id,k]=$5
				next
			}
			END {
				first=1
				for (i=nb; i>=1; i--) {
					id=ord[i]
					g=gn[id]+0; r=rn[id]+0
					if (g==0 && r==0) continue
					if (!first) printf ","
					first=0
					printf "{\"id\":\"%s\",\"ts\":%s,\"label\":\"%s\",\"geo_n\":%d,\"grp_n\":%d,\"geos\":[", esc(id), ts[id], esc(lbl[id]), g, r
					for (j=1; j<=g; j++) {
						if (j>1) printf ","
						printf "{\"key\":\"%s\",\"label\":\"%s\",\"act\":\"%s\",\"slot\":%s,\"prev_act\":\"%s\",\"prev_slot\":%s}", \
							esc(gk[id,j]), esc(glbl(gk[id,j])), esc(ga[id,j]), gs[id,j], esc(gpa[id,j]), gps[id,j]
					}
					printf "],\"grps\":["
					for (j=1; j<=r; j++) {
						if (j>1) printf ","
						printf "{\"id\":\"%s\",\"name\":\"%s\"}", esc(rid[id,j]), esc(rnm[id,j])
					}
					printf "]}"
				}
			}
		'
	fi
	printf ']}\n'
}

imp_stage_old() {   # $1=stage $2=current uptime; 2 means the stage still needs a timestamp
	[ -f "$1" ] && { IFS="$IMP_TAB" read -r _iao_tag _iao_at < "$1"; } 2>/dev/null || return 1
	[ "$_iao_tag" = U ] || return 2
	case "$_iao_at" in ''|*[!0-9]*|999999999) return 2 ;; esac
	[ "$(($2 - _iao_at))" -ge "$IMP_ORPHAN_SEC" ]
}

# The commit of one staged batch. Ends the shell: the verb is its whole work, imp_adopt calls it in a subshell.
imp_commit() {   # $1=orphan only (0/1), $2=token, the rest = label
	_cm_orphan="$1"; _cm_tok="$2"; shift 2
	valid_tok "$_cm_tok" || { echo "битый токен импорта"; exit 1; }
	_cm_lbl=$(imp_san_label "$*")
	imp_ram_init
	imp_lock_hold
	_cm_f="$IMP_RAM/stage-$_cm_tok"
	# A browser may have staged another row since the scan. Give pre-update RAM stages a full grace period.
	if [ "$_cm_orphan" = 1 ]; then
		_cm_now=$(uptime_s)
		[ "$_cm_now" != 999999999 ] || { imp_lock_free; exit 0; }
		imp_stage_old "$_cm_f" "$_cm_now"
		case "$?" in
			0) ;;
			2) lbl_commit_out "$_cm_f" imp_stage_out imp_stage_rows "$_cm_f"
			   _cm_stamp_rc=$?; imp_lock_free; exit "$_cm_stamp_rc" ;;
			*) imp_lock_free; exit 0 ;;
		esac
	fi
	_cm_gn=0; _cm_rn=0
	if [ -s "$_cm_f" ]; then
		_cm_gn=$(awk -F"$IMP_TAB" '$1=="G" && NF>=6 && ($3 != $5 || ($3 == "vpn" && $4 != $6)) { c++ } END { print c+0 }' "$_cm_f" 2>/dev/null)
		_cm_rn=$(awk -F"$IMP_TAB" '$1=="R" && NF>=4 { c++ } END { print c+0 }' "$_cm_f" 2>/dev/null)
	fi
	case "$_cm_gn" in ''|*[!0-9]*) _cm_gn=0 ;; esac
	case "$_cm_rn" in ''|*[!0-9]*) _cm_rn=0 ;; esac
	if [ $((_cm_gn + _cm_rn)) -eq 0 ]; then
		rm -f "$_cm_f" 2>/dev/null
		imp_lock_free
		printf 'id=\ngeo_n=0\ngrp_n=0\n'
		exit 0
	fi
	_cm_ts=$(date +%s)
	case "$_cm_ts" in ''|*[!0-9]*) _cm_ts=0 ;; esac
	_cm_seq=0
	if [ -s "$IMP_STORE" ]; then
		_cm_seq=$(awk -F"$IMP_TAB" -v pfx="b${_cm_ts}_" '
			$1=="B" && index($2, pfx)==1 {
				v=substr($2, length(pfx)+1)+0
				if (v > m) m=v
			}
			END { print m+0 }
		' "$IMP_STORE" 2>/dev/null)
		case "$_cm_seq" in ''|*[!0-9]*) _cm_seq=0 ;; esac
	fi
	_cm_bid="b${_cm_ts}_$((_cm_seq + 1))"
	mkdir -p "$ENODIA_STATE" 2>/dev/null
	umask 077
	lbl_commit_out "$IMP_STORE" store_append_out "$_cm_bid" "$_cm_ts" "$_cm_lbl" "$_cm_f" || { imp_lock_free; echo "не удалось сохранить запись импорта (нет места?)"; exit 1; }
	rm -f "$_cm_f" 2>/dev/null
	imp_lock_free
	printf 'id=%s\ngeo_n=%s\ngrp_n=%s\n' "$_cm_bid" "$_cm_gn" "$_cm_rn"
	exit 0
}
# The panel stages every rule and commits at the end, so a closed tab or a lost connection left live groups without «Отменить импорт».
# A batch nobody has touched for thirty minutes is written to the journal as it stands (an empty one is dropped).
imp_adopt() {
	_ia_apply=0
	_ia_now=$(uptime_s)
	[ "$_ia_now" != 999999999 ] || return 0
	for _ia_f in "$IMP_RAM"/stage-*; do
		imp_stage_old "$_ia_f" "$_ia_now" || [ "$?" = 2 ] || continue
		_ia_result=$(imp_commit 1 "${_ia_f##*/stage-}" "Импорт прервался" 2>/dev/null) || continue
		case "$_ia_result" in *'geo_n='[1-9]*) _ia_apply=1 ;; esac
	done
	# Registry changes outlive the browser. Only the scan that journaled them asks geo to build.
	if [ "$_ia_apply" = 1 ] && [ -f "$ENODIA_DIR/geo.sh" ] && command -v daemon_fork_sh >/dev/null 2>&1; then
		daemon_fork_sh '' "$ENODIA_DIR/geo.sh" apply
	fi
}

case "${1:-}" in
	list)
		imp_adopt
		emit_list_json ;;

	stage-geo)   # stage-geo <tok> <key> <prev_act> <prev_slot> <new_act> <new_slot>
		_st_tok="$2"; _st_k="$3"; _st_pa="$4"; _st_ps="$5"; _st_na="$6"; _st_ns="$7"
		valid_tok "$_st_tok" || { echo "битый токен импорта"; exit 1; }
		valid_key "$_st_k" || { echo "битый ключ гео"; exit 1; }
		valid_act "$_st_pa" && valid_act "$_st_na" || { echo "битое действие"; exit 1; }
		valid_slot "$_st_ps" && valid_slot "$_st_ns" || { echo "битый слот"; exit 1; }
		imp_ram_init
		imp_lock_hold
		_st_f="$IMP_RAM/stage-$_st_tok"
		lbl_commit_out "$_st_f" imp_stage_out stage_geo_out "$_st_f" "$_st_k" "$_st_na" "$_st_ns" "$_st_pa" "$_st_ps" || { imp_lock_free; exit 1; }
		chmod 600 "$_st_f" 2>/dev/null
		imp_lock_free ;;

	stage-geo-slot)   # stage-geo-slot <tok> <key> <new_slot>
		_ss_tok="$2"; _ss_k="$3"; _ss_sl="$4"
		valid_tok "$_ss_tok" || { echo "битый токен импорта"; exit 1; }
		valid_key "$_ss_k" || { echo "битый ключ гео"; exit 1; }
		valid_slot "$_ss_sl" || { echo "битый слот"; exit 1; }
		imp_ram_init
		imp_lock_hold
		_ss_f="$IMP_RAM/stage-$_ss_tok"
		if [ -s "$_ss_f" ]; then
			lbl_commit_out "$_ss_f" imp_stage_out stage_geo_slot_out "$_ss_f" "$_ss_k" "$_ss_sl" || { imp_lock_free; exit 1; }
			chmod 600 "$_ss_f" 2>/dev/null
		fi
		imp_lock_free ;;

	stage-grp)   # stage-grp <tok> <gid> <sig> <name…>
		_sr_tok="$2"; _sr_id="$3"; _sr_sig="$4"; shift 4; _sr_nm=$(imp_san_name "$*")
		valid_tok "$_sr_tok" || { echo "битый токен импорта"; exit 1; }
		valid_gid "$_sr_id" || { echo "битый id группы"; exit 1; }
		valid_sig "$_sr_sig" || { echo "битая подпись группы"; exit 1; }
		[ -n "$_sr_nm" ] || _sr_nm="$_sr_id"
		imp_ram_init
		imp_lock_hold
		_sr_f="$IMP_RAM/stage-$_sr_tok"
		lbl_commit_out "$_sr_f" imp_stage_out stage_grp_out "$_sr_f" "$_sr_id" "$_sr_sig" "$_sr_nm" || { imp_lock_free; exit 1; }
		chmod 600 "$_sr_f" 2>/dev/null
		imp_lock_free ;;

	commit)   # commit <tok> [label…] — atomically persist staged batch into $IMP_STORE
		shift; [ $# -gt 0 ] || set -- ""
		imp_commit 0 "$@" ;;
	undo)   # undo <bid> [--no-geo-build] — ONE router operation to undo batch via owners
		_uid="$2"; _unb=0
		[ "${3:-}" = "--no-geo-build" ] && _unb=1
		valid_tok "$_uid" || { echo "битый id импорта"; exit 1; }
		imp_ram_init
		imp_undo_hold
		imp_lock_hold
		if [ ! -s "$IMP_STORE" ] || ! awk -F"$IMP_TAB" -v id="$_uid" '$1=="B" && ($2 "")==(id "") { f=1 } END { exit !f }' "$IMP_STORE"; then
			imp_lock_free; imp_undo_free
			echo "запись импорта не найдена"
			exit 1
		fi
		_ugp="$IMP_RAM/.undo-geo.$$"; _urp="$IMP_RAM/.undo-grp.$$"
		lbl_commit_out "$_ugp" awk -F"$IMP_TAB" -v OFS="$IMP_TAB" -v id="$_uid" '$1=="G" && ($2 "")==(id "") && NF>=7 { print $3, $4, $5, $6, $7 }' "$IMP_STORE" \
			|| { rm -f "$_ugp" "$_urp"; imp_lock_free; imp_undo_free; echo "не удалось подготовить отмену импорта (нет места в ОЗУ?)"; exit 1; }
		lbl_commit_out "$_urp" awk -F"$IMP_TAB" -v OFS="$IMP_TAB" -v id="$_uid" '$1=="R" && ($2 "")==(id "") && NF>=5 { print $3, $4, $5 }' "$IMP_STORE" \
			|| { rm -f "$_ugp" "$_urp"; imp_lock_free; imp_undo_free; echo "не удалось подготовить отмену импорта (нет места в ОЗУ?)"; exit 1; }
		# Release IMP_LOCK BEFORE synchronous groups.sh do_apply / geo.sh so concurrent stage-* never times out.
		imp_lock_free
		_u_gr=0; _u_ga=0; _u_gk=0; _u_bg=0; _u_gnb=0; _u_kgeo=""
		_u_rr=0; _u_ra=0; _u_rk=0; _u_kgrp=""
		# Groups FIRST: if groups.sh fails (ENOSPC or do_apply rc!=0), geo/actions.tsv stays untouched.
		if [ -s "$_urp" ]; then
			if [ ! -f "$ENODIA_DIR/groups.sh" ]; then
				rm -f "$_ugp" "$_urp"; imp_undo_free
				echo "groups.sh не установлен"; exit 1
			fi
			_u_rout=$(sh "$ENODIA_DIR/groups.sh" batch-undo < "$_urp"); _u_rrc=$?
			if [ "$_u_rrc" -ne 0 ]; then
				rm -f "$_ugp" "$_urp"; imp_undo_free
				printf '%s\n' "$_u_rout"; exit 1
			fi
			_u_rr=$(printf '%s\n' "$_u_rout" | sed -n 's/^grp_removed=//p' | head -1)
			_u_ra=$(printf '%s\n' "$_u_rout" | sed -n 's/^grp_already=//p' | head -1)
			_u_rk=$(printf '%s\n' "$_u_rout" | sed -n 's/^grp_kept=//p' | head -1)
			_u_kgrp=$(printf '%s\n' "$_u_rout" | grep "^kept_grp$IMP_TAB" 2>/dev/null || true)
		fi
		if [ -s "$_ugp" ]; then
			if [ ! -f "$ENODIA_DIR/geo.sh" ]; then
				rm -f "$_ugp" "$_urp"; imp_undo_free
				echo "geo.sh не установлен"; exit 1
			fi
			_u_gout=$(sh "$ENODIA_DIR/geo.sh" batch-undo --no-build < "$_ugp"); _u_grc=$?
			if [ "$_u_grc" -ne 0 ]; then
				rm -f "$_ugp" "$_urp"; imp_undo_free
				if [ "${_u_rr:-0}" -gt 0 ] 2>/dev/null; then
					echo "группы откатаны, но гео-реестр не обновился — повторите отмену"
				else
					printf '%s\n' "$_u_gout"
				fi
				exit 1
			fi
			_u_gr=$(printf '%s\n' "$_u_gout" | sed -n 's/^geo_restored=//p' | head -1)
			_u_ga=$(printf '%s\n' "$_u_gout" | sed -n 's/^geo_already=//p' | head -1)
			_u_gk=$(printf '%s\n' "$_u_gout" | sed -n 's/^geo_kept=//p' | head -1)
			_u_bg=$(printf '%s\n' "$_u_gout" | sed -n 's/^gen=//p' | head -1)
			_u_gnb=$(printf '%s\n' "$_u_gout" | sed -n 's/^geo_need_build=//p' | head -1)
			_u_kgeo=$(printf '%s\n' "$_u_gout" | grep "^kept_geo$IMP_TAB" 2>/dev/null || true)
		fi
		rm -f "$_ugp" "$_urp" 2>/dev/null
		for _uv in _u_gr _u_ga _u_gk _u_bg _u_gnb _u_rr _u_ra _u_rk; do
			eval "_uvv=\$$_uv"; case "$_uvv" in ''|*[!0-9]*) eval "$_uv=0" ;; esac
		done
		[ "$_u_gr" -gt 0 ] && _u_gnb=1
		imp_lock_hold
		if ! store_drop_batch "$_uid"; then
			imp_lock_free; imp_undo_free
			if [ "$_unb" = 0 ] && [ "$_u_gnb" = 1 ] && [ -f "$ENODIA_DIR/geo.sh" ]; then
				sh "$ENODIA_DIR/geo.sh" apply >/dev/null
			fi
			echo "реестры откатаны, но не удалось обновить журнал импортов — повторите отмену"
			exit 1
		fi
		imp_lock_free
		imp_undo_free
		_u_brc=0
		if [ "$_unb" = 0 ] && [ "$_u_gnb" = 1 ] && [ -f "$ENODIA_DIR/geo.sh" ]; then
			sh "$ENODIA_DIR/geo.sh" apply >/dev/null; _u_brc=$?
		fi
		printf 'geo_restored=%s\ngeo_already=%s\ngeo_kept=%s\ngrp_removed=%s\ngrp_already=%s\ngrp_kept=%s\nbefore_gen=%s\ngeo_need_build=%s\n' \
			"$_u_gr" "$_u_ga" "$_u_gk" "$_u_rr" "$_u_ra" "$_u_rk" "$_u_bg" "$_u_gnb"
		[ -z "$_u_kgeo" ] || printf '%s\n' "$_u_kgeo"
		[ -z "$_u_kgrp" ] || printf '%s\n' "$_u_kgrp"
		exit "$_u_brc" ;;

	*)
		echo "rt-import.sh — журнал пачек импорта правил и отмена"
		echo "  list | stage-geo <tok> <key> <pa> <ps> <na> <ns> | stage-geo-slot <tok> <key> <slot>"
		echo "  stage-grp <tok> <gid> <sig> <name> | commit <tok> [label] | undo <id> [--no-geo-build]"
		exit 1 ;;
esac
