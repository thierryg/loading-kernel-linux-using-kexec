#!/bin/sh
# kdump-check.sh - check whether this machine is ready to capture a kernel
# crash dump with kdump, and say how to fix what is not.
#
# Usage:
#   kdump-check.sh [options]
#   kdump-check.sh --test --yes
#
# Checks (each prints PASS, WARN, FAIL or INFO and a detail; every WARN/FAIL
# is followed by "FIX:" lines with commands for this distribution family):
#   kernel     running configuration: CRASH_DUMP, PROC_VMCORE, KEXEC or
#              KEXEC_FILE, CRASH_RESERVE, VMCORE_INFO, RELOCATABLE,
#              CRASH_HOTPLUG, DEBUG_INFO, MAGIC_SYSRQ
#   reserve    crashkernel= on the command line (size[@offset], ranges
#              start-[end]:size,..., ,high / ,low / ,cma), memory actually
#              reserved (kexec_crash_size, "Crash kernel" in /proc/iomem)
#              and a recommended size for this amount of RAM
#   capture    capture kernel loaded (kexec_crash_loaded), lockdown and
#              Secure Boot implications (kexec -p -s, signed image)
#   service    kdump-tools (Debian/Ubuntu/Mint), kdump.service + kdumpctl
#              (Fedora/RHEL), kdump.service + /etc/sysconfig/kdump
#              (openSUSE/SLES), manual setup elsewhere
#   tools      kexec, makedumpfile, crash, vmcore-dmesg
#   target     dump directory, free space against an estimate of the dump
#              size for the configured makedumpfile dump level
#   settings   kernel.panic, kernel.panic_on_oops, kernel.sysrq, ...
# A verdict (READY or NOT READY) and an ordered list of next steps follow.
# Root is not required: what a normal user cannot read is reported as INFO.
#
# Options:
#   --target DIR      dump directory to check (default: from the kdump
#                     configuration, else /var/crash)
#   --strict          count WARN as FAIL (verdict NOT READY)
#   -q, --quiet       print only WARN and FAIL checks (and the summary)
#   --no-color        no ANSI colors (also when NO_COLOR is set or not a tty)
#   --test            DANGEROUS: crash the machine on purpose to test kdump
#                     (echo c > /proc/sysrq-trigger after a 5-second
#                     countdown). Needs --yes, root and a READY verdict.
#   --yes             confirm --test
#   -h, --help        show this help
#
# Environment: DISTRO=debian|fedora|suse|arch|gentoo|alpine|void|nixos
# overrides the distribution family (default: /etc/os-release).
# Exit code: 0 READY, 1 NOT READY or failure, 2 usage error.
#
# Examples:
#   kdump-check.sh
#   kdump-check.sh -q --target /srv/crash
#   sudo kdump-check.sh --test --yes      # maintenance window only

set -eu

PROG=kdump-check.sh

usage() { sed -n '2,/^$/{s/^# \{0,1\}//;p}' "$0"; }
die() { printf '%s: %s\n' "$PROG" "$*" >&2; exit 1; }
die_usage() { printf '%s: %s\n' "$PROG" "$*" >&2; printf "Try '%s --help'.\n" "$PROG" >&2; exit 2; }
info() { printf '==> %s\n' "$*"; }
have() { command -v "$1" >/dev/null 2>&1; }

TARGET="" STRICT=0 QUIET=0 COLOR=1 TEST=0 YES=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --target)   [ "$#" -ge 2 ] || die_usage "$1 needs an argument"; TARGET=$2; shift ;;
    --strict)   STRICT=1 ;;
    -q|--quiet) QUIET=1 ;;
    --no-color) COLOR=0 ;;
    --test)     TEST=1 ;;
    --yes)      YES=1 ;;
    -h|--help)  usage; exit 0 ;;
    *)          die_usage "unknown argument '$1'" ;;
  esac
  shift
done
[ "$YES" = 0 ] || [ "$TEST" = 1 ] || die_usage "--yes only applies to --test"
[ "$TEST" = 0 ] || [ "$YES" = 1 ] ||
  die_usage "--test crashes this machine on purpose (sysrq-c): add --yes to confirm"
[ -t 1 ] && [ -z "${NO_COLOR:-}" ] || COLOR=0

TMP=$(mktemp -d "${TMPDIR:-/tmp}/kdump-check.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
trap 'exit 130' INT TERM
REC=$TMP/rec; : > "$REC"
TAB=$(printf '\t')
UID_NOW=$(id -u)
SUDO=""; [ "$UID_NOW" -eq 0 ] || SUDO="sudo "
ARCH=$(uname -m)
KREL=$(uname -r)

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
# shellcheck disable=SC1091
OS_ID=$( [ -r /etc/os-release ] && . /etc/os-release 2>/dev/null; echo "${ID:-}" )

# pkg TOOL: package that provides TOOL on this family (empty: not packaged)
pkg() {
  case "$FAMILY:$1" in
    debian:kexec|debian:vmcore-dmesg|fedora:kexec|suse:kexec|arch:kexec|alpine:kexec|void:kexec) echo kexec-tools ;;
    fedora:vmcore-dmesg|suse:vmcore-dmesg|arch:vmcore-dmesg|void:vmcore-dmesg) echo kexec-tools ;;
    gentoo:kexec|gentoo:vmcore-dmesg) echo sys-apps/kexec-tools ;;
    debian:makedumpfile) echo makedumpfile ;;
    gentoo:makedumpfile) echo "" ;;
    arch:makedumpfile) echo "makedumpfile (AUR)" ;;
    alpine:makedumpfile) echo "" ;;
    *:makedumpfile) echo makedumpfile ;;
    gentoo:crash) echo dev-debug/crash ;;
    alpine:crash) echo "" ;;
    *:crash) echo crash ;;
    *) echo "$1" ;;
  esac
}
install_cmd() {
  case "$FAMILY" in
    debian) echo "${SUDO}apt install $*" ;;
    fedora) echo "${SUDO}dnf install $*" ;;
    suse)   echo "${SUDO}zypper install $*" ;;
    arch)   echo "${SUDO}pacman -S $*" ;;
    gentoo) echo "${SUDO}emerge --ask $*" ;;
    alpine) echo "${SUDO}apk add $*" ;;
    void)   echo "${SUDO}xbps-install $*" ;;
    nixos)  echo "add $* to environment.systemPackages (configuration.nix)" ;;
    *)      echo "install: $* (apt/dnf/zypper/pacman/emerge/apk)" ;;
  esac
}

