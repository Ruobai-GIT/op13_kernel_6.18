#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
# Exercise full-relink snapshots with a tiny ELF, without a kernel build or Git.
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
HELPER=$ROOT/scripts/scx_kernel_inputs.sh
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
KERNEL=$TMP/kernel
INPUT=$TMP/inputs
IMAGE=$TMP/boot-full.img
mkdir -p "$KERNEL/include/config" "$TMP/common" "$TMP/bin"

# Distinct source revisions make the provenance checks independent of host Git.
cat > "$TMP/bin/git" <<'EOF'
#!/bin/sh
[ "$#" = 4 ] && [ "$1" = -C ] && [ "$3" = rev-parse ] && [ "$4" = HEAD ] || exit 1
if [ "$2" = "$TEST_SCX_COMMON" ]; then
    printf '%s\n' 1111111111111111111111111111111111111111
else
    printf '%s\n' 2222222222222222222222222222222222222222
fi
EOF
chmod +x "$TMP/bin/git"
export TEST_SCX_COMMON=$TMP/common
export PATH="$TMP/bin:$PATH" OBJCOPY=objcopy

fail() { printf 'scx_kernel_inputs_test: %s\n' "$*" >&2; exit 1; }
expect() {
	if ! bash "$HELPER" "$@" > "$TMP/result.log" 2>&1; then
		cat "$TMP/result.log" >&2
		fail "command failed: $*"
	fi
}
reject() {
	if bash "$HELPER" "$@" > "$TMP/result.log" 2>&1; then
		fail "command unexpectedly succeeded: $*"
	fi
}

printf 'int main(void) { return 0; }\n' | cc -x c - -o "$KERNEL/vmlinux"
printf 'full relink BTF\n' > "$TMP/full.btf"
objcopy --add-section ".BTF=$TMP/full.btf" "$KERNEL/vmlinux"
printf 'CONFIG_INITRAMFS_SOURCE="initramfs-full.cpio"\nCONFIG_CMDLINE="full"\n' > "$TMP/full.config"
cp "$TMP/full.config" "$KERNEL/.config"
printf '%s\n' 6.18.67-palaziks.ShiftPorts > "$KERNEL/include/config/kernel.release"
printf 'boot header and full kernel\n' > "$IMAGE"

expect snapshot "$KERNEL" "$TMP/common" "$INPUT"
reject verify "$INPUT"
reject snapshot "$KERNEL" "$TMP/common" "$INPUT"
cmp -s "$TMP/full.btf" "$INPUT/vmlinux.btf" || fail 'snapshot lost full BTF'
cmp -s "$TMP/full.config" "$INPUT/.config" || fail 'snapshot lost full configuration'
[ "$(cat "$INPUT/common-revision.txt")" = 1111111111111111111111111111111111111111 ] \
	|| fail 'incorrect ACK revision'
[ "$(cat "$INPUT/port-revision.txt")" = 2222222222222222222222222222222222222222 ] \
	|| fail 'incorrect port revision'

# Simulate the next relink and config restore. In-place writes also catch
# accidentally hard-linked snapshots of files copied by the helper.
printf 'ordinary boot BTF\n' > "$TMP/base.btf"
objcopy --update-section ".BTF=$TMP/base.btf" "$KERNEL/vmlinux"
printf 'CONFIG_INITRAMFS_SOURCE=""\nCONFIG_CMDLINE="restored"\n' > "$KERNEL/.config"
printf '%s\n' changed-release > "$KERNEL/include/config/kernel.release"
cmp -s "$TMP/full.btf" "$INPUT/vmlinux.btf" || fail 'second relink changed snapshot BTF'
cmp -s "$TMP/full.config" "$INPUT/.config" || fail 'config restore changed snapshot'
[ "$(cat "$INPUT/kernel.release")" = 6.18.67-palaziks.ShiftPorts ] \
	|| fail 'source overwrite changed snapshot release'

before_footer=$(sha256sum "$IMAGE" | cut -d' ' -f1)
printf 'simulated final AVB footer\n' >> "$IMAGE"
expect seal "$INPUT" "$IMAGE"
expect verify "$INPUT"
final_digest=$(sha256sum "$IMAGE" | cut -d' ' -f1)
[ "$(cat "$INPUT/boot-full.sha256")" = "$final_digest" ] \
	|| fail 'seal did not hash final image'
[ "$final_digest" != "$before_footer" ] || fail 'footer fixture did not change image'
reject seal "$INPUT" "$IMAGE"

# Old inputs had no final-full schema, so they cannot enter the new path.
cp -R "$INPUT" "$TMP/old-format"
rm "$TMP/old-format/input-format.txt" "$TMP/old-format/boot-image.txt" "$TMP/old-format/boot-full.sha256"
reject verify "$TMP/old-format"

cp -R "$INPUT" "$TMP/corrupt"
printf 'corrupted BTF\n' >> "$TMP/corrupt/vmlinux.btf"
reject verify "$TMP/corrupt"

# A self-consistent checksum cannot make an invalid image digest acceptable.
cp -R "$INPUT" "$TMP/invalid-digest"
printf '%064d\n' 0 | tr 0 g > "$TMP/invalid-digest/boot-full.sha256"
replacement=$(cd "$TMP/invalid-digest" && sha256sum boot-full.sha256)
sed -i "s/^.*  boot-full\.sha256$/$replacement/" "$TMP/invalid-digest/SHA256SUMS"
reject verify "$TMP/invalid-digest"

# A manifest containing only a valid subset must not authorize unchecked files.
cp -R "$INPUT" "$TMP/incomplete-manifest"
sed -i '/  \.config$/d' "$TMP/incomplete-manifest/SHA256SUMS"
reject verify "$TMP/incomplete-manifest"

printf '%s\n' 'scx_kernel_inputs_test: all checks passed'
