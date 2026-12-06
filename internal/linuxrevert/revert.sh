# EasyRMM keep-or-revert for Linux changes (internal/linuxrevert).
#
# A library of POSIX sh functions, never run on its own: the firewall script
# and the SSH manager source it (see linuxrevert.Script), and the revert
# runner restore.sh is this text plus one call at its end.
#
# A change is armed before anything changes: the files it touches and the
# runtime state it changes are saved, a systemd timer is loaded, and only then
# does the caller make its change. If nobody keeps the change before the
# deadline, the timer (PID 1, so it does not matter whether the agent lives)
# runs restore.sh, which puts everything back and reads it back. One change is
# open on a computer at a time, and the lock below serialises keep and revert.
#
# Every public function ends with one line "RV_RESULT <code> [detail]" and
# returns 0 when the code is a good one. Codes:
#   armed, kept, reverted, already_reverted, already_kept, status, cleaned
#   revert_pending, revert_unavailable, container, bad_args, bad_file,
#   unknown, revert_failed
#
# Files and runtime are kept in /var/lib/easyrmm-change/<opId>/ (root, 0700):
#   meta        key=value: opId, module, kind, window, deadline (epoch and UTC),
#               boot, mono (seconds of uptime when armed), armedAt
#   state       arming | armed | kept | reverting | reverted | revert_failed
#   result      what the revert found (reverted, or revert_failed and why)
#   files.list  n TAB path TAB mode TAB uid:gid TAB sha256, or n TAB path TAB absent
#   files/<n>   the saved copy
#   runtime/    what each kind saves (see rv_save_runtime) and what the caller
#               records through rv_put and rv_record
#   restore.sh  the revert runner
# /var/lib/easyrmm-change/current names the open change.
#
# What the caller records in runtime/ (rv_put writes the file, rv_record adds
# a line), by kind:
#   fw-ipt       ipt.save.<command> (the whole iptables-save text, for a change that takes rules away; put back by
#                iptables-restore), ipt.policy "CMD TABLE CHAIN POLICY" (policy to put back),
#                ipt.chains "CMD TABLE CHAIN" (chains the change made)
#   fw-ufw       nothing (the rules carry the comment easyrmm-policy-<opId8>); ufw.reload (any content) for a change
#                that took rules away and saved ufw's files with rv_arm: the files go back and ufw reloads
#   fw-firewalld fwd.readd (same fields: runtime additions the change took away, put back), fwd.add "ZONE TAB KIND TAB VALUE" (ZONE "-" is the default
#                zone; KIND service, port, rich-rule or source),
#                fwd.target "ZONE TAB TARGET" (the target to put back)
#   fw-prune     the rules a template prune removed: nft.table (saved by arming, as fw-nft) and prune.ipt
#                "CMD TAB TABLE TAB CHAIN TAB RULE-TEXT" in removal order (put back in reverse, at the top)
#   fw-rule      rule.engine (nft, ipt, ufw or fwd), rule.op (replace or remove),
#                rule.saved, rule.current, and for nft rule.fam, rule.table,
#                rule.chain, rule.prev (the rule before it); for ipt rule.cmd,
#                rule.table, rule.chain, rule.pos; ufw and fwd keep their
#                rule files (passed to rv_arm), which go back and are reloaded
#   sshd         ssh.service (when not ssh or sshd), ssh.semanage (one port
#                per line that the change allowed)

# RV_LIBRARY_BEGIN
RV_BASE=${RV_BASE:-/var/lib/easyrmm-change}
RV_UNITDIR=${RV_UNITDIR:-/etc/systemd/system}
RV_STAMPDIR=${RV_STAMPDIR:-/var/lib/systemd/timers}
RV_SYSD=${RV_SYSD:-/run/systemd/system}
RV_TAB=$(printf '\t')

# rv_say CODE [DETAIL]: the result line.
rv_say() {
	if [ $# -ge 2 ]; then printf 'RV_RESULT %s %s\n' "$1" "$2"; else printf 'RV_RESULT %s\n' "$1"; fi
}

# rv_id_ok ID: an operation ID is hex digits and dashes, 8 to 64 characters.
rv_id_ok() {
	case $1 in '' | *[!0-9a-fA-F-]*) return 1 ;; esac
	[ ${#1} -ge 8 ] && [ ${#1} -le 64 ]
}

# rv_name_ok NAME: a name for runtime/ files: letters, digits, dot, dash.
rv_name_ok() {
	case $1 in '' | .* | *[!A-Za-z0-9._-]*) return 1 ;; esac
	return 0
}

# rv_busy: when a change is open (armed or reverting), prints its ID and
# returns 0. It reads and takes no lock. A change that is still arming counts
# for two minutes. (A pinned copy sits in the hardening script.)
# RV_BUSY_BEGIN
rv_busy() {
	rb_base=${RV_BASE:-/var/lib/easyrmm-change}
	rb_op=$(cat "$rb_base/current" 2>/dev/null) || return 1
	case $rb_op in '' | *[!0-9a-fA-F-]*) return 1 ;; esac
	case $(cat "$rb_base/$rb_op/state" 2>/dev/null) in
	armed | reverting)
		printf '%s\n' "$rb_op"
		return 0
		;;
	arming)
		[ -z "$(find "$rb_base/$rb_op/state" -mmin +2 2>/dev/null)" ] || return 1
		printf '%s\n' "$rb_op"
		return 0
		;;
	esac
	return 1
}
# RV_BUSY_END

