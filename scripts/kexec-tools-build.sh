#!/bin/sh
# kexec-tools-build.sh - fetch, verify and build kexec-tools (and optionally
# makedumpfile) from upstream sources, natively or for another architecture.
#
# kexec-tools comes from https://www.kernel.org/pub/linux/utils/kernel/kexec/.
# Before anything is built, the tarball is checked twice:
#   1. sha256sums.asc: its clear-text signature (kernel.org autosigner,
#      B8868C80BA62A1FFFAF5FDA9632D3A06589DA6B1), then the SHA-256 of the
#      tarball (grep + sha256sum -c);
#   2. kexec-tools-X.Y.Z.tar.sign: a detached signature over the
#      decompressed tar, which must come from the pinned maintainer key
#      (Simon Horman, E27CD9A1F5ACC2FF4BFE7285D7CF64696A374FBE).
# Keys are fetched into an isolated, temporary GnuPG home (WKD first, then
# keyserver.ubuntu.com, then keys.openpgp.org) and accepted only by their
# pinned fingerprints: your personal keyring is never touched.
#
# makedumpfile (--makedumpfile) comes from the GitHub release tag of
# https://github.com/makedumpfile/makedumpfile. Upstream publishes no
# tarball signature and no checksums (only GPG-signed git tags), so the
# downloaded archive cannot be verified here: a warning is printed.
#
# Usage:
#   kexec-tools-build.sh [options]
#
# Options:
#   -v, --version VER       kexec-tools version: latest (default) or X.Y.Z
#   -s, --static            link statically (for initramfs and test guests)
#   -x, --cross PREFIX      cross-compile with PREFIX (e.g. aarch64-linux-gnu-;
#                           mapped to --host=aarch64-linux-gnu)
#   -p, --prefix DIR        installation prefix (default /usr/local)
#   -d, --destdir DIR       stage the installation in DIR (DESTDIR=); without
#                           it, PREFIX must be writable
#   -w, --workdir DIR       download and build directory (default: current dir)
#   -j, --jobs N            parallel make jobs (default: number of CPUs)
#   -m, --makedumpfile      also fetch and build makedumpfile
#       --makedumpfile-version VER
#                           makedumpfile release tag: latest (default) or X.Y.Z
#       --no-verify         skip verification (strongly discouraged)
#       --no-install        build only, do not run "make install"
#   -h, --help              show this help
#
# Exit codes: 0 success, 1 failure (download, verification, build), 2 usage
# error.
#
# Requirements: curl or wget, xz, tar, gpg and sha256sum (verification), a C
# compiler and make; for makedumpfile: libdw/libelf (elfutils), zlib, bzip2
# and liblzma development files (static archives for --static).
#
# Examples:
#   kexec-tools-build.sh --static --prefix /usr --destdir /tmp/kt-root
#   kexec-tools-build.sh --version 2.0.32 --static --no-install
#   kexec-tools-build.sh --cross aarch64-linux-gnu- --static --destdir /tmp/kt-arm64
#   kexec-tools-build.sh --makedumpfile --prefix "$HOME/.local"

set -eu

PROG=kexec-tools-build.sh
KT_URL=https://www.kernel.org/pub/linux/utils/kernel/kexec
KT_FPR=E27CD9A1F5ACC2FF4BFE7285D7CF64696A374FBE
KT_UID=horms@kernel.org
AS_FPR=B8868C80BA62A1FFFAF5FDA9632D3A06589DA6B1
AS_UID=autosigner@kernel.org
KEYSERVERS="hkps://keyserver.ubuntu.com hkps://keys.openpgp.org"
MDF_REPO=makedumpfile/makedumpfile
MDF_API=https://api.github.com/repos/$MDF_REPO/releases/latest

usage() { sed -n '2,/^$/{s/^# \{0,1\}//;p}' "$0"; }
die() { printf '%s: %s\n' "$PROG" "$*" >&2; exit 1; }
die_usage() { printf '%s: %s\n' "$PROG" "$*" >&2; printf "Try '%s --help'.\n" "$PROG" >&2; exit 2; }
info() { printf '==> %s\n' "$*"; }
warn() { printf '%s: WARNING: %s\n' "$PROG" "$*" >&2; }
have() { command -v "$1" >/dev/null 2>&1; }
need_arg() { [ "$1" -ge 2 ] || die_usage "$2 needs an argument"; }
ncpus() { getconf _NPROCESSORS_ONLN 2>/dev/null || nproc 2>/dev/null || echo 2; }

VERSION=latest STATIC=0 CROSS="" PREFIX=/usr/local DESTDIR="" WORKDIR=. JOBS=""
MDF=0 MDF_VERSION=latest VERIFY=1 INSTALL=1

