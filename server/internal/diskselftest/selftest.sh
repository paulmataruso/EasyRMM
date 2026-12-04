#!/bin/bash
# EasyRMM drive self-test (ADR-0065, slice 7), run by the EasyRMM agent as
# root. One action per run, on one disk:
#   short      start the drive's own short self-test (about two minutes)
#   extended   start the drive's own extended self-test (minutes to hours)
#   log        print the drive's self-test log (read only)
#
# Arguments (never script text; the server validates them and this script
# checks them again): <action> <disk>, where <disk> is the kernel's name for
# the disk, like sda or nvme0n1 (no path).
#
# The test runs inside the drive, in the background: the disk stays usable,
# the computer does not wait, and this script ends as soon as the drive has
# accepted the command. It uses smartctl (smartmontools), or nvme (nvme-cli)
# for an NVMe drive, neither of which EasyRMM installs: where the tool is
# missing the run fails and says so. Nothing here aborts
# a test, enables or disables SMART, or writes anything else to the drive.

set -u
set -f
export LC_ALL=C
# EASYRMM_ST_PATH replaces the search path (the tests use it to stand in tools).
PATH="${EASYRMM_ST_PATH:-$PATH:/usr/sbin:/sbin:/usr/local/sbin}"
export PATH

action="${1:-}"
disk="${2:-}"

case "$action" in
short) mode=short ;;
extended) mode=long ;;
log) mode= ;;
*)
	echo "Unknown action. Use short, extended or log."
	exit 2
	;;
esac

# The kernel's names for disks; never a path, an option or anything with a
# space.
case "$disk" in
sd[a-z] | sd[a-z][a-z] | vd[a-z] | vd[a-z][a-z] | xvd[a-z] | xvd[a-z][a-z] | hd[a-z] | nvme[0-9]n[0-9] | nvme[0-9]n[0-9][0-9] | nvme[0-9][0-9]n[0-9] | nvme[0-9][0-9]n[0-9][0-9] | mmcblk[0-9] | mmcblk[0-9][0-9]) ;;
*)
	echo "That is not the name of a disk."
	exit 2
	;;
esac
# EASYRMM_ST_DEVDIR replaces /dev (the tests use it, with plain files).
devdir="${EASYRMM_ST_DEVDIR:-/dev}"
dev="$devdir/$disk"

# An NVMe drive is asked through nvme-cli when it is installed (its Device
# Self-test admin command is what the standard defines); the controller's
# character device, nvme0, takes the command, not the namespace's block device.
# Without nvme-cli the run falls through to smartctl as before.
case "$disk" in
nvme*)
	if command -v nvme >/dev/null 2>&1; then
		ctrl="${disk%%n[0-9]*}"
		cdev="$devdir/$ctrl"
		if [ ! -c "$cdev" ] && [ -z "${EASYRMM_ST_DEVDIR:-}" ]; then
			echo "$cdev is not an NVMe controller on this computer now."
			exit 4
		fi
		case "$action" in
		short) nvme device-self-test "$cdev" --self-test-code=1 ;;
		extended) nvme device-self-test "$cdev" --self-test-code=2 ;;
		*) nvme self-test-log "$cdev" ;;
		esac
		rc=$?
		if [ "$rc" -ne 0 ]; then
			echo "nvme could not do that (exit status $rc)."
			exit 5
		fi
		exit 0
	fi
	;;
esac

if ! command -v smartctl >/dev/null 2>&1; then
	echo "smartctl is not installed on this computer. EasyRMM never installs it: install the smartmontools package, then try again."
	exit 3
fi
if [ ! -b "$dev" ] && [ -z "${EASYRMM_ST_DEVDIR:-}" ]; then
	echo "$dev is not a disk on this computer now."
	exit 4
fi

if [ -z "$mode" ]; then
	smartctl -l selftest "$dev"
	rc=$?
else
	smartctl -t "$mode" "$dev"
	rc=$?
fi
# smartctl's exit status is a bit mask: bits 0 and 1 are failures to run (a bad
# command line, a device it could not open); the higher bits describe the
# drive's health and are not a failure of this command.
if [ $((rc & 3)) -ne 0 ]; then
	echo "smartctl could not do that (exit status $rc)."
	exit 5
fi
exit 0
