#!/bin/bash
# build_scx.sh <kernel inputs>: native ARM64, static scx_simple from this port's pinned ACK.
# The inputs are exported by build.yml from the same GKI build: its actual BTF, configuration,
# release, and source revisions. No host-kernel BTF and no unrelated sched_ext release are used.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
die() { echo "build_scx: $*" >&2; exit 1; }
[ "$#" = 1 ] || die "usage: bash scripts/build_scx.sh <kernel-input-directory>"
INPUT=$(cd "$1" && pwd)
if [ "$(uname -s)" != Linux ] || [ "$(uname -m)" != aarch64 ]; then
	die "use native ARM64 Linux (CI: ubuntu-24.04-arm)"
fi
for tool in git make gcc clang llvm-strip readelf pkg-config sha256sum zip tar python3; do
	command -v "$tool" > /dev/null || die "missing build tool: $tool"
done
bash "$ROOT/scripts/scx_kernel_inputs.sh" verify "$INPUT"
release=$(cat "$INPUT/kernel.release")
[[ "$release" =~ ^6\.18\.[0-9]+-palaziks\.ShiftPorts$ ]] || die "unexpected kernel release: $release"
for option in SCHED_CLASS_EXT DEBUG_INFO_BTF BPF_SYSCALL BPF_JIT; do
	grep -qx "CONFIG_$option=y" "$INPUT/.config" || die "kernel lacks CONFIG_$option=y"
done

