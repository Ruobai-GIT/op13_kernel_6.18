#!/bin/bash
# Snapshot the full relink before the next image overwrites its vmlinux/config;
# seal those inputs only after the final boot-full image has its AVB footer.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
die() { echo "scx_kernel_inputs: $*" >&2; exit 1; }
usage() { die "usage: $0 snapshot <kernel-out> <common-src> <destination> | seal <inputs> <boot-full.img> | verify <inputs>"; }
check_snapshot() {
	local input=$1 file
	for file in vmlinux.btf .config kernel.release common-revision.txt port-revision.txt input-format.txt; do
		[ -s "$input/$file" ] || die "missing snapshot file: $file"
	done
	[ "$(cat "$input/input-format.txt")" = boot-full-v1 ] || die "unsupported input format"
	for file in common-revision.txt port-revision.txt; do
		[[ "$(cat "$input/$file")" =~ ^[0-9a-f]{40}$ ]] || die "invalid revision: $file"
	done
}
[ "$#" -ge 1 ] || usage
action=$1
shift
case "$action" in
snapshot)
	[ "$#" = 3 ] || usage
	kernel=$1 common=$2 input=$3
	[ ! -e "$input" ] || die "snapshot destination already exists: $input"
	for file in vmlinux .config include/config/kernel.release; do
		[ -s "$kernel/$file" ] || die "missing full relink output: $file"
	done
	mkdir -p "$input"
	"${OBJCOPY:-llvm-objcopy}" --dump-section ".BTF=$input/vmlinux.btf" "$kernel/vmlinux"
	cp "$kernel/.config" "$kernel/include/config/kernel.release" "$input/"
	git -C "$common" rev-parse HEAD > "$input/common-revision.txt"
	git -C "$ROOT" rev-parse HEAD > "$input/port-revision.txt"
	printf '%s\n' boot-full-v1 > "$input/input-format.txt"
	check_snapshot "$input"
	;;
seal)
	[ "$#" = 2 ] || usage
	input=$1 image=$2
	check_snapshot "$input"
	[ ! -e "$input/SHA256SUMS" ] || die "snapshot is already sealed"
	[ "$(basename "$image")" = boot-full.img ] && [ -s "$image" ] || die "expected the final boot-full.img"
	printf '%s\n' boot-full.img > "$input/boot-image.txt"
	sha256sum "$image" | cut -d' ' -f1 > "$input/boot-full.sha256"
	(cd "$input" && sha256sum vmlinux.btf .config kernel.release common-revision.txt \
		port-revision.txt input-format.txt boot-image.txt boot-full.sha256 > SHA256SUMS)
	;;
verify)
	[ "$#" = 1 ] || usage
	input=$1
	check_snapshot "$input"
	for file in boot-image.txt boot-full.sha256 SHA256SUMS; do
		[ -s "$input/$file" ] || die "unsealed snapshot: missing $file"
	done
	[ "$(cat "$input/boot-image.txt")" = boot-full.img ] || die "unexpected boot image"
	[[ "$(cat "$input/boot-full.sha256")" =~ ^[0-9a-f]{64}$ ]] || die "invalid boot image digest"
	# Require the complete, fixed manifest, not just whichever files a supplied manifest names.
	expected=$(cd "$input" && sha256sum vmlinux.btf .config kernel.release common-revision.txt \
		port-revision.txt input-format.txt boot-image.txt boot-full.sha256)
	[ "$(cat "$input/SHA256SUMS")" = "$expected" ] || die "snapshot checksum manifest differs"
	;;
*) usage ;;
esac