# --- reporting ------------------------------------------------------------------------------
# $REC: "R<TAB>seq<TAB>status<TAB>check" and "F<TAB>seq<TAB>priority<TAB>fix line"
P_TOOLS=1 P_KERNEL=2 P_CMDLINE=3 P_SERVICE=4 P_TARGET=5 P_TUNE=6
SEQ=0 SHOWN=1 NPASS=0 NWARN=0 NFAIL=0 NINFO=0
if [ "$COLOR" = 1 ]; then
  C_PASS=$(printf '\033[32m') C_WARN=$(printf '\033[33m') C_FAIL=$(printf '\033[31m')
  C_INFO=$(printf '\033[36m') C_BOLD=$(printf '\033[1m') C_OFF=$(printf '\033[0m')
else
  C_PASS="" C_WARN="" C_FAIL="" C_INFO="" C_BOLD="" C_OFF=""
fi
out() { printf '%s\n' "$*"; }
section() { [ "$QUIET" = 1 ] || { out ""; out "${C_BOLD}== $1 ==${C_OFF}"; }; }
report() { # report STATUS CHECK DETAIL
  SEQ=$((SEQ + 1))
  case "$1" in
    PASS) NPASS=$((NPASS + 1)); c=$C_PASS ;;
    WARN) NWARN=$((NWARN + 1)); c=$C_WARN ;;
    FAIL) NFAIL=$((NFAIL + 1)); c=$C_FAIL ;;
    *)    NINFO=$((NINFO + 1)); c=$C_INFO ;;
  esac
  printf 'R\t%s\t%s\t%s\n' "$SEQ" "$1" "$2" >> "$REC"
  SHOWN=1
  if [ "$QUIET" = 1 ] && [ "$1" != WARN ] && [ "$1" != FAIL ]; then SHOWN=0; return 0; fi
  printf '%s%-4s%s  %-20s %s\n' "$c" "$1" "$C_OFF" "$2" "$3"
}
note() { [ "$SHOWN" = 0 ] || out "      $1"; }
fix() { # fix PRIORITY LINE
  printf 'F\t%s\t%s\t%s\n' "$SEQ" "$1" "$(printf '%s' "$2" | tr '\t\n' '  ')" >> "$REC"
  [ "$SHOWN" = 0 ] || out "      FIX: $2"
}

# --- helpers --------------------------------------------------------------------------------
rd() { cat "$1" 2>/dev/null | head -n 1 || true; }
sysk() {
  if [ -r "/sys/kernel/kexec/$1" ]; then rd "/sys/kernel/kexec/$1"
  elif [ -r "/sys/kernel/kexec_$1" ]; then rd "/sys/kernel/kexec_$1"; fi
}
human() { # human BYTES
  awk -v b="$1" 'BEGIN { split("B KiB MiB GiB TiB", u, " "); i = 1
    while (b >= 1024 && i < 5) { b /= 1024; i++ }
    printf (i == 1 ? "%d %s" : "%.1f %s"), b, u[i] }'
}
mem_kb() { awk -v k="$1:" '$1 == k { print $2; f = 1; exit } END { if (!f) print 0 }' /proc/meminfo 2>/dev/null || echo 0; }
# getvar FILE NAME: value of NAME=... in a shell-style config file (quotes removed)
getvar() {
  [ -r "$1" ] || return 0
  sed -n "s/^[ \t]*$2=[\"']\{0,1\}\([^\"']*\)[\"']\{0,1\}[ \t]*\(#.*\)\{0,1\}$/\1/p" "$1" | tail -n 1
}
# AWK: size strings with K/M/G/T suffixes to bytes
AWK_SZ='function sz(s,  n, u) { n = s + 0; u = toupper(substr(s, length(s)))
  if (u == "K") n *= 1024; else if (u == "M") n *= 1048576; else if (u == "G") n *= 1073741824
  else if (u == "T") n *= 1099511627776; return n }'
# crash_eval SPEC RAM_BYTES: bytes requested by a crashkernel= value on this machine
crash_eval() {
  awk -v spec="$1" -v ram="$2" "$AWK_SZ"'
    BEGIN { s = spec; sub(/@.*/, "", s); sub(/,(high|low|cma)$/, "", s)
      if (s !~ /:/) { print sz(s); exit }
      n = split(s, r, ","); for (i = 1; i <= n; i++) {
        split(r[i], p, ":"); split(p[1], se, "-")
        lo = sz(se[1]); hi = (se[2] == "" ? -1 : sz(se[2]))
        if (ram >= lo && (hi < 0 || ram < hi)) { print sz(p[2]); exit } }
      print 0 }'
}

