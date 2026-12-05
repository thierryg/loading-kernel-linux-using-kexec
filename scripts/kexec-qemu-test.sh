#!/bin/sh
# kexec-qemu-test.sh - automated kexec and kdump test in QEMU (KVM when
# available). Never runs kexec on the host: everything happens in a guest.
#
# A generated BusyBox initramfs holds a static kexec (and vmcore-dmesg when
# it sits next to kexec), the second kernel B and a stage-2 initramfs. One
# init script, driven by a stage marker on the kernel command line, plays
# both roles:
#   kexec  A boots, loads B (kexec -l, plus -s or -c), checks
#          /sys/kernel/kexec_loaded and runs "kexec -e"; B reports its
#          release, command line and the marker A gave it.
#   kdump  A boots with crashkernel=SIZE, loads B as the panic kernel
#          (kexec -p ... irqpoll nr_cpus=1 reset_devices), checks
#          /sys/kernel/kexec_crash_loaded, crashes with sysrq-c; the capture
#          kernel checks /proc/vmcore and runs vmcore-dmesg on it.
#   jump   KEXEC_JUMP (x86): A loads B with kexec -c --load-preserve-context,
#          B loads the jump-back helper and returns to A, which must resume.
#   all    every mode above (arm64: kexec and kdump), one QEMU run each.
# The console log is parsed and the timings (cold boot, kexec reboot,
# crash-to-capture) are measured on the host from serial-line timestamps.
#
# Usage:
#   kexec-qemu-test.sh --kernel A [options]
#
# Options:
#   -k, --kernel A          first kernel (bzImage, arm64 Image) [required]
#   -K, --second-kernel B   kernel loaded with kexec (default: same as A)
#   -M, --mode MODE         kexec (default), kdump, jump or all
#   -s, --file              load with kexec_file_load (kexec -s)
#   -c, --classic           load with kexec_load (kexec -c)
#                           (default: kexec-tools decides: it tries
#                           kexec_file_load first and falls back;
#                           jump mode always uses -c)
#   -x, --kexec BIN         statically linked kexec for the guest arch
#                           (default: kexec from PATH, if static);
#                           vmcore-dmesg is taken from the same directory
#   -b, --busybox PATH      statically linked busybox for the guest arch
#                           (default: busybox from PATH, if static)
#   -a, --arch ARCH         x86_64 (default) or arm64 (TCG on x86 hosts;
#                           needs an arm64 Image, busybox and kexec)
#   -C, --crashkernel SIZE  crashkernel= reservation for kdump (default 128M
#                           on x86_64, 256M on arm64)
#   -S, --save-vmcore FILE  kdump: copy /proc/vmcore out of the guest through
#                           a raw virtio disk and save it as FILE
#   -A, --append ARGS       extra command-line arguments for both kernels
#   -m, --memory MB         guest memory (default 1024)
#   -p, --cpus N            guest CPUs (default 2)
#   -t, --timeout SEC       give up after SEC seconds per mode (default 120)
#       --no-kvm            force TCG emulation
#   -l, --log FILE          keep the serial console log (with --mode all:
#                           FILE.kexec, FILE.kdump, FILE.jump)
#   -h, --help              show this help
#
# Exit codes: 0 every requested mode passed, 1 a mode failed (or setup
#             failure), 2 usage error.
#
# Examples:
#   kexec-qemu-test.sh -k build/arch/x86/boot/bzImage -x /opt/kt/sbin/kexec
#   kexec-qemu-test.sh -k bzImage -K other/bzImage --file -M kexec
#   kexec-qemu-test.sh -k bzImage -x kexec -M kdump -C 160M -S /tmp/vmcore
#   kexec-qemu-test.sh -a arm64 -k Image -x aarch64/kexec -b aarch64/busybox
#
# Build a static kexec with: kexec-tools-build.sh --static

set -eu

PROG=kexec-qemu-test.sh
TAG=KXT

usage() { sed -n '2,/^$/{s/^# \{0,1\}//;p}' "$0"; }
die() { printf '%s: %s\n' "$PROG" "$*" >&2; exit 1; }
die_usage() { printf '%s: %s\n' "$PROG" "$*" >&2; printf "Try '%s --help'.\n" "$PROG" >&2; exit 2; }
info() { printf '==> %s\n' "$*"; }
have() { command -v "$1" >/dev/null 2>&1; }
need_arg() { [ "$1" -ge 2 ] || die_usage "$2 needs an argument"; }

