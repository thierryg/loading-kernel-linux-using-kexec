#!/bin/sh
# kexec-reboot.sh - choose, load and (optionally) execute a kernel with kexec,
# safely: a preflight checks permissions, kernel configuration, sysctls,
# lockdown, Secure Boot and signatures before anything is loaded.
#
# Usage:
#   kexec-reboot.sh [selection] [command line] [method] [action] [options]
#   kexec-reboot.sh --status
#
# Kernel selection (default: --default):
#   --kernel IMG      kernel image to load (bzImage, Image, vmlinuz, ...)
#   --release REL     /boot/vmlinuz-REL (also vmlinux-REL, Image-REL)
#   --default         the default boot entry: Boot Loader Specification
#                     entries (/boot/loader/entries, /efi/loader/entries;
#                     loader.conf "default", GRUB saved_entry, else the
#                     highest version), else "grubby --default-kernel",
#                     else the newest /boot/vmlinuz-* (sort -V; *.old and
#                     rescue images skipped)
#   --uki FILE        Unified Kernel Image: kernel, initrd and command line
#                     come from its .linux, .initrd and .cmdline sections
#                     (kexec-tools >= 2.0.29 UKI loader; forces --file)
#   --initrd FILE     initramfs (default: auto-detected next to the kernel:
#                     initrd.img-REL, initramfs-REL.img, initrd-REL,
#                     initramfs-REL, initramfs-<flavor>, ...)
#   --no-initrd       load no initramfs
#   --dtb FILE        device tree for the new kernel (arm64, arm, riscv, ppc;
#                     default: the running kernel's /sys/firmware/fdt);
#                     refused on x86
#
# Command line (default: --reuse-cmdline, or the UKI's .cmdline):
#   --reuse-cmdline   reuse /proc/cmdline (BOOT_IMAGE= and initrd= removed)
#   --cmdline STR     replace the command line with STR
#   --append STR      append STR (to the reused, replaced or UKI command line)
#
# Load method (default: auto):
#   --file            kexec_file_load(2), "kexec -s": the kernel parses and
#                     may verify the signature of the image
#   --classic         kexec_load(2), "kexec -c": kexec-tools parses the image
#   auto              -s when lockdown, KEXEC_SIG_FORCE, a UKI, Secure Boot or
#                     a kernel without CONFIG_KEXEC require it; -c when the
#                     kernel lacks CONFIG_KEXEC_FILE or the image is an ELF
#                     vmlinux on x86_64; otherwise -a (file first; classic
#                     only after ENOSYS/EINVAL/ENOEXEC/ENOTSUP, never after
#                     EPERM or a signature error)
#
# Actions (default: --load-only):
#   --load-only       preflight and load; reboot later with --exec
#   --exec            load (unless only --exec is given and an image is
#                     already loaded), then reboot into it: "systemctl kexec"
#                     when systemd is PID 1 (clean shutdown of all services;
#                     systemd 236+ can also load the default BLS entry by
#                     itself, and since 255 "systemctl reboot" kexecs when an
#                     image is loaded)
#   --force-direct    with --exec when PID 1 is not systemd: sync, then
#                     "kexec -e" immediately; services are NOT stopped
#   --unload          unload the loaded image ("kexec -u")
#   --status          show the kexec state (no root needed) and exit
#
# Options:
#   --kexec PATH      kexec binary (default: kexec in PATH, /sbin, /usr/sbin)
#   --boot DIR        boot directory searched by --release/--default
#                     (default: /boot)
#   -n, --dry-run     run the preflight and print the commands, run nothing
#   --yes             required by --exec (it reboots the machine)
#   -q, --quiet       print only WARN and FAIL preflight lines
#   -h, --help        show this help
#
# Environment: DISTRO=debian|fedora|suse|arch|gentoo|alpine|void|nixos
# overrides the distribution family used in FIX hints (default:
# /etc/os-release); NO_COLOR disables colors.
# Exit code: 0 success, 1 failure (preflight FAIL, load or exec error),
# 2 usage error. Load, unload and exec need root; --status, --dry-run and
# the preflight work as a normal user.
#
# Examples:
#   kexec-reboot.sh --status
#   kexec-reboot.sh --default -n
#   kexec-reboot.sh --release "$(uname -r)" --append "systemd.unit=rescue.target"
#   kexec-reboot.sh --kernel /boot/vmlinuz-7.3.7 --initrd /boot/initrd.img-7.3.7 --exec --yes
#   kexec-reboot.sh --uki /efi/EFI/Linux/linux-7.3.7.efi --exec --yes
#   kexec-reboot.sh --kernel /k2 --initrd /initrd.gz --file --exec --force-direct --yes

set -eu

PROG=kexec-reboot.sh

usage() { sed -n '2,/^$/{s/^# \{0,1\}//;p}' "$0"; }
die() { printf '%s: %s\n' "$PROG" "$*" >&2; exit 1; }
die_usage() { printf '%s: %s\n' "$PROG" "$*" >&2; printf "Try '%s --help'.\n" "$PROG" >&2; exit 2; }
info() { [ "$QUIET" = 1 ] || printf '==> %s\n' "$*"; }
warn() { printf '%s: warning: %s\n' "$PROG" "$*" >&2; }
have() { command -v "$1" >/dev/null 2>&1; }

SEL="" KERNEL="" RELEASE="" UKI="" INITRD="" NO_INITRD=0 DTB=""
CMDMODE="" CMDLINE_ARG="" APPEND="" METHOD=auto ACTION="" FORCE_DIRECT=0
KEXEC="" BOOT=/boot BOOT_SET=0 DRY_RUN=0 YES=0 QUIET=0

set_sel() { [ -z "$SEL" ] || [ "$SEL" = "$1" ] || die_usage "--kernel, --release, --default and --uki are mutually exclusive"; SEL=$1; }
set_action() { [ -z "$ACTION" ] || [ "$ACTION" = "$1" ] || die_usage "--load-only, --exec, --unload and --status are mutually exclusive"; ACTION=$1; }
set_cmdmode() { [ -z "$CMDMODE" ] || [ "$CMDMODE" = "$1" ] || die_usage "--reuse-cmdline and --cmdline are mutually exclusive"; CMDMODE=$1; }

while [ "$#" -gt 0 ]; do
  case "$1" in
    --kernel)        [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; set_sel kernel; KERNEL=$2; shift ;;
    --release)       [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; set_sel release; RELEASE=$2; shift ;;
    --default)       set_sel default ;;
    --uki)           [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; set_sel uki; UKI=$2; shift ;;
    --initrd)        [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; INITRD=$2; shift ;;
    --no-initrd)     NO_INITRD=1 ;;
    --dtb)           [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; DTB=$2; shift ;;
    --reuse-cmdline) set_cmdmode reuse ;;
    --cmdline|--command-line)
                     [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; set_cmdmode replace; CMDLINE_ARG=$2; shift ;;
    --append)        [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; APPEND=$2; shift ;;
    --file)          [ "$METHOD" = auto ] || [ "$METHOD" = file ] || die_usage "--file and --classic are mutually exclusive"; METHOD="file" ;;
    --classic)       [ "$METHOD" = auto ] || [ "$METHOD" = classic ] || die_usage "--file and --classic are mutually exclusive"; METHOD="classic" ;;
    --load-only)     set_action load ;;
    --exec)          set_action exec ;;
    --unload)        set_action unload ;;
    --status)        set_action status ;;
    --force-direct)  FORCE_DIRECT=1 ;;
    --kexec)         [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; KEXEC=$2; shift ;;
    --boot)          [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; BOOT=$2; BOOT_SET=1; shift ;;
    -n|--dry-run)    DRY_RUN=1 ;;
    --yes)           YES=1 ;;
    -q|--quiet)      QUIET=1 ;;
    -h|--help)       usage; exit 0 ;;
    --)              shift; [ "$#" -eq 0 ] || die_usage "unexpected argument '$1'"; break ;;
    *)               die_usage "unknown argument '$1'" ;;
  esac
  shift