# --- kernel configuration -------------------------------------------------------------------
KCONFIG="" KCONFIG_SRC=""
for c in "/boot/config-$KREL" "/lib/modules/$KREL/config" "/usr/lib/modules/$KREL/config" "/lib/modules/$KREL/build/.config"; do
  if [ -r "$c" ]; then KCONFIG=$c KCONFIG_SRC=$c; break; fi
done
if [ -z "$KCONFIG" ] && [ -r /proc/config.gz ] && gzip -dc /proc/config.gz > "$TMP/kconfig" 2>/dev/null; then
  KCONFIG=$TMP/kconfig KCONFIG_SRC=/proc/config.gz
fi
kcfg() {
  [ -n "$KCONFIG" ] || { echo "?"; return; }
  v=$(sed -n "s/^CONFIG_$1=\(.*\)/\1/p" "$KCONFIG" | head -n 1)
  echo "${v:-n}"
}
rebuild_fix() { fix "$P_KERNEL" "rebuild the kernel with configs/fragments/kdump.config (Chapter 3), or install your distribution's stock kernel"; }

check_kernel() {
  section "kernel ($KREL, $ARCH)"
  if [ -z "$KCONFIG" ]; then
    report WARN kconfig "configuration of $KREL not found: config checks skipped"
    fix "$P_TOOLS" "${SUDO}modprobe configs   # /proc/config.gz when CONFIG_IKCONFIG=m; or keep /boot/config-$KREL"
    return 0
  fi
  report INFO kconfig "$KCONFIG_SRC"
  v=$(kcfg CRASH_DUMP)
  if [ "$v" = y ]; then report PASS CRASH_DUMP "y: this kernel can run as a capture kernel"
  else report FAIL CRASH_DUMP "not set: no crashkernel= reservation, no capture kernel support"; rebuild_fix; fi
  v=$(kcfg PROC_VMCORE)
  if [ "$v" = y ]; then report PASS PROC_VMCORE "y: /proc/vmcore in the capture kernel"
  else report FAIL PROC_VMCORE "not set: the capture kernel (usually this same kernel) cannot export /proc/vmcore"; rebuild_fix; fi
  k=$(kcfg KEXEC) f=$(kcfg KEXEC_FILE)
  if [ "$k" = y ] || [ "$f" = y ]; then report PASS KEXEC "KEXEC=$k KEXEC_FILE=$f: kexec -p can load a capture kernel"
  else report FAIL KEXEC "neither KEXEC nor KEXEC_FILE: no way to load a capture kernel"; rebuild_fix; fi
  [ "$f" = y ] || [ "$k" != y ] || note "without KEXEC_FILE, a locked-down kernel cannot load a capture kernel"
  # CRASH_RESERVE and VMCORE_INFO are hidden symbols selected by CRASH_DUMP
  # (kernel 6.9 and later); older kernels have neither line in their config.
  cd=$(kcfg CRASH_DUMP)
  for sym in CRASH_RESERVE VMCORE_INFO; do
    v=$(kcfg "$sym")
    case "$sym" in CRASH_RESERVE) what="crashkernel= is parsed" ;; *) what="vmcoreinfo for makedumpfile and crash" ;; esac
    if [ "$v" = y ]; then report PASS "$sym" "y: $what"
    elif [ "$cd" = y ] && ! grep -q "CONFIG_${sym}[= ]" "$KCONFIG"; then
      report INFO "$sym" "absent: kernel older than 6.9, where CRASH_DUMP provides it"
    else report WARN "$sym" "not set: $what is missing"; rebuild_fix; fi
  done
  v=$(kcfg RELOCATABLE)
  case "$ARCH:$v" in
    *:y) report PASS RELOCATABLE "y: the same image can run from the reserved region" ;;
    x86_64:*|i?86:*|aarch64:*|ppc64*:*|riscv64:*)
       report WARN RELOCATABLE "not set: the capture kernel must be a separate build linked at the reserved address"
       fix "$P_KERNEL" "set CONFIG_RELOCATABLE=y (Chapter 3), or build a dedicated capture kernel (configs/fragments/kdump-capture.config)" ;;
    *) report INFO RELOCATABLE "$v" ;;
  esac
  v=$(kcfg CRASH_HOTPLUG)
  report INFO CRASH_HOTPLUG "$v$( [ "$v" = y ] && echo ': CPU/memory hotplug updates the loaded elfcorehdr, no reload needed' || echo ': reload the capture kernel after CPU/memory hotplug (udev rules of kdump services do this)')"
  v=$(kcfg DEBUG_INFO)
  if [ "$v" = y ]; then report INFO DEBUG_INFO "y: build a vmlinux with debug info for crash(8)"
  else
    report INFO DEBUG_INFO "not set: crash(8) needs a vmlinux with debug info (distribution debuginfo package)"
    case "$FAMILY" in
      debian) note "Ubuntu: linux-image-$KREL-dbgsym from ddebs.ubuntu.com; Debian: linux-image-*-dbg" ;;
      fedora) note "${SUDO}dnf debuginfo-install kernel-$KREL" ;;
      suse)   note "${SUDO}zypper install kernel-default-debuginfo (debug repository enabled)" ;;
    esac
  fi
  v=$(kcfg MAGIC_SYSRQ)
  if [ "$v" = y ]; then report PASS MAGIC_SYSRQ "y: /proc/sysrq-trigger can force a test crash"
  else report INFO MAGIC_SYSRQ "not set: no sysrq-c test crash (--test unavailable)"; fi
}

