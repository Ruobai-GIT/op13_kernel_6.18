#!/system/bin/sh
# SPDX-License-Identifier: GPL-2.0
# KernelSU resets files outside system/bin to 0644 before sourcing this hook.
# The controller runs the loader directly. Keep both scripts executable too.
for scx_file in bin/scx_simple scxctl.sh service.sh; do
	set_perm "$MODPATH/$scx_file" 0 0 0755 || abort "! Cannot set permissions on $scx_file"
done

# A previous package may have armed a different scheduler build. Require a new
# manual test after every install, including an upgrade from the test-81 module.
rm -f "${OP13_SCX_DATA:-/data/adb/op13-scx}/autostart" || abort "! Cannot disable previous boot startup"
ui_print "- SCX boot startup off. Test manually with scxctl.sh after reboot."