done

EXPLICIT_SEL=$SEL
[ -n "$ACTION" ] || ACTION=load
if [ "$ACTION" = status ] || [ "$ACTION" = unload ]; then
  [ -z "$SEL$INITRD$DTB$CMDMODE$APPEND" ] && [ "$NO_INITRD" = 0 ] ||
    die_usage "--$ACTION takes no kernel, initrd, dtb or command line options"
fi
[ "$FORCE_DIRECT" = 0 ] || [ "$ACTION" = exec ] || die_usage "--force-direct only applies to --exec"
[ "$YES" = 0 ] || [ "$ACTION" = exec ] || die_usage "--yes only applies to --exec"
[ -z "$INITRD" ] || [ "$NO_INITRD" = 0 ] || die_usage "--initrd and --no-initrd are mutually exclusive"
case "$(uname -m)" in
  x86_64|i?86) [ -z "$DTB" ] || die_usage "--dtb is not supported on x86 (kexec-tools ignores it there with an 'unrecognized option' warning)" ;;
esac
[ "$SEL" != uki ] || [ "$METHOD" != classic ] ||
  die_usage "--uki needs kexec_file_load: the kexec-tools UKI loader only works with --file"
[ "$BOOT_SET" = 0 ] || [ -d "$BOOT" ] || die_usage "--boot: not a directory: $BOOT"
for f in ${KERNEL:+"$KERNEL"} ${UKI:+"$UKI"} ${INITRD:+"$INITRD"} ${DTB:+"$DTB"}; do
  [ -e "$f" ] || die_usage "no such file: $f"
done

TMP=$(mktemp -d "${TMPDIR:-/tmp}/kexec-reboot.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
trap 'exit 130' INT TERM
UID_NOW=$(id -u)
SUDO=""; [ "$UID_NOW" -eq 0 ] || SUDO="sudo "
ARCH=$(uname -m)
KREL=$(uname -r)

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  C_PASS=$(printf '\033[32m') C_WARN=$(printf '\033[33m') C_FAIL=$(printf '\033[31m')
  C_INFO=$(printf '\033[36m') C_BOLD=$(printf '\033[1m') C_OFF=$(printf '\033[0m')
else
  C_PASS="" C_WARN="" C_FAIL="" C_INFO="" C_BOLD="" C_OFF=""
fi

# --- distribution family (same logic as kernel-install.sh) ----------------------------------
detect_family() {
  [ -r /etc/os-release ] || { echo generic; return; }
  # shellcheck disable=SC1091
  ids=$(. /etc/os-release; echo "${ID:-} ${ID_LIKE:-}")
  for id in $ids; do
    case "$id" in
      debian|ubuntu|linuxmint|pop|raspbian)        echo debian; return ;;
      fedora|rhel|centos|rocky|almalinux|ol)       echo fedora; return ;;
      opensuse*|sles|sled|suse)                    echo suse; return ;;
      gentoo)                                      echo gentoo; return ;;
      arch|manjaro|endeavouros)                    echo arch; return ;;
      alpine)                                      echo alpine; return ;;
      void)                                        echo void; return ;;
      nixos)                                       echo nixos; return ;;
    esac
  done
  echo generic
}
FAMILY=${DISTRO:-$(detect_family)}
case "$FAMILY" in debian|fedora|suse|gentoo|arch|alpine|void|nixos|generic) ;; *) FAMILY=generic ;; esac

# install_hint TOOL: how to get TOOL on this family
install_hint() {
  case "$FAMILY:$1" in
    debian:kexec)    echo "${SUDO}apt install kexec-tools" ;;
    fedora:kexec)    echo "${SUDO}dnf install kexec-tools" ;;
    suse:kexec)      echo "${SUDO}zypper install kexec-tools" ;;
    arch:kexec)      echo "${SUDO}pacman -S kexec-tools" ;;
    gentoo:kexec)    echo "${SUDO}emerge --ask sys-apps/kexec-tools" ;;
    alpine:kexec)    echo "${SUDO}apk add kexec-tools" ;;
    void:kexec)      echo "${SUDO}xbps-install kexec-tools" ;;
    nixos:kexec)     echo "add pkgs.kexec-tools to environment.systemPackages in configuration.nix" ;;
    *:kexec)         echo "scripts/kexec-tools-build.sh --version latest --static   # or your package manager" ;;
    debian:sbverify) echo "${SUDO}apt install sbsigntool" ;;
    alpine:sbverify) echo "${SUDO}apk add sbsigntool" ;;
    gentoo:sbverify) echo "${SUDO}emerge --ask app-crypt/sbsigntools" ;;
    fedora:sbverify) echo "${SUDO}dnf install sbsigntools" ;;
    suse:sbverify)   echo "${SUDO}zypper install sbsigntools" ;;
    arch:sbverify)   echo "${SUDO}pacman -S sbsigntools" ;;
    *:sbverify)      echo "install sbsigntools (sbverify)" ;;
    *:mokutil)       case "$FAMILY" in
                       debian) echo "${SUDO}apt install mokutil" ;; fedora) echo "${SUDO}dnf install mokutil" ;;
                       suse) echo "${SUDO}zypper install mokutil" ;; arch) echo "${SUDO}pacman -S mokutil" ;;
                       gentoo) echo "${SUDO}emerge --ask sys-boot/mokutil" ;; *) echo "install mokutil" ;;
                     esac ;;
    *) echo "install $1" ;;
  esac
}

# --- reporting ------------------------------------------------------------------------------
NPASS=0 NWARN=0 NFAIL=0 NINFO=0 SHOWN=1
section() { [ "$QUIET" = 1 ] || printf '\n%s== %s ==%s\n' "$C_BOLD" "$1" "$C_OFF"; }
# report STATUS CHECK DETAIL
report() {
  case "$1" in
    PASS) NPASS=$((NPASS + 1)); c=$C_PASS ;;
    WARN) NWARN=$((NWARN + 1)); c=$C_WARN ;;
    FAIL) NFAIL=$((NFAIL + 1)); c=$C_FAIL ;;
    *)    NINFO=$((NINFO + 1)); c=$C_INFO ;;
  esac
  SHOWN=1
  if [ "$QUIET" = 1 ] && [ "$1" != WARN ] && [ "$1" != FAIL ]; then SHOWN=0; return 0; fi
  printf '%s%-4s%s  %-23s %s\n' "$c" "$1" "$C_OFF" "$2" "$3"
}
note() { [ "$SHOWN" = 0 ] || printf '      %s\n' "$1"; }
fix() { [ "$SHOWN" = 0 ] || printf '      FIX: %s\n' "$1"; }