KERNEL="" KERNEL2="" MODE=kexec LOADER=auto KEXEC="" BUSYBOX="" ARCH=x86_64
CRASHKERNEL="" SAVE_VMCORE="" APPEND="" MEMORY=1024 CPUS=2 TIMEOUT=120 KVM=auto LOG=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    -k|--kernel)        need_arg "$#" "$1"; KERNEL=$2; shift ;;
    -K|--second-kernel) need_arg "$#" "$1"; KERNEL2=$2; shift ;;
    -M|--mode)          need_arg "$#" "$1"; MODE=$2; shift ;;
    -s|--file)          LOADER="file" ;;
    -c|--classic)       LOADER="classic" ;;
    -x|--kexec)         need_arg "$#" "$1"; KEXEC=$2; shift ;;
    -b|--busybox)       need_arg "$#" "$1"; BUSYBOX=$2; shift ;;
    -a|--arch)          need_arg "$#" "$1"; ARCH=$2; shift ;;
    -C|--crashkernel)   need_arg "$#" "$1"; CRASHKERNEL=$2; shift ;;
    -S|--save-vmcore)   need_arg "$#" "$1"; SAVE_VMCORE=$2; shift ;;
    -A|--append)        need_arg "$#" "$1"; APPEND=$2; shift ;;
    -m|--memory)        need_arg "$#" "$1"; MEMORY=$2; shift ;;
    -p|--cpus)          need_arg "$#" "$1"; CPUS=$2; shift ;;
    -t|--timeout)       need_arg "$#" "$1"; TIMEOUT=$2; shift ;;
    --no-kvm)           KVM=no ;;
    -l|--log)           need_arg "$#" "$1"; LOG=$2; shift ;;
    -h|--help)          usage; exit 0 ;;
    *)                  die_usage "unknown argument '$1'" ;;
  esac
  shift
done

# --- validate the arguments --------------------------------------------------------------
[ -n "$KERNEL" ] || die_usage "--kernel is required"
case "$MODE" in kexec|kdump|jump) MODES=$MODE ;; all) MODES="kexec kdump jump" ;;
  *) die_usage "--mode must be kexec, kdump, jump or all" ;; esac
for n in "$MEMORY" "$CPUS" "$TIMEOUT"; do
  case "$n" in ''|*[!0-9]*) die_usage "memory, cpus and timeout must be numbers" ;; esac
done
case "$CRASHKERNEL" in ''|[0-9]*[KMG]|*@*|*:*) ;; *) die_usage "--crashkernel: expected a size such as 128M" ;; esac
[ -z "$SAVE_VMCORE" ] || case " $MODES " in *" kdump "*) ;; *) die_usage "--save-vmcore needs --mode kdump or all" ;; esac
case "$ARCH" in
  x86_64)
    QEMU=qemu-system-x86_64; CONSOLE=ttyS0; MACHINE="-machine q35"
    ELF_MACHINE="x86-64"; KDUMP_ARGS="irqpoll nr_cpus=1 reset_devices"
    : "${CRASHKERNEL:=128M}" ;;
  arm64|aarch64)
    ARCH=arm64; QEMU=qemu-system-aarch64; CONSOLE=ttyAMA0; MACHINE="-machine virt,gic-version=3"
    ELF_MACHINE="aarch64"; KDUMP_ARGS="nr_cpus=1 reset_devices"
    : "${CRASHKERNEL:=256M}" ;;
  *) die_usage "unsupported --arch '$ARCH' (x86_64, arm64)" ;;
esac
if [ "$ARCH" = arm64 ]; then
  # KEXEC_JUMP exists on x86 only (ARCH_SUPPORTS_KEXEC_JUMP)
  [ "$MODE" != jump ] || die_usage "jump mode is x86 only (no KEXEC_JUMP on arm64)"
  [ "$MODE" != all ] || MODES="kexec kdump"
fi
[ -n "$KERNEL2" ] || KERNEL2=$KERNEL
[ -r "$KERNEL" ] || die "kernel A not readable: $KERNEL"
[ -r "$KERNEL2" ] || die "kernel B not readable: $KERNEL2"
have "$QEMU" || die "$QEMU not found (install qemu-system)"
have cpio || die "cpio is required to build the initramfs"
have gzip || die "gzip is required to build the initramfs"