# --- crashkernel= and reservation -----------------------------------------------------------
RAM_KB=$(mem_kb MemTotal)
RAM=$((RAM_KB * 1024))
CK_ALL="" CRASH_SIZE=0 REC_SIZE=0 REC_SPEC="" REC_SRC=""
grub_fix() { # grub_fix VALUE: how to set crashkernel=VALUE on this family
  case "$FAMILY" in
    debian)
      if [ "$OS_ID" = ubuntu ]; then
        fix "$P_CMDLINE" "${SUDO}apt install linux-crashdump   # kdump-tools; sets crashkernel= in /etc/default/grub.d/kdump-tools.cfg"
      else
        fix "$P_CMDLINE" "${SUDO}apt install kdump-tools   # then check crashkernel= in /etc/default/grub.d/kdump-tools.cfg"
      fi
      fix "$P_CMDLINE" "or set crashkernel=$1 in GRUB_CMDLINE_LINUX_DEFAULT (/etc/default/grub); ${SUDO}update-grub; reboot" ;;
    fedora)
      fix "$P_CMDLINE" "${SUDO}kdumpctl reset-crashkernel --kernel=ALL   # distribution default; or:"
      fix "$P_CMDLINE" "${SUDO}grubby --update-kernel=ALL --args=crashkernel=$1; reboot" ;;
    suse)
      fix "$P_CMDLINE" "${SUDO}yast2 kdump   # or crashkernel=$1 in GRUB_CMDLINE_LINUX_DEFAULT (/etc/default/grub)"
      fix "$P_CMDLINE" "${SUDO}grub2-mkconfig -o /boot/grub2/grub.cfg; reboot" ;;
    nixos)
      fix "$P_CMDLINE" "boot.crashDump.enable = true; (reservation: boot.crashDump.reservedMemory) then nixos-rebuild boot; reboot" ;;
    alpine)
      fix "$P_CMDLINE" "add crashkernel=$1 to default_kernel_opts in /etc/update-extlinux.conf (or GRUB_CMDLINE_LINUX_DEFAULT), update-extlinux, reboot" ;;
    *)
      fix "$P_CMDLINE" "add crashkernel=$1 to the kernel command line: GRUB_CMDLINE_LINUX_DEFAULT in /etc/default/grub then ${SUDO}grub-mkconfig -o /boot/grub/grub.cfg,"
      fix "$P_CMDLINE" "or the options line of /boot/loader/entries/*.conf (systemd-boot); reboot" ;;
  esac
}
recommend() {
  # Rough guidance only: the real need depends on the capture kernel, its
  # initramfs and drivers. Verify with a test crash (--test --yes).
  case "$FAMILY" in
    fedora) REC_SPEC="2G-64G:256M,64G-:512M"
            REC_SRC="current kdump-utils default for x86_64 (older RHEL 9: 1G-4G:192M,4G-64G:256M,64G-:512M; check: kdumpctl get-default-crashkernel)" ;;
    debian) REC_SPEC="2G-4G:320M,4G-32G:512M,32G-64G:1024M,64G-128G:2048M,128G-:4096M"
            REC_SRC="recent Ubuntu kdump-tools ranges (check /etc/default/grub.d/kdump-tools.cfg)" ;;
    *)      REC_SPEC="1G-4G:256M,4G-64G:384M,64G-:512M"
            REC_SRC="generic guidance of this guide (Chapter 8); SUSE: kdumptool calibrate" ;;
  esac
  REC_SIZE=$(crash_eval "$REC_SPEC" "$RAM")
  [ "$REC_SIZE" -gt 0 ] || REC_SIZE=$((256 * 1048576))
}
check_reserve() {
  section "crashkernel= and reservation"
  report INFO memory "MemTotal $(human "$RAM") (the kernel matches crashkernel= ranges against all system RAM, slightly more)"
  recommend
  rec_m=$((REC_SIZE / 1048576))
  CK_ALL=$(tr ' ' '\n' < /proc/cmdline | sed -n 's/^crashkernel=//p')
  if [ -z "$CK_ALL" ]; then
    report FAIL crashkernel "no crashkernel= on the kernel command line: no memory reserved for a capture kernel"
    grub_fix "${rec_m}M"
  else
    for ck in $CK_ALL; do
      case "$ck" in
        auto) report WARN crashkernel "crashkernel=auto: a RHEL 8 patch, not an upstream syntax (ignored by upstream kernels)"
              grub_fix "${rec_m}M"; continue ;;
        *,cma) d="extra CMA area, still needs a normal reservation for the kernel and initrd" ;;
        *,high) d="above 4G (plus an automatic low area, see crashkernel=,low)" ;;
        *,low) d="below 4G, used together with ,high" ;;
        *:*) d="RAM-dependent ranges: $(human "$(crash_eval "$ck" "$RAM")") on this machine" ;;
        *@*) d="fixed offset ${ck#*@}" ;;
        *) d="size, offset chosen by the kernel" ;;
      esac
      report PASS crashkernel "crashkernel=$ck ($d)"
    done
  fi
  # what was actually reserved
  CRASH_SIZE=$(sysk crash_size)
  CRASH_SIZE=${CRASH_SIZE:-0}
  iomem=$(grep -i 'crash kernel' /proc/iomem 2>/dev/null || true)
  cma=$(sysk crash_cma_ranges)
  if [ "$CRASH_SIZE" -gt 0 ]; then
    report PASS reserved "$(human "$CRASH_SIZE") (kexec_crash_size)"
  elif [ -n "$CK_ALL" ]; then
    report FAIL reserved "crashkernel= given but nothing reserved (size too large, bad syntax or memory in use)"
    if dmesg 2>/dev/null | grep -i 'crashkernel' > "$TMP/dmesg" && [ -s "$TMP/dmesg" ]; then
      while IFS= read -r l; do note "dmesg: $l"; done < "$TMP/dmesg"
    else
      note "see: ${SUDO}dmesg | grep -i crashkernel"
    fi
    fix "$P_CMDLINE" "try a smaller size or add ,high (e.g. crashkernel=${rec_m}M,high) and reboot"
  else
    report FAIL reserved "kexec_crash_size is 0: no crash kernel memory"
  fi
  if [ -n "$iomem" ]; then
    case "$iomem" in
      *00000000-00000000*) report INFO iomem "\"Crash kernel\" present in /proc/iomem (addresses hidden: run as root)" ;;
      *) report INFO iomem "$(printf '%s' "$iomem" | sed 's/^ *//' | tr '\n' ';' | sed 's/;$//; s/;/; /g')" ;;
    esac
  elif [ "$CRASH_SIZE" -gt 0 ]; then
    report INFO iomem "no \"Crash kernel\" line readable in /proc/iomem"
  fi
  [ -z "$cma" ] || report INFO cma-ranges "$(printf '%s' "$cma" | tr '\n' ' ')"
  # sufficient?
  if [ "$CRASH_SIZE" -gt 0 ]; then
    if [ "$CRASH_SIZE" -ge "$REC_SIZE" ]; then
      report PASS size "$(human "$CRASH_SIZE") >= ${rec_m} MiB recommended for $(human "$RAM") RAM"
    else
      report WARN size "$(human "$CRASH_SIZE") < ${rec_m} MiB recommended for $(human "$RAM") RAM"
      fix "$P_CMDLINE" "raise crashkernel= (e.g. crashkernel=$REC_SPEC), then reboot and run a test crash"
    fi
    note "recommendation: $REC_SPEC ($REC_SRC)"
    case "$FAMILY" in
      fedora) note "measure: ${SUDO}kdumpctl estimate" ;;
      suse) note "measure: ${SUDO}kdumptool calibrate" ;;
    esac
  else
    report INFO size "recommended for $(human "$RAM") RAM: about ${rec_m} MiB ($REC_SRC)"
  fi
}