# rv_lock [SECONDS]: takes the change lock (descriptor 9) for the rest of the
# process or until rv_unlock.
rv_lock() {
	mkdir -p "$RV_BASE" 2>/dev/null && chmod 700 "$RV_BASE" 2>/dev/null || return 1
	command -v flock >/dev/null 2>&1 || return 1
	exec 9>"$RV_BASE/.lock" || return 1
	flock -w "${1:-30}" 9
}
rv_unlock() { exec 9>&-; }

# rv_state OP: the record's state, empty when there is none.
rv_state() { cat "$RV_BASE/$1/state" 2>/dev/null; }

# rv_setstate OP STATE: replaces the state in one step.
rv_setstate() {
	printf '%s\n' "$2" >"$RV_BASE/$1/state.tmp" && mv -f "$RV_BASE/$1/state.tmp" "$RV_BASE/$1/state"
}

# rv_meta OP KEY: a value from meta.
rv_meta() { sed -n "s/^$2=//p" "$RV_BASE/$1/meta" 2>/dev/null | head -n 1; }

# rv_put OP NAME VALUE: writes runtime/NAME (the caller's saved state).
rv_put() {
	rv_id_ok "$1" && rv_name_ok "$2" || return 1
	[ -d "$RV_BASE/$1/runtime" ] || return 1
	printf '%s\n' "$3" >"$RV_BASE/$1/runtime/$2"
}

# rv_record OP NAME LINE: appends a line to runtime/NAME (what the change
# added: one line each, fields separated by a tab).
rv_record() {
	rv_id_ok "$1" && rv_name_ok "$2" || return 1
	[ -d "$RV_BASE/$1/runtime" ] || return 1
	printf '%s\n' "$3" >>"$RV_BASE/$1/runtime/$2"
}

# rv_systemd_ok: systemd is PID 1 and this is not a container; says why not.
rv_systemd_ok() {
	if [ ! -d "$RV_SYSD" ] || ! command -v systemctl >/dev/null 2>&1; then
		rv_say revert_unavailable 'systemd is not running here'
		return 1
	fi
	if command -v systemd-detect-virt >/dev/null 2>&1 && systemd-detect-virt --container --quiet 2>/dev/null; then
		rv_say container 'a container: the revert timer would not outlive it'
		return 1
	fi
	return 0
}

# rv_utc EPOCH: the time as systemd's OnCalendar reads it.
rv_utc() { date -u -d "@$1" '+%Y-%m-%d %H:%M:%S UTC'; }

# rv_id8 OP: the short form units are named by.
rv_id8() { printf '%s' "$1" | cut -c1-8; }

# rv_save_runtime OP KIND: what each kind saves before the change.
rv_save_runtime() {
	sr_r=$RV_BASE/$1/runtime
	case $2 in
	fw-nft | fw-prune)
		command -v nft >/dev/null 2>&1 || return 1
		if nft list table inet easyrmm_fw >"$sr_r/nft.table" 2>/dev/null; then :; else
			rm -f "$sr_r/nft.table"
			: >"$sr_r/nft.absent"
		fi
		;;
	fw-ufw)
		command -v ufw >/dev/null 2>&1 || return 1
		sr_s=$(ufw status verbose 2>/dev/null)
		printf '%s\n' "$sr_s" | sed -n 's/^Default: \([a-z]*\) (incoming).*/\1/p' | head -n 1 >"$sr_r/ufw.default"
		case $sr_s in 'Status: active'*) echo yes ;; *) echo no ;; esac >"$sr_r/ufw.active"
		;;
	fw-ipt) printf 'easyrmm:policy:%s\n' "$(rv_id8 "$1")" >"$sr_r/ipt.tag" ;;
	fw-firewalld) command -v firewall-cmd >/dev/null 2>&1 || command -v firewall-offline-cmd >/dev/null 2>&1 || return 1 ;;
	sshd)
		for sr_u in ssh sshd; do
			if systemctl cat "$sr_u.service" >/dev/null 2>&1; then
				echo "$sr_u" >"$sr_r/ssh.service"
				break
			fi
		done
		if systemctl is-active --quiet ssh.socket 2>/dev/null; then echo yes; else echo no; fi >"$sr_r/ssh.socket"
		if command -v sshd >/dev/null 2>&1; then
			sshd -T 2>/dev/null | awk '$1 == "port" { print $2 }' | sort -u >"$sr_r/ssh.ports"
		fi
		;;
	esac
	return 0
}

# rv_unit_cleanup OP: stops and removes OP's timer and service. It does not
# stop the service, which may be the process that calls it.
rv_unit_cleanup() {
	uc_n=easyrmm-change-$(rv_id8 "$1")
	systemctl disable --now "$uc_n.timer" >/dev/null 2>&1
	systemctl stop "$uc_n.timer" >/dev/null 2>&1
	rm -f "${RV_UNITDIR:?}/${uc_n:?}.timer" "${RV_UNITDIR:?}/${uc_n:?}.service" "${RV_STAMPDIR:?}/stamp-${uc_n:?}.timer"
	systemctl daemon-reload >/dev/null 2>&1
	return 0
}

# rv_restore_text OP: the text of restore.sh, from the library the caller
# sourced (RV_LIB names the file that holds it): the library, then one call.
rv_restore_text() {
	cat "$RV_LIB" || return 1
	printf "\nrv_restore_main '%s' \"\${1:-}\"\n" "$1"
}

# rv_arm_rollback OP: takes a change that failed to arm back out, and
# releases the lock.
rv_arm_rollback() {
	rv_unit_cleanup "$1"
	if [ "$(cat "$RV_BASE/current" 2>/dev/null)" = "$1" ]; then rm -f "$RV_BASE/current"; fi
	rm -rf "${RV_BASE:?}/${1:?}"
	rv_unlock
}