# is_static FILE : true if FILE is a statically linked ELF for the guest arch
is_static() {
  have file || return 0
  desc=$(file -L "$1")
  case "$desc" in *"$ELF_MACHINE"*) ;; *) return 1 ;; esac
  case "$desc" in *"statically linked"*|*"static-pie linked"*) return 0 ;; esac
  return 1
}

[ -n "$BUSYBOX" ] || BUSYBOX=$(command -v busybox 2>/dev/null || true)
[ -n "$BUSYBOX" ] && [ -x "$BUSYBOX" ] || die "busybox not found: install busybox-static or pass --busybox"
is_static "$BUSYBOX" || die "$BUSYBOX is not a static $ARCH binary: pass a static busybox with --busybox"

if [ -z "$KEXEC" ]; then
  KEXEC=$(command -v kexec 2>/dev/null || true)
  [ -n "$KEXEC" ] || die "no kexec in PATH: build one with 'kexec-tools-build.sh --static' and pass --kexec"
fi
[ -x "$KEXEC" ] || die "kexec binary not executable: $KEXEC"
if ! is_static "$KEXEC"; then
  hint="kexec-tools-build.sh --static"
  [ "$ARCH" = x86_64 ] || hint="$hint --cross aarch64-linux-gnu-"
  die "$KEXEC is not a statically linked $ARCH binary (the guest has no libc): build one with '$hint' and pass --kexec"
fi
VMCORE_DMESG=$(dirname "$KEXEC")/vmcore-dmesg
if [ -x "$VMCORE_DMESG" ] && is_static "$VMCORE_DMESG"; then :; else VMCORE_DMESG=""; fi

if [ "$LOADER" = file ] && [ "$MODE" = jump ]; then
  die_usage "jump mode needs kexec_load: --load-preserve-context is not supported with --file"
fi

# KVM only for a native guest with an accessible /dev/kvm
host_arch=$(uname -m)
ACCEL="-accel tcg -cpu max"
if [ "$KVM" = auto ] && [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
  case "$ARCH:$host_arch" in
    x86_64:x86_64|arm64:aarch64) ACCEL="-accel kvm -cpu host" ;;
  esac
fi
ACCEL_NAME=$(echo "$ACCEL" | cut -d' ' -f2)

WORK=$(mktemp -d)
QPID="" RPID=""
# shellcheck disable=SC2329  # invoked through trap
cleanup() {
  [ -n "$QPID" ] && kill "$QPID" 2>/dev/null || true
  [ -n "$RPID" ] && kill "$RPID" 2>/dev/null || true
  rm -rf "$WORK"
}
trap cleanup EXIT INT TERM

# --- initramfs -----------------------------------------------------------------------------
# copy_bin SRC DST : strip a copy when possible (smaller crashkernel needs)
copy_bin() {
  if have strip && strip -o "$2" "$1" 2>/dev/null; then :; else cp "$1" "$2"; fi
  chmod 755 "$2"
}

root=$WORK/root
mkdir -p "$root/bin" "$root/dev" "$root/proc" "$root/sys" "$root/tmp" "$root/etc"
cp "$BUSYBOX" "$root/bin/busybox"
for applet in sh mount uname cat echo ls poweroff sleep dmesg grep head tail sync \
              stat dd od tr cut sed wc test; do
  ln -s busybox "$root/bin/$applet"
done
copy_bin "$KEXEC" "$root/bin/kexec"
[ -z "$VMCORE_DMESG" ] || copy_bin "$VMCORE_DMESG" "$root/bin/vmcore-dmesg"

case "$LOADER" in file) LOADFLAG=-s ;; classic) LOADFLAG=-c ;; *) LOADFLAG="" ;; esac
# jump: B runs below JUMP_MAX while A's pages there are swapped out of the way;
# the backup segments count as image memory, and sanity_check_segment_list()
# refuses (EINVAL) an image larger than half of RAM: use a quarter
JUMP_MAX=$(printf '0x%x' $(( MEMORY * 1024 * 1024 / 4 - 1 )))
# kexec-tools does not restrict B's memory map for --load-preserve-context:
# B would use (and destroy) A's memory above JUMP_MAX, so confine it
JUMP_MEMMAP=$(printf 'memmap=exactmap memmap=0x9e000@0x1000 memmap=0x%x@0x100000' \
  $(( MEMORY * 1024 * 1024 / 4 - 0x100000 )))