# --- capture kernel, lockdown, Secure Boot --------------------------------------------------
LOCKDOWN="" SB="" LOADED=""
check_capture() {
  section "capture kernel"
  if [ -r /sys/kernel/security/lockdown ]; then
    LOCKDOWN=$(sed -n 's/.*\[\([a-z]*\)\].*/\1/p' /sys/kernel/security/lockdown 2>/dev/null || true)
  fi
  f=/sys/firmware/efi/efivars/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c
  [ ! -r "$f" ] || SB=$(od -An -tu1 -j4 -N1 "$f" 2>/dev/null | tr -d ' ' || true)
  if [ -z "$SB" ] && have mokutil; then
    case "$(mokutil --sb-state 2>/dev/null || true)" in *"SecureBoot enabled"*) SB=1 ;; *"SecureBoot disabled"*) SB=0 ;; esac
  fi
  LOADED=$(sysk crash_loaded)
  case "$LOADED" in
    1) report PASS crash-loaded "a capture kernel is loaded (kexec_crash_loaded=1)" ;;
    0) report FAIL crash-loaded "no capture kernel loaded (kexec_crash_loaded=0)"
       service_load_fix ;;
    *) report FAIL crash-loaded "kexec_crash_loaded not present: kernel without CRASH_DUMP"
       rebuild_fix ;;
  esac
  case "$LOCKDOWN" in
    integrity|confidentiality)
      if [ "$LOADED" = 1 ]; then
        report PASS lockdown "$LOCKDOWN: capture kernel loaded anyway (kexec_file_load with a trusted signature)"
      else
        report WARN lockdown "$LOCKDOWN: kexec -p must use -s (kexec_file_load) and a kernel signed by a trusted key"
        fix "$P_SERVICE" "make sure the kdump service loads with -s; distribution kernels are signed, custom ones need sbsign + MOK (Chapter 9)"
      fi ;;
    none) report INFO lockdown "none: kexec -p (kexec_load) or kexec -p -s both work" ;;
    *) report INFO lockdown "unknown (no lockdown LSM, or securityfs not readable)" ;;
  esac
  case "$SB" in
    1) report INFO secure-boot "enabled: expect lockdown on most distribution kernels" ;;
    0) report INFO secure-boot "disabled" ;;
    *) if [ -d /sys/firmware/efi ]; then report INFO secure-boot "unknown (no readable efivar, no mokutil)"
       else report INFO secure-boot "not a UEFI boot"; fi ;;
  esac
}
service_load_fix() {
  case "$FAMILY" in
    debian) fix "$P_SERVICE" "${SUDO}systemctl enable --now kdump-tools   # then: ${SUDO}kdump-config show" ;;
    fedora|suse) fix "$P_SERVICE" "${SUDO}systemctl enable --now kdump   # loads the capture kernel at boot" ;;
    nixos) fix "$P_SERVICE" "boot.crashDump.enable = true; nixos-rebuild switch" ;;
    *)
      s=""; [ "$LOCKDOWN" = integrity ] || [ "$LOCKDOWN" = confidentiality ] && s=" -s"
      fix "$P_SERVICE" "${SUDO}kexec -p$s /boot/vmlinuz-$KREL --initrd=/boot/INITRD-$KREL --reuse-cmdline --append='irqpoll nr_cpus=1 reset_devices'"
      fix "$P_SERVICE" "run it at every boot (a systemd unit, OpenRC local.d script or runit service; Chapter 8)" ;;
  esac
}