# rv_write_units OP DEADLINE SECONDS: the revert service and its timer.
rv_write_units() {
	wu_n=easyrmm-change-$(rv_id8 "$1")
	{
		printf '[Unit]\nDescription=EasyRMM change revert %s\n' "$(rv_id8 "$1")"
		printf 'After=network-pre.target nftables.service firewalld.service ufw.service ssh.service sshd.service ssh.socket\n'
		printf '[Service]\nType=oneshot\nExecStart=/bin/sh %s/%s/restore.sh\n' "$RV_BASE" "$1"
	} >"$RV_UNITDIR/$wu_n.service" || return 1
	{
		printf '[Unit]\nDescription=EasyRMM change revert timer %s\n' "$(rv_id8 "$1")"
		printf '[Timer]\nOnCalendar=%s\nOnActiveSec=%s\nPersistent=true\nAccuracySec=1s\nUnit=%s.service\n' \
			"$(rv_utc "$2")" "$3" "$wu_n"
		printf '[Install]\nWantedBy=timers.target\n'
	} >"$RV_UNITDIR/$wu_n.timer"
}

# rv_arm_check_args: the arguments of rv_arm, which are named before it
# changes anything.
rv_arm_check_args() {
	rv_id_ok "$1" || {
		rv_say bad_args 'operation ID'
		return 1
	}
	case $2 in '' | *[!a-z0-9_]*)
		rv_say bad_args module
		return 1
		;;
	esac
	case $3 in '' | *[!0-9]* | 0?*)
		rv_say bad_args seconds
		return 1
		;;
	esac
	if [ "$3" -lt 20 ] || [ "$3" -gt 3600 ]; then
		rv_say bad_args 'seconds: 20 to 3600'
		return 1
	fi
	case $4 in fw-nft | fw-ipt | fw-ufw | fw-firewalld | fw-rule | fw-prune | sshd) ;; *)
		rv_say bad_args kind
		return 1
		;;
	esac
	shift 4
	for ac_f in "$@"; do
		case $ac_f in /*) ;; *)
			rv_say bad_args "path $ac_f"
			return 1
			;;
		esac
		case $ac_f in *"$RV_TAB"* | *'
'*)
			rv_say bad_args path
			return 1
			;;
		esac
		if [ -L "$ac_f" ] || { [ -e "$ac_f" ] && [ ! -f "$ac_f" ]; }; then
			rv_say bad_file "$ac_f"
			return 1
		fi
	done
	return 0
}

# rv_arm OP MODULE SECONDS KIND [FILE...]: arms a change. Saves FILE... (a
# file that is absent is saved as absent) and the kind's runtime state, writes
# the revert runner and its timer, and proves them. Nothing has changed when
# it fails.
rv_arm() {
	[ $# -ge 4 ] || {
		rv_say bad_args 'rv_arm OP MODULE SECONDS KIND [FILE...]'
		return 1
	}
	rv_arm_check_args "$@" || return 1
	ra_op=$1 ra_mod=$2 ra_secs=$3 ra_kind=$4
	shift 4
	rv_systemd_ok || return 1
	if [ -z "${RV_LIB:-}" ] || [ ! -r "$RV_LIB" ]; then
		rv_say revert_unavailable 'the library text is not at hand (RV_LIB)'
		return 1
	fi
	rv_lock 30 || {
		rv_say revert_unavailable 'the change lock'
		return 1
	}
	if ra_cur=$(rv_busy); then
		rv_unlock
		rv_say revert_pending "$ra_cur"
		return 1
	fi
	ra_d=$RV_BASE/$ra_op
	if [ -e "$ra_d" ]; then
		rv_unlock
		rv_say bad_args 'operation ID already used'
		return 1
	fi
	ra_id8=$(rv_id8 "$ra_op")
	ra_now=$(date +%s)
	ra_dl=$((ra_now + ra_secs))
	ra_up=$(cut -d. -f1 /proc/uptime 2>/dev/null)
	# Anything that fails from here takes everything back out.
	if (
		umask 077
		mkdir "$ra_d" "$ra_d/files" "$ra_d/runtime" || exit 1
		{
			echo "opId=$ra_op"
			echo "module=$ra_mod"
			echo "kind=$ra_kind"
			echo "window=$ra_secs"
			echo "deadline=$ra_dl"
			echo "deadlineUtc=$(rv_utc "$ra_dl")"
			echo "armedAt=$ra_now"
			echo "boot=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)"
			echo "mono=${ra_up:-0}"
		} >"$ra_d/meta" || exit 1
		echo arming >"$ra_d/state" || exit 1
		printf '%s\n' "$ra_op" >"$RV_BASE/current" || exit 1
		: >"$ra_d/files.list"
		ra_n=0
		for ra_f in "$@"; do
			ra_n=$((ra_n + 1))
			if [ -f "$ra_f" ]; then
				cp -p "$ra_f" "$ra_d/files/$ra_n" || exit 1
				printf '%s\t%s\t%s\t%s\t%s\n' "$ra_n" "$ra_f" "$(stat -c %a "$ra_f")" "$(stat -c %u:%g "$ra_f")" \
					"$(sha256sum <"$ra_f" | cut -d' ' -f1)" >>"$ra_d/files.list" || exit 1
			else
				printf '%s\t%s\tabsent\n' "$ra_n" "$ra_f" >>"$ra_d/files.list" || exit 1
			fi
		done
		rv_save_runtime "$ra_op" "$ra_kind" || exit 1
		rv_restore_text "$ra_op" >"$ra_d/restore.sh" || exit 1
		chmod 700 "$ra_d/restore.sh" || exit 1
		sh -n "$ra_d/restore.sh" || exit 1
		sh "$ra_d/restore.sh" --probe >/dev/null || exit 1
		exit 0
	); then :; else
		rv_arm_rollback "$ra_op"
		rv_say revert_unavailable 'the saved state or the runner could not be written'
		return 1
	fi
	ra_u=easyrmm-change-$ra_id8
	if rv_write_units "$ra_op" "$ra_dl" "$ra_secs"; then :; else
		rv_arm_rollback "$ra_op"
		rv_say revert_unavailable 'the units could not be written'
		return 1
	fi
	rv_setstate "$ra_op" armed
	if systemctl daemon-reload >/dev/null 2>&1 && systemctl enable --now "$ra_u.timer" >/dev/null 2>&1 &&
		systemctl list-timers --all --no-pager 2>/dev/null | grep -q "$ra_u"; then :; else
		rv_arm_rollback "$ra_op"
		rv_say revert_unavailable 'systemd did not load the timer'
		return 1
	fi
	rv_unlock
	rv_say armed "$ra_op $ra_dl"
	return 0
}

# rv_keep OP [PERSIST...]: keeps an armed change. State kept, then the runner
# goes, then PERSIST (a command that makes the change permanent, run while
# the lock is held), then the lock is released. A change that was already
# reverted answers already_reverted and changes nothing.
rv_keep() {
	rv_id_ok "${1:-}" || {
		rv_say bad_args 'operation ID'
		return 1
	}
	rk_op=$1
	shift
	rv_lock 30 || {
		rv_say revert_unavailable 'the change lock'
		return 1
	}
	rk_s=$(rv_state "$rk_op")
	case $rk_s in
	'')
		rv_unlock
		rv_say unknown "$rk_op"
		return 1
		;;
	kept)
		rv_unlock
		rv_say kept "$rk_op"
		return 0
		;;
	armed) ;;
	*)
		rv_unlock
		rv_say already_reverted "$rk_s"
		return 0
		;;
	esac
	rv_setstate "$rk_op" kept
	echo "keptAt=$(date +%s)" >>"$RV_BASE/$rk_op/meta"
	rv_unit_cleanup "$rk_op"
	rk_res=
	if [ $# -gt 0 ]; then "$@" || rk_res=persist_failed; fi
	if [ "$(cat "$RV_BASE/current" 2>/dev/null)" = "$rk_op" ]; then rm -f "$RV_BASE/current"; fi
	rv_unlock
	rv_say kept "$rk_op${rk_res:+ $rk_res}"
	return 0
}

# rv_status [OP]: what the host holds for OP (the open change without it).
rv_status() {
	if [ -n "${1:-}" ]; then
		rv_id_ok "$1" || {
			rv_say bad_args 'operation ID'
			return 1
		}
		rs_op=$1
	else
		rs_op=$(cat "$RV_BASE/current" 2>/dev/null)
	fi
	if [ -z "$rs_op" ] || [ ! -f "$RV_BASE/$rs_op/state" ]; then
		rv_say unknown "${rs_op:-none}"
		return 1
	fi
	printf 'state=%s\n' "$(rv_state "$rs_op")"
	cat "$RV_BASE/$rs_op/meta"
	[ ! -f "$RV_BASE/$rs_op/result" ] || sed 's/^/result=/' "$RV_BASE/$rs_op/result"
	rs_dl=$(rv_meta "$rs_op" deadline)
	[ -z "$rs_dl" ] || printf 'remaining=%s\n' "$((rs_dl - $(date +%s)))"
	rv_say status "$rs_op"
	return 0
}

# rv_revert_now OP: reverts an armed change at once, through its own service
# so that the revert survives this process.
rv_revert_now() {
	rv_id_ok "${1:-}" || {
		rv_say bad_args 'operation ID'
		return 1
	}
	rn_op=$1
	case $(rv_state "$rn_op") in
	'')
		rv_say unknown "$rn_op"
		return 1
		;;
	kept)
		rv_say already_kept "$rn_op"
		return 0
		;;
	reverted)
		rv_say reverted "$rn_op"
		return 0
		;;
	esac
	rn_u=easyrmm-change-$(rv_id8 "$rn_op")
	if [ -f "$RV_UNITDIR/$rn_u.service" ] && systemctl start "$rn_u.service" >/dev/null 2>&1; then :; else
		sh "$RV_BASE/$rn_op/restore.sh" >/dev/null 2>&1
	fi
	case $(rv_state "$rn_op") in
	reverted)
		rv_say reverted "$rn_op"
		return 0
		;;
	kept)
		rv_say already_kept "$rn_op"
		return 0
		;;
	esac
	rv_say revert_failed "$rn_op"
	return 1
}

# rv_clean: removes records that ended more than seven days ago.
rv_clean() {
	if [ ! -d "$RV_BASE" ]; then
		rv_say cleaned 0
		return 0
	fi
	rc_n=0
	for rc_d in "$RV_BASE"/*/; do
		[ -d "$rc_d" ] || continue
		rc_op=$(basename "$rc_d")
		rv_id_ok "$rc_op" || continue
		case $(rv_state "$rc_op") in
		kept | reverted | revert_failed) ;;
		*) continue ;;
		esac
		[ -n "$(find "$rc_d/state" -mtime +7 2>/dev/null)" ] || continue
		rv_unit_cleanup "$rc_op"
		rm -rf "${RV_BASE:?}/${rc_op:?}"
		rc_n=$((rc_n + 1))
	done
	rv_say cleaned "$rc_n"
	return 0
}

