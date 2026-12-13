#!/system/bin/sh
# SPDX-License-Identifier: GPL-2.0
MODDIR=${0%/*}
DATA=${OP13_SCX_DATA:-/data/adb/op13-scx}
[ -f "$DATA/autostart" ] || exit 0
[ ! -e "$MODDIR/disable" ] && [ ! -e "$MODDIR/remove" ] || exit 0
# The scheduler changes placement of every runnable task. Wait for Android and
# its default scheduler/governor policy to settle before handing over the CPUs.
n=0
while [ "$(getprop sys.boot_completed 2>/dev/null)" != 1 ]; do
	[ "$n" -lt 180 ] || exit 0
	sleep 2
	n=$((n + 1))
done
exec sh "$MODDIR/scxctl.sh" boot