# --- kdump service --------------------------------------------------------------------------
DUMP_DIR="" DUMP_LEVEL="" DUMP_REMOTE=""
unit_state() { # unit_state UNIT: "enabled/active", or empty without systemd
  have systemctl && [ -d /run/systemd/system ] || return 0
  printf '%s/%s' "$(systemctl is-enabled "$1" 2>/dev/null || true)" "$(systemctl is-active "$1" 2>/dev/null || true)"
}
check_unit() { # check_unit UNIT ENABLE_HINT
  st=$(unit_state "$1")
  case "$st" in
    "") report INFO "$1" "no systemd: start the kdump loader from your init system" ;;
    enabled/active) report PASS "$1" "enabled, active" ;;
    enabled/*) report WARN "$1" "enabled but ${st#*/}"
               fix "$P_SERVICE" "${SUDO}systemctl restart $1; ${SUDO}journalctl -b -u $1" ;;
    /*|not-found/*|*/unknown) report FAIL "$1" "not installed"; fix "$P_TOOLS" "$2" ;;
    *) report FAIL "$1" "${st%/*}, ${st#*/}"; fix "$P_SERVICE" "${SUDO}systemctl enable --now $1" ;;
  esac
}
check_service() {
  section "kdump service ($FAMILY family)"
  case "$FAMILY" in
    debian)
      if [ "$OS_ID" = ubuntu ]; then
        if dpkg-query -W -f='${Status}' linux-crashdump 2>/dev/null | grep -q 'ok installed'; then
          report PASS linux-crashdump "installed (pulls kdump-tools, crash, kexec-tools)"
        else
          report INFO linux-crashdump "not installed (Ubuntu metapackage: kdump-tools + crash + kexec-tools)"
        fi
      fi
      if have kdump-config; then report PASS kdump-config "$(command -v kdump-config)"
      else report FAIL kdump-tools "kdump-config not found"; fix "$P_TOOLS" "$(install_cmd kdump-tools)"; fi
      conf=/etc/default/kdump-tools
      if [ -r "$conf" ]; then
        u=$(getvar "$conf" USE_KDUMP)
        if [ "${u:-0}" = 1 ]; then report PASS USE_KDUMP "1 ($conf)"
        else report FAIL USE_KDUMP "${u:-unset} in $conf: kdump disabled"
             fix "$P_SERVICE" "${SUDO}sed -i 's/^USE_KDUMP=.*/USE_KDUMP=1/' $conf"; fi
        DUMP_DIR=$(getvar "$conf" KDUMP_COREDIR)
        a=$(getvar "$conf" MAKEDUMP_ARGS)
        DUMP_LEVEL=$(printf '%s\n' "${a:--c -d 31}" | sed -n 's/.*-d *\([0-9]*\).*/\1/p')
        [ -z "$(getvar "$conf" SSH)$(getvar "$conf" NFS)" ] || DUMP_REMOTE="$(getvar "$conf" SSH)$(getvar "$conf" NFS)"
      fi
      DUMP_DIR=${DUMP_DIR:-/var/crash}
      check_unit kdump-tools.service "$(install_cmd kdump-tools)"
      if have kdump-config && [ "$UID_NOW" -eq 0 ]; then
        s=$(kdump-config show 2>/dev/null | sed -n 's/^current state: *//p' | head -n 1 || true)
        [ -z "$s" ] || report INFO kdump-config "current state: $s"
      else
        report INFO kdump-config "details: ${SUDO}kdump-config show"
      fi ;;
    fedora)
      if have kdumpctl; then
        p=""; have rpm && p=$(rpm -qf "$(command -v kdumpctl)" 2>/dev/null || true)
        report PASS kdumpctl "$(command -v kdumpctl)${p:+ ($p)}"
      else
        report FAIL kdumpctl "not found"
        fix "$P_TOOLS" "${SUDO}dnf install kdump-utils   # recent Fedora/RHEL 10 (split from kexec-tools); older releases: kexec-tools"
      fi
      conf=/etc/kdump.conf
      if [ -r "$conf" ]; then
        DUMP_DIR=$(sed -n 's/^[ \t]*path[ \t]\{1,\}\([^ \t#]*\).*/\1/p' "$conf" | tail -n 1)
        cc=$(sed -n 's/^[ \t]*core_collector[ \t]\{1,\}//p' "$conf" | tail -n 1)
        DUMP_LEVEL=$(printf '%s\n' "${cc:-makedumpfile -l -d 31}" | sed -n 's/.*-d *\([0-9]*\).*/\1/p')
        DUMP_REMOTE=$(sed -n 's/^[ \t]*\(nfs\|ssh\)[ \t]\{1,\}\([^ \t#]*\).*/\1 \2/p' "$conf" | tail -n 1)
        t=$(sed -n 's/^[ \t]*\(ext[234]\|xfs\|btrfs\|raw\)[ \t]\{1,\}\([^ \t#]*\).*/\1 \2/p' "$conf" | tail -n 1)
        [ -z "$t" ] || report INFO kdump-target "$t (path is relative to that file system)"
      else
        report INFO kdump.conf "$conf not readable or absent"
      fi
      DUMP_DIR=${DUMP_DIR:-/var/crash}
      check_unit kdump.service "${SUDO}dnf install kdump-utils   # or kexec-tools on older releases"
      report INFO kdumpctl "details: ${SUDO}kdumpctl status; size estimate: ${SUDO}kdumpctl estimate" ;;
    suse)
      conf=/etc/sysconfig/kdump
      if [ -r "$conf" ]; then
        report PASS sysconfig "$conf"
        DUMP_DIR=$(getvar "$conf" KDUMP_SAVEDIR)
        DUMP_LEVEL=$(getvar "$conf" KDUMP_DUMPLEVEL)
        case "$DUMP_DIR" in file://*) DUMP_DIR=${DUMP_DIR#file://} ;; *://*) DUMP_REMOTE=$DUMP_DIR ;; esac
      else
        report FAIL sysconfig "$conf missing: kdump package not installed"
        fix "$P_TOOLS" "${SUDO}zypper install kdump yast2-kdump"
      fi
      DUMP_DIR=${DUMP_DIR:-/var/crash}
      check_unit kdump.service "${SUDO}zypper install kdump yast2-kdump"
      report INFO yast2-kdump "configure with: ${SUDO}yast2 kdump; size: ${SUDO}kdumptool calibrate" ;;
    nixos)
      report INFO nixos "declarative: boot.crashDump.enable = true; in configuration.nix (check the NixOS options search)"
      DUMP_DIR=/var/crash ;;
    *)
      report INFO service "$FAMILY: no standard kdump service; load the capture kernel yourself (Chapter 8)"
      note "boot: kexec -p [-s] KERNEL --initrd=CAPTURE_INITRD --append='... irqpoll nr_cpus=1 reset_devices'"
      note "capture initramfs: makedumpfile -c -d 31 /proc/vmcore /var/crash/vmcore (or cp), then reboot -f"
      DUMP_DIR=/var/crash ;;
  esac
}