# ---------------------------------------------------------------------------
# The revert.

# rv_fail TEXT: notes a failure of the revert.
rv_fail() {
	RV_FAILS="${RV_FAILS:+$RV_FAILS
}$1"
}

# rv_restore_files OP KIND: puts the saved files back (a file that was absent
# is removed). An iptables persistence file goes back only if it now holds the
# change's tag: un-kept rules that leaked to disk.
rv_restore_files() {
	rf_d=$RV_BASE/$1
	rf_tag=
	[ "$2" != fw-ipt ] || rf_tag=$(cat "$rf_d/runtime/ipt.tag" 2>/dev/null)
	while IFS="$RV_TAB" read -r rf_n rf_p rf_m rf_o rf_s; do
		[ -n "$rf_n" ] || continue
		if [ -n "$rf_tag" ]; then
			{ [ -f "$rf_p" ] && grep -qF -- "$rf_tag" "$rf_p" 2>/dev/null; } || continue
		fi
		if [ "$rf_m" = absent ]; then
			rm -f "$rf_p" || rv_fail "$rf_p could not be removed"
			continue
		fi
		if [ "$(sha256sum <"$rf_d/files/$rf_n" 2>/dev/null | cut -d' ' -f1)" != "$rf_s" ]; then
			rv_fail "the saved copy of $rf_p does not match its digest"
			continue
		fi
		rf_t=$rf_p.rv-$(rv_id8 "$1").tmp
		if cp -p "$rf_d/files/$rf_n" "$rf_t" && chmod "$rf_m" "$rf_t" && chown "$rf_o" "$rf_t" && mv -f "$rf_t" "$rf_p"; then :; else
			rm -f "$rf_t"
			rv_fail "$rf_p could not be put back"
		fi
	done <"$rf_d/files.list"
}