# --- small helpers --------------------------------------------------------------------------
rd() { cat "$1" 2>/dev/null | head -n 1 || true; }
# sysk NAME: /sys/kernel/kexec/NAME (7.x) or the legacy /sys/kernel/kexec_NAME link
sysk() {
  if [ -r "/sys/kernel/kexec/$1" ]; then rd "/sys/kernel/kexec/$1"
  elif [ -r "/sys/kernel/kexec_$1" ]; then rd "/sys/kernel/kexec_$1"
  elif [ "$1" = crash_elfcorehdr_size ] && [ -r /sys/kernel/crash_elfcorehdr_size ]; then rd /sys/kernel/crash_elfcorehdr_size
  fi
}
human() { # human BYTES
  awk -v b="$1" 'BEGIN { split("B KiB MiB GiB TiB", u, " "); i = 1
    while (b >= 1024 && i < 5) { b /= 1024; i++ }
    printf (i == 1 ? "%d %s" : "%.1f %s"), b, u[i] }'
}
# q ARG: ARG quoted for the shell (only when needed)
q() {
  case "$1" in
    "" ) printf "''" ;;
    *[!A-Za-z0-9_./:=,+@%-]*) printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")" ;;
    *) printf '%s' "$1" ;;
  esac
}
CMD=""
cmd_add() { for a in "$@"; do CMD="$CMD${CMD:+ }$(q "$a")"; done; }
# run_cmd: print (dry run) or run the command accumulated in $CMD
run_cmd() {
  if [ "$DRY_RUN" = 1 ]; then printf '[dry-run] %s\n' "$CMD"; return 0; fi
  info "running: $CMD"
  eval "_run $CMD"
}
# shellcheck disable=SC2329  # called through eval in run_cmd
_run() { "$@"; }
if printf '1\n' | sort -V >/dev/null 2>&1; then vsort() { sort -V; }; else vsort() { sort; }; fi

# le BYTES...: little-endian unsigned integer from decimal bytes
le() { n=0 m=1; for b in "$@"; do n=$((n + b * m)); m=$((m * 256)); done; echo "$n"; }
# rbytes FILE OFFSET COUNT: COUNT bytes at OFFSET as a little-endian integer
rbytes() {
  # shellcheck disable=SC2046
  le $(od -An -tu1 -j "$2" -N "$3" "$1" 2>/dev/null)
}
# pe_sections FILE: "name offset size" for each section of a PE image (empty if not PE)
pe_sections() {
  [ "$(od -An -c -N2 "$1" 2>/dev/null | tr -d ' ')" = MZ ] || return 0
  lfanew=$(rbytes "$1" 60 4)
  [ "$(od -An -c -j "$lfanew" -N2 "$1" 2>/dev/null | tr -d ' ')" = PE ] || return 0
  nsec=$(rbytes "$1" $((lfanew + 6)) 2)
  optsz=$(rbytes "$1" $((lfanew + 20)) 2)
  off=$((lfanew + 24 + optsz)) i=0
  while [ "$i" -lt "$nsec" ] && [ "$i" -lt 96 ]; do
    name=$(dd if="$1" bs=1 skip="$off" count=8 2>/dev/null | tr -d '\000')
    vsize=$(rbytes "$1" $((off + 8)) 4)
    rawsz=$(rbytes "$1" $((off + 16)) 4)
    rawptr=$(rbytes "$1" $((off + 20)) 4)
    sz=$vsize; [ "$sz" -gt 0 ] && [ "$sz" -le "$rawsz" ] || sz=$rawsz
    printf '%s %s %s\n' "$name" "$rawptr" "$sz"
    off=$((off + 40)) i=$((i + 1))
  done
}
# pe_extract FILE SECTION OUT: copy a PE section to OUT (returns 1 if absent)
pe_extract() {
  set -- "$1" "$2" "$3" "$(pe_sections "$1" | awk -v s="$2" '$1 == s { print $2, $3; exit }')"
  [ -n "$4" ] || return 1
  # shellcheck disable=SC2086
  set -- "$1" "$2" "$3" $4
  tail -c +"$(($4 + 1))" "$1" | head -c "$5" > "$3"
}
# pe_signed FILE: yes / no (PE without a certificate table) / notpe
pe_signed() {
  [ "$(od -An -c -N2 "$1" 2>/dev/null | tr -d ' ')" = MZ ] || { echo notpe; return; }
  lfanew=$(rbytes "$1" 60 4)
  [ "$(od -An -c -j "$lfanew" -N2 "$1" 2>/dev/null | tr -d ' ')" = PE ] || { echo notpe; return; }
  opt=$((lfanew + 24))
  case "$(rbytes "$1" "$opt" 2)" in
    523) dd=$((opt + 112)) ;;   # 0x20b PE32+
    267) dd=$((opt + 96)) ;;    # 0x10b PE32
    *) echo notpe; return ;;
  esac
  if [ "$(rbytes "$1" $((dd + 36)) 4)" -gt 0 ]; then echo yes; else echo no; fi
}
# bz_version FILE: release string embedded in an x86 bzImage (empty if unknown)
bz_version() {
  [ "$(dd if="$1" bs=1 skip=514 count=4 2>/dev/null)" = HdrS ] || return 0
  o=$(rbytes "$1" 526 2)
  [ "$o" -gt 0 ] || return 0
  dd if="$1" bs=1 skip=$((o + 512)) count=200 2>/dev/null | tr '\000' '\n' | head -n 1 | awk '{ print $1 }'
}
# img_release FILE: release of a kernel image or UKI, if it can be read
img_release() {
  [ -r "$1" ] || return 0
  r=$(bz_version "$1")
  if [ -z "$r" ] && pe_extract "$1" .uname "$TMP/uname" 2>/dev/null; then r=$(tr -d '\000\n' < "$TMP/uname"); fi
  printf '%s' "$r"
}

# --- kernel configuration of the running kernel ---------------------------------------------
KCONFIG="" KCONFIG_SRC=""
load_kconfig() {
  for c in "/boot/config-$KREL" "/lib/modules/$KREL/config" "/usr/lib/modules/$KREL/config" "/lib/modules/$KREL/build/.config"; do
    if [ -r "$c" ]; then cp "$c" "$TMP/kconfig" && KCONFIG=$TMP/kconfig KCONFIG_SRC=$c && return 0; fi
  done
  if [ -r /proc/config.gz ]; then
    if gzip -dc /proc/config.gz > "$TMP/kconfig" 2>/dev/null; then KCONFIG=$TMP/kconfig KCONFIG_SRC=/proc/config.gz; return 0; fi
  fi
  return 0
}
# kcfg SYM: y, m, n, or "?" when the configuration is unknown
kcfg() {
  [ -n "$KCONFIG" ] || { echo "?"; return; }
  v=$(sed -n "s/^CONFIG_$1=\(.*\)/\1/p" "$KCONFIG" | head -n 1)
  echo "${v:-n}"
}

# --- runtime state --------------------------------------------------------------------------
LOCKDOWN="" SB=""
read_state() {
  LOCKDOWN=""
  if [ -r /sys/kernel/security/lockdown ]; then
    LOCKDOWN=$(sed -n 's/.*\[\([a-z]*\)\].*/\1/p' /sys/kernel/security/lockdown 2>/dev/null || true)
  fi
  SB=""
  f=/sys/firmware/efi/efivars/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c
  if [ -r "$f" ]; then SB=$(od -An -tu1 -j4 -N1 "$f" 2>/dev/null | tr -d ' ' || true); fi
  if [ -z "$SB" ] && have mokutil; then
    case "$(mokutil --sb-state 2>/dev/null || true)" in
      *"SecureBoot enabled"*) SB=1 ;; *"SecureBoot disabled"*) SB=0 ;;
    esac
  fi
  [ -d /sys/firmware/efi ] || SB=${SB:-nouefi}
}
pid1() { if [ -d /run/systemd/system ]; then echo systemd; else rd /proc/1/comm; fi; }