# --- tools ----------------------------------------------------------------------------------
check_tools() {
  section tools
  tool() { # tool NAME SEVERITY PURPOSE
    if p=$(command -v "$1" 2>/dev/null); then report PASS "$1" "$p"; return 0; fi
    report "$2" "$1" "not found: $3"
    pk=$(pkg "$1")
    if [ -n "$pk" ]; then fix "$P_TOOLS" "$(install_cmd "$pk")"
    else fix "$P_TOOLS" "not packaged on $FAMILY: build $1 from source (scripts/kexec-tools-build.sh --makedumpfile)"; fi
  }
  tool kexec WARN "loads the capture kernel (kexec -p)"
  tool makedumpfile WARN "filters and compresses /proc/vmcore (dump levels, -c/-l/-z)"
  tool crash INFO "analyzes the dump (needs a vmlinux with debug info)"
  tool vmcore-dmesg INFO "extracts the kernel log from a vmcore (kexec-tools)"
}

# --- dump target ----------------------------------------------------------------------------
check_target() {
  section "dump target"
  [ -z "$TARGET" ] || { DUMP_DIR=$TARGET; DUMP_REMOTE=""; }
  [ -n "$DUMP_DIR" ] || DUMP_DIR=/var/crash
  if [ -n "$DUMP_REMOTE" ]; then
    report INFO target "remote: $DUMP_REMOTE (free space and reachability not checked here)"
    return 0
  fi
  if [ -d "$DUMP_DIR" ]; then report PASS target "$DUMP_DIR exists"
  else
    report WARN target "$DUMP_DIR does not exist"
    fix "$P_TARGET" "${SUDO}mkdir -p $DUMP_DIR && ${SUDO}chmod 700 $DUMP_DIR"
  fi
  d=$DUMP_DIR; while [ ! -d "$d" ]; do d=$(dirname "$d"); done
  avail_kb=$(df -Pk "$d" 2>/dev/null | awk 'NR == 2 { print $4 }')
  avail=$(( ${avail_kb:-0} * 1024 ))
  lvl=${DUMP_LEVEL:-31}
  # Estimate: level 31 drops zero, cache, user and free pages, so the dump
  # holds about the kernel's own memory; level 0 copies all of RAM.
  free_kb=$(mem_kb MemFree) cached_kb=$(mem_kb Cached) buf_kb=$(mem_kb Buffers) anon_kb=$(mem_kb AnonPages)
  case "$lvl" in
    31|*[!0-9]*) est_kb=$((RAM_KB - free_kb - cached_kb - buf_kb - anon_kb)) ;;
    0) est_kb=$RAM_KB ;;
    *) est_kb=$((RAM_KB - free_kb)) ;;
  esac
  [ "$est_kb" -gt 0 ] || est_kb=$((RAM_KB / 10))
  est=$((est_kb * 1024))
  report INFO dump-level "makedumpfile -d $lvl$( [ -n "$DUMP_LEVEL" ] || echo ' (assumed)'): estimated dump size about $(human "$est") before compression"
  note "estimate from /proc/meminfo now; it varies with the load at crash time"
  if [ "$avail" -le 0 ]; then
    report INFO free-space "unknown (df failed on $d)"
  elif [ "$avail" -lt "$est" ]; then
    report WARN free-space "$(human "$avail") free on $d < estimated dump $(human "$est")"
    fix "$P_TARGET" "free space on $d, or point the dump directory to a larger file system (or a remote target)"
  elif [ "$avail" -lt "$RAM" ]; then
    report PASS free-space "$(human "$avail") free on $d (>= estimate; a full unfiltered dump would need up to $(human "$RAM"))"
  else
    report PASS free-space "$(human "$avail") free on $d (>= RAM, even an unfiltered dump fits)"
  fi
}

