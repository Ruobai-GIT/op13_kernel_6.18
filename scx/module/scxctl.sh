#!/system/bin/sh
# SPDX-License-Identifier: GPL-2.0
# Paths can be overridden by host-side tests.
MODDIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P) || exit 1
DATA=${OP13_SCX_DATA:-/data/adb/op13-scx}
SYS=${OP13_SCX_SYS:-/sys/kernel/sched_ext}
PROC=${OP13_SCX_PROC:-/proc}
BTF=${OP13_SCX_BTF:-/sys/kernel/btf/vmlinux}
BIN=$MODDIR/bin/scx_simple
PIDFILE=$DATA/scheduler.pid
LOG=$DATA/scheduler.log
LOCK=$DATA/control.lock
READY_TIMEOUT=${OP13_SCX_READY_TIMEOUT:-15}
BOOT_TRIAL_SECONDS=${OP13_SCX_BOOT_TRIAL_SECONDS:-30}
locked=0
starting=0

say() { printf '%s\n' "op13-scx: $*"; }
fail() { say "$*" >&2; exit 1; }
value() { cat "$1" 2>/dev/null; }
state() { value "$SYS/state"; }
ops() { value "$SYS/root/ops"; }

# /proc/<pid>/stat field 22 is the process start time. Remove the potentially
# space-containing comm before splitting the fields; reject zombies.
identity() {
	line=$(value "$PROC/$1/stat") || return 1
	fields=${line##*) }
	[ "$fields" != "$line" ] || return 1
	printf '%s\n' "$fields" | awk '$1 != "Z" && NF >= 20 { print $20 }'
}

owned() {
	[ -r "$PIDFILE" ] || return 1
	read -r pid stamp < "$PIDFILE" || return 1
	case "$pid:$stamp" in *[!0-9:]*|:*|*:) return 1 ;; esac
	[ "$pid" -gt 1 ] || return 1
	kill -0 "$pid" 2>/dev/null || return 1
	[ "$(identity "$pid")" = "$stamp" ] || return 1
	[ "$(readlink "$PROC/$pid/exe" 2>/dev/null)" = "$BIN" ]
}

ready() { owned && [ "$(state)" = enabled ] && [ "$(ops)" = simple ]; }

terminate() {
	# Revalidate the PID before every signal; never kill by process name.
	owned || return 0
	kill -TERM "$pid" 2>/dev/null || return 1
	n=0
	while owned && [ "$n" -lt 5 ]; do sleep 1; n=$((n + 1)); done
	if owned; then
		kill -KILL "$pid" 2>/dev/null || return 1
		n=0
		while owned && [ "$n" -lt 5 ]; do sleep 1; n=$((n + 1)); done
	fi
	! owned
}

cleanup() {
	if [ "$starting" = 1 ]; then terminate; rm -f "$PIDFILE"; fi
	if [ "$locked" = 1 ]; then rm -f "$LOCK/pid"; rmdir "$LOCK"; fi
}

lock() {
	umask 077
	mkdir -p "$DATA" || fail "cannot create $DATA"
	# Diagnose a stale lock instead of guessing whether another start is active.
	mkdir "$LOCK" 2>/dev/null || fail "another command is active; inspect $LOCK/pid if a command was interrupted"
	locked=1
	printf '%s\n' "$$" > "$LOCK/pid"
	trap cleanup EXIT
	trap 'exit 130' INT
	trap 'exit 143' TERM HUP
}

check() {
	case "$(uname -m)" in aarch64|arm64) ;; *) fail "an ARM64 device is required" ;; esac
	[ -s "$MODDIR/kernel.release" ] || fail "package is missing kernel.release"
	[ "$(uname -r)" = "$(value "$MODDIR/kernel.release")" ] || fail "kernel differs from the package: $(uname -r)"
	[ -r "$SYS/state" ] || fail "sched_ext state is unavailable"
	if [ ! -r "$BTF" ] || [ ! -s "$BTF" ]; then
		fail "kernel BTF is unavailable at $BTF"
	fi
	[ -x "$BIN" ] || fail "missing executable: $BIN"
}