find_kexec() {
  if [ -n "$KEXEC" ]; then
    [ -x "$KEXEC" ] || die_usage "--kexec: not executable: $KEXEC"
    return 0
  fi
  KEXEC=$(command -v kexec 2>/dev/null || true)
  [ -n "$KEXEC" ] || for c in /sbin/kexec /usr/sbin/kexec /usr/local/sbin/kexec; do
    [ -x "$c" ] && { KEXEC=$c; break; }
  done
  return 0
}

# --- kernel selection -----------------------------------------------------------------------
SRC_DESC="" BLS_OPTIONS="" INITRDS=""
skip_image() {
  case "$1" in
    *.old|*.bak|*~|*rescue*|*.sig|*.hmac|*.efi.signed|*.dpkg-*|*.rpmnew|*.rpmsave) return 0 ;;
  esac
  return 1
}
# rel_of IMG: release suffix of a kernel file name (vmlinuz-REL, Image-REL, ...)
rel_of() {
  b=$(basename "$1")
  case "$b" in
    vmlinuz-*|vmlinux-*|Image-*|bzImage-*|kernel-*) printf '%s' "${b#*-}" ;;
  esac
}
# find_initrd DIR REL: first initramfs that matches the distribution naming
find_initrd() {
  for c in "$1/initrd.img-$2" "$1/initramfs-$2.img" "$1/initrd-$2" "$1/initramfs-$2" \
           "$1/initrd-$2.img" "$1/initramfs-genkernel-$ARCH-$2" "$1/initrd-$2.gz" "$1/initramfs-$2.cpio.gz"; do
    [ -e "$c" ] && { printf '%s' "$c"; return 0; }
  done
  return 0
}
# BLS: one line per entry, fields separated by $US (ASCII unit separator, so
# that empty fields survive "read"): id version linux initrd... options devicetree uki base
US=$(printf '\037')
bls_list() {
  for d in "$BOOT/loader/entries" /efi/loader/entries /boot/efi/loader/entries; do
    [ -d "$d" ] || continue
    base=$(dirname "$(dirname "$d")")
    for f in "$d"/*.conf; do
      [ -r "$f" ] || continue
      id=$(basename "$f" .conf)
      awk -v id="$id" -v base="$base" '
        { sub(/\r$/, "") }
        /^[ \t]*#/ { next }
        { k = $1; $1 = ""; sub(/^[ \t]+/, ""); v = $0 }
        k == "version" { ver = v } k == "linux" { lin = v } k == "options" { opt = (opt == "" ? v : opt " " v) }
        k == "initrd" { ird = (ird == "" ? v : ird " " v) } k == "devicetree" { dtb = v } k == "uki" { uki = v }
        END { printf "%s%s%s%s%s%s%s%s%s%s%s%s%s%s%s\n", id, us, ver, us, lin, us, ird, us, opt, us, dtb, us, uki, us, base }' us="$US" "$f"
    done
  done
}
bls_path() { # bls_path BASE PATH
  if [ -e "$1$2" ]; then printf '%s' "$1$2"
  elif [ -e "$BOOT$2" ]; then printf '%s' "$BOOT$2"
  else printf '%s' "$1$2"; fi
}
select_default() {
  bls_list > "$TMP/bls" 2>/dev/null || true
  if [ -s "$TMP/bls" ]; then
    pick="" why=""
    # 1. systemd-boot loader.conf "default" (exact id or glob; @saved and friends ignored)
    for lc in "$BOOT/loader/loader.conf" /efi/loader/loader.conf /boot/efi/loader/loader.conf; do
      [ -r "$lc" ] || continue
      def=$(sed -n 's/^[ \t]*default[ \t]\{1,\}\([^ \t]*\).*/\1/p' "$lc" | tail -n 1)
      def=${def%.conf}
      case "$def" in ""|@*) continue ;; esac
      while IFS=$US read -r id _; do
        # shellcheck disable=SC2254
        case "$id" in $def) pick=$id; why="loader.conf default '$def' ($lc)"; break ;; esac
      done < "$TMP/bls"
      [ -z "$pick" ] || break
    done
    # 2. GRUB saved_entry (Fedora/RHEL BLS with GRUB)
    if [ -z "$pick" ]; then
      for ge in "$BOOT/grub2/grubenv" "$BOOT/grub/grubenv"; do
        [ -r "$ge" ] || continue
        se=$(sed -n 's/^saved_entry=//p' "$ge" | head -n 1)
        [ -n "$se" ] && awk -F"$US" -v s="$se" '$1 == s { f = 1 } END { exit !f }' "$TMP/bls" &&
          { pick=$se; why="GRUB saved_entry ($ge)"; break; }
      done
    fi
    # 3. grubby --default-kernel matched against the entries
    if [ -z "$pick" ] && have grubby; then
      gk=$(grubby --default-kernel 2>/dev/null || true)
      if [ -n "$gk" ]; then
        pick=$(awk -F"$US" -v k="$gk" '{ n = split(k, a, "/") } $3 == "/" a[n] || $8 $3 == k || $3 == k { print $1; exit }' "$TMP/bls")
        [ -z "$pick" ] || why="grubby --default-kernel"
      fi
    fi
    # 4. highest version
    if [ -z "$pick" ]; then
      pick=$(awk -F"$US" '{ print ($2 == "" ? $1 : $2) "\t" $1 }' "$TMP/bls" | vsort | tail -n 1 | cut -f2)
      why="highest BLS version"
    fi
    line=$(awk -F"$US" -v p="$pick" '$1 == p { print; exit }' "$TMP/bls")
    IFS=$US read -r b_id b_ver b_linux b_initrd b_opt b_dtb b_uki b_base <<EOF
$line
EOF
    SRC_DESC="BLS entry $b_id ($why)"
    BLS_OPTIONS=$b_opt
    if [ -n "$b_uki" ] && [ -z "$b_linux" ]; then
      SEL=uki UKI=$(bls_path "$b_base" "$b_uki"); return 0
    fi
    [ -n "$b_linux" ] || die "BLS entry $b_id has no 'linux' line"
    KERNEL=$(bls_path "$b_base" "$b_linux")
    RELEASE=$b_ver
    if [ -z "$INITRD" ] && [ "$NO_INITRD" = 0 ] && [ -n "$b_initrd" ]; then
      for i in $b_initrd; do INITRDS="$INITRDS${INITRDS:+ }$(bls_path "$b_base" "$i")"; done
    fi
    [ -n "$DTB" ] || [ -z "$b_dtb" ] || DTB=$(bls_path "$b_base" "$b_dtb")
    return 0
  fi
  if have grubby; then
    gk=$(grubby --default-kernel 2>/dev/null || true)
    if [ -n "$gk" ] && [ -e "$gk" ]; then
      KERNEL=$gk SRC_DESC="grubby --default-kernel"
      gi=$(grubby --info="$gk" 2>/dev/null | sed -n 's/^initrd="\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' | head -n 1 || true)
      [ -n "$INITRD" ] || [ "$NO_INITRD" = 1 ] || [ -z "$gi" ] || [ ! -e "$gi" ] || INITRDS=$gi
      return 0
    fi
  fi
  newest=""
  for pat in vmlinuz vmlinux Image; do
    for f in "$BOOT/$pat"-*; do
      [ -e "$f" ] || continue
      skip_image "$f" && continue
      printf '%s\t%s\n' "$(rel_of "$f")" "$f"
    done > "$TMP/imgs"
    if [ -s "$TMP/imgs" ]; then newest=$(vsort < "$TMP/imgs" | tail -n 1 | cut -f2); break; fi
  done
  [ -n "$newest" ] || die "no kernel found: no BLS entry, no grubby, no $BOOT/vmlinuz-*; use --kernel or --release"
  KERNEL=$newest SRC_DESC="newest $BOOT/$(basename "$newest" | sed 's/-.*//')-* (sort -V)"
}
select_release() {
  KERNEL=""
  for c in "$BOOT/vmlinuz-$RELEASE" "$BOOT/vmlinux-$RELEASE" "$BOOT/Image-$RELEASE" "$BOOT/kernel-$RELEASE"; do
    [ -e "$c" ] && { KERNEL=$c; break; }
  done
  if [ -z "$KERNEL" ]; then
    # Arch/Alpine style names (vmlinuz-linux, vmlinuz-lts): match the embedded release
    for f in "$BOOT"/vmlinuz-* "$BOOT"/Image-*; do
      [ -r "$f" ] || continue
      skip_image "$f" && continue
      [ "$(img_release "$f")" = "$RELEASE" ] && { KERNEL=$f; break; }
    done
  fi
  [ -n "$KERNEL" ] || die "no kernel image for release $RELEASE in $BOOT (vmlinuz-$RELEASE, vmlinux-$RELEASE, Image-$RELEASE)"
  SRC_DESC="--release $RELEASE"
}

