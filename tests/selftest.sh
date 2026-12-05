#!/bin/sh
# tests/selftest.sh - no-root, no-network, no-QEMU self-tests of the scripts.
# Run from the repository root (make test).
set -eu
S=scripts
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
# shellcheck disable=SC2016  # the stub script is written literally
printf '#!/bin/sh\n[ "$1" = --version ] && echo "kexec-tools 2.0.32 (stub)"; exit 0\n' > "$T/kexec"; chmod +x "$T/kexec"
mkdir -p "$T/boot/loader/entries"; : > "$T/boot/vmlinuz-9.9.9"; : > "$T/boot/initrd.img-9.9.9"
printf 'version 9.9.9\nlinux /vmlinuz-9.9.9\ninitrd /initrd.img-9.9.9\n' > "$T/boot/loader/entries/t-9.9.9.conf"
expect() { want=$1; shift; set +e; "$@" >/dev/null 2>&1; got=$?; set -e
  [ "$got" = "$want" ] || { echo "FAIL: exit $got (want $want): $*"; exit 1; }; }
expect 0 sh $S/kexec-reboot.sh --help
expect 0 sh $S/kexec-reboot.sh --status
expect 2 sh $S/kexec-reboot.sh --bogus
expect 2 sh $S/kexec-reboot.sh --default --release 1
expect 2 sh $S/kexec-reboot.sh --file --classic
expect 2 sh $S/kexec-reboot.sh --yes
sh $S/kexec-reboot.sh --boot "$T/boot" --default --kexec "$T/kexec" -n --file 2>&1 |
  grep -q -- "-l -s $T/boot/vmlinuz-9.9.9 --initrd=$T/boot/initrd.img-9.9.9" || { echo "FAIL: BLS dry run"; exit 1; }
expect 0 sh $S/kdump-check.sh --help
expect 2 sh $S/kdump-check.sh --test          # never crashes: --yes missing
expect 2 sh $S/kdump-check.sh --yes
set +e; sh $S/kdump-check.sh --no-color >/dev/null 2>&1; rc=$?; set -e
[ "$rc" = 0 ] || [ "$rc" = 1 ] || { echo "FAIL: kdump-check exit $rc"; exit 1; }
expect 0 sh $S/kexec-qemu-test.sh --help
expect 2 sh $S/kexec-qemu-test.sh
expect 2 sh $S/kexec-qemu-test.sh -k x -M bogus
expect 2 sh $S/kexec-qemu-test.sh -k x -m abc
expect 0 sh $S/kexec-tools-build.sh --help
expect 2 sh $S/kexec-tools-build.sh --version foo
expect 2 sh $S/kexec-tools-build.sh --cross aarch64
echo "self-tests passed"