rv_rt_nft() {
	rn_r=$RV_BASE/$1/runtime
	{
		printf 'table inet easyrmm_fw\ndelete table inet easyrmm_fw\n'
		[ ! -f "$rn_r/nft.table" ] || cat "$rn_r/nft.table"
	} >"$rn_r/nft.apply"
	nft -f "$rn_r/nft.apply" || rv_fail 'nft could not load the saved table'
	if [ -f "$rn_r/nft.table" ]; then
		[ "$(nft list table inet easyrmm_fw 2>/dev/null)" = "$(cat "$rn_r/nft.table")" ] || rv_fail 'the table is not as it was saved'
	elif nft list table inet easyrmm_fw >/dev/null 2>&1; then
		rv_fail 'the table EasyRMM added is still there'
	fi
}

# rv_ipt_tagged CMD TAG: the delete commands for every rule that carries TAG.
rv_ipt_tagged() {
	"$1-save" 2>/dev/null | awk -v tag="$2" '/^\*/ { t = substr($0, 2) } /^-A / && index($0, tag) { sub(/^-A /, "-D "); print "-t " t " " $0 }'
}

rv_rt_ipt() {
	ri_r=$RV_BASE/$1/runtime
	ri_tag=$(cat "$ri_r/ipt.tag")
	for ri_c in iptables ip6tables; do
		command -v "$ri_c" >/dev/null 2>&1 || continue
		rv_ipt_tagged "$ri_c" "$ri_tag" | while IFS= read -r ri_l; do
			eval "$ri_c $ri_l" >/dev/null 2>&1
		done
		# Policies and chains the change made, one line each: "COMMAND TABLE CHAIN [POLICY]".
		while IFS=' ' read -r ri_cmd ri_t ri_ch ri_pol; do
			[ "$ri_cmd" = "$ri_c" ] || continue
			if [ -n "$ri_pol" ]; then "$ri_c" -t "$ri_t" -P "$ri_ch" "$ri_pol" >/dev/null 2>&1; fi
		done <"$ri_r/ipt.policy" 2>/dev/null
		while IFS=' ' read -r ri_cmd ri_t ri_ch; do
			[ "$ri_cmd" = "$ri_c" ] || continue
			"$ri_c" -t "$ri_t" -F "$ri_ch" >/dev/null 2>&1
			"$ri_c" -t "$ri_t" -X "$ri_ch" >/dev/null 2>&1
		done <"$ri_r/ipt.chains" 2>/dev/null
		# A change that took rules away saves the whole ruleset first (runtime/ipt.save.<command>): it goes back as it was.
		if [ -s "$ri_r/ipt.save.$ri_c" ]; then
			"$ri_c-restore" <"$ri_r/ipt.save.$ri_c" >/dev/null 2>&1 || rv_fail "$ri_c-restore could not put the saved rules back"
		fi
		if "$ri_c-save" 2>/dev/null | grep -qF -- "$ri_tag"; then rv_fail "$ri_c still holds rules tagged $ri_tag"; fi
	done
}

rv_rt_ufw() {
	ru_r=$RV_BASE/$1/runtime
	ru_tag=easyrmm-policy-$(rv_id8 "$1")
	ru_i=0
	while [ "$ru_i" -lt 1000 ]; do
		ru_i=$((ru_i + 1))
		ru_num=$(ufw status numbered 2>/dev/null | sed -n "s/^\[ *\([0-9][0-9]*\)\].*# *$ru_tag.*\$/\1/p" | tail -n 1)
		[ -n "$ru_num" ] || break
		ufw --force delete "$ru_num" >/dev/null 2>&1 || {
			rv_fail "ufw could not delete rule $ru_num"
			break
		}
	done
	ru_def=$(cat "$ru_r/ufw.default" 2>/dev/null)
	if [ -n "$ru_def" ]; then ufw default "$ru_def" incoming >/dev/null 2>&1 || rv_fail 'ufw could not set the default back'; fi
	if [ "$(cat "$ru_r/ufw.active" 2>/dev/null)" = no ]; then ufw --force disable >/dev/null 2>&1 || rv_fail 'ufw could not be turned off again'; fi
	# A change that took rules away saved ufw's files (rv_arm) and asks for a reload: the saved rules load again.
	if [ -f "$ru_r/ufw.reload" ]; then ufw reload >/dev/null 2>&1 || rv_fail 'ufw could not load the saved rules'; fi
	if ufw status numbered 2>/dev/null | grep -q "$ru_tag"; then rv_fail 'ufw still holds rules of the change'; fi
}