resolve_selection() {
  case "$SEL" in
    ""|default) SEL=default; select_default ;;
    release) select_release ;;
    kernel) SRC_DESC="--kernel" ;;
    uki) SRC_DESC="--uki" ;;
  esac
  # initrd auto-detection
  if [ "$SEL" != uki ] && [ -z "$INITRD" ] && [ -z "$INITRDS" ] && [ "$NO_INITRD" = 0 ]; then
    r=$(rel_of "$KERNEL")
    [ -z "$r" ] || INITRDS=$(find_initrd "$(dirname "$KERNEL")" "$r")
    if [ -z "$INITRDS" ] && [ -n "$RELEASE" ] && [ "$RELEASE" != "$r" ]; then
      INITRDS=$(find_initrd "$(dirname "$KERNEL")" "$RELEASE")
    fi
  fi
  [ -z "$INITRD" ] || INITRDS=$INITRD
}

# --- command line ---------------------------------------------------------------------------
UKI_CMDLINE="" UKI_HAS_INITRD=0 CMDLINE="" CMDLINE_SRC=""
strip_cmdline() { # remove BOOT_IMAGE= and initrd= (paths of the old boot)
  awk '{ s = ""; for (i = 1; i <= NF; i++) if ($i !~ /^(BOOT_IMAGE|initrd)=/) s = (s == "" ? $i : s " " $i); print s }'
}
build_cmdline() {
  mode=$CMDMODE
  [ -n "$mode" ] || { if [ "$SEL" = uki ] && [ -n "$UKI_CMDLINE" ]; then mode=uki; else mode=reuse; fi; }
  case "$mode" in
    replace) CMDLINE=$CMDLINE_ARG CMDLINE_SRC="--cmdline" ;;
    uki)     CMDLINE=$UKI_CMDLINE CMDLINE_SRC="UKI .cmdline section" ;;
    reuse)   CMDLINE=$(strip_cmdline < /proc/cmdline) CMDLINE_SRC="/proc/cmdline (reused)" ;;
  esac
  if [ -n "$APPEND" ]; then CMDLINE="$CMDLINE${CMDLINE:+ }$APPEND"; CMDLINE_SRC="$CMDLINE_SRC + --append"; fi
}