# --- supporting settings --------------------------------------------------------------------
check_settings() {
  section "panic and sysrq settings"
  p=$(rd /proc/sys/kernel/panic)
  report INFO kernel.panic "${p:-?}: seconds before reboot after a panic in the capture kernel too (0 = hang); kdump runs before this timer"
  o=$(rd /proc/sys/kernel/panic_on_oops)
  case "$o" in
    1) report PASS kernel.panic_on_oops "1: an oops panics and triggers kdump" ;;
    0) report WARN kernel.panic_on_oops "0: an oops does not panic, so kdump captures nothing"
       fix "$P_TUNE" "echo 'kernel.panic_on_oops = 1' | ${SUDO}tee /etc/sysctl.d/90-kdump.conf; ${SUDO}sysctl --system" ;;
    *) report INFO kernel.panic_on_oops "not readable" ;;
  esac
  s=$(rd /proc/sys/kernel/sysrq)
  report INFO kernel.sysrq "${s:-?}: affects the keyboard only; /proc/sysrq-trigger works for root regardless"
  for n in panic_on_warn hung_task_panic softlockup_panic hardlockup_panic unknown_nmi_panic panic_on_unrecovered_nmi; do
    v=$(rd "/proc/sys/kernel/$n")
    [ -z "$v" ] || printf '%s=%s ' "$n" "$v"
  done > "$TMP/panics"
  [ ! -s "$TMP/panics" ] || report INFO panic-triggers "$(cat "$TMP/panics")(1 = that event panics and is dumped)"
}

# --- summary --------------------------------------------------------------------------------
VERDICT=""
summary() {
  if [ "$NFAIL" -gt 0 ] || { [ "$STRICT" = 1 ] && [ "$NWARN" -gt 0 ]; }; then VERDICT="NOT READY"; else VERDICT=READY; fi
  printf '\n%sSummary:%s %d PASS, %d WARN, %d FAIL, %d INFO\n' "$C_BOLD" "$C_OFF" "$NPASS" "$NWARN" "$NFAIL" "$NINFO"
  [ "$VERDICT" = READY ] && c=$C_PASS || c=$C_FAIL
  printf '%sVerdict: %s%s%s\n' "$C_BOLD" "$c" "$VERDICT" "$C_OFF"
  awk -F'\t' '$1 == "R" && ($3 == "WARN" || $3 == "FAIL") { bad[$2] = $4 }
              $1 == "F" && ($2 in bad) { print $3 "\t" $2 "\t" bad[$2] "\t" $4 }' "$REC" |
    sort -s -t "$TAB" -k1,1n -k2,2n > "$TMP/steps"
  if [ -s "$TMP/steps" ]; then
    printf '\nNext steps (in order):\n'
    awk -F'\t' '
      { if (seen[$4]++) next
        if ($2 != last) { n++; printf "%2d. [%s]\n", n, $3; last = $2 }
        printf "      %s\n", $4 }
      END { printf "%2d. reboot if crashkernel= changed, re-run this check, then test in a maintenance window:\n", n + 1
            printf "      sudo kdump-check.sh --test --yes\n" }' "$TMP/steps"
  elif [ "$VERDICT" = READY ]; then
    printf '\nNext step: test in a maintenance window (the machine crashes and reboots):\n  sudo %s --test --yes\n' "$PROG"
  fi
}

# --- test crash -----------------------------------------------------------------------------
test_crash() {
  printf '\n'
  [ "$UID_NOW" -eq 0 ] || die "--test: refused, must run as root (writes /proc/sysrq-trigger)"
  [ "$VERDICT" = READY ] || die "--test: refused, kdump is NOT READY (fix the FAIL lines first)"
  [ -w /proc/sysrq-trigger ] || die "--test: refused, /proc/sysrq-trigger missing (CONFIG_MAGIC_SYSRQ) or not writable"
  printf '*** kdump test: this machine will PANIC in 5 seconds (sysrq-c). ***\n'
  printf '*** The capture kernel should boot, save the dump and reboot.    ***\n'
  printf '*** Press Ctrl-C now to abort.                                   ***\n'
  for i in 5 4 3 2 1; do printf '%s... ' "$i"; sleep 1; done
  printf '\n'
  sync
  echo c > /proc/sysrq-trigger
  sleep 5
  die "--test: still running after sysrq-c (crash not triggered?)"
}

# --- main -----------------------------------------------------------------------------------
[ "$QUIET" = 1 ] ||
  printf '%s%s%s on %s, kernel %s, %s family%s\n' "$C_BOLD" "$PROG" "$C_OFF" "$(uname -n)" "$KREL" "$FAMILY" \
    "$( [ "$UID_NOW" -eq 0 ] || echo ' (not root: some details hidden)')"
check_kernel
check_reserve
check_capture
check_service
check_tools
check_target
check_settings
summary
[ "$TEST" = 0 ] || test_crash
[ "$VERDICT" = READY ]