cat > "$root/etc/kx.conf" <<EOF
CONSOLE='$CONSOLE'
APPEND='$APPEND'
LOADFLAG='$LOADFLAG'
KDUMP_ARGS='$KDUMP_ARGS'
JUMP_MAX='$JUMP_MAX'
JUMP_MEMMAP='$JUMP_MEMMAP'
EOF

cat > "$root/init" <<'EOF'
#!/bin/sh
# kexec-qemu-test.sh guest init: one script, the stage comes from kxstage=
mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t devtmpfs devtmpfs /dev 2>/dev/null || true
. /etc/kx.conf
STAGE=1 MODE=kexec TOKEN=none MARK=none SAVE=0 JUMPENTRY=""
for w in $(cat /proc/cmdline); do
  case "$w" in
    kxstage=*) STAGE=${w#*=} ;;
    kxmode=*) MODE=${w#*=} ;;
    kxtoken=*) TOKEN=${w#*=} ;;
    kxmark=*) MARK=${w#*=} ;;
    kxsave=*) SAVE=${w#*=} ;;
    kexec_jump_back_entry=*) JUMPENTRY=${w#*=} ;;
  esac
done
say() { echo "KXT: $*"; }
up() { cut -d' ' -f1 /proc/uptime; }
finish() { sync; say "poweroff"; poweroff -f; sleep 5; }
# fail RESULT : show kexec's error and the last kernel messages, then stop
fail() {
  grep -v 'segment\[' /tmp/err 2>/dev/null | sed 's/^/KXT: kexec: /'
  dmesg | grep -i 'kexec\|crash\|lockdown\|signature' | grep -v 'stack depth\|kxmode\|kxstage' | tail -n 4 |
    sed 's/^/KXT: dmesg: /'
  say "RESULT $1"; finish
}
dmesg -n 1 2>/dev/null || true
echo
say "stage $STAGE userspace mode=$MODE uptime=$(up)"
say "release $(uname -r)"
say "cmdline $(cat /proc/cmdline)"

B_CMDLINE="console=$CONSOLE panic=-1 kxstage=2 kxmode=$MODE kxmark=$TOKEN kxsave=$SAVE $APPEND"

if [ "$STAGE" = 1 ]; then
  case "$MODE" in
  kexec)
    say "loading: kexec $LOADFLAG -l /k2 --initrd=/initrd.cpio.gz"
    t0=$(up)
    # shellcheck disable=SC2086
    if ! kexec $LOADFLAG -l /k2 --initrd=/initrd.cpio.gz --command-line="$B_CMDLINE" 2>/tmp/err; then
      fail load-failed
    fi
    say "loaded in $t0..$(up) kexec_loaded=$(cat /sys/kernel/kexec_loaded)"
    say "exec uptime=$(up)"
    kexec -e
    say "RESULT kexec-e-returned"; finish ;;
  kdump)
    say "crash_size=$(cat /sys/kernel/kexec_crash_size)"
    grep -i 'crash kernel' /proc/iomem | sed 's/^ */KXT: iomem /'
    # shellcheck disable=SC2086
    if ! kexec $LOADFLAG -p /k2 --initrd=/initrd.cpio.gz --append="$B_CMDLINE $KDUMP_ARGS" 2>/tmp/err; then
      fail load-failed
    fi
    say "kexec_crash_loaded=$(cat /sys/kernel/kexec_crash_loaded)"
    [ "$(cat /sys/kernel/kexec_crash_loaded)" = 1 ] || { say "RESULT not-loaded"; finish; }
    say "crash uptime=$(up)"
    echo 1 > /proc/sys/kernel/sysrq
    echo c > /proc/sysrq-trigger
    say "RESULT sysrq-returned"; finish ;;
  jump)
    say "loading: kexec -c -l --load-preserve-context --mem-max=$JUMP_MAX"
    if ! kexec -c -l /k2 --load-preserve-context --mem-max="$JUMP_MAX" \
         --initrd=/initrd.cpio.gz --command-line="$B_CMDLINE $JUMP_MEMMAP" 2>/tmp/err; then
      fail load-failed
    fi
    say "kexec_loaded=$(cat /sys/kernel/kexec_loaded)"
    say "exec uptime=$(up)"
    kexec -e 2>/tmp/err; rc=$?
    sed 's/^/KXT: kexec: /' /tmp/err
    say "resumed in first kernel rc=$rc uptime=$(up) release=$(uname -r)"
    say "RESULT jump-back-ok"; finish ;;
  esac