# --- preflight ------------------------------------------------------------------------------
EFFECTIVE="" METHOD_WHY="" IMG_SIGNED=""
preflight() {
  section "preflight ($ARCH, kernel $KREL, $FAMILY family)"
  # kexec binary
  if [ -n "$KEXEC" ]; then
    v=$("$KEXEC" --version 2>/dev/null | head -n 1 || true)
    report PASS kexec "$KEXEC (${v:-version unknown})"
    if [ "$SEL" = uki ]; then
      case "$v" in
        *2.0.2[0-8]*|*2.0.1[0-9]*|*2.0.[0-9]) report FAIL kexec-uki "$v has no UKI loader (added in kexec-tools 2.0.29)"
                                               fix "scripts/kexec-tools-build.sh --version latest --static" ;;
      esac
    fi
  else
    report FAIL kexec "kexec (kexec-tools) not found"
    fix "$(install_hint kexec)"
  fi
  # privileges
  if [ "$UID_NOW" -eq 0 ]; then
    report PASS root "running as root (CAP_SYS_BOOT)"
  elif [ "$DRY_RUN" = 1 ]; then
    report INFO root "not root: fine for a dry run; loading needs root (CAP_SYS_BOOT)"
  else
    report FAIL root "loading and executing a kernel need root (CAP_SYS_BOOT)"
    fix "sudo $0 ...   # re-run the same command as root"
  fi
  # kernel configuration
  load_kconfig
  ck=$(kcfg KEXEC) cf=$(kcfg KEXEC_FILE) cs=$(kcfg KEXEC_SIG) csf=$(kcfg KEXEC_SIG_FORCE)
  if [ -z "$KCONFIG" ]; then
    report WARN kconfig "configuration of $KREL not found (/boot/config-$KREL, /proc/config.gz)"
    fix "${SUDO}modprobe configs   # provides /proc/config.gz when CONFIG_IKCONFIG=m"
  else
    report INFO kconfig "$KCONFIG_SRC"
    if [ "$ck" = y ]; then report PASS CONFIG_KEXEC "y: kexec_load(2) available (--classic)"
    elif [ "$cf" = y ]; then report INFO CONFIG_KEXEC "not set: only kexec_file_load(2) (--file)"
    else report FAIL CONFIG_KEXEC "not set"; fi
    if [ "$cf" = y ]; then report PASS CONFIG_KEXEC_FILE "y: kexec_file_load(2) available (--file)"
    elif [ "$ck" = y ]; then report WARN CONFIG_KEXEC_FILE "not set: no signature verification, no kexec under lockdown"
    else report FAIL CONFIG_KEXEC_FILE "not set: this kernel cannot kexec at all"
         fix "rebuild with configs/fragments/kexec.config (CONFIG_KEXEC=y, CONFIG_KEXEC_FILE=y), see Chapter 3"; fi
    report INFO KEXEC_SIG "KEXEC_SIG=$cs KEXEC_SIG_FORCE=$csf"
    [ "$csf" != y ] || note "KEXEC_SIG_FORCE: kexec_file_load accepts only images signed by a trusted key"
    [ "$csf" != y ] || [ "$ck" != y ] || note "kexec_load(2) does not check signatures: KEXEC_SIG_FORCE alone does not close it, lockdown does"
  fi
  # sysctls
  d=$(rd /proc/sys/kernel/kexec_load_disabled)
  case "$d" in
    1) report FAIL kexec_load_disabled "1: kexec_load and kexec_file_load are disabled until the next reboot (one-way switch)"
       fix "nothing to do at run time; remove kernel.kexec_load_disabled=1 from /etc/sysctl.d/*.conf and reboot (firmware reboot)" ;;
    0) report PASS kexec_load_disabled "0" ;;
    *) report INFO kexec_load_disabled "not readable (kernel without kexec support?)" ;;
  esac
  l=$(rd /proc/sys/kernel/kexec_load_limit_reboot)
  case "$l" in
    "") ;;
    -1) report PASS kexec_load_limit_reboot "-1 (unlimited)" ;;
    0)  report FAIL kexec_load_limit_reboot "0: no kexec load left until the next reboot"
        fix "the limit can only be lowered at run time; remove it from /etc/sysctl.d/*.conf and reboot" ;;
    *)  report WARN kexec_load_limit_reboot "$l load(s) left (each load attempt, successful or not, uses one)" ;;
  esac
  l=$(rd /proc/sys/kernel/kexec_load_limit_panic)
  [ -z "$l" ] || report INFO kexec_load_limit_panic "$l (crash kernel loads; -1 = unlimited)"
  # lockdown and Secure Boot
  read_state
  case "$LOCKDOWN" in
    none) report PASS lockdown "none" ;;
    integrity|confidentiality)
      report INFO lockdown "$LOCKDOWN: kexec_load(2) refused, kexec_file_load(2) needs a signed image" ;;
    *) report INFO lockdown "unknown (/sys/kernel/security/lockdown not readable or no lockdown LSM)" ;;
  esac
  case "$SB" in
    1) report INFO secure-boot "enabled: distribution kernels usually enable lockdown, kexec needs signed images" ;;
    0) report INFO secure-boot "disabled" ;;
    nouefi) report INFO secure-boot "not a UEFI boot" ;;
    *) report INFO secure-boot "unknown (SecureBoot efivar not readable, no mokutil)"; fix "$(install_hint mokutil)" ;;
  esac
  # load method
  if [ "$SEL" = uki ]; then EFFECTIVE=file METHOD_WHY="UKI loader needs kexec_file_load"
  elif [ "$METHOD" != auto ]; then EFFECTIVE=$METHOD METHOD_WHY="--$METHOD"
  elif [ "$LOCKDOWN" = integrity ] || [ "$LOCKDOWN" = confidentiality ]; then EFFECTIVE=file METHOD_WHY="lockdown=$LOCKDOWN"
  elif [ "$csf" = y ]; then EFFECTIVE=file METHOD_WHY="KEXEC_SIG_FORCE=y"
  elif [ "$ck" = n ] && [ "$cf" = y ]; then EFFECTIVE=file METHOD_WHY="no CONFIG_KEXEC"
  elif [ "$cf" = n ] && [ "$ck" = y ]; then EFFECTIVE=classic METHOD_WHY="no CONFIG_KEXEC_FILE"
  elif [ "$SB" = 1 ] && [ "$cf" != n ]; then EFFECTIVE=file METHOD_WHY="Secure Boot enabled"
  else EFFECTIVE=auto METHOD_WHY="kexec_file_load first, kexec_load as a fallback"; fi
  case "$EFFECTIVE" in file) mflag=-s ;; classic) mflag=-c ;; *) mflag=-a ;; esac
  [ "$REUSE_LOADED" = 1 ] || report INFO method "kexec $mflag ($METHOD_WHY)"
  if [ "$EFFECTIVE" = classic ]; then
    if [ "$LOCKDOWN" = integrity ] || [ "$LOCKDOWN" = confidentiality ]; then
      report FAIL method "--classic under lockdown: kexec_load(2) returns EPERM"
      fix "use --file with a signed image (or the auto method)"
    elif [ "$ck" = n ]; then
      report FAIL method "--classic but the running kernel has no CONFIG_KEXEC"
      fix "use --file"
    fi
  fi
  if [ "$EFFECTIVE" = file ] && [ "$cf" = n ]; then
    report FAIL method "kexec_file_load needed but the running kernel has no CONFIG_KEXEC_FILE"
    fix "rebuild the running kernel with CONFIG_KEXEC_FILE=y (configs/fragments/kexec-secure.config)"
  fi
  [ "$REUSE_LOADED" = 1 ] || check_files
}