# Keep scripts/fetch.sh as the only pin. Parse its one source record as data, never source or eval it
# (fetch.sh would also fetch all of the phone's other drivers).
mapfile -t records < <(sed -nE 's/^[[:space:]]*"(src\/common[|][^"[:space:]]+)"[[:space:]]*$/\1/p' "$ROOT/scripts/fetch.sh")
[ "${#records[@]}" = 1 ] || die "expected exactly one src/common pin in scripts/fetch.sh"
IFS='|' read -r source_path source_url source_rev extra <<< "${records[0]}"
if [ "$source_path" != src/common ] \
	|| [ "$source_url" != https://android.googlesource.com/kernel/common ] \
	|| [[ ! "$source_rev" =~ ^[0-9a-f]{40}$ ]] || [ -n "$extra" ]; then
	die "invalid ACK source pin"
fi
[ "$(cat "$INPUT/common-revision.txt")" = "$source_rev" ] || die "BTF and ACK source pins differ"
[ "$(cat "$INPUT/port-revision.txt")" = "$(git -C "$ROOT" rev-parse HEAD)" ] \
	|| die "kernel inputs were built from a different port revision"
packaging_revision=${SCX_PACKAGING_REVISION:-$(git -C "$ROOT" rev-parse HEAD)}
[[ "$packaging_revision" =~ ^[0-9a-f]{40}$ ]] || die "invalid SCX packaging revision"

C=$ROOT/src/common
if [ ! -d "$C/.git" ]; then
	[ ! -e "$C" ] || die "$C exists without a Git checkout"
	mkdir -p "$C"
	git -C "$C" init -q
	git -C "$C" remote add origin "$source_url"
	# Only the scheduler/tools, the ARM64 UAPI and BPF sources they need, and license texts.
	# No SoC/vendor sources are needed for the host-side scx_simple build.
	git -C "$C" sparse-checkout set --cone \
		tools include scripts LICENSES arch/arm64/include kernel/bpf
	git -C "$C" fetch -q --depth 1 --no-tags --filter=blob:none origin "$source_rev"
	git -C "$C" -c advice.detachedHead=false checkout -q FETCH_HEAD
fi
[ "$(git -C "$C" rev-parse HEAD)" = "$source_rev" ] || die "$C is at a different ACK revision"
git -C "$C" diff --quiet HEAD -- \
	tools/sched_ext tools/lib/bpf tools/include tools/build tools/scripts tools/arch tools/bpf/bpftool \
	include arch/arm64/include kernel/bpf scripts/bpf_doc.py \
	|| die "sched_ext build sources have local changes"

OUT=$ROOT/out/scx
[ ! -e "$OUT" ] || die "$OUT already exists; choose a clean build checkout"
mkdir -p "$OUT"
# This ACK sample calls a setter absent from its kernel and common.bpf.h. Its
# kernel/sched/ext.c bpf_scx_btf_struct_access() explicitly permits dsq_vtime writes.
# Restore the equivalent field assignments without changing weighted-time accounting.
# Bind the compatibility fix to the reviewed source bytes, and ship the exact diff.
python3 - "$C/tools/sched_ext/scx_simple.bpf.c" <<'PY'
import hashlib
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
original = path.read_bytes()
if hashlib.sha256(original).hexdigest() != "18d6d3d4e5e81ee9d06b03827d261aa0a083f7822ba8389c53b4e3d981c91d84":
    raise SystemExit("build_scx: unreviewed scx_simple source for dsq_vtime compatibility fix")
replacements = {
    b"scx_bpf_task_set_dsq_vtime(p, p->scx.dsq_vtime + delta);": b"p->scx.dsq_vtime += delta;",
    b"scx_bpf_task_set_dsq_vtime(p, vtime_now);": b"p->scx.dsq_vtime = vtime_now;",
}
for before, after in replacements.items():
    if original.count(before) != 1:
        raise SystemExit("build_scx: unexpected dsq_vtime setter call sites")
    original = original.replace(before, after)
path.write_bytes(original)
PY
git -C "$C" diff HEAD -- tools/sched_ext/scx_simple.bpf.c > "$OUT/scx-simple-compat.patch"
# Build normally: passing -static through this Makefile also reaches the host tools and libbpf's
# shared-library link. Relink only the final loader statically after those tools have finished.
make -C "$C/tools/sched_ext" -j"${JOBS:-$(nproc)}" O="$OUT" \
	VMLINUX_BTF="$INPUT/vmlinux.btf" CC=gcc HOSTCC=gcc CLANG=clang scx_simple
read -r -a elf_libs <<< "$(pkg-config --libs --static libelf)"
gcc -static -o "$OUT/scx_simple" \
	"$OUT/build/obj/sched_ext/scx_simple.o" "$OUT/build/obj/libbpf/libbpf.a" \
	-Wl,--start-group "${elf_libs[@]}" -lz -lpthread -Wl,--end-group
readelf -h "$OUT/scx_simple" | grep -q 'Machine:.*AArch64' || die "loader is not ARM64"
if readelf -l "$OUT/scx_simple" | grep -q INTERP \
	|| readelf -d "$OUT/scx_simple" 2>/dev/null | grep -q NEEDED; then
	die "loader needs a dynamic linker or shared libraries"
fi
llvm-strip --strip-debug "$OUT/scx_simple"

if [ ! -f "$ROOT/scx/module/module.prop" ] || [ ! -f "$ROOT/scx/module/scxctl.sh" ]; then
	die "missing SCX startup module"
fi
cp -a "$ROOT/scx/module" "$OUT/module"
mkdir -p "$OUT/module/bin" "$OUT/module/licenses"
cp "$OUT/scx_simple" "$OUT/module/bin/scx_simple"
chmod 755 "$OUT/module/bin/scx_simple" "$OUT/module/"*.sh
cp "$C/LICENSES/preferred/GPL-2.0" "$C/LICENSES/preferred/LGPL-2.1" \
	"$C/LICENSES/preferred/BSD-2-Clause" "$OUT/module/licenses/"
cp "$INPUT/kernel.release" "$INPUT/common-revision.txt" "$INPUT/port-revision.txt" "$OUT/module/"
{
	printf 'scheduler=scx_simple\n'
	printf 'compatibility=direct-dsq-vtime-writes\n'
	printf 'source=%s/+/%s/tools/sched_ext/\n' "$source_url" "$source_rev"
	printf 'kernel_release=%s\n' "$release"
	printf 'input_format=%s\n' "$(cat "$INPUT/input-format.txt")"
	printf 'boot_image=%s\n' "$(cat "$INPUT/boot-image.txt")"
	printf 'boot_image_sha256=%s\n' "$(cat "$INPUT/boot-full.sha256")"
	printf 'common_revision=%s\n' "$source_rev"
	printf 'port_revision=%s\n' "$(cat "$INPUT/port-revision.txt")"
	printf 'kernel_port_revision=%s\n' "$(cat "$INPUT/port-revision.txt")"
	printf 'scx_packaging_revision=%s\n' "$packaging_revision"
	printf 'kernel_run_id=%s\n' "${SCX_KERNEL_RUN_ID:-local}"
	printf 'kernel_run_number=%s\n' "${SCX_KERNEL_RUN_NUMBER:-local}"
	printf 'btf_sha256=%s\n' "$(sha256sum "$INPUT/vmlinux.btf" | cut -d' ' -f1)"
	printf 'config_sha256=%s\n' "$(sha256sum "$INPUT/.config" | cut -d' ' -f1)"
	gcc --version | head -1
	clang --version | head -1
} > "$OUT/module/source.txt"

# Include the matching build sources and relinkable objects in a companion artifact. The toolchain
# and distribution-provided static libraries are identified by the package versions alongside it.
dpkg-query -W gcc libc6-dev libelf-dev zlib1g-dev libzstd-dev clang llvm > "$OUT/build-packages.txt"
tar -czf "$OUT/op13-scx-sources.tar.gz" -C "$C" \
	COPYING LICENSES tools/sched_ext tools/lib/bpf tools/include tools/build tools/scripts tools/arch tools/bpf/bpftool \
	include/linux include/uapi arch/arm64/include kernel/bpf scripts/bpf_doc.py \
	-C "$ROOT" scripts/build_scx.sh scripts/scx_kernel_inputs.sh scripts/fetch.sh scx/module \
	-C "$INPUT" vmlinux.btf .config kernel.release common-revision.txt port-revision.txt \
	input-format.txt boot-image.txt boot-full.sha256 SHA256SUMS \
	-C "$OUT" build/obj/sched_ext/scx_simple.o build/obj/libbpf/libbpf.a build-packages.txt module/source.txt scx-simple-compat.patch
(cd "$OUT/module" && zip -q -r "$OUT/op13-scx.zip" .)
(cd "$OUT" && sha256sum op13-scx.zip scx_simple op13-scx-sources.tar.gz > SHA256SUMS)
echo "build_scx: static ARM64 loader and opt-in module: $OUT/op13-scx.zip"
