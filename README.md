# Loading a Linux Kernel Without Rebooting: kexec

A modern technical guide to `kexec`, the Linux mechanism that boots a new
kernel directly from the running one, skipping firmware and boot loader. It
covers fast reboots, kdump crash capture, signatures and lockdown, boot
loaders built on kexec, live update (KHO), testing and troubleshooting, plus
tested helper scripts.

The guide covers every major distribution family:

- Debian / Ubuntu / Linux Mint
- Fedora / RHEL / CentOS Stream / AlmaLinux / Rocky
- openSUSE / SLES
- Gentoo
- Arch
- Alpine, Void, NixOS and others

It is the 2026 edition of Thierry GAYET's French article *Chargez un noyau
Linux sans reboot avec kexec* (2013), translated into US technical English,
then fully reviewed, modernized and expanded. Reference versions: Linux
7.3.7, kexec-tools 2.0.32.

Companion guide: [Building the Linux Kernel from Sources](../build-linux-kernel-from-sources).

## Contents

| Path | Description |
|---|---|
| [`docs/loading-kernel-linux-using-kexec.md`](docs/loading-kernel-linux-using-kexec.md) | Guide source (pandoc Markdown) |
| [`docs/loading-kernel-linux-using-kexec.pdf`](docs/loading-kernel-linux-using-kexec.pdf) | Rendered guide (A4) |
| `docs/diagrams/*.dot` | Figures: workflows, flowcharts, sequence diagrams (Graphviz) |
| `docs/style.css`, `docs/build-pdf.sh` | Print stylesheet and Markdown → PDF build script |
| `docs/fr/` | Original French article (2013) |
| [`scripts/`](scripts/) | Helper scripts (see below) |
| [`configs/fragments/`](configs/fragments/) | Kconfig fragments: kexec, kdump, capture kernel, secure kexec, KHO |

## Guide outline

1. Introduction and workflow
2. Concepts and history
3. Kernel configuration for kexec and kdump
4. Getting kexec-tools, makedumpfile and crash
5. Using kexec
6. kexec and the init system
7. Inside kexec: how a kernel replaces itself
8. kdump: capturing crash dumps with kexec
9. Security: signatures, lockdown and Secure Boot
10. Boot loaders and network boot built on kexec
11. Use cases: fast reboot, live update and beyond
12. Testing kexec and kdump in QEMU and CI
13. Troubleshooting
14. References

Annexes: A. repository scripts, B. distribution cheat sheet, C. Kconfig
fragments, D. glossary, E. map of the Linux kernel documentation by chapter.

## Scripts

All scripts are POSIX `sh` and clean under shellcheck. Each one documents
itself with `--help`.

| Script | Role |
|---|---|
| `scripts/kexec-reboot.sh` | Choose a kernel (`--default` from BLS/grubby/newest, `--release`, `--kernel`, `--uki`), run preflight checks (config, sysctls, lockdown, Secure Boot, signatures), load it with `kexec -s`/`-c` chosen automatically, then reboot through `systemctl kexec` or a guarded `kexec -e`; `--status`, `--unload`, dry run with `-n` |
| `scripts/kdump-check.sh` | kdump readiness check: kernel config, `crashkernel=` syntax and size, capture kernel loaded, distribution service, makedumpfile/crash, dump target space, sysctls, lockdown; PASS/WARN/FAIL with FIX commands per distribution, READY/NOT READY verdict; `--test --yes` triggers a test crash |
| `scripts/kexec-qemu-test.sh` | Boot a kernel in QEMU/KVM with a generated BusyBox initramfs, kexec into a second kernel, crash into a kdump capture kernel and read `/proc/vmcore` (optionally save it), or try kexec jump; PASS/FAIL with timings; never runs kexec on the host |
| `scripts/kexec-tools-build.sh` | Fetch kexec-tools from kernel.org, verify `sha256sums.asc` (kernel.org autosigner) and the `.tar.sign` (pinned Simon Horman key), build native, cross or static; `--makedumpfile` adds makedumpfile (upstream ships no signature) |

`tests/selftest.sh` (run by `make test`) exercises the scripts without root,
network or QEMU, using a stub `kexec` and a fake `/boot`.

```sh
scripts/kexec-tools-build.sh --static --prefix /usr --destdir /tmp/kt-root
scripts/kexec-qemu-test.sh -k ~/src/build/arch/x86/boot/bzImage -x /tmp/kt-root/usr/sbin/kexec -M all
scripts/kexec-reboot.sh --status
scripts/kexec-reboot.sh --default -n           # print the plan
sudo scripts/kexec-reboot.sh --default --exec --yes
scripts/kdump-check.sh
```

## Building the guide

```sh
make            # docs/loading-kernel-linux-using-kexec.pdf
make lint       # shellcheck
make test       # quick self-tests of the scripts (no network, no root)
```

`docs/build-pdf.sh` renders the Graphviz diagrams, expands the
`<!-- include-code: LANG PATH -->` lines (so Annexes A and C always show the
current scripts and fragments), converts the Markdown to HTML with pandoc and
prints it to an A4 PDF with headless Chrome (or WeasyPrint).

Requirements: `pandoc`, `graphviz`, `google-chrome` / `chromium` (>= 131 for
page numbers) or `weasyprint`, DejaVu fonts.

## Author

Thierry GAYET. English 2026 edition, reviewed and completed. The original
French article is in `docs/fr/`.