check_files() {
  section "image"
  report INFO source "$SRC_DESC"
  img=${UKI:-$KERNEL}
  if [ ! -e "$img" ]; then report FAIL image "$img: no such file"; return 0; fi
  if [ ! -r "$img" ]; then
    report INFO image "$img (not readable as $(id -un): type and signature not checked)"
  else
    rel=$(img_release "$img")
    report PASS image "$img${rel:+ (release $rel)}"
  fi
  if [ "$SEL" != uki ] && [ -r "$img" ] && [ "$(od -An -c -N4 "$img" 2>/dev/null | tr -d ' ')" = '177ELF' ]; then
    case "$ARCH:$EFFECTIVE" in
      x86_64:auto) EFFECTIVE=classic METHOD_WHY="ELF vmlinux: x86_64 kexec_file_load accepts only bzImage"
                   report INFO image-format "ELF vmlinux: using kexec -c (with -s or -a kexec-tools fails: 'Invalid memory segment')" ;;
      x86_64:file) report FAIL image-format "ELF vmlinux cannot be loaded with kexec_file_load on x86_64 ($METHOD_WHY)"
                   fix "load the bzImage (arch/x86/boot/bzImage, /boot/vmlinuz-*) instead of vmlinux" ;;
      *) report INFO image-format "ELF image" ;;
    esac
  fi
  if [ "$SEL" = uki ] && [ -r "$UKI" ]; then
    secs=$(pe_sections "$UKI" | awk '{ printf "%s%s", (NR > 1 ? " " : ""), $1 }')
    report INFO uki-sections "${secs:-not a PE file}"
    case " $secs " in *" .linux "*) ;; *) report FAIL uki "no .linux section: not a UKI" ;; esac
    case " $secs " in *" .initrd "*) UKI_HAS_INITRD=1 ;; esac
    if pe_extract "$UKI" .cmdline "$TMP/cmdline" 2>/dev/null; then
      UKI_CMDLINE=$(tr -d '\000' < "$TMP/cmdline" | tr '\n' ' ' | sed 's/ *$//')
    fi
    case " $secs " in *" .ucode "*) report WARN uki-ucode ".ucode section present: kexec-tools ignores it (microcode stays as loaded)" ;; esac
    case " $secs " in *" .profile "*) report INFO uki-profile "multi-profile UKI: kexec-tools uses the base sections only" ;; esac
    case " $secs " in *" .dtb "*) [ -n "$DTB" ] || report INFO uki-dtb ".dtb section ignored by kexec-tools; pass --dtb if needed" ;; esac
    note "kexec-tools 2.0.32 extracts .linux and .initrd but not .cmdline: this script passes .cmdline explicitly"
    pe_extract "$UKI" .linux "$TMP/linux" 2>/dev/null || true
  fi
  # initrd
  if [ "$SEL" = uki ]; then
    if [ -n "$INITRD" ]; then report INFO initrd "$INITRD (overrides the UKI .initrd)"
    elif [ "$UKI_HAS_INITRD" = 1 ]; then report PASS initrd "UKI .initrd section"
    else report INFO initrd "none (UKI without .initrd)"; fi
  elif [ "$NO_INITRD" = 1 ]; then
    report INFO initrd "none (--no-initrd)"
  elif [ -z "$INITRDS" ]; then
    report WARN initrd "no initramfs found for $(basename "$KERNEL"): the new kernel must mount root by itself"
    case "$FAMILY" in
      debian) fix "${SUDO}update-initramfs -c -k RELEASE   # or pass --initrd FILE / --no-initrd" ;;
      fedora|suse) fix "${SUDO}dracut --kver RELEASE   # or pass --initrd FILE / --no-initrd" ;;
      arch) fix "${SUDO}mkinitcpio -P   # or pass --initrd FILE / --no-initrd" ;;
      alpine) fix "${SUDO}mkinitfs RELEASE   # or pass --initrd FILE / --no-initrd" ;;
      gentoo) fix "${SUDO}dracut --kver RELEASE   # or genkernel initramfs; or pass --initrd FILE" ;;
      *) fix "pass --initrd FILE (or --no-initrd if the kernel needs none)" ;;
    esac
  else
    for i in $INITRDS; do
      if [ ! -e "$i" ]; then report FAIL initrd "$i: no such file"
      elif [ ! -r "$i" ] && [ "$UID_NOW" -ne 0 ]; then report INFO initrd "$i (not readable as a user)"
      else report PASS initrd "$i"; fi
    done
    # shellcheck disable=SC2086
    set -- $INITRDS
    [ "$#" -le 1 ] || note "$# initrds (e.g. microcode + main): concatenated into one file for kexec"
  fi
  if [ -n "$BLS_OPTIONS" ] && [ -z "$CMDMODE" ]; then
    report INFO bls-options "entry options not used (default --reuse-cmdline); pass --cmdline to use them:"
    note "$BLS_OPTIONS"
  fi
  # DTB
  case "$ARCH" in
    aarch64|arm*|riscv*|ppc*)
      if [ -n "$DTB" ]; then report INFO dtb "$DTB"
      elif [ -r /sys/firmware/fdt ]; then report INFO dtb "none given: kexec reuses /sys/firmware/fdt of the running kernel"
      else report INFO dtb "none given and no /sys/firmware/fdt (ACPI boot): fine on ACPI systems"; fi ;;
    *) ;;
  esac
  # signature
  sigimg=$img
  [ "$SEL" != uki ] || [ ! -s "$TMP/linux" ] || sigimg=$TMP/linux
  IMG_SIGNED=""
  if [ -r "$sigimg" ]; then IMG_SIGNED=$(pe_signed "$sigimg"); fi
  what=image; [ "$sigimg" = "$img" ] || what="UKI .linux"
  must_sign=0
  if [ "$EFFECTIVE" != classic ] && { [ "$LOCKDOWN" = integrity ] || [ "$LOCKDOWN" = confidentiality ] || [ "$(kcfg KEXEC_SIG_FORCE)" = y ]; }; then must_sign=1; fi
  case "$IMG_SIGNED" in
    yes)
      issuer=""
      if have sbverify; then
        issuer=$(sbverify --list "$sigimg" 2>/dev/null | sed -n 's/^ *- *\(subject\|issuer\): *//p; /image signature issuers:/{n;s/^ *- *//p;}' | head -n 1 || true)
      fi
      report PASS signature "$what is PE-signed${issuer:+ (issuer: $issuer)}"
      [ "$must_sign" = 0 ] || note "the kernel accepts it only if the signer is in the builtin/secondary keyring (or the platform/MOK keyring with INTEGRITY_PLATFORM_KEYRING)" ;;
    no|notpe)
      d="$what has no PE signature"; [ "$IMG_SIGNED" = no ] || d="$what is not a PE (EFI stub) image: no PE signature possible"
      if [ "$must_sign" = 1 ] && [ "$IMG_SIGNED" = notpe ]; then
        report WARN signature "$d; lockdown/KEXEC_SIG_FORCE requires a signature the kernel can verify"
        note "s390 uses appended module-style signatures and IMA appraisal can also allow the load: trying anyway"
      elif [ "$must_sign" = 1 ]; then
        report FAIL signature "$d, but lockdown/KEXEC_SIG_FORCE requires a valid signature"
        if [ "$SEL" = uki ]; then
          fix "rebuild the UKI with a signed kernel: ukify build --linux=vmlinuz --sign-kernel --secureboot-private-key=KEY --secureboot-certificate=CERT ..."
        else
          fix "sbsign --key KEY --cert CERT --output $(basename "$sigimg").signed $sigimg   # key trusted by the kernel (MOK or builtin)"
        fi
        note "signing and MOK enrollment: companion guide 'Building the Linux Kernel from Sources', Chapter 15; this guide, Chapter 9"
      else
        report INFO signature "$d (fine without lockdown/KEXEC_SIG_FORCE)"
      fi ;;
    *)
      if [ "$must_sign" = 1 ]; then
        report WARN signature "image not readable: cannot tell whether it is signed (required here)"
      else
        report INFO signature "not checked (image not readable as $(id -un))"
      fi ;;
  esac
  return 0
}

# --- actions --------------------------------------------------------------------------------
do_status() {
  printf '%skexec status%s (%s, kernel %s, %s family)\n' "$C_BOLD" "$C_OFF" "$ARCH" "$KREL" "$FAMILY"
  read_state
  load_kconfig
  v=""; [ -z "$KEXEC" ] || v=$("$KEXEC" --version 2>/dev/null | head -n 1 || true)
  s=$(sysk crash_size)
  printf '  %-24s %s\n' "kexec binary" "${KEXEC:-not found}${v:+ ($v)}"
  printf '  %-24s %s\n' "kexec_loaded" "$(sysk loaded || true)"
  printf '  %-24s %s\n' "kexec_crash_loaded" "$(sysk crash_loaded || true)"
  printf '  %-24s %s\n' "kexec_crash_size" "${s:-n/a}${s:+ ($(human "$s"))}"
  cma=$(sysk crash_cma_ranges | head -n 1)
  [ -z "$cma" ] || printf '  %-24s %s\n' "kexec_crash_cma_ranges" "$cma"
  eh=$(sysk crash_elfcorehdr_size)
  [ -z "$eh" ] || printf '  %-24s %s\n' "crash_elfcorehdr_size" "$eh"
  printf '  %-24s %s\n' "kexec_load_disabled" "$(rd /proc/sys/kernel/kexec_load_disabled)"
  printf '  %-24s %s\n' "kexec_load_limit_reboot" "$(rd /proc/sys/kernel/kexec_load_limit_reboot)"
  printf '  %-24s %s\n' "kexec_load_limit_panic" "$(rd /proc/sys/kernel/kexec_load_limit_panic)"
  printf '  %-24s %s\n' "lockdown" "${LOCKDOWN:-unknown}"
  case "$SB" in 1) sbs=enabled ;; 0) sbs=disabled ;; nouefi) sbs="not UEFI" ;; *) sbs=unknown ;; esac
  printf '  %-24s %s\n' "secure boot" "$sbs"
  printf '  %-24s %s\n' "config" "KEXEC=$(kcfg KEXEC) KEXEC_FILE=$(kcfg KEXEC_FILE) KEXEC_SIG=$(kcfg KEXEC_SIG) KEXEC_SIG_FORCE=$(kcfg KEXEC_SIG_FORCE) CRASH_DUMP=$(kcfg CRASH_DUMP)"
  printf '  %-24s %s\n' "PID 1" "$(pid1)"
  printf '  %-24s %s\n' "cmdline" "$(cat /proc/cmdline 2>/dev/null)"
  return 0
}