while [ "$#" -gt 0 ]; do
  case "$1" in
    -v|--version)   need_arg "$#" "$1"; VERSION=$2; shift ;;
    -s|--static)    STATIC=1 ;;
    -x|--cross)     need_arg "$#" "$1"; CROSS=$2; shift ;;
    -p|--prefix)    need_arg "$#" "$1"; PREFIX=$2; shift ;;
    -d|--destdir)   need_arg "$#" "$1"; DESTDIR=$2; shift ;;
    -w|--workdir)   need_arg "$#" "$1"; WORKDIR=$2; shift ;;
    -j|--jobs)      need_arg "$#" "$1"; JOBS=$2; shift ;;
    -j[0-9]*)       JOBS=${1#-j} ;;
    -m|--makedumpfile) MDF=1 ;;
    --makedumpfile-version) need_arg "$#" "$1"; MDF_VERSION=$2; MDF=1; shift ;;
    --no-verify)    VERIFY=0 ;;
    --no-install)   INSTALL=0 ;;
    -h|--help)      usage; exit 0 ;;
    *)              die_usage "unknown argument '$1'" ;;
  esac
  shift
done

case "$VERSION" in latest|[0-9]*.[0-9]*) ;; *) die_usage "--version: latest or X.Y.Z" ;; esac
case "$MDF_VERSION" in latest|[0-9]*.[0-9]*) ;; *) die_usage "--makedumpfile-version: latest or X.Y.Z" ;; esac
[ -n "$JOBS" ] || JOBS=$(ncpus)
case "$JOBS" in ''|*[!0-9]*) die_usage "--jobs must be a number" ;; esac
case "$PREFIX" in /*) ;; *) die_usage "--prefix must be an absolute path" ;; esac
case "$CROSS" in ''|*-) ;; *) die_usage "--cross: PREFIX ends with '-' (e.g. aarch64-linux-gnu-)" ;; esac

for t in tar xz make; do have "$t" || die "$t is required"; done
CC=${CROSS}gcc
have "$CC" || die "compiler $CC not found${CROSS:+ (install the cross toolchain)}"
if [ "$VERIFY" = 1 ]; then
  have gpg || die "gpg is required for verification (or --no-verify, not recommended)"
  have sha256sum || die "sha256sum is required for verification"
fi
if [ "$INSTALL" = 1 ] && [ -z "$DESTDIR" ]; then
  t=$PREFIX
  while [ ! -d "$t" ]; do t=$(dirname "$t"); done
  [ -w "$t" ] || die "$PREFIX is not writable: use --destdir DIR (staged install), --prefix or --no-install"
fi

mkdir -p "$WORKDIR"
WORKDIR=$(cd "$WORKDIR" && pwd)
[ -z "$DESTDIR" ] || { mkdir -p "$DESTDIR"; DESTDIR=$(cd "$DESTDIR" && pwd); }

# fetch URL [OUTPUT]
fetch() {
  if have curl; then
    if [ "$#" -ge 2 ]; then curl -fsSL --retry 3 -o "$2" "$1"; else curl -fsSL --retry 3 "$1"; fi
  elif have wget; then
    if [ "$#" -ge 2 ]; then wget -q -O "$2" "$1"; else wget -q -O - "$1"; fi
  else
    die "curl or wget is required"
  fi
}

GNUPG_TMP=""
# shellcheck disable=SC2329  # invoked through trap
cleanup() { [ -n "$GNUPG_TMP" ] && rm -rf "$GNUPG_TMP"; return 0; }
trap cleanup EXIT INT TERM

# --- resolve the version -------------------------------------------------------------
if [ "$VERSION" = latest ]; then
  VERSION=$(fetch "$KT_URL/" | sed -n 's/.*href="kexec-tools-\([0-9][0-9.]*[0-9]\)\.tar\.xz".*/\1/p' |
            sort -t. -k1,1n -k2,2n -k3,3n | tail -n 1) || true
  [ -n "$VERSION" ] || die "cannot find the latest version in $KT_URL/"
  info "latest kexec-tools release: $VERSION"
fi
name=kexec-tools-$VERSION
tarball=$name.tar.xz
src=$WORKDIR/$name

# --- download and verify ----------------------------------------------------------------
info "downloading $KT_URL/$tarball"
fetch "$KT_URL/$tarball" "$WORKDIR/$tarball.part" || die "download failed: $KT_URL/$tarball"
mv -f "$WORKDIR/$tarball.part" "$WORKDIR/$tarball"

