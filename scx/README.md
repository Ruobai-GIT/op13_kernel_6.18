# OnePlus 13 sched_ext startup test

`op13-scx.zip` is an **opt-in test module** for the matching OnePlus 13 Linux
6.18 build. It packages `scx_simple` from the exact Android Common Kernel
revision used to build the kernel, as a static ARM64 binary. The kernel config
turns on `SCHED_CLASS_EXT`, BPF syscalls/JIT and BTF; this module starts an
actual sched_ext scheduler. With the module installed but not armed, WALT and
the existing Android scheduler stay in effect.

The pinned ACK sample calls `scx_bpf_task_set_dsq_vtime`, which that kernel does
not implement. The loader build restores equivalent direct `dsq_vtime` field
writes, explicitly allowed by that kernel's sched_ext verifier. It preserves
the sample's weighted-time accounting, checks the original source hash before
applying the fix, and includes `scx-simple-compat.patch` in the source archive.

`scx_simple` is upstream's small weighted virtual-time example, useful for
checking BPF loading and the scheduler handoff. It is **not tuned for the
OnePlus 13, battery life, WALT's CPU-frequency governor, or ColorOS**. Keep the
phone cool, compare battery and responsiveness under your own workload, and
stop immediately if the phone becomes unstable. This test does not change the
CPU-frequency governor.

## Install and test manually

If you are upgrading from an earlier SCX package, use its `scxctl.sh` to run
`disable-boot` and `stop` first. The KernelSU installer hook restores executable
permissions on the loader and startup scripts and turns boot startup off on
every install. Re-test manually after an upgrade.

Temporarily boot the `boot-full.img` from the kernel run named in the SCX
package's `source.txt`. Install the inner `op13-scx.zip` in KernelSU, reboot, and
temporarily boot that image again before running:

```sh
adb shell su -c 'sh /data/adb/modules/op13_scx/scxctl.sh check'
adb shell su -c 'sh /data/adb/modules/op13_scx/scxctl.sh start'
adb shell su -c 'cat /sys/kernel/sched_ext/state; cat /sys/kernel/sched_ext/root/ops'
```

Expected output is `enabled` then `simple`. Check boot logs and governor state;
the startup script reports each cpufreq policy and stores the loader/verifier
log at `/data/adb/op13-scx/scheduler.log`.

Stop the loader to detach the BPF scheduler and return to the kernel's normal
scheduler classes:

```sh
adb shell su -c 'sh /data/adb/modules/op13_scx/scxctl.sh stop'
```

## Optional boot startup

Only arm this **after a successful manual start**, observing the phone in use
and confirming `state=enabled` and `ops=simple`. Keep startup off if you are only
temporarily booting the matching image; another kernel can share its release
string and pass the runtime version check.

```sh
adb shell su -c 'sh /data/adb/modules/op13_scx/scxctl.sh enable-boot'
adb reboot
```

The module waits for Android's `sys.boot_completed` property, then enables SCX
for a 30-second boot trial. If startup fails or the scheduler exits, automatic
startup is disarmed. A reboot during the trial leaves a latch that prevents
SCX from restarting until you manually confirm the phone and re-arm it. Status,
disable and stop commands are:

```sh
adb shell su -c 'sh /data/adb/modules/op13_scx/scxctl.sh status'
adb shell su -c 'sh /data/adb/modules/op13_scx/scxctl.sh disable-boot'
adb shell su -c 'sh /data/adb/modules/op13_scx/scxctl.sh stop'
```

To remove the test, use KernelSU to disable or uninstall `op13_scx` and
reboot. The next boot starts the kernel's default scheduler as usual.

SCX must attach with root/BPF permissions and working BTF. To troubleshoot a
failed attach, capture `/data/adb/op13-scx/scheduler.log`, `dmesg`, Android's
SELinux mode, and the value at `/sys/kernel/sched_ext/state` before retrying.
The module requires the exact `uname -r` embedded at build time. Pair it with the
kernel build identified by `kernel_run_id` and `kernel_run_number` in the
artifact's `source.txt`. The same file records the kernel's source revision,
BTF/configuration hashes and the SCX packaging revision. A later SCX-only build
can reuse that kernel's inputs without rebuilding the kernel.

The test-86-based build captures BTF and configuration immediately after the
`boot-full` relink, before `boot.img` overwrites the build outputs. Its sealed
`boot-full-v1` input manifest records the SHA256 of the final image including
its AVB footer. Match that digest to your downloaded image; a matching version
string alone does not establish compatibility. Earlier SCX packages used an
initial GKI snapshot and lack this final-image pairing evidence. Rebuild them
when updating the kernel; the new workflow rejects those older input bundles.

To rebuild only the loader and startup module, dispatch `build.yml` with
`scx=true` and `kernel_run_id` set to the successful kernel build's Actions run
ID. The workflow checks the original build job and allows only SCX packaging or
workflow changes since that kernel revision; kernel or source-pin changes
require a new full build. Leave `kernel_run_id` empty for a full build, which
continues to restore the kernel's existing ccache.