rv_rt_fwd() {
	rw_r=$RV_BASE/$1/runtime
	rw_run=no
	if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then rw_run=yes; fi
	# Additions the change made: "ZONE KIND VALUE", ZONE "-" for the default zone.
	while IFS="$RV_TAB" read -r rw_z rw_k rw_v; do
		[ -n "$rw_k" ] || continue
		case $rw_k in service | port | rich-rule | source) ;; *) continue ;; esac
		if [ "$rw_z" = - ]; then rw_za=; else rw_za=--zone=$rw_z; fi
		if [ "$rw_run" = yes ]; then
			firewall-cmd ${rw_za:+"$rw_za"} "--remove-$rw_k=$rw_v" >/dev/null 2>&1
			firewall-cmd --permanent ${rw_za:+"$rw_za"} "--remove-$rw_k=$rw_v" >/dev/null 2>&1
			if firewall-cmd ${rw_za:+"$rw_za"} "--query-$rw_k=$rw_v" >/dev/null 2>&1; then rv_fail "firewalld still has $rw_k $rw_v"; fi
		elif command -v firewall-offline-cmd >/dev/null 2>&1; then
			firewall-offline-cmd ${rw_za:+"$rw_za"} "--remove-$rw_k=$rw_v" >/dev/null 2>&1
		fi
	done <"$rw_r/fwd.add" 2>/dev/null
	# Additions the change took away, "ZONE KIND VALUE": they go back (runtime; the permanent files were not touched).
	while IFS="$RV_TAB" read -r rw_z rw_k rw_v; do
		[ -n "$rw_k" ] || continue
		case $rw_k in service | port | rich-rule | source) ;; *) continue ;; esac
		if [ "$rw_z" = - ]; then rw_za=; else rw_za=--zone=$rw_z; fi
		if [ "$rw_run" = yes ]; then
			firewall-cmd ${rw_za:+"$rw_za"} "--add-$rw_k=$rw_v" >/dev/null 2>&1
			firewall-cmd ${rw_za:+"$rw_za"} "--query-$rw_k=$rw_v" >/dev/null 2>&1 || rv_fail "firewalld could not put back $rw_k $rw_v"
		fi
	done <"$rw_r/fwd.readd" 2>/dev/null
	# Targets the change set: "ZONE TARGET" is the target to put back.
	rw_t=no
	while IFS="$RV_TAB" read -r rw_z rw_tg; do
		[ -n "$rw_tg" ] || continue
		rw_t=yes
		if [ "$rw_run" = yes ]; then
			firewall-cmd --permanent "--zone=$rw_z" "--set-target=$rw_tg" >/dev/null 2>&1 || rv_fail "firewalld could not set the target of $rw_z"
		elif command -v firewall-offline-cmd >/dev/null 2>&1; then
			firewall-offline-cmd "--zone=$rw_z" "--set-target=$rw_tg" >/dev/null 2>&1 || rv_fail "firewalld could not set the target of $rw_z"
		fi
	done <"$rw_r/fwd.target" 2>/dev/null
	if [ "$rw_t" = yes ] && [ "$rw_run" = yes ]; then firewall-cmd --reload >/dev/null 2>&1 || rv_fail 'firewalld did not reload'; fi
}

# rv_rt_prune OP: puts back the rules a prune took out: our table as saved, and each iptables rule at the top of its
# chain, the last one removed first so that the order they had is the order they get.
rv_rt_prune() {
	rp_r=$RV_BASE/$1/runtime
	if command -v nft >/dev/null 2>&1; then rv_rt_nft "$1"; fi
	[ -s "$rp_r/prune.ipt" ] || return 0
	awk '{ a[NR] = $0 } END { for (i = NR; i >= 1; i--) print a[i] }' "$rp_r/prune.ipt" |
		while IFS="$RV_TAB" read -r rp_cmd rp_t rp_ch rp_spec; do
			[ -n "$rp_cmd" ] || continue
			eval "$rp_cmd -t $rp_t -C $rp_ch $rp_spec" >/dev/null 2>&1 || eval "$rp_cmd -t $rp_t -w -I $rp_ch 1 $rp_spec" >/dev/null 2>&1 ||
				echo "$rp_cmd could not put a rule back" >>"$rp_r/prune.failed"
		done
	[ ! -s "$rp_r/prune.failed" ] || rv_fail 'iptables could not put every rule back'
}

# rv_rt_rule_files: ufw and firewalld keep their rules in files, which rv_restore_files has put back; the
# running firewall reads them again.
rv_rt_rule_reload() {
	case $1 in
	ufw) if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then ufw reload >/dev/null 2>&1 || rv_fail 'ufw did not reload'; fi ;;
	fwd) if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then firewall-cmd --reload >/dev/null 2>&1 || rv_fail 'firewalld did not reload'; fi ;;
	esac
}