diagnostics() {
	say "kernel=$(uname -r) state=$(state) ops=$(ops)"
	if command -v getenforce >/dev/null 2>&1; then say "SELinux=$(getenforce)"; fi
	for policy in /sys/devices/system/cpu/cpufreq/policy*/scaling_governor; do
		[ -r "$policy" ] && say "$policy=$(value "$policy")"
	done
	say "loader/verifier log: $LOG"
}

start() {
	check
	if ready; then say "already running (pid $pid)"; return 0; fi
	if owned; then fail "our loader is alive but SCX is not ready; stop it before retrying"; fi
	[ "$(state)" = disabled ] || fail "SCX is already active or changing; refusing to replace another scheduler"
	rm -f "$PIDFILE"
	[ ! -f "$LOG" ] || mv -f "$LOG" "$LOG.previous"
	# Android's /system/bin/sh supports this; POSIX sh does not specify ulimit -l.
	# shellcheck disable=SC3045
	ulimit -l unlimited 2>/dev/null || :
	# scx_simple writes a statistic each second to stdout. Discard it; retain
	# libbpf and verifier diagnostics on stderr in a bounded-size log file.
	nohup "$BIN" -v </dev/null >/dev/null 2>"$LOG" &
	pid=$!
	stamp=
	n=0
	while [ "$n" -lt 5 ]; do
		stamp=$(identity "$pid")
		[ -n "$stamp" ] && break
		kill -0 "$pid" 2>/dev/null || break
		sleep 1
		n=$((n + 1))
	done
	if [ -z "$stamp" ]; then
		kill -TERM "$pid" 2>/dev/null || :
		fail "loader exited before startup; see $LOG"
	fi
	printf '%s %s\n' "$pid" "$stamp" > "$PIDFILE"
	starting=1
	n=0
	while [ "$n" -lt "$READY_TIMEOUT" ]; do
		if ready; then
			starting=0
			say "enabled, ops=simple, pid=$pid"
			return 0
		fi
		kill -0 "$pid" 2>/dev/null || break
		sleep 1
		n=$((n + 1))
	done
	rm -f "$DATA/autostart"
	diagnostics >&2
	fail "SCX did not become ready within $READY_TIMEOUT seconds; boot startup is disarmed"
}

stop() {
	if owned; then
		terminate || fail "loader did not stop; see $LOG"
		rm -f "$PIDFILE"
		say "loader stopped; state=$(state)"
	else
		rm -f "$PIDFILE"
		say "no owned loader; state=$(state) ops=$(ops)"
	fi
}

status() {
	say "state=$(state) ops=$(ops)"
	if owned; then say "owned loader pid=$pid"; else say "no owned loader"; fi
	if [ -f "$DATA/autostart" ]; then say "boot startup armed"; else say "boot startup off"; fi
	if [ -f "$DATA/boot-attempt" ]; then say "previous boot trial needs manual confirmation before re-arming"; fi
}

[ "$(id -u)" = 0 ] || fail "run through su as root"
case "${1:-status}" in
	status) status ;;
	check) check; diagnostics ;;
	start) lock; start ;;
	stop) lock; stop ;;
	enable-boot)
		lock
		ready || fail "start manually and confirm state=enabled, ops=simple first"
		rm -f "$DATA/boot-attempt"
		: > "$DATA/autostart"
		say "boot startup armed (after Android reports boot_completed)"
		;;
	disable-boot)
		lock
		rm -f "$DATA/autostart" "$DATA/boot-attempt"
		say "boot startup off; use stop to detach the running scheduler"
		;;
	boot)
		lock
		[ -f "$DATA/autostart" ] || exit 0
		[ ! -e "$MODDIR/disable" ] && [ ! -e "$MODDIR/remove" ] || exit 0
		[ ! -f "$DATA/boot-attempt" ] || fail "previous boot trial needs manual confirmation; start manually and re-arm"
		: > "$DATA/boot-attempt"
		# Keep the latch across early reboot, attach failure, or crash. A failed
		# trial cannot repeatedly enable an untested scheduler on each boot.
		start
		sleep "$BOOT_TRIAL_SECONDS"
		ready || { rm -f "$DATA/autostart"; fail "SCX exited during the boot trial; startup disarmed"; }
		rm -f "$DATA/boot-attempt"
		say "boot startup confirmed for $BOOT_TRIAL_SECONDS seconds"
		;;
	*) fail "usage: sh $0 {check|status|start|stop|enable-boot|disable-boot}" ;;
esac