# check_sig STATUS-TEXT WHAT FPR : require a good signature by key FPR
check_sig() {
  case "$1" in *"[GNUPG:] VALIDSIG "*) ;; *)
    printf '%s\n' "$1" | grep -E 'BADSIG|ERRSIG|NO_PUBKEY|EXPKEYSIG|REVKEYSIG' >&2 || true
    die "$2: bad or unknown signature" ;;
  esac
  fpr=$(printf '%s\n' "$1" | sed -n 's/^\[GNUPG:\] VALIDSIG [0-9A-F]* .* \([0-9A-F]*\)$/\1/p' | head -n 1)
  who=$(printf '%s\n' "$1" | sed -n 's/^\[GNUPG:\] GOODSIG [0-9A-F]* //p' | head -n 1)
  [ "$fpr" = "$3" ] || die "$2: signed by $fpr, not by the pinned key $3"
  printf '    good signature: %s\n    primary key:    %s\n' "$who" "$fpr"
}

if [ "$VERIFY" = 1 ]; then
  fetch "$KT_URL/$name.tar.sign" "$WORKDIR/$name.tar.sign" || die "download failed: $name.tar.sign"
  fetch "$KT_URL/sha256sums.asc" "$WORKDIR/sha256sums.asc" || die "download failed: sha256sums.asc"

  GNUPG_TMP=$(mktemp -d)
  chmod 700 "$GNUPG_TMP"
  GNUPGHOME=$GNUPG_TMP
  export GNUPGHOME
  # get_key UID FPR : WKD by user ID, then the keyservers by fingerprint
  get_key() {
    info "fetching key $2 ($1)"
    if gpg --batch --quiet --auto-key-locate clear,nodefault,wkd --locate-keys "$1" >/dev/null 2>&1 &&
       gpg --batch --list-keys "$2" >/dev/null 2>&1; then
      printf '    from WKD\n'
      return 0
    fi
    for ks in $KEYSERVERS; do
      if gpg --batch --quiet --keyserver "$ks" --recv-keys "$2" >/dev/null 2>&1 &&
         gpg --batch --list-keys "$2" >/dev/null 2>&1; then
        printf '    from %s (WKD gave no key with this fingerprint)\n' "$ks"
        return 0
      fi
    done
    die "could not fetch key $2 (network, WKD, keyservers)"
  }
  get_key "$AS_UID" "$AS_FPR"
  get_key "$KT_UID" "$KT_FPR"

  info "checking the signature of sha256sums.asc"
  st=$(gpg --batch --status-fd 1 --verify "$WORKDIR/sha256sums.asc" 2>/dev/null || true)
  check_sig "$st" sha256sums.asc "$AS_FPR"
  info "checking SHA-256 of $tarball"
  grep -E "^[0-9a-f]{64}  $tarball\$" "$WORKDIR/sha256sums.asc" > "$WORKDIR/$tarball.sha256" ||
    die "$tarball is not listed in sha256sums.asc"
  (cd "$WORKDIR" && sha256sum -c "$tarball.sha256") | sed 's/^/    /'
  (cd "$WORKDIR" && sha256sum -c --status "$tarball.sha256") || die "SHA-256 mismatch for $tarball"
  info "checking the developer signature (over the decompressed tar)"
  st=$(xz -dc "$WORKDIR/$tarball" | gpg --batch --status-fd 1 --verify "$WORKDIR/$name.tar.sign" - 2>/dev/null || true)
  check_sig "$st" "$name.tar.sign" "$KT_FPR"
  rm -f "$WORKDIR/$tarball.sha256"
else
  warn "verification disabled (--no-verify)"
fi

# --- build kexec-tools ---------------------------------------------------------------------
info "extracting $tarball"
rm -rf "$src"
tar -C "$WORKDIR" -xJf "$WORKDIR/$tarball"
[ -d "$src" ] || die "$tarball did not extract to $src"

set -- --prefix="$PREFIX"
if [ -n "$CROSS" ]; then
  set -- "$@" --host="${CROSS%-}"
fi
ldflags=""
[ "$STATIC" = 0 ] || ldflags="-static"
info "configuring $name (prefix $PREFIX${CROSS:+, host ${CROSS%-}}${ldflags:+, static})"
(cd "$src" && CC=$CC LDFLAGS="$ldflags" ./configure "$@") > "$WORKDIR/$name-configure.log" 2>&1 ||
  { tail -n 20 "$WORKDIR/$name-configure.log" >&2; die "configure failed (log: $WORKDIR/$name-configure.log)"; }
info "building with -j$JOBS"
make -C "$src" -j"$JOBS" > "$WORKDIR/$name-make.log" 2>&1 ||
  { tail -n 20 "$WORKDIR/$name-make.log" >&2; die "make failed (log: $WORKDIR/$name-make.log)"; }