do_unload() {
  [ -n "$KEXEC" ] || { report FAIL kexec "kexec not found"; fix "$(install_hint kexec)"; exit 1; }
  if [ "$UID_NOW" -ne 0 ] && [ "$DRY_RUN" = 0 ]; then die "--unload needs root (CAP_SYS_BOOT): sudo $0 --unload"; fi
  # kexec-tools tries kexec_file_load(2) first, then kexec_load(2): either kind is unloaded
  CMD=""; cmd_add "$KEXEC" -u
  run_cmd || die "kexec -u failed"
  [ "$DRY_RUN" = 1 ] || info "kexec_loaded=$(sysk loaded)"
}

do_load() {
  CMD=""
  cmd_add "${KEXEC:-kexec}" -l
  case "$EFFECTIVE" in file) cmd_add -s ;; classic) cmd_add -c ;; *) cmd_add -a ;; esac
  if [ "$SEL" = uki ]; then cmd_add "$UKI"; else cmd_add "$KERNEL"; fi
  if [ -n "$INITRD" ]; then
    cmd_add "--initrd=$INITRD"
  elif [ "$SEL" != uki ] && [ -n "$INITRDS" ]; then
    # shellcheck disable=SC2086
    set -- $INITRDS
    if [ "$#" -gt 1 ]; then
      # several initrds (BLS: microcode + main): concatenated cpio archives
      cat "$@" > "$TMP/initrd.combined" 2>/dev/null || [ "$DRY_RUN" = 1 ] || die "cannot read initrds: $*"
      cmd_add "--initrd=$TMP/initrd.combined"
      [ "$DRY_RUN" = 0 ] || printf '[dry-run] cat %s > %s\n' "$*" "$TMP/initrd.combined"
    else
      cmd_add "--initrd=$1"
    fi
  fi
  [ -z "$DTB" ] || cmd_add "--dtb=$DTB"
  cmd_add "--command-line=$CMDLINE"
  info "command line ($CMDLINE_SRC): $CMDLINE"
  # the kexec-tools UKI loader leaves /tmp/KernelXXXXXX and /tmp/InitrdXXXXXX behind
  [ "$SEL" != uki ] || ls -d /tmp/Kernel?????? /tmp/Initrd?????? > "$TMP/uki-before" 2>/dev/null || true
  if ! run_cmd; then
    printf '%s: kexec failed to load the image.\n' "$PROG" >&2
    if [ "$LOCKDOWN" = integrity ] || [ "$LOCKDOWN" = confidentiality ]; then
      printf '  lockdown=%s: unsigned images and kexec_load(2) are refused; see "dmesg | grep -i lockdown"\n' "$LOCKDOWN" >&2
    fi
    printf '  check "dmesg | tail" for the kernel reason (signature, memory, image format)\n' >&2
    exit 1
  fi
  [ "$DRY_RUN" = 1 ] && return 0
  if [ "$SEL" = uki ]; then
    for f in /tmp/Kernel?????? /tmp/Initrd??????; do
      if [ -f "$f" ] && [ "$(stat -c %u "$f" 2>/dev/null)" = "$UID_NOW" ] && ! grep -qx "$f" "$TMP/uki-before"; then
        rm -f "$f"
      fi
    done
  fi
  l=$(sysk loaded)
  [ "$l" = 1 ] || die "kexec returned success but kexec_loaded=$l"
  info "loaded: kexec_loaded=1"
}

do_exec() {
  p=$(pid1)
  if [ "$p" = systemd ]; then
    if [ "$DRY_RUN" = 1 ]; then printf '[dry-run] systemctl kexec\n'; return 0; fi
    info "systemctl kexec: systemd stops all services, unmounts the file systems,"
    info "then systemd-shutdown jumps into the loaded kernel (reboot(LINUX_REBOOT_CMD_KEXEC))."
    info "(systemd 236+ would load the default BLS entry itself if nothing were loaded;"
    info " since 255 a plain 'systemctl reboot' also kexecs when an image is loaded)"
    exec systemctl kexec
  fi
  if [ "$FORCE_DIRECT" = 0 ]; then
    die "PID 1 is '${p:-unknown}', not systemd: refusing a direct 'kexec -e' that stops no service.
  Use your init system's kexec integration (Chapter 6: Debian kexec-tools with /etc/default/kexec,
  OpenRC/runit scripts), or stop the services yourself and re-run with --force-direct."
  fi
  if [ "$DRY_RUN" = 1 ]; then printf '[dry-run] sync\n[dry-run] %s -e\n' "$KEXEC"; return 0; fi
  {
    printf '\n'
    printf '*** WARNING: direct kexec -e (PID 1 is %s) ***\n' "${p:-unknown}"
    printf '*** Services are NOT stopped and file systems are NOT unmounted.  ***\n'
    printf '*** Unsaved data is lost; journaled file systems will replay logs. ***\n'
    printf '\n'
  } >&2
  sync
  "$KEXEC" -e || die "kexec -e failed (is an image loaded? kexec_loaded=$(sysk loaded))"
}

# --- main -----------------------------------------------------------------------------------
find_kexec
case "$ACTION" in
  status) do_status; exit 0 ;;
  unload) do_unload; exit 0 ;;
esac

if [ "$ACTION" = exec ] && [ -z "$EXPLICIT_SEL" ] && [ "$(sysk loaded)" = 1 ]; then
  REUSE_LOADED=1
else
  REUSE_LOADED=0
  resolve_selection
fi
preflight
if [ "$REUSE_LOADED" = 0 ]; then build_cmdline; fi

if [ "$QUIET" = 0 ]; then
  printf '\n%s== plan ==%s\n' "$C_BOLD" "$C_OFF"
  if [ "$REUSE_LOADED" = 1 ]; then
    printf '  %-10s %s\n' image "already loaded (kexec_loaded=1): executing it"
  else
    printf '  %-10s %s\n' image "${UKI:-$KERNEL}"
    printf '  %-10s %s\n' initrd "$(if [ -n "$INITRD" ]; then echo "$INITRD"; elif [ "$SEL" = uki ]; then echo "UKI .initrd"; else echo "${INITRDS:-none}"; fi)"
    printf '  %-10s %s\n' cmdline "$CMDLINE"
    printf '  %-10s %s\n' method "$EFFECTIVE ($METHOD_WHY)"
  fi
  how=""
  if [ "$ACTION" = exec ]; then
    if [ "$(pid1)" = systemd ]; then how=" via systemctl kexec"
    elif [ "$FORCE_DIRECT" = 1 ]; then how=" via sync + kexec -e (--force-direct)"
    else how=" refused: PID 1 is not systemd and --force-direct is not given"; fi
  fi
  printf '  %-10s %s\n' action "$ACTION$how"
fi

DRY_FAIL=0
if [ "$NFAIL" -gt 0 ]; then
  if [ "$DRY_RUN" = 1 ]; then
    warn "preflight: $NFAIL FAIL(s); the commands below would not be run (exit 1)"
    DRY_FAIL=1
  else
    die "preflight failed ($NFAIL FAIL, $NWARN WARN): nothing was loaded"
  fi
fi
[ "$ACTION" != exec ] || [ "$YES" = 1 ] || [ "$DRY_RUN" = 1 ] ||
  die "--exec reboots this machine into the new kernel: add --yes to confirm"

printf '\n'
[ "$REUSE_LOADED" = 1 ] || do_load
if [ "$ACTION" = exec ]; then
  do_exec                     # returns only in a dry run
elif [ "$DRY_RUN" = 0 ]; then
  info "reboot into it later with: $0 --exec --yes (or: systemctl kexec)"
fi
[ "$DRY_FAIL" = 0 ] || exit 1
exit 0
