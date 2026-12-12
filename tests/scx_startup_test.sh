#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# Exercises the manager with a fake kernel interface and a native fake BPF
# scheduler. No host scheduler or device kernel interface is touched.
set -eu
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d)
trap 'if [ -n "${CTL:-}" ] && [ -x "$TMP/module/bin/scx_simple" ]; then OP13_SCX_DATA="$TMP/data" OP13_SCX_SYS="$TMP/sys" OP13_SCX_BTF="$TMP/btf" TEST_SCX_SYS="$TMP/sys" PATH="$TMP/fake-bin:$TMP/bin:$PATH" sh "$CTL" stop >/dev/null 2>&1 || :; fi; rm -rf "$TMP"' EXIT
STAGE=$TMP/module
DATA=$TMP/data
SYS=$TMP/sys
BTF=$TMP/btf
CTL=$STAGE/scxctl.sh
mkdir -p "$STAGE/bin" "$TMP/bin" "$DATA" "$SYS/root" "$TMP/fake-bin"
cp -R "$ROOT/scx/module/." "$STAGE/"
cc -O2 -Wall -Wextra -Werror "$ROOT/tests/scx_startup_mock.c" -o "$STAGE/bin/scx_simple"
printf '%s\n' mock-6.18.67 > "$STAGE/kernel.release"
printf '\0' > "$BTF"
printf '%s\n' disabled > "$SYS/state"
: > "$SYS/root/ops"

# The controller must see the mock device's architecture, kernel release and
# root UID; all scheduler state remains in this temporary directory.
cat > "$TMP/fake-bin/uname" <<'EOF'
#!/bin/sh
case "$1" in
	-m) printf '%s\n' aarch64 ;;
	-r) printf '%s\n' mock-6.18.67 ;;
	*) exec /usr/bin/uname "$@" ;;
esac
EOF
cat > "$TMP/fake-bin/id" <<'EOF'
#!/bin/sh
[ "${1:-}" = -u ] && { printf '%s\n' 0; exit 0; }
exec /usr/bin/id "$@"
EOF
chmod +x "$TMP/fake-bin/uname" "$TMP/fake-bin/id" "$STAGE/bin/scx_simple"
PATH="$TMP/fake-bin:$TMP/bin:$PATH"
export PATH

ctl() {
	OP13_SCX_DATA=$DATA OP13_SCX_SYS=$SYS OP13_SCX_BTF=$BTF \
	TEST_SCX_SYS=$SYS TEST_SCX_FAIL_AFTER_ATTACH=${TEST_SCX_FAIL_AFTER_ATTACH:-} \
	PATH="$PATH" sh "$CTL" "$@"
}
expect() {
	if ! ctl "$@" >"$TMP/test.out" 2>"$TMP/test.err"; then
		cat "$TMP/test.out" "$TMP/test.err" >&2
		printf 'scx_startup_test: command failed: %s\n' "$*" >&2
		exit 1
	fi
}
reject() {
	if ctl "$@" >"$TMP/test.out" 2>"$TMP/test.err"; then
		printf 'scx_startup_test: command unexpectedly succeeded: %s\n' "$*" >&2
		exit 1
	fi
}
has() { grep -Fq -- "$1" "$TMP/test.out" "$TMP/test.err" || { printf 'scx_startup_test: missing: %s\n' "$1" >&2; cat "$TMP/test.out" "$TMP/test.err" >&2; exit 1; }; }

expect check
expect start
grep -qx enabled "$SYS/state"
grep -qx simple "$SYS/root/ops"
expect start
has 'already running'
expect enable-boot
test -f "$DATA/autostart"
expect status
has 'boot startup armed'
expect disable-boot
test ! -e "$DATA/autostart"
expect stop
grep -qx disabled "$SYS/state"

# Never replace or stop an unrelated scheduler.
printf '%s\n' enabled > "$SYS/state"
printf '%s\n' incumbent > "$SYS/root/ops"
reject start
grep -qx incumbent "$SYS/root/ops"
printf '%s\n' disabled > "$SYS/state"
: > "$SYS/root/ops"

# A failed image/kernel match stops before it starts a process.
printf '%s\n' another-kernel > "$STAGE/kernel.release"
reject start
printf '%s\n' mock-6.18.67 > "$STAGE/kernel.release"

# A confirmed boot trial leaves SCX running; the manager never changes WALT or
# the CPU-frequency governor. Failure disarms future automatic starts.
: > "$DATA/autostart"
export OP13_SCX_BOOT_TRIAL_SECONDS=1
expect boot
test ! -e "$DATA/boot-attempt"
grep -qx enabled "$SYS/state"
expect stop

: > "$DATA/autostart"
export OP13_SCX_READY_TIMEOUT=10 OP13_SCX_BOOT_TRIAL_SECONDS=3 TEST_SCX_FAIL_AFTER_ATTACH=1
reject boot
test ! -e "$DATA/autostart"
test -f "$DATA/boot-attempt"
grep -qx disabled "$SYS/state"
unset TEST_SCX_FAIL_AFTER_ATTACH OP13_SCX_READY_TIMEOUT OP13_SCX_BOOT_TRIAL_SECONDS

printf '%s\n' 'scx_startup_test: lifecycle, conflict, version check and boot fail-safe passed'