for b in kexec vmcore-dmesg; do
  [ -x "$src/build/sbin/$b" ] || die "missing build/sbin/$b after the build"
done
if have file; then file "$src/build/sbin/kexec" | sed "s|^$src/||; s/^/    /"; fi
if [ -z "$CROSS" ]; then printf '    %s\n' "$("$src/build/sbin/kexec" --version 2>&1)"; fi

if [ "$INSTALL" = 1 ]; then
  info "installing into ${DESTDIR}${PREFIX}"
  make -C "$src" install DESTDIR="$DESTDIR" > "$WORKDIR/$name-install.log" 2>&1 ||
    { tail -n 20 "$WORKDIR/$name-install.log" >&2; die "make install failed"; }
fi

# --- makedumpfile ------------------------------------------------------------------------
if [ "$MDF" = 1 ]; then
  if [ "$MDF_VERSION" = latest ]; then
    MDF_VERSION=$(fetch "$MDF_API" | sed -n 's/^ *"tag_name": *"\([^"]*\)".*/\1/p' | head -n 1) || true
    [ -n "$MDF_VERSION" ] || die "cannot read the latest makedumpfile release from $MDF_API"
    info "latest makedumpfile release: $MDF_VERSION"
  fi
  mname=makedumpfile-$MDF_VERSION
  murl=https://github.com/$MDF_REPO/archive/refs/tags/$MDF_VERSION.tar.gz
  info "downloading $murl"
  fetch "$murl" "$WORKDIR/$mname.tar.gz" || die "download failed: $murl"
  warn "makedumpfile publishes no signed tarball or checksums: $mname.tar.gz is NOT verified"
  printf '    (its git tags are GPG-signed: verify with "git verify-tag %s" in a clone)\n' "$MDF_VERSION" >&2
  printf '    sha256 %s\n' "$(sha256sum "$WORKDIR/$mname.tar.gz" | cut -d' ' -f1)"
  rm -rf "${WORKDIR:?}/$mname"
  tar -C "$WORKDIR" -xzf "$WORKDIR/$mname.tar.gz"
  [ -d "$WORKDIR/$mname" ] || die "$mname.tar.gz did not extract to $WORKDIR/$mname"
  # makedumpfile's Makefile: TARGET selects the arch, LINKTYPE=static links statically
  set -- CC="$CC"
  if [ -n "$CROSS" ]; then
    case "$CROSS" in
      aarch64-*) set -- "$@" TARGET=aarch64 ;;
      x86_64-*) set -- "$@" TARGET=x86_64 ;;
      riscv64-*) set -- "$@" TARGET=riscv64 ;;
      powerpc64*|ppc64*) set -- "$@" TARGET=ppc64 ;;
      s390x-*) set -- "$@" TARGET=s390x ;;
      *) warn "unknown makedumpfile TARGET for $CROSS: letting the Makefile guess" ;;
    esac
  fi
  [ "$STATIC" = 0 ] || set -- "$@" LINKTYPE=static
  info "building $mname${ldflags:+ (static)}"
  make -C "$WORKDIR/$mname" -j"$JOBS" "$@" > "$WORKDIR/$mname-make.log" 2>&1 ||
    { tail -n 20 "$WORKDIR/$mname-make.log" >&2
      die "makedumpfile build failed (needs elfutils libdw/libelf, zlib, bzip2, liblzma dev files; log: $WORKDIR/$mname-make.log)"; }
  [ -x "$WORKDIR/$mname/makedumpfile" ] || die "makedumpfile binary missing after the build"
  if have file; then file "$WORKDIR/$mname/makedumpfile" | sed "s|^$WORKDIR/||; s/^/    /"; fi
  if [ "$INSTALL" = 1 ]; then
    info "installing makedumpfile into ${DESTDIR}${PREFIX}/sbin"
    mkdir -p "${DESTDIR}${PREFIX}/sbin" "${DESTDIR}${PREFIX}/share/man/man8" "${DESTDIR}${PREFIX}/share/man/man5"
    cp "$WORKDIR/$mname/makedumpfile" "${DESTDIR}${PREFIX}/sbin/"
    [ ! -f "$WORKDIR/$mname/makedumpfile.8" ] || cp "$WORKDIR/$mname/makedumpfile.8" "${DESTDIR}${PREFIX}/share/man/man8/"
    [ ! -f "$WORKDIR/$mname/makedumpfile.conf.5" ] || cp "$WORKDIR/$mname/makedumpfile.conf.5" "${DESTDIR}${PREFIX}/share/man/man5/"
  fi
fi

info "done: binaries in $src/build/sbin"
[ "$INSTALL" = 0 ] || printf '    installed under %s\n' "${DESTDIR}${PREFIX}"