fi

# stage 2: the second kernel (kexec, jump) or the capture kernel (kdump)
say "mark $MARK"
case "$MODE" in
kexec)
  say "RESULT second-kernel-ok"; finish ;;
kdump)
  if [ -e /proc/vmcore ]; then
    say "vmcore size $(stat -c %s /proc/vmcore)"
  else
    say "RESULT no-vmcore"; finish
  fi
  if [ -x /bin/vmcore-dmesg ]; then
    vmcore-dmesg /proc/vmcore > /tmp/vmcore-dmesg.txt 2>&1 || say "vmcore-dmesg failed"
    say "vmcore-dmesg lines $(wc -l < /tmp/vmcore-dmesg.txt)"
    grep -E 'sysrq: Trigger a crash|Kernel panic' /tmp/vmcore-dmesg.txt | head -n 3 | sed 's/^/KXT: vmcore-dmesg: /'
  else
    say "vmcore-dmesg not in the initramfs"
  fi
  if [ "$SAVE" = 1 ] && [ -b /dev/vda ]; then
    say "saving vmcore to /dev/vda"
    dd if=/proc/vmcore of=/dev/vda bs=1M 2>/dev/null && sync && say "vmcore saved"
  fi
  say "RESULT capture-ok"; finish ;;
jump)
  say "jump back entry ${JUMPENTRY:-missing}"
  [ -n "$JUMPENTRY" ] || { say "RESULT no-jump-entry"; finish; }
  if ! kexec -c --load-jump-back-helper --entry="$JUMPENTRY" 2>/tmp/err; then
    fail helper-failed
  fi
  say "jumping back uptime=$(up)"
  kexec -e 2>/tmp/err
  sed 's/^/KXT: kexec: /' /tmp/err
  say "RESULT jump-back-returned"; finish ;;
esac
say "RESULT unknown-mode"; finish
EOF
chmod +x "$root/init"

# stage-2 initramfs: no second kernel inside, to keep the crashkernel need low
(cd "$root" && find . -print0 | cpio --null -o -H newc --quiet | gzip -9) > "$WORK/stage2.cpio.gz"
# stage-1 initramfs: the same plus /k2 and the stage-2 initramfs
cp "$KERNEL2" "$root/k2"
cp "$WORK/stage2.cpio.gz" "$root/initrd.cpio.gz"
(cd "$root" && find . -print0 | cpio --null -o -H newc --quiet | gzip -9) > "$WORK/stage1.cpio.gz"
rm -rf "$root"

# --- helpers for a run ------------------------------------------------------------------------
# now : host time in seconds with nanoseconds (GNU date), or whole seconds
now() { date +%s.%N 2>/dev/null | sed 's/\.N$/.0/'; }

# reader LOG MARKS : copy the serial stream to LOG (CR removed) and stamp the
# interesting lines into MARKS as "<host time> <line>"
CR=$(printf '\r')
reader() {
  : > "$1"; : > "$2"
  while IFS= read -r line; do
    line=${line%"$CR"}
    printf '%s\n' "$line" >> "$1"
    case "$line" in
      *"$TAG: "*|*"Linux version"*|*"Kernel panic"*|*"sysrq: Trigger"*|*"Starting new kernel"*)
        printf '%s %s\n' "$(now)" "$line" >> "$2" ;;
    esac
  done
}

# mark_time PATTERN [N] : host time of the Nth (default 1st) marked line
mark_time() {
  grep -F -- "$1" "$MARKS" | sed -n "${2:-1}p" | cut -d' ' -f1
}
# diff_s T0 T1 : T1 - T0 with 3 decimals
diff_s() { awk -v a="$1" -v b="$2" 'BEGIN { if (a == "" || b == "") print "n/a"; else printf "%.3f", b - a }'; }
# field NAME : value of NAME=... on a KXT line
field() { grep -a "$TAG: " "$1" | sed -n "s/.*$2=\([^ ]*\).*/\1/p" | head -n 1; }