# rv_nft_handle FAMILY TABLE CHAIN TEXT: the handle of the rule that reads TEXT.
rv_nft_handle() {
	nft -a list chain "$1" "$2" "$3" 2>/dev/null | awk -v t="$4" '
		{ line = $0; sub(/^[ \t]+/, "", line)
		  if (match(line, / # handle [0-9]+$/)) { if (substr(line, 1, RSTART - 1) == t) { print substr(line, RSTART + 10); exit } } }'
}

# rv_rule_get OP NAME: a value the caller recorded for a rule edit.
rv_rule_get() { cat "$RV_BASE/$1/runtime/rule.$2" 2>/dev/null; }

# rv_rt_rule_nft OP: puts an nft rule back at its place, found by its neighbour's text.
rv_rt_rule_nft() {
	rn_op=$(rv_rule_get "$1" op) rn_saved=$(rv_rule_get "$1" saved) rn_cur=$(rv_rule_get "$1" current)
	rn_fam=$(rv_rule_get "$1" fam) rn_tbl=$(rv_rule_get "$1" table) rn_ch=$(rv_rule_get "$1" chain) rn_prev=$(rv_rule_get "$1" prev)
	if [ -z "$(rv_nft_handle "$rn_fam" "$rn_tbl" "$rn_ch" "$rn_saved")" ]; then
		rn_h=
		[ "$rn_op" != replace ] || [ -z "$rn_cur" ] || rn_h=$(rv_nft_handle "$rn_fam" "$rn_tbl" "$rn_ch" "$rn_cur")
		set -f
		if [ -n "$rn_h" ]; then
			# shellcheck disable=SC2086 # the rule text is nft's own words
			nft replace rule "$rn_fam" "$rn_tbl" "$rn_ch" handle "$rn_h" $rn_saved || rv_fail 'nft could not put the rule back'
		else
			rn_hp=
			[ -z "$rn_prev" ] || rn_hp=$(rv_nft_handle "$rn_fam" "$rn_tbl" "$rn_ch" "$rn_prev")
			if [ -n "$rn_hp" ]; then
				# shellcheck disable=SC2086 # the rule text is nft's own words
				nft add rule "$rn_fam" "$rn_tbl" "$rn_ch" position "$rn_hp" $rn_saved || rv_fail 'nft could not put the rule back'
			else
				# shellcheck disable=SC2086 # the rule text is nft's own words
				nft insert rule "$rn_fam" "$rn_tbl" "$rn_ch" $rn_saved || rv_fail 'nft could not put the rule back'
			fi
		fi
		set +f
	fi
	[ -n "$(rv_nft_handle "$rn_fam" "$rn_tbl" "$rn_ch" "$rn_saved")" ] || rv_fail 'the rule is not back'
}

# rv_rt_rule_ipt OP: puts an iptables rule back at its position.
rv_rt_rule_ipt() {
	ri_op=$(rv_rule_get "$1" op) ri_saved=$(rv_rule_get "$1" saved) ri_cur=$(rv_rule_get "$1" current)
	ri_cmd=$(rv_rule_get "$1" cmd) ri_tbl=$(rv_rule_get "$1" table) ri_ch=$(rv_rule_get "$1" chain) ri_pos=$(rv_rule_get "$1" pos)
	ri_ss=${ri_saved#"-A $ri_ch "}
	ri_cs=${ri_cur#"-A $ri_ch "}
	if [ -n "$ri_cur" ] && [ "$ri_op" = replace ] && eval "$ri_cmd -t $ri_tbl -C $ri_ch $ri_cs" >/dev/null 2>&1; then
		eval "$ri_cmd -t $ri_tbl -D $ri_ch $ri_cs" >/dev/null 2>&1 || rv_fail 'iptables could not remove the new rule'
	fi
	if ! eval "$ri_cmd -t $ri_tbl -C $ri_ch $ri_ss" >/dev/null 2>&1; then
		eval "$ri_cmd -t $ri_tbl -I $ri_ch ${ri_pos:-1} $ri_ss" >/dev/null 2>&1 || rv_fail 'iptables could not put the rule back'
	fi
	eval "$ri_cmd -t $ri_tbl -C $ri_ch $ri_ss" >/dev/null 2>&1 || rv_fail 'the rule is not back'
}

# rv_banner PORT: whether something on this computer answers on PORT with an SSH banner.
rv_banner() {
	if command -v bash >/dev/null 2>&1; then
		rb_b=$(timeout 6 bash -c "exec 3<>/dev/tcp/127.0.0.1/$1 && head -c 8 <&3" 2>/dev/null)
		case $rb_b in SSH-2.0-) return 0 ;; esac
	fi
	if command -v nc >/dev/null 2>&1; then
		rb_b=$(nc -w 3 127.0.0.1 "$1" </dev/null 2>/dev/null | head -c 8)
		case $rb_b in SSH-2.0-) return 0 ;; esac
		return 1
	fi
	command -v ss >/dev/null 2>&1 && ss -ltn 2>/dev/null | awk '{ print $4 }' | grep -q ":$1\$"
}

# rv_banner_wait PORT: rv_banner, tried again for up to RV_BANNER_WAIT seconds (60), because a revert that runs
# at boot can come before sshd listens.
rv_banner_wait() {
	rw_n=0
	while ! rv_banner "$1"; do
		rw_n=$((rw_n + 1))
		[ "$rw_n" -le "${RV_BANNER_WAIT:-60}" ] || return 1
		sleep 1
	done
}

rv_rt_sshd() {
	rs_r=$RV_BASE/$1/runtime
	rs_svc=$(cat "$rs_r/ssh.service" 2>/dev/null)
	[ -n "$rs_svc" ] || rs_svc=ssh
	systemctl daemon-reload >/dev/null 2>&1
	# A port the change allowed in SELinux goes back out.
	if [ -s "$rs_r/ssh.semanage" ] && command -v semanage >/dev/null 2>&1; then
		while IFS= read -r rs_p; do
			[ -z "$rs_p" ] || semanage port -d -t ssh_port_t -p tcp "$rs_p" >/dev/null 2>&1
		done <"$rs_r/ssh.semanage"
	fi
	if command -v selinuxenabled >/dev/null 2>&1 && selinuxenabled 2>/dev/null && command -v restorecon >/dev/null 2>&1; then
		while IFS="$RV_TAB" read -r rs_n rs_f _; do
			if [ -n "$rs_n" ] && [ -e "$rs_f" ]; then restorecon -F "$rs_f" >/dev/null 2>&1; fi
		done <"$RV_BASE/$1/files.list"
	fi
	command -v sshd >/dev/null 2>&1 || return 0
	# A socket-activated sshd has no /run/sshd until it first runs, and sshd -t refuses without it (Ubuntu 24.04).
	[ -d /run/sshd ] || mkdir -m 0755 /run/sshd >/dev/null 2>&1
	if ! sshd -t >/dev/null 2>&1; then
		rv_fail 'sshd -t rejects the restored configuration'
		return 0
	fi
	rs_now=$(sshd -T 2>/dev/null | awk '$1 == "port" { print $2 }' | sort -u)
	rs_was=$(cat "$rs_r/ssh.ports" 2>/dev/null)
	# A socket-activated sshd listens where the change left it: restart the
	# socket when the ports the change set differ from the ones to restore.
	if [ "$(cat "$rs_r/ssh.socket" 2>/dev/null)" = yes ] && [ "$(cat "$rs_r/ssh.ports.changed" 2>/dev/null)" != "$rs_was" ]; then
		systemctl restart ssh.socket >/dev/null 2>&1 || rv_fail 'ssh.socket did not restart'
	fi
	if systemctl is-active --quiet "$rs_svc.service" 2>/dev/null; then
		systemctl reload "$rs_svc.service" >/dev/null 2>&1 || systemctl restart "$rs_svc.service" >/dev/null 2>&1 ||
			rv_fail "$rs_svc did not reload"
	fi
	for rs_p in $rs_now; do
		rv_banner_wait "$rs_p" || rv_fail "nothing answers with an SSH banner on port $rs_p"
	done
}

# rv_restore_probe OP: whether the record reads and every saved file is whole.
# It changes nothing and takes no lock (rv_arm holds it).
rv_restore_probe() {
	rp_d=$RV_BASE/$1
	case $(rv_state "$1") in arming | armed) ;; *) return 3 ;; esac
	[ -s "$rp_d/meta" ] || return 3
	while IFS="$RV_TAB" read -r rp_n _ rp_m _ rp_s; do
		[ -n "$rp_n" ] || continue
		[ "$rp_m" != absent ] || continue
		[ "$(sha256sum <"$rp_d/files/$rp_n" | cut -d' ' -f1)" = "$rp_s" ] || return 3
	done <"$rp_d/files.list"
	return 0
}

# rv_restore_main OP [--probe]: the revert. restore.sh calls it.
rv_restore_main() {
	rm_op=$1
	rv_id_ok "$rm_op" || exit 2
	rm_d=$RV_BASE/$rm_op
	if [ "${2:-}" = --probe ]; then
		rv_restore_probe "$rm_op"
		exit $?
	fi
	rv_lock 300 || exit 4
	case $(rv_state "$rm_op") in
	armed | reverting | revert_failed) ;;
	arming)
		# Armed never finished: nothing was changed.
		if [ "$(cat "$RV_BASE/current" 2>/dev/null)" = "$rm_op" ]; then rm -f "$RV_BASE/current"; fi
		rv_unit_cleanup "$rm_op"
		exit 0
		;;
	*)
		# Kept, reverted or unknown: nothing to do.
		rv_unit_cleanup "$rm_op"
		exit 0
		;;
	esac
	rm_kind=$(rv_meta "$rm_op" kind)
	rv_setstate "$rm_op" reverting
	RV_FAILS=
	# The ports the change left, read before its files go back.
	if [ "$rm_kind" = sshd ] && command -v sshd >/dev/null 2>&1 && [ ! -f "$rm_d/runtime/ssh.ports.changed" ]; then
		sshd -T 2>/dev/null | awk '$1 == "port" { print $2 }' | sort -u >"$rm_d/runtime/ssh.ports.changed"
	fi
	rv_restore_files "$rm_op" "$rm_kind"
	case $rm_kind in
	fw-nft) rv_rt_nft "$rm_op" ;;
	fw-ipt) rv_rt_ipt "$rm_op" ;;
	fw-ufw) rv_rt_ufw "$rm_op" ;;
	fw-firewalld) rv_rt_fwd "$rm_op" ;;
	fw-prune) rv_rt_prune "$rm_op" ;;
	fw-rule)
		case $(rv_rule_get "$rm_op" engine) in
		nft) rv_rt_rule_nft "$rm_op" ;;
		ipt) rv_rt_rule_ipt "$rm_op" ;;
		ufw) rv_rt_rule_reload ufw ;;
		fwd) rv_rt_rule_reload fwd ;;
		*) rv_fail 'the saved rule is unreadable' ;;
		esac
		;;
	sshd) rv_rt_sshd "$rm_op" ;;
	esac
	if [ -z "$RV_FAILS" ]; then
		echo reverted >"$rm_d/result"
		rv_setstate "$rm_op" reverted
	else
		{
			echo revert_failed
			printf '%s\n' "$RV_FAILS"
		} >"$rm_d/result"
		rv_setstate "$rm_op" revert_failed
	fi
	echo "endedAt=$(date +%s)" >>"$rm_d/meta"
	if [ "$(cat "$RV_BASE/current" 2>/dev/null)" = "$rm_op" ]; then rm -f "$RV_BASE/current"; fi
	rv_unit_cleanup "$rm_op"
	rv_unlock
	if [ -n "$RV_FAILS" ]; then
		printf 'revert_failed: %s\n' "$RV_FAILS" >&2
		exit 1
	fi
	exit 0
}
# RV_LIBRARY_END