# run_mode MODE : one QEMU run; prints the report, returns 0 on PASS
run_mode() {
  mode=$1
  token=$(od -An -N4 -tx4 /dev/urandom | tr -d ' ')
  cmdline="console=$CONSOLE panic=-1 kxstage=1 kxmode=$mode kxtoken=$token"
  extra=""
  if [ "$mode" = kdump ]; then
    cmdline="$cmdline crashkernel=$CRASHKERNEL"
    if [ -n "$SAVE_VMCORE" ]; then
      disk=$WORK/vmcore.img
      rm -f "$disk"
      dd if=/dev/null of="$disk" bs=1M seek=$((MEMORY + 64)) 2>/dev/null
      extra="-drive file=$disk,format=raw,if=virtio"
      cmdline="$cmdline kxsave=1"
    fi
  fi
  [ -z "$APPEND" ] || cmdline="$cmdline $APPEND"

  if [ -n "$LOG" ]; then
    if [ "$MODE" = all ]; then log=$LOG.$mode; else log=$LOG; fi
  else
    log=$WORK/console-$mode.log
  fi
  MARKS=$WORK/marks-$mode
  fifo=$WORK/serial-$mode.fifo
  mkfifo "$fifo"

  info "mode $mode: booting $KERNEL ($ARCH, $ACCEL_NAME, ${MEMORY}M, $CPUS cpus, loader ${LOADER})"
  reader "$log" "$MARKS" < "$fifo" &
  RPID=$!
  t_start=$(now)
  # shellcheck disable=SC2086
  "$QEMU" $MACHINE $ACCEL -m "$MEMORY" -smp "$CPUS" -no-reboot \
      -display none -monitor none -serial stdio $extra \
      -kernel "$KERNEL" -initrd "$WORK/stage1.cpio.gz" -append "$cmdline" \
      </dev/null >"$fifo" 2>"$WORK/qemu-$mode.err" &
  QPID=$!

  elapsed=0 result=timeout
  while [ "$elapsed" -lt "$TIMEOUT" ]; do
    if ! kill -0 "$QPID" 2>/dev/null; then result=exited; break; fi
    sleep 1
    elapsed=$((elapsed + 1))
  done
  [ "$result" = exited ] || kill "$QPID" 2>/dev/null || true
  wait "$QPID" 2>/dev/null || true
  QPID=""
  wait "$RPID" 2>/dev/null || true
  RPID=""
  rm -f "$fifo"

  grep -a "$TAG: " "$log" | sed 's/^/    /' || true
  [ ! -s "$WORK/qemu-$mode.err" ] || sed 's/^/    qemu: /' "$WORK/qemu-$mode.err"

  # timings, from host timestamps of the serial lines
  t_a=$(mark_time "$TAG: stage 1 userspace")
  t_b=$(mark_time "$TAG: stage 2 userspace")
  up_a=$(field "$log" uptime)
  up_b=$(grep -a "$TAG: stage 2 userspace" "$log" | sed -n 's/.*uptime=\([^ ]*\).*/\1/p' | head -n 1)
  printf '    timing: cold boot to userspace %ss (host), kernel A uptime %ss\n' \
    "$(diff_s "$t_start" "$t_a")" "${up_a:-n/a}"

  verdict=FAIL reason=""
  case "$mode" in
    kexec)
      t_x=$(mark_time "$TAG: exec")
      t_lv=$(mark_time "Linux version" 2)
      [ -z "$t_b" ] || printf '    timing: kexec -e to B userspace %ss (host), kernel B uptime %ss\n' \
        "$(diff_s "$t_x" "$t_b")" "${up_b:-n/a}"
      [ -z "$t_lv" ] || printf '    timing: kexec -e to B first message %ss (shutdown, purgatory, decompression)\n' \
        "$(diff_s "$t_x" "$t_lv")"
      if grep -aq "$TAG: RESULT second-kernel-ok" "$log" && grep -aq "$TAG: mark $token" "$log"; then
        verdict=PASS
      fi ;;
    kdump)
      # the kernel's own line; ours may be cut by the crash messages
      t_x=$(mark_time "sysrq: Trigger a crash")
      [ -n "$t_x" ] || t_x=$(mark_time "$TAG: crash")
      t_lv=$(mark_time "Linux version" 2)
      [ -z "$t_lv" ] || printf '    timing: sysrq-c to capture kernel first message %ss\n' "$(diff_s "$t_x" "$t_lv")"
      [ -z "$t_b" ] || printf '    timing: sysrq-c to capture userspace %ss (host), capture uptime %ss\n' \
        "$(diff_s "$t_x" "$t_b")" "${up_b:-n/a}"
      if grep -aq "$TAG: RESULT capture-ok" "$log" && grep -aq "$TAG: vmcore size" "$log"; then
        if [ -n "$VMCORE_DMESG" ] && ! grep -aq "$TAG: vmcore-dmesg: .*sysrq: Trigger a crash" "$log"; then
          reason="vmcore-dmesg did not show the sysrq crash"
        else
          verdict=PASS
        fi
      fi
      if [ "$verdict" = PASS ] && [ -n "$SAVE_VMCORE" ]; then
        size=$(sed -n "s/.*$TAG: vmcore size \([0-9]*\).*/\1/p" "$log" | head -n 1)
        if grep -aq "$TAG: vmcore saved" "$log" && [ -n "$size" ]; then
          head -c "$size" "$disk" > "$SAVE_VMCORE"
          printf '    vmcore saved: %s (%s bytes)\n' "$SAVE_VMCORE" "$size"
        else
          verdict=FAIL reason="could not save the vmcore (virtio-blk missing in the capture kernel?)"
        fi
      fi ;;
    jump)
      t_x=$(mark_time "$TAG: exec")
      t_r=$(mark_time "$TAG: resumed in first kernel")
      [ -z "$t_b" ] || printf '    timing: kexec -e to B userspace %ss (host)\n' "$(diff_s "$t_x" "$t_b")"
      [ -z "$t_r" ] || printf '    timing: B userspace to A resumed %ss (host)\n' "$(diff_s "$t_b" "$t_r")"
      if grep -aq "$TAG: RESULT jump-back-ok" "$log" && grep -aq "$TAG: mark $token" "$log"; then
        verdict=PASS
      fi ;;
  esac

  if [ "$verdict" = PASS ]; then
    printf '==> %s: PASS\n' "$mode"
    [ "$log" = "$WORK/console-$mode.log" ] || printf '    console log: %s\n' "$log"
    return 0
  fi
  if [ -z "$reason" ]; then
    res=$(sed -n "s/.*$TAG: RESULT \([^ ]*\).*/\1/p" "$log" | tail -n 1)
    case "$res" in
      load-failed)
        reason="kexec could not load the kernel"
        if grep -aqi 'not implemented\|ENOSYS\|not available' "$log"; then
          reason="$reason: syscall missing in kernel A (no CONFIG_KEXEC_FILE for --file, or no CONFIG_KEXEC for --classic)"
        elif grep -aqi 'not permitted\|EPERM\|lockdown' "$log"; then
          reason="$reason: refused (lockdown or signature policy)"
        elif grep -aqi 'crashkernel\|not reserved\|Cannot assign\|EADDRNOTAVAIL\|EINVAL\|too big\|No such' "$log"; then
          reason="$reason (crashkernel too small, or option not supported by kernel A?)"
        fi ;;
      helper-failed)
        reason="B could not load the jump-back helper"
        if grep -aq 'Cannot allocate memory' "$log"; then
          reason="$reason (ENOMEM: kexec-tools passes a zero-length segment, which recent kernels treat as covering all memory in kimage_is_destination_range())"
        fi ;;
      jump-back-returned) reason="B's kexec -e returned instead of jumping back to A" ;;
      "") if [ "$mode" = jump ] && grep -aq "$TAG: jumping back" "$log"; then
            reason="A never resumed after B jumped back ($result after ${elapsed}s)"
          elif grep -aq 'Kernel panic' "$log"; then reason="kernel panic ($result after ${elapsed}s)"
          else reason="$result after ${elapsed}s"; fi ;;
      *) reason="guest reported $res" ;;
    esac
  fi
  printf '==> %s: FAIL (%s); last console lines:\n' "$mode" "$reason" >&2
  tail -n 20 "$log" | sed 's/^/    /' >&2
  return 1
}

info "initramfs: $(wc -c < "$WORK/stage1.cpio.gz") bytes (stage 2: $(wc -c < "$WORK/stage2.cpio.gz")), kexec: $KEXEC${VMCORE_DMESG:+, vmcore-dmesg}"
rc=0 summary=""
for m in $MODES; do
  if run_mode "$m"; then summary="$summary $m=PASS"; else summary="$summary $m=FAIL"; rc=1; fi
done
if [ "$MODE" = all ]; then info "summary:$summary"; fi
exit "$rc"
