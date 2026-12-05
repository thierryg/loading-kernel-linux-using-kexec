---
title: "Loading a Linux Kernel Without Rebooting: kexec"
subtitle: "A modern, professional guide for Debian, Ubuntu, Linux Mint, Fedora, RHEL, openSUSE, Gentoo, Arch and other distributions: fast reboot, kdump, signatures and lockdown, boot loaders, live update, testing and troubleshooting"
author: "Thierry GAYET"
date: "December 2026 edition (Linux 7.3, kexec-tools 2.0.32)"
lang: en-US
---

# 1. Introduction and Workflow

Most people reboot to switch to a new kernel. The firmware runs its
self-tests and trains the memory again. It initializes every option ROM,
storage controller and network card. Then the boot loader runs, and only
then does the kernel you wanted start. On a laptop that takes a few seconds.
On a large server with terabytes of RAM, RAID controllers and many PCIe
devices, the firmware alone can take several minutes. **kexec** removes
that part. The running Linux kernel loads a second kernel into memory, shuts
itself down cleanly, and jumps straight into the new kernel's entry point. The
firmware and the boot loader never run.

This guide covers kexec in depth, as it exists in December 2026:
- the system calls and the `kexec-tools` user interface;
- how a kernel replaces itself, down to the relocation stub and purgatory;
- kdump, the crash-dump facility built on top of kexec;
- signature verification, lockdown and Secure Boot;
- boot loaders and network boot built on kexec, and live update;
- testing all of this safely in QEMU.

It replaces the author's 2013 French-language article on loading a new Linux
kernel "hot" with kexec (kernel 3.8, Ubuntu 12.04 "precise"). This edition keeps that
article's structure and intent and corrects what has changed since.

## 1.1 What kexec Is and Why It Exists

kexec ("kernel execute") is a Linux mechanism that boots a new kernel from
the currently running one, without going through the platform firmware. It
has two halves:

- **Kernel support.** Two system calls, `kexec_load(2)` and
  `kexec_file_load(2)`, stage a new kernel image in memory. The
  `reboot(2)` command `LINUX_REBOOT_CMD_KEXEC` then transfers control to it.
  The Kconfig options are `CONFIG_KEXEC` and `CONFIG_KEXEC_FILE` (Chapter 3).
- **User space.** The `kexec` command from **kexec-tools** loads, unloads and
  executes images. Service managers wrap it, as in `systemctl kexec`, and so
  do crash-dump tools such as `kdump-tools` and `kdumpctl`.

kexec exists for four reasons:

1. **Faster reboots.** Kernel updates, configuration tests and maintenance
   reboots skip the firmware. The time saved is often large on servers
   (Chapter 11).
2. **Crash dumps.** kdump loads a *capture kernel* in advance into memory
   that the running kernel never uses. On a panic, kexec jumps into it
   without a reset, so the RAM of the crashed kernel is still intact and can
   be saved as `/proc/vmcore` (Chapter 8).
3. **Linux as a boot loader.** Petitboot, LinuxBoot/u-root and similar
   projects boot a small Linux kernel from flash. They use it to find,
   verify and kexec the real operating system (Chapter 10).
4. **Live update.** Kexec HandOver (KHO) and the Live Update Orchestrator
   (LUO) carry selected memory and device state across a kexec. A hypervisor
   host can then update its kernel while virtual machines keep their memory
   (Chapter 11).

The 2013 article presented kexec mainly as a way to "test a kernel without
rebooting". That is still a valid use. But the terms "hot" or "without
rebooting" can mislead: kexec *is* a reboot. User space stops, the kernel
shuts down, and a new kernel starts from scratch. What is skipped is the
firmware and the boot loader, not the operating system's own shutdown and
startup. The next section makes this precise.

## 1.2 What kexec Skips, and What It Does Not

A kexec reboot skips:

- **Firmware initialization:** BIOS or UEFI POST, memory training and
  testing, CPU microcode loading by the firmware, and the option ROMs of
  RAID, HBA, network and graphics cards. On servers, the baseboard management
  controller (BMC) also adds delays.
- **The boot menu and the boot loader:** shim, GRUB 2, systemd-boot, or the
  firmware boot manager. Their timeouts are skipped too.
- **The UEFI boot services phase.** The firmware is not re-entered. Two
  consequences follow (Section 2.8). First, the new kernel inherits the EFI
  runtime mappings of the first boot. Second, the TPM PCRs are not reset.

A kexec reboot does **not** skip:

- **The orderly shutdown of user space.** With `systemctl kexec`, systemd
  stops services, unmounts file systems and syncs disks, exactly as for
  `systemctl reboot`. The only difference is the final step (Chapter 6).
  Running `kexec -e` directly skips this part, which is why the guide
  discourages it.
- **The kernel's own shutdown.** For a normal kexec, `kernel_kexec()` in
  `kernel/kexec_core.c` calls `kernel_restart_prepare("kexec reboot")`. That
  function runs the reboot notifiers and `device_shutdown()`. It then moves
  to the boot CPU, runs `syscore_shutdown()` and `machine_shutdown()`, and
  only then calls `machine_kexec()`. Drivers get their `.shutdown()` callback,
  as they do on a normal reboot.
- **The new kernel's initialization.** The target kernel decompresses
  itself, sets up memory management, probes every device, runs its
  initramfs and starts init. kexec saves firmware time, not kernel boot
  time.

> **Note:** The 2013 article listed the steps that kexec skips: firmware,
> hardware tests, the boot loader. That list is still right. What it did not
> say is that devices are *not* reset by firmware after a kexec. The new
> kernel finds them as the old kernel's drivers left them. This is the most
> common source of kexec failures (Section 2.8, Chapter 13).

## 1.3 Audience and Prerequisites

This guide is for:

- system administrators who want faster maintenance reboots or reliable crash
  dumps on Debian, Ubuntu, Linux Mint, Fedora, RHEL and its rebuilds
  (CentOS Stream, AlmaLinux, Rocky Linux), openSUSE/SLES, Gentoo, Arch,
  Alpine, Void and NixOS;
- kernel and platform engineers who build their own kernels, sign them for
  Secure Boot, or work on boot loaders and firmware;
- developers who test kernels repeatedly and want short boot cycles;
- anyone who must understand what happens when a kernel replaces itself.

You should be comfortable with a shell, `sudo`, the package manager of your
distribution, and the basics of the Linux boot process. That means knowing
what the kernel image, the initramfs and the kernel command line are.
Chapters 3 and 7 assume that you can read C and Kconfig. For building
kernels in general, see the companion guide (Section 1.7).

To follow the examples, you need:

- a Linux system on which you are allowed to reboot. Better still, use a
  QEMU/KVM virtual machine: Chapter 12 shows how to test everything in QEMU
  first.
- root access on the test machine.
- the `kexec-tools` package or a source build (Chapter 4).
- a kernel built with `CONFIG_KEXEC` and/or `CONFIG_KEXEC_FILE`. Every
  mainstream distribution kernel has both (Section 3.10).

> **Warning:** A kexec reboot is a real reboot. Every process is stopped and
> every unsaved document is lost. Graphical sessions end. Remote sessions
> drop, and come back only if the new kernel boots and brings the network up.
> Practice on a virtual machine or on a machine with out-of-band console
> access.

## 1.4 Quick Start

The commands below kexec into a kernel that is already installed, with its
initramfs, and reuse the current command line. They use the newest
installed kernel or the running one. To pick another kernel, replace the
file names, as shown with `ls /boot`.

Before you start, check the current state:

```sh
uname -r                          # running kernel release
cat /proc/cmdline                 # its command line
ls /boot                          # installed kernels and initramfs images
cat /sys/kernel/kexec_loaded      # 0: nothing loaded yet
cat /sys/kernel/security/lockdown # e.g. "[none] integrity confidentiality"
```

If lockdown is active, the bracketed word in the last line is
`integrity` or `confidentiality`. That is usually the case under UEFI
Secure Boot. You must then use `kexec_file_load`, which is option `-s`, and
the target kernel must be signed by a key that the running kernel trusts
(Chapter 9). Distribution kernels are signed. A kernel you built yourself is
not, until you sign it (see the companion guide, Chapter 15).

**Debian, Ubuntu, Linux Mint:**

```sh
sudo apt install kexec-tools
sudo kexec -s -l /boot/vmlinuz-"$(uname -r)" \
     --initrd=/boot/initrd.img-"$(uname -r)" --reuse-cmdline
sudo systemctl kexec
```

The package installation may ask a debconf question (Section 4.1.1). The
default answer is fine for the quick start.

**Fedora, RHEL, CentOS Stream, AlmaLinux, Rocky Linux:**

```sh
sudo dnf install kexec-tools
sudo kexec -s -l /boot/vmlinuz-"$(uname -r)" \
     --initrd=/boot/initramfs-"$(uname -r)".img --reuse-cmdline
sudo systemctl kexec
```

**Arch Linux:**

```sh
sudo pacman -S kexec-tools
sudo kexec -s -l /boot/vmlinuz-linux \
     --initrd=/boot/initramfs-linux.img --reuse-cmdline
sudo systemctl kexec
```

What the options mean:

- `-l` loads the image.
- `-s` forces `kexec_file_load`. Without `-s` or `-c`, kexec-tools 2.0.32
  tries `kexec_file_load` first and falls back to `kexec_load` (Section 2.5).
- `--initrd` passes the initramfs.
- `--reuse-cmdline` copies `/proc/cmdline`. kexec-tools removes
  `BOOT_IMAGE=`, which only makes sense for the current boot. It also
  removes `crashkernel=`, but only when it loads a capture kernel with `-p`,
  so the new kernel keeps its crash reservation.

`systemctl kexec` then shuts the system down cleanly and executes the loaded
kernel.

> **Tip:** Since systemd 236, `systemctl kexec` can load a kernel by itself
> when nothing is loaded. It picks the default boot loader entry on UEFI
> systems with Boot Loader Specification entries (Section 6.2.1). Check
> `systemctl(1)` on your system. Loading it yourself, as above, works
> everywhere and shows errors before the shutdown starts.

After the new kernel has booted, log in again and verify:

```sh
uname -r                    # the release you loaded
uname -v                    # build number and date: tells two builds of one release apart
cat /proc/cmdline           # the command line you passed
journalctl -b -1 -n 30      # the end of the previous boot: look for "kexec" messages
systemd-analyze             # no "firmware" or "loader" times after a kexec boot
```

To kexec into the *same* release (for example, to measure the time saved),
`uname -r` stays the same. Compare `uname -v`, the uptime, or
`journalctl --list-boots` instead.

If something goes wrong, run `sudo kexec -u` (or `-s -u`) before you start
the shutdown. It unloads the kernel, and `systemctl reboot` then does a
normal firmware reboot. Chapter 5 covers all `kexec` options. Chapter 6
covers how each init system handles kexec. The repository script
`scripts/kexec-reboot.sh` wraps the steps above with preflight checks:

```sh
sudo scripts/kexec-reboot.sh --default --load-only   # choose, check and load
sudo scripts/kexec-reboot.sh --status
sudo scripts/kexec-reboot.sh --default --exec --yes  # load and run systemctl kexec
```

## 1.5 The kexec Workflow

Figure 1.1 shows the workflow that the rest of the guide follows:

1. **Choose the target kernel.** It can be an installed distribution kernel,
   a kernel you built (Chapter 3), or a Unified Kernel Image (Section 2.7).
2. **Check the prerequisites:**
   - the running kernel's configuration (Chapter 3);
   - the presence of kexec-tools (Chapter 4);
   - the `kexec_load_disabled` sysctl;
   - above all, whether lockdown or Secure Boot is active. If it is, only
     `kexec_file_load` with a signed image will work (Chapter 9).
3. **Load** the image with `kexec -l`, adding `-s` when signatures are
   required. Check that `/sys/kernel/kexec_loaded` reads `1` (Chapter 5).
4. **Execute gracefully** with `systemctl kexec`, or the equivalent of your
   init system (Chapter 6), rather than `kexec -e`.
5. **Verify** the new kernel: release, command line, logs, and devices that
   may not have survived the transition (Chapter 13).
6. **Optionally set up kdump.** This means `crashkernel=`, `kexec -p` and a
   tested dump target. Verify it in QEMU first (Chapters 8 and 12).

![Figure 1.1: The kexec workflow, from choosing a kernel to an optional kdump setup](diagrams/ch01-workflow.svg)

## 1.6 Conventions Used in This Guide

| Convention | Meaning |
|---|---|
| `$ command` | In a transcript (`text` block): run as an unprivileged user. |
| `# command` | In a transcript: run as root. Command blocks (`sh`) contain plain commands, with `sudo` where root is needed. |
| `(...)` | Output trimmed for brevity. |
| running kernel | The kernel that executes `kexec`; also called the first or old kernel (Section 2.4). |
| target kernel | The kernel being loaded and started; also called the second or new kernel. |
| capture kernel | The target kernel of kdump, loaded with `kexec -p` and started on panic. |
| `CONFIG_FOO` | A Kconfig option. Every option cited was checked in Linux 7.3.7. |
| `Documentation/...` | A file in the kernel source tree, also published on docs.kernel.org. |
| `scripts/kexec-*.sh`, `scripts/kdump-check.sh` | Helper scripts in this guide's repository (Annex A). The kernel's own `scripts/` directory is written `linux-7.3.7/scripts/`. |
| `configs/fragments/*.config` | Kconfig fragments in this guide's repository (Annex C). |

Version numbers in examples are real releases as of the date of writing:

- **Linux 7.3.7** is the reference stable kernel. Mainline is at 7.4-rc5.
- **kexec-tools 2.0.32** was released on 2025-10-16.
- **makedumpfile 1.8.0** and **crash 9.0.3** are the latest releases of
  those tools (Section 4.3).

The real outputs in this guide come from two places:

- an Ubuntu 22.04 build host (GCC 11.4, 16 logical CPUs);
- QEMU/KVM guests, for anything that actually runs kexec.

No kexec was ever run on the build host itself. User names and host names
in outputs are replaced by `user` and `host`.

> **Note:** Additional information or background.

> **Tip:** A shortcut or a best practice.

> **Warning:** Something that can lose data, hang a machine, or weaken its
> security if ignored.

## 1.7 Relationship to the Companion Guide

This guide has a companion, *"Building the Linux Kernel from Sources"*. That
guide covers the general mechanics of building a kernel, and this one does
not repeat them:

- configuration and Kconfig fragments (companion Chapter 5);
- out-of-tree builds with `O=` (companion Chapter 7);
- build artifacts and boot images per architecture (companion Chapter 8);
- installation, initramfs generators and boot loaders (companion Chapter 9,
  Annex D);
- distribution packaging (companion Chapters 10 to 14);
- module signing, Secure Boot, MOK and lockdown (companion Chapter 15);
- QEMU testing (companion Chapter 17);
- cross-compilation (companion Chapter 19);
- hardening (companion Chapter 21);
- the kernel symbol table (companion Annex F).

This guide focuses on what is specific to kexec and kdump:

- which options to enable and why (Chapter 3);
- how to get and build the user-space tools (Chapter 4);
- how to use, secure, test and troubleshoot kexec.

Where a kexec topic depends on a build topic, the text gives a short
pointer, such as "companion Chapter 15". The companion's
`scripts/kernel-build.sh` is used for the real builds in Chapter 3.

> **Kernel documentation:** [kdump](https://docs.kernel.org/admin-guide/kdump/kdump.html), [Kexec Handover](https://docs.kernel.org/core-api/kho/index.html), [Live Update Orchestrator](https://docs.kernel.org/core-api/liveupdate.html), [kernel parameters](https://docs.kernel.org/admin-guide/kernel-parameters.html). See Annex E.


# 2. Concepts and History

This chapter covers the vocabulary and the background:

- where the name and the idea come from, and how the feature evolved;
- the two system calls and how they differ;
- which architectures and image formats work;
- what kexec leaves in place, and why that matters.

Chapter 7 goes into the implementation.

## 2.1 The Name and the `exec()` Analogy

The name comes from `exec()`. A Unix process that calls `execve(2)` replaces
its own program image with a new one, in place: the process ID stays the
same, but the code, data and stack are new. kexec does the same one level
lower. The kernel replaces itself with another kernel, in the same machine
and the same RAM, without going back to the firmware. Like `execve()`, it is
a one-way trip, with one exception: the "preserve context" mode
(Section 2.6) can jump back.

The `CONFIG_KEXEC` help text in `kernel/Kconfig.kexec` puts it in one
sentence: "It is like a reboot but it is independent of the system firmware.
And like a reboot you can start any kernel with it, not just Linux." The
help text also notes: "The name comes from the similarity to the exec system
call."

The analogy holds in one more respect. `execve()` is done in two steps
inside the kernel: the new image is checked and mapped, then control is
transferred. kexec splits the same two steps into two separate operations:

- **load**, with `kexec -l` or `-p`. The image is copied into kernel memory,
  checked and staged. Nothing else happens; the system keeps running, and you
  can unload the image.
- **execute**, with `kexec -e` or `systemctl kexec`. Control is transferred.

This split is what makes kdump possible: the capture kernel is loaded at
boot time and executed only when a panic occurs.

## 2.2 History

Figure 2.1 summarizes the milestones. Dates are those of the mainline
release that first contained a feature, unless stated otherwise.

**Before kexec: dumping from the dying kernel.** At the end of the 1990s,
Linux had no in-tree crash-dump facility. Several out-of-tree projects
filled the gap:

- **LKCD** (Linux Kernel Crash Dumps) was started at SGI around 1999. It
  made the crashed kernel write its own memory to a dump device.
- Red Hat shipped **netdump** and **diskdump**, which followed the same
  principle.

This design has a basic weakness. It relies on the kernel that has just
failed to drive the disk or the network correctly. LKCD was never merged
into mainline. Its development stopped around 2005–2006, after kdump made it
unnecessary, and the project's site is now available only through web
archives.

> **Note:** The 2013 article said that LKCD "used kexec" to compress memory
> into free pages and then reboot. That describes experiments that were
> made around 2003–2004 to combine LKCD with kexec. It does not describe
> LKCD itself, and the kexec-based design that was merged is **kdump**. kdump
> compresses nothing in the crashed kernel. It reserves memory at boot and
> lets a separate capture kernel read the old memory through `/proc/vmcore`
> (Chapter 8).

**kexec, 2002–2005.** Eric W. Biederman developed kexec from late 2002,
starting with x86. It was carried in Andrew Morton's `-mm` tree for some
time. He also wrote the first `kexec-tools`, including the *purgatory*
code that runs between the two kernels. The `News` file of kexec-tools 2.0.32
still records its early history. Release 1.9 says it uses "kexec reserved
syscall numbers (in Linux 2.6.6-mm3)". Release 1.93 added the GPLv2 license
"with permission from Eric Biederman".

kexec was merged into mainline in **Linux 2.6.13**, released in August 2005.
That release also brought the first version of **kdump**, developed mainly
at IBM, with Vivek Goyal as the main author. It included the
`crashkernel=` reservation, the `/proc/vmcore` interface in the capture
kernel, and `kexec -p` ("load panic").

**Growing up, 2006–2013.** Support spread to other architectures: ppc64,
ia64, s390, sh, ARM, MIPS. Later came arm64, around Linux 4.8 for kexec
and 4.12 for kdump. **kexec jump**, also called preserve-context, was
contributed by Huang Ying and merged in **Linux 2.6.26** (2008). It lets
the target kernel return to the original one (Section 2.6). Simon Horman
took over maintenance of kexec-tools. He still signs its releases; the
2.0.32 tarball was verified against his key in Section 4.2.1.

At the same time, kexec became the basis of boot loaders:

- **Petitboot** was started around 2007 for the PlayStation 3 and the Cell
  platform. It later became the boot loader of OpenPOWER servers.
- **kexecboot** filled the same role on embedded devices.

**The security problem, and `kexec_file_load`, 2013–2014.** By 2013, UEFI
Secure Boot was shipping on PCs. Its threat model says that root must not be
able to run unsigned code in ring 0. kexec broke that rule: with
`kexec_load`, root hands the kernel an arbitrary list of memory segments and
an entry point. Matthew Garrett's 2013 lockdown patches (cited in the
original article's links) simply disabled kexec under Secure Boot.

The upstream answer was a new system call, **`kexec_file_load(2)`**,
written by Vivek Goyal. It was merged in **Linux 3.17** (October 2014) for
x86_64. With it, the kernel receives file descriptors instead of
pre-processed segments, parses the image itself, and can check its
signature. The option was first called `KEXEC_VERIFY_SIG`, together with
`KEXEC_BZIMAGE_VERIFY_SIG`.

Other architectures followed, roughly:

| Architecture | Linux release |
|---|---|
| ppc64 | 4.10 |
| s390 | 4.17 |
| arm64 | 5.0 |
| riscv (64-bit) | 5.19 |
| LoongArch, PA-RISC | later releases |

**Lockdown, 2019.** The kernel lockdown LSM (`SECURITY_LOCKDOWN_LSM`) was
merged in **Linux 5.4**. That series also renamed `KEXEC_VERIFY_SIG` to
`KEXEC_SIG` and added `KEXEC_SIG_FORCE`. Under lockdown:

- `kexec_load` is refused, because the lockdown reason `LOCKDOWN_KEXEC` is
  "kexec of unsigned images";
- `kexec_file_load` works only with a valid signature, unless IMA appraisal
  covers the image. This check lives in the `KEXEC_SIG` code: a kernel built
  without `KEXEC_SIG` loads unsigned images with `kexec_file_load` even
  under lockdown (tested in Section 9.4.5).

Section 2.5 and Chapter 9 give the exact rules.

**LinuxBoot, 2018.** The LinuxBoot project replaces most of the UEFI DXE
phase with a Linux kernel and a Go user space, u-root. Its boot loaders
use kexec to start the final operating system. It became a Linux Foundation
project in 2018.

**Crash hotplug, 2023.** Before this change, kdump had a problem with
hotplug: the list of CPUs and memory ranges that the capture kernel dumps
(the *elfcorehdr*) was fixed at load time. Every CPU or memory hotplug event
forced user space to unload and reload the capture kernel. That was slow and
racy on large virtual machines. Eric DeVolder's crash hotplug series lets the
kernel update the elfcorehdr in place. It was merged in **Linux 6.6**
(2023) as `CONFIG_CRASH_HOTPLUG`. The `kexec --hotplug` option and the
`KEXEC_UPDATE_ELFCOREHDR` flag support it for `kexec_load` as well.

**KHO and live update, 2025–2026.** **Kexec HandOver (KHO)** was merged in
**Linux 6.16** (released July 2025). Mike Rapoport, Alexander Graf, Changyuan
Lyu, Pasha Tatashin and others developed it. KHO lets a kernel preserve
memory regions across kexec. It describes them in a flattened device tree
that the next kernel reads (`Documentation/core-api/kho/`).

The **Live Update Orchestrator (LUO)**, by Pasha Tatashin, builds on KHO. It
manages preserved file descriptors through sessions on `/dev/liveupdate`;
the first such files are memfds. Its author's Linux Plumbers 2025
presentation gives Linux 6.19 as the release that added LUO. In the 7.3.7
reference tree, LUO lives in `kernel/liveupdate/` together with KHO, as
`CONFIG_LIVEUPDATE` (Section 3.3).

> **Note:** The KHO and LUO interfaces were still changing in the 7.x
> releases. Read `Documentation/core-api/kho/` and
> `Documentation/userspace-api/liveupdate.rst` in the exact kernel you run.
> Chapter 11 covers their use.

**Tooling, 2023–2025.** The tools around kexec changed as well:

- **kexec-tools.** kexec-tools 2.0.32 (October 2025) can load Unified Kernel
  Images (`kexec/kexec-uki.c`) and self-decompressing PE "zboot" kernels
  (`kexec/kexec-pe-zboot.c`). When neither `-s` nor `-c` is given, it tries
  `kexec_file_load` first and falls back to `kexec_load`.
- **Fedora.** Fedora split the kdump scripts out of `kexec-tools`, into
  `kdump-utils` and a separate `makedumpfile` package, in the Fedora 41
  time frame (2024).
- **Debian.** Debian removed its option to turn every reboot into a kexec
  in kexec-tools 1:2.0.27-1, the version line that Debian 13 "trixie"
  ships; Debian 12 keeps the old behavior (Section 4.1.1).
- **Ubuntu.** Ubuntu 24.10 enabled kdump by default on installations that
  meet its hardware requirements.

![Figure 2.1: Milestones of kexec and kdump, 1999-2026](diagrams/ch02-timeline.svg)

> **Note:** Some dates above could not be checked against a primary source
> while writing. They are marked "around" or "roughly": the per-architecture
> `kexec_file_load` releases, the arm64 kexec and kdump releases, and the
> start dates of LKCD and Petitboot. If a date matters to you, check it with
> `git log --diff-filter=A -- <file>` in a mainline clone.

## 2.3 The Core Idea: Cold Boot versus kexec

Figure 2.2 compares the two paths. Both start with the same orderly shutdown
of user space and of the kernel's devices, and both end with the same kernel
initialization. They differ only in the middle:

- A **cold reboot** resets the CPU and goes through the firmware and the boot
  loader, which load the new kernel from disk.
- A **kexec reboot** has already loaded the new kernel into RAM.
  `machine_kexec()` disables paging-related state as needed and copies the
  staged segments to their final place, using a small relocation stub.
  It then runs *purgatory*, a tiny standalone program that verifies the
  segments' SHA-256 digests and sets up the entry conditions. Finally it jumps
  to the new kernel's entry point. Chapter 7 covers this sequence step by
  step.

![Figure 2.2: A cold reboot and a kexec reboot: the firmware and boot loader stages are replaced by machine_kexec() and purgatory](diagrams/ch02-coldboot-vs-kexec.svg)

Figure 2.3 shows the same comparison as a sequence between the actors
involved. In a cold reboot (steps 1 to 5) the running kernel hands control
to the firmware, which runs the boot loader, which loads the new kernel from
disk. In a kexec reboot (steps 6 to 10) the new kernel is staged in RAM while
the system is still running. The same clean shutdown follows, and then the
running kernel jumps directly into the new kernel. The firmware and boot
loader lifelines receive no messages at all.

![Figure 2.3: Sequence of a cold reboot (steps 1-5) and of a kexec reboot (steps 6-10)](diagrams/ch02-reboot-seq.svg)

kexec saves time only where the red boxes of Figure 2.2 are slow. Here is
what to expect:

- **Physical servers:** a saving of a minute or more is common, when memory
  training and option ROMs dominate.
- **Virtual machines:** it depends on the virtual firmware. With QEMU's
  SeaBIOS and direct kernel boot (`-kernel`), a kexec reboot was not faster
  than a cold one in our measurements, and even about 0.1 s slower. With the
  UEFI firmware OVMF, a cold reboot took about 2.5 s and a kexec reboot 0.3
  to 0.45 s, 5 to 8 times faster (Table 11.1).
- **Laptops:** the gain is a few seconds, and it may come with graphics
  problems (Section 2.8).

Chapter 11 gives measurements.

## 2.4 Terminology

| Term | Meaning |
|---|---|
| running kernel | The kernel that calls `kexec_load` or `kexec_file_load` and later executes the image. Also called the *first*, *old* or *production* kernel. |
| target kernel | The kernel being loaded and booted. Also called the *second* or *new* kernel. It may be a different release or the same one. kexec can also boot non-Linux images (multiboot, ELF). |
| panic kernel, capture kernel, dump-capture kernel | The target kernel of kdump. It is loaded with `kexec -p`, which sets the `KEXEC_ON_CRASH` / `KEXEC_FILE_ON_CRASH` flag, into the reserved crash kernel region. It starts only when the running kernel panics, or on `sysrq-c`. |
| segment | A contiguous piece of the image to be placed at a given physical address: kernel, initrd, boot parameters, command line, device tree, purgatory, elfcorehdr. Described by `struct kexec_segment` (`buf`, `bufsz`, `mem`, `memsz`). |
| `struct kimage` | The kernel's in-memory representation of a loaded image: its segments, entry point, type (default or crash) and control pages (Chapter 7). |
| purgatory | A small relocatable program that runs between the two kernels. It checks the SHA-256 digest of the segments and prepares the entry state. With `kexec_load`, kexec-tools builds it. With `kexec_file_load`, the kernel embeds and relocates its own (`arch/x86/purgatory/`). |
| relocation stub | Architecture code (`relocate_kernel` on x86) that copies the staged pages to their destinations, after which nothing of the old kernel may be trusted any longer. |
| crashkernel reservation | Memory set aside at boot with `crashkernel=` (e.g. `crashkernel=512M`, `crashkernel=1G-4G:256M,...`, `,high`, `,low`, `,cma`) for the capture kernel. Its size is in `/sys/kernel/kexec_crash_size`. |
| elfcorehdr | ELF program headers that describe the old kernel's memory and CPUs. They are passed to the capture kernel with `elfcorehdr=`. |
| vmcore | The old kernel's memory as seen from the capture kernel, exported as `/proc/vmcore` in ELF format. `makedumpfile` filters and compresses it. `crash` and `gdb` analyze it. |
| VMCOREINFO | Symbol addresses and structure offsets of the old kernel, embedded in the dump (`CONFIG_VMCORE_INFO`, `/sys/kernel/vmcoreinfo`), that let tools read the vmcore. |
| KHO, LUO | Kexec HandOver and the Live Update Orchestrator (Section 2.2, Chapter 11). |

## 2.5 The Two System Calls: `kexec_load` versus `kexec_file_load`

Linux offers two ways to load an image. Both are restricted to processes
with `CAP_SYS_BOOT` in the initial user namespace. Both are subject to the
`kernel.kexec_load_disabled` sysctl and the `kernel.kexec_load_limit_panic`
and `kernel.kexec_load_limit_reboot` sysctls
(`Documentation/admin-guide/sysctl/kernel.rst`).

```c
long kexec_load(unsigned long entry, unsigned long nr_segments,
                struct kexec_segment *segments, unsigned long flags);
long kexec_file_load(int kernel_fd, int initrd_fd,
                     unsigned long cmdline_len, const char *cmdline,
                     unsigned long flags);
```

With **`kexec_load`**, the *classic* call, user space does all the work.
kexec-tools:

- reads the kernel file and recognizes its format;
- decompresses it and lays it out;
- builds the boot parameters, the initrd segment and its own purgatory;
- passes an array of segments and an entry point.

The kernel only checks that the destinations are valid RAM and copies the
buffers. It cannot know what it is loading, so it cannot check a signature.

With **`kexec_file_load`**, user space passes:

- open file descriptors for the kernel and the initrd;
- the command line;
- flags: `KEXEC_FILE_UNLOAD`, `KEXEC_FILE_ON_CRASH`,
  `KEXEC_FILE_NO_INITRAMFS`, `KEXEC_FILE_DEBUG`, `KEXEC_FILE_NO_CMA` and
  `KEXEC_FILE_FORCE_DTB` in `include/uapi/linux/kexec.h`.

The kernel reads the files, recognizes the format with one of its
`kexec_file_loaders[]`, builds the segments and the purgatory, and, with
`CONFIG_KEXEC_SIG`, verifies the image's signature first. Figure 2.4
summarizes both paths.

| Aspect | `kexec_load` (`kexec -c`) | `kexec_file_load` (`kexec -s`) |
|---|---|---|
| Kconfig option | `CONFIG_KEXEC` | `CONFIG_KEXEC_FILE` |
| Who parses the image | kexec-tools in user space | The kernel (`kexec_file_loaders[]`) |
| Purgatory | Built by kexec-tools | Embedded in the kernel (`ARCH_SUPPORTS_KEXEC_PURGATORY` on x86, s390, ppc64, riscv) |
| Signature verification | Impossible | `CONFIG_KEXEC_SIG`: PE/Authenticode signature, checked against the builtin, secondary and (with `INTEGRITY_PLATFORM_KEYRING`) platform keyrings. s390 uses its own module-style signature. |
| Under lockdown (integrity or confidentiality) | Refused (`LOCKDOWN_KEXEC`) | With `KEXEC_SIG`: allowed if the signature is valid, or if IMA appraises the image. Without `KEXEC_SIG`: not restricted (Section 9.4.5) |
| Forced signatures | Not applicable | `CONFIG_KEXEC_SIG_FORCE` (x86 only), or automatically with `IMA_ARCH_POLICY` under Secure Boot |
| Architectures (Linux 7.3.7) | arm, arm64, x86 (32 and 64-bit), powerpc, s390, riscv, mips, loongarch, parisc, m68k, sh | x86_64, arm64, riscv (64-bit), powerpc (ppc64), s390, loongarch (64-bit), parisc |
| Image formats | Everything kexec-tools understands (Section 2.7) | Per architecture: x86_64 bzImage; arm64 Image; riscv ELF and Image; ppc64 ELF; s390 ELF and image; loongarch EFI and ELF; parisc ELF |
| Initrd | A segment built by kexec-tools | A file descriptor; `KEXEC_FILE_NO_INITRAMFS` if none |
| Command line | Embedded by kexec-tools in the boot parameters | A string argument, at most a page long on most architectures |
| Device tree (arm64, riscv) | Passed with `--dtb` | Taken from the running kernel; `--dtb` is not applicable |
| Preserve-context (kexec jump) | Supported (`--load-preserve-context`) | Not supported |
| IMA measurement list carry-over | No | Yes, with `IMA_KEXEC` |
| KHO, crash dm-crypt keys | No | Yes (`KEXEC_HANDOVER` selects `KEXEC_FILE`; `CRASH_DM_CRYPT` depends on it) |

The architecture row comes from the `ARCH_SUPPORTS_KEXEC` and
`ARCH_SUPPORTS_KEXEC_FILE` definitions in `arch/*/Kconfig` of 7.3.7. 32-bit
x86 and 32-bit ARM have no `kexec_file_load`. The loader lists come from
each architecture's `kexec_file_loaders[]`.

kexec-tools 2.0.32 chooses the call with three options:

- `-c` (`--kexec-syscall`) forces `kexec_load`.
- `-s` (`--kexec-file-syscall`) forces `kexec_file_load`.
- `-a` (`--kexec-syscall-auto`) is the default. It tries `kexec_file_load`
  first and falls back to `kexec_load` when the call is not implemented
  or the kernel does not understand the image.

The man page explains: "There is no one single interface that always works,
so this is the default." Under Xen, kexec-tools always uses `kexec_load`.

![Figure 2.4: The two load paths. kexec_file_load lets the kernel parse and verify the image; kexec_load trusts user space](diagrams/ch02-syscalls.svg)

Figure 2.5 shows the same two paths as a sequence: who talks to whom, and
where the signature and lockdown checks happen. In steps 1 to 4 kexec-tools
does all the parsing and the kernel can only ask the lockdown LSM whether
unsigned images are allowed. In steps 5 to 12 the kernel's own image loader
parses the file and asks the keyrings to verify it before anything is staged.

![Figure 2.5: Sequence of a kexec_load (steps 1-4) and a kexec_file_load (steps 5-12) call](diagrams/ch02-load-seq.svg)

> **Tip:** Use `-s` explicitly in scripts on Secure Boot systems. In
> kexec-tools 2.0.32 the automatic mode does not fall back to `kexec_load`
> after `EPERM` or a signature error (Section 9.4), but it does fall back
> when the kernel lacks `kexec_file_load` or rejects the image format, and
> lockdown then refuses `kexec_load` with a less clear error. Forcing `-s`
> shows the real cause. The repository script `scripts/kexec-reboot.sh`
> chooses `--file` automatically when lockdown, `KEXEC_SIG_FORCE`, Secure
> Boot or a UKI requires it.

## 2.6 The Reboot Path and Preserve-Context (kexec Jump)

Loading only stages the image. Executing it goes through `reboot(2)`:

```c
reboot(LINUX_REBOOT_MAGIC1, LINUX_REBOOT_MAGIC2,
       LINUX_REBOOT_CMD_KEXEC, NULL);
```

In `kernel/reboot.c`, `LINUX_REBOOT_CMD_KEXEC` calls `kernel_kexec()`. The
call fails with `EINVAL` when nothing is loaded; `kexec -e` then prints
"Nothing has been loaded!". For a normal image, `kernel_kexec()` does the
following:

1. runs the live-update hook (`liveupdate_reboot()`);
2. calls `kernel_restart_prepare()`, which runs the reboot notifiers and
   `device_shutdown()`;
3. moves to the reboot CPU and runs `syscore_shutdown()`;
4. prints "Starting new kernel";
5. calls `machine_shutdown()`, which stops the other CPUs, among other
   things;
6. calls `machine_kexec()`, which does not return.

systemd's `systemctl kexec` and `kexec -e` both end in this system call.
They differ in what happens before it (Chapter 6).

On panic, the path is different: `__crash_kexec()` runs. No notifiers, no
device shutdown: the crashed kernel is not trusted to do any of that. It
only calls `machine_crash_shutdown()` and jumps. This difference explains why
the capture kernel must cope with devices that are still active
(Chapter 8).

**Preserve-context, or kexec jump.** An image loaded with the
`KEXEC_PRESERVE_CONTEXT` flag (`kexec --load-preserve-context`) is
executed differently. `kernel_kexec()` freezes processes and suspends
devices, as hibernation does (`freeze_processes()`, `dpm_suspend_start()`,
`syscore_suspend()`). It then jumps to the target, keeping the original
kernel's memory intact. The target can later jump back, and the original
kernel resumes its devices and continues. The feature needs
`CONFIG_KEXEC_JUMP`, which depends on `KEXEC` and `HIBERNATION`. Only x86
and sh select `ARCH_SUPPORTS_KEXEC_JUMP`. It works only with `kexec_load`:
kexec-tools refuses `--load-preserve-context` with `-s`.

Kexec jump was designed for two uses:

- running firmware or BIOS code in physical mode;
- having a separate kernel write a hibernation image.

It remains a niche feature. `scripts/kexec-qemu-test.sh --mode jump` tests
it in QEMU. With Linux 7.3.7 and kexec-tools 2.0.32 the round trip does not
complete: the second kernel cannot load the jump-back helper (Sections 5.13
and 11.4).

## 2.7 Supported Architectures and Image Formats

kexec-tools 2.0.32 has code for these architectures in `kexec/arch/`:

- alpha, cris, ia64 (historical);
- arm, arm64;
- hppa;
- i386, x86_64;
- loongarch;
- m68k, mips;
- ppc, ppc64;
- riscv;
- s390;
- sh.

The kernel side in 7.3.7 supports `kexec_load` on arm, arm64, x86,
powerpc, s390, riscv, mips, loongarch, parisc, m68k and sh. ia64 was
removed from the kernel in 6.7. Here are the image formats that the
user-space loaders recognize. The names are those printed by `kexec --help`
or the source file names.

Figure 2.6 shows how the four main formats are laid out. Knowing the layout
explains two behaviors of kexec. First, the PE header and the Authenticode
signature are what `KEXEC_SIG` checks; a bzImage or an arm64 Image without
them cannot pass a signature check. Second, the payload that the kernel
finally runs (the green boxes) is wrapped differently in each format, and
kexec-tools must unwrap zboot and UKI files before the kernel can load them.

![Figure 2.6: Anatomy of the image formats kexec loads: x86 bzImage, arm64 Image, PE zboot and Unified Kernel Image (not to scale)](diagrams/ch02-image-anatomy.svg)

| Format | Where | Notes |
|---|---|---|
| bzImage (x86) | `kexec/arch/i386/kexec-bzImage.c`, `kexec/arch/x86_64/kexec-bzImage64.c` | The normal x86 kernel. With `kexec_file_load`, the kernel's own `kexec-bzimage64.c` loader is used and the PE signature is checked. |
| ELF `vmlinux` | `kexec-elf-x86_64.c`, `kexec-elf-arm64.c`, `kexec-elf-riscv.c`, `kexec-elf-ppc64.c`, ... | Uncompressed ELF kernels. This is the normal format on ppc64. On x86 it is mostly used for testing. |
| arm64 `Image` | `kexec/arch/arm64/kexec-image-arm64.c` | The raw arm64 kernel. It is also the only format that the arm64 `kexec_file_load` loader accepts. kexec-tools decompresses gzip `Image.gz` for you. |
| PE zboot `vmlinuz.efi` | `kexec/kexec-pe-zboot.c`, `kexec/arch/arm64/kexec-vmlinuz-arm64.c`, `kexec/arch/loongarch/kexec-pez-loongarch.c` | An EFI application that decompresses an embedded kernel (`CONFIG_EFI_ZBOOT`), used by some distributions on arm64 and LoongArch. The kernel cannot load it with `kexec_file_load`. kexec-tools decompresses it into a temporary file (template `/tmp/ImageXXXXXX`) and passes that file instead. |
| Unified Kernel Image (UKI) | `kexec/kexec-uki.c` (registered as `uki` on x86_64 and arm64) | A PE file with `.linux`, `.initrd`, `.cmdline` and `.dtb` sections. kexec-tools extracts the `.linux` and `.initrd` sections into temporary files (`/tmp/KernelXXXXXX`, `/tmp/InitrdXXXXXX`) and loads them with `kexec_file_load` only. The `.cmdline` section is ignored in 2.0.32: pass the command line yourself (Section 5.12). |
| uImage (legacy U-Boot) | `kexec/kexec-uImage.c` with arm, arm64 and ppc wrappers | Legacy single-image U-Boot headers (`IH_TYPE_KERNEL`). |
| FIT | Not supported | kexec-tools 2.0.32 has no FIT (Flattened Image Tree) parser. Extract the kernel and DTB with `dumpimage` from U-Boot's tools first. |
| zImage (arm, ppc64) | `kexec-zImage-arm.c`, `kexec-zImage-ppc64.c` | Self-decompressing 32-bit ARM and ppc64 images. |
| s390 image | `kexec/arch/s390/kexec-image.c` | The s390 kernel image. kdump on s390 also has the separate stand-alone *zfcpdump* path. |
| multiboot, multiboot2 | `kexec-multiboot-x86.c`, `kexec-mb2-x86.c` | Boots multiboot kernels such as Xen or test kernels on x86, with `--module`. |
| beoboot, nbi | `kexec-beoboot-x86.c`, `kexec-nbi.c` | Historical x86 network boot formats. |

> **Note:** On a UKI, the PE signature belongs to the *whole* UKI, not to
> the `.linux` section that kexec-tools extracts. Under lockdown, the
> extracted kernel must therefore carry its own valid signature.
> Distribution kernels inside UKIs usually do. Chapter 9 discusses this.

## 2.8 What kexec Does Not Reset

Section 1.2 showed that a kexec reboot skips the firmware. The other side of
this is that the target kernel does not get a freshly reset machine. Most
kexec problems come from here, and Chapters 7 and 13 come back to it in
detail:

- **Firmware state.**
  - UEFI is not re-entered. On x86, the target kernel reuses the runtime
    service mappings that the first kernel set up. `/sys/firmware/efi/runtime-map`
    exports them, and kexec-tools passes them on. `--noefi` disables this.
  - ACPI tables are reused, and so are SMBIOS and the e820 or EFI memory map.
  - Settings that the firmware applies only at reset are not applied:
    memory configuration, microcode loaded by the firmware, and some
    security settings.
  - TPM PCRs are not reset, so measured boot sees the extension of the
    previous boot. IMA can carry its measurement list over with
    `CONFIG_IMA_KEXEC` to keep attestation consistent.
- **Device state and DMA.** `device_shutdown()` asks every driver to quiesce
  its hardware, but not every driver does it completely. Two kinds of
  failure follow:
  - A device may still DMA into memory that now belongs to the new kernel,
    which corrupts it silently.
  - A device may be left in a state that the new kernel's driver does not
    expect at probe time, which makes the probe fail.
  On the crash path no device is shut down at all. The capture kernel uses
  `reset_devices` and drivers that can reset their hardware from any state.
- **IOMMU.** The IOMMU's translation tables, interrupt remapping tables and
  pending faults may survive. Modern Intel VT-d and AMD-Vi drivers either
  disable translation cleanly or, in the kdump case, copy and reuse the old
  tables. Bugs here show up as DMA faults or lost interrupts after a kexec.
- **Graphics.** The boot framebuffer (`efifb`, `simpledrm`) describes the
  mode that the firmware set. After the first kernel's GPU driver has
  changed the mode, that description may be wrong. The new kernel may then
  show a black screen until its own DRM driver takes over. kexec-tools
  offers `--reset-vga` and `--console-vga` on x86 for legacy VGA. On modern
  hardware the fix is in the DRM driver.
- **Interrupt controllers, timers and CPUs.** Secondary CPUs must be parked
  in a state from which the new kernel can wake them. arm64 needs PSCI
  `CPU_OFF` for this; on x86 it is INIT/SIPI. Interrupt controllers must
  not deliver interrupts that the new kernel has not asked for. Missing
  CPUs after a kexec are a known symptom (Chapter 13).
- **Memory contents.** RAM is not cleared. That is precisely what kdump
  and KHO rely on. It also means that the secrets of the old kernel are
  still in memory unless they are wiped (Chapter 9).

The same mechanism that makes kexec fast also makes it fragile, and each new
platform brings its own issues. The rule of thumb that the `CONFIG_KEXEC`
help text has carried since 2005 still applies: "do not be surprised if this
code does not initially work for you". Test on the exact hardware, firmware
and driver set that you will use in production (Chapter 12).

> **Kernel documentation:** [kdump](https://docs.kernel.org/admin-guide/kdump/kdump.html), [Kexec Handover](https://docs.kernel.org/core-api/kho/index.html), [Live Update Orchestrator](https://docs.kernel.org/core-api/liveupdate.html), [sysctl kernel.*](https://docs.kernel.org/admin-guide/sysctl/kernel.html), [x86 boot protocol](https://docs.kernel.org/arch/x86/boot.html), [EFI boot stub](https://docs.kernel.org/admin-guide/efi-stub.html), [swap suspend](https://docs.kernel.org/power/swsusp.html). See Annex E.


# 3. Kernel Configuration for kexec and kdump

kexec needs support in **both** kernels:

- **The running kernel** must have the system calls (`KEXEC`, `KEXEC_FILE`).
  If you want kdump, it also needs the crash reservation (`CRASH_DUMP`
  selects `CRASH_RESERVE`). If you want signed kexec, it needs the
  signature checks (`KEXEC_SIG` and friends).
- **The target kernel** must be able to boot at the address where it is
  placed (`RELOCATABLE`). A capture kernel must also export the old memory
  (`CRASH_DUMP`, `PROC_VMCORE`).
- **For live update**, both sides must have `KEXEC_HANDOVER`.

This chapter lists every relevant option, as defined in Linux 7.3.7. For
each option it gives the dependencies and defaults, and what the x86_64 and
arm64 `defconfig` targets set. It then groups the options by purpose and
builds a real kexec-ready kernel. Figure 3.1 is the short version: which
options you need for what.

![Figure 3.1: Choosing the kexec-related Kconfig options and the repository fragments that enable them](diagrams/ch03-config-decision.svg)

## 3.1 Where the Options Live

| File (Linux 7.3.7) | Contents |
|---|---|
| `kernel/Kconfig.kexec` | Menu "Kexec and crash features": `KEXEC`, `KEXEC_FILE`, `KEXEC_SIG`, `KEXEC_SIG_FORCE`, `KEXEC_IMAGE_VERIFY_SIG`, `KEXEC_BZIMAGE_VERIFY_SIG`, `KEXEC_JUMP`, `CRASH_DUMP`, `CRASH_DM_CRYPT`, `CRASH_HOTPLUG`, `CRASH_MAX_MEMORY_RANGES`, and the hidden `KEXEC_CORE`, `CRASH_RESERVE`, `VMCORE_INFO`, `KEXEC_ELF`, `HAVE_IMA_KEXEC` |
| `kernel/liveupdate/Kconfig` | Menu "Live Update and Kexec HandOver": `KEXEC_HANDOVER`, `KEXEC_HANDOVER_DEBUG`, `KEXEC_HANDOVER_DEBUGFS`, `KEXEC_HANDOVER_ENABLE_DEFAULT`, `LIVEUPDATE`, `LIVEUPDATE_MEMFD` |
| `fs/proc/Kconfig` | `PROC_VMCORE`, `PROC_VMCORE_DEVICE_DUMP` |
| `arch/*/Kconfig` | The `ARCH_SUPPORTS_KEXEC*`, `ARCH_SELECTS_KEXEC*`, `ARCH_SUPPORTS_CRASH_*` and `ARCH_DEFAULT_*` symbols, plus `RELOCATABLE`, `RANDOMIZE_BASE` and `PHYSICAL_START` |
| `security/lockdown/Kconfig`, `security/integrity/Kconfig`, `security/integrity/ima/Kconfig`, `certs/Kconfig` | Lockdown, keyrings, IMA |

In `menuconfig`, the kexec options are under **General setup -> Kexec and
crash features** in 7.3.7. Before the 6.x reorganization they were under
"Processor type and features", and older guides send you there. The fastest
way to find an option is the `/` search in `menuconfig` (companion
Chapter 5).

## 3.2 Core kexec and Crash Options

Figure 3.2 shows how the core options depend on each other. Two patterns
explain most of it:

- The user-visible options `KEXEC`, `KEXEC_FILE` and `CRASH_DUMP` all *select*
  or *depend on* the hidden `KEXEC_CORE`. `KEXEC_CORE` holds the code that
  both system calls share.
- Every signature option hangs off `KEXEC_SIG`, which needs `KEXEC_FILE`.
  `KEXEC_HANDOVER` *selects* `KEXEC_FILE`. Enabling live update therefore
  turns on the file-based call even if you did not ask for it.

![Figure 3.2: Dependencies between the kexec, kdump and live update options in Linux 7.3.7](diagrams/ch03-kconfig-deps.svg)

The two right-hand columns of the table below were measured by running
`make ARCH=x86_64 defconfig` and `make ARCH=arm64 defconfig` in separate
`O=` directories on the 7.3.7 tree. "n/a" means that the option cannot be
enabled on that architecture, or that it is hidden because a dependency is
off.

| Option | Type, default | Depends on / selects | x86_64 defconfig | arm64 defconfig |
|---|---|---|---|---|
| `KEXEC_CORE` | hidden bool | selected by `KEXEC`, `KEXEC_FILE` | y | y |
| `KEXEC` | bool, n | depends on `ARCH_SUPPORTS_KEXEC`; selects `KEXEC_CORE` | y | y |
| `KEXEC_FILE` | bool, n | depends on `ARCH_SUPPORTS_KEXEC_FILE`; selects `KEXEC_CORE`, `CRYPTO_LIB_SHA256` | not set | y |
| `KEXEC_SIG` | bool, n | depends on `ARCH_SUPPORTS_KEXEC_SIG`, `KEXEC_FILE` | n/a (no `KEXEC_FILE`) | not set |
| `KEXEC_SIG_FORCE` | bool, n | depends on `ARCH_SUPPORTS_KEXEC_SIG_FORCE` (x86 only), `KEXEC_SIG` | n/a | n/a |
| `KEXEC_BZIMAGE_VERIFY_SIG` | bool, n | depends on `ARCH_SUPPORTS_KEXEC_BZIMAGE_VERIFY_SIG` (x86), `KEXEC_SIG`, `SIGNED_PE_FILE_VERIFICATION`; selects `SYSTEM_TRUSTED_KEYRING` | n/a | n/a |
| `KEXEC_IMAGE_VERIFY_SIG` | bool, default `ARCH_DEFAULT_KEXEC_IMAGE_VERIFY_SIG` (y on arm64) | depends on `ARCH_SUPPORTS_KEXEC_IMAGE_VERIFY_SIG` (arm64), `KEXEC_SIG`, `EFI`, `SIGNED_PE_FILE_VERIFICATION` | n/a | n/a (no `KEXEC_SIG`) |
| `KEXEC_JUMP` | bool, n | depends on `ARCH_SUPPORTS_KEXEC_JUMP` (x86, sh), `KEXEC`, `HIBERNATION` | not set | n/a |
| `CRASH_RESERVE` | hidden bool | selected by `CRASH_DUMP`; provides `crashkernel=` | y | y |
| `VMCORE_INFO` | hidden bool | selected by `CRASH_DUMP`; provides `/sys/kernel/vmcoreinfo` | y | y |
| `CRASH_DUMP` | bool, default `ARCH_DEFAULT_CRASH_DUMP` | depends on `ARCH_SUPPORTS_CRASH_DUMP`, `KEXEC_CORE`; selects `VMCORE_INFO`, `CRASH_RESERVE` | y | y |
| `CRASH_DM_CRYPT` | bool, n | depends on `KEXEC_FILE`, `CRASH_DUMP`, `DM_CRYPT`, `KEYS` | n/a | not set |
| `CRASH_HOTPLUG` | bool, y | depends on `CRASH_DUMP`, `HOTPLUG_CPU` or `MEMORY_HOTPLUG`, `ARCH_SUPPORTS_CRASH_HOTPLUG` (x86, ppc64) | y | n/a |
| `CRASH_MAX_MEMORY_RANGES` | int, 8192 | depends on `CRASH_HOTPLUG` | 8192 | n/a |
| `PROC_VMCORE` | bool, y | depends on `PROC_FS`, `CRASH_DUMP` | y | y |
| `PROC_VMCORE_DEVICE_DUMP` | bool, n | depends on `PROC_VMCORE` | not set | not set |
| `RELOCATABLE` | bool (arch) | x86: default y; arm64: always y | y | y |
| `RANDOMIZE_BASE` | bool (arch) | depends on `RELOCATABLE` on x86 | y | y |

What each option does:

- **`KEXEC`** provides `kexec_load(2)`. Disable it on systems that must
  accept only signed kernels: lockdown refuses it anyway, and leaving it out
  removes attack surface.
- **`KEXEC_FILE`** provides `kexec_file_load(2)`. It is required for
  signature checking, for KHO and for kdump to dm-crypt targets. Recent
  kexec-tools prefer it as well. x86_64 `defconfig` still leaves it off;
  every major distribution turns it on (Section 3.10).
- **`KEXEC_SIG`** enables signature verification in `kexec_file_load`.
  Without `KEXEC_SIG_FORCE` and without lockdown, the result is only
  logged: an unsigned image *and* an image signed with an untrusted key are
  both accepted (tested in Section 9.4). The Kconfig help says that a
  signature that can be checked "must be valid", but in 7.3.7
  `kimage_validate_signature()` rejects a failed check only with
  `KEXEC_SIG_FORCE`, under lockdown, or when IMA's architecture policy
  enforces signatures. The arch-specific options choose the format:
  `KEXEC_BZIMAGE_VERIFY_SIG` on x86 and `KEXEC_IMAGE_VERIFY_SIG` on arm64,
  both PE/Authenticode, through `kexec_kernel_verify_pe_sig()`.
- **`KEXEC_SIG_FORCE`** makes the check mandatory at build time. The same
  effect is reached at run time on x86 with `IMA_ARCH_POLICY` when Secure
  Boot is on: `arch_get_ima_policy()` calls `set_kexec_sig_enforced()`.
- **`KEXEC_JUMP`** provides preserve-context kexec (Section 2.6).
- **`CRASH_DUMP`** is needed on *both* sides of kdump. In the production
  kernel, it reserves memory with `crashkernel=` and accepts
  `kexec -p`. In the capture kernel, it reads the old memory through
  `elfcorehdr=`. The help text still calls it an option for "special crash
  dump kernels", but since the 6.x crash/kexec split it is the switch for
  kdump as a whole. On x86, arm64, riscv, s390, ppc and loongarch it now
  defaults to y.
- **`CRASH_HOTPLUG`** and **`CRASH_MAX_MEMORY_RANGES`** let the kernel update
  the capture kernel's elfcorehdr on CPU and memory hotplug (Section 2.2).
  They also add `/sys/kernel/crash_elfcorehdr_size`.
- **`CRASH_DM_CRYPT`** lets user space store dm-crypt keys in
  `/sys/kernel/config/crash_dm_crypt_keys`, so that the capture kernel can
  write the dump to an encrypted volume (Chapter 8).
- **`PROC_VMCORE`** exports `/proc/vmcore` in the capture kernel.
  **`PROC_VMCORE_DEVICE_DUMP`** adds device firmware dumps collected by
  drivers before they reset their hardware.

> **Note:** The 2013 article, and many old kdump guides, said that the
> capture kernel had to be built with a different `CONFIG_PHYSICAL_START`.
> That is obsolete. Every architecture that matters builds relocatable
> kernels (`RELOCATABLE=y` in both defconfigs), so the same image can run
> from the crash region. `PHYSICAL_START` still exists on x86, with default
> `0x1000000`. It is only shown when `EXPERT` or `CRASH_DUMP` is set, and it
> should be left alone. `RANDOMIZE_BASE` (KASLR) is compatible with kexec
> and kdump: the target kernel picks its own random offset. Pass `nokaslr`
> only when you debug.

## 3.3 Live Update Options

| Option | Type, default | Depends on / selects | Purpose |
|---|---|---|---|
| `KEXEC_HANDOVER` | bool, n | depends on `ARCH_SUPPORTS_KEXEC_HANDOVER` (x86_64, arm64) and `ARCH_SUPPORTS_KEXEC_FILE`; selects `KEXEC_FILE`, `MEMBLOCK_KHO_SCRATCH`, `LIBFDT`, `CMA` | Preserve memory across kexec, described in a KHO FDT. Needed in *both* kernels. |
| `KEXEC_HANDOVER_DEBUG` | bool, n | depends on `KEXEC_HANDOVER` | Extra sanity checks, with a run-time cost. |
| `KEXEC_HANDOVER_DEBUGFS` | bool, default `KEXEC_HANDOVER` | selects `DEBUG_FS` | The debugfs interface (`/sys/kernel/debug/kho/`) to inspect the outgoing and incoming FDTs. The help text still mentions finalizing and aborting, but 7.3.7 has no such files (Section 11.3.4). |
| `KEXEC_HANDOVER_ENABLE_DEFAULT` | bool, n | depends on `KEXEC_HANDOVER` | Enable KHO without `kho=on` on the command line. `kho=off` still overrides it. |
| `LIVEUPDATE` | bool, n | depends on `KEXEC_HANDOVER` | The Live Update Orchestrator, `/dev/liveupdate`. Boot with `liveupdate=on`; the default is off. |
| `LIVEUPDATE_MEMFD` | bool, default `LIVEUPDATE` | depends on `MEMFD_CREATE`, `SHMEM` | Preserve memfd contents, for example VM memory. |

Neither defconfig enables any of them. The boot parameters are documented in
`Documentation/admin-guide/kernel-parameters.txt`:

- `kho=` (and `kho_scratch=` for the scratch area size);
- `liveupdate=`.

Chapter 11 shows how to use them.

## 3.4 Architecture Support Options

Architectures announce what they can do through hidden symbols. A
user-visible option appears in `menuconfig` only when the corresponding
`ARCH_SUPPORTS_*` symbol is `y`. The table is built from
`grep -n 'config ARCH_SUPPORTS_KEXEC\|config ARCH_SUPPORTS_CRASH' arch/*/Kconfig`
in 7.3.7:

| Capability | Architectures that select it (7.3.7) |
|---|---|
| `ARCH_SUPPORTS_KEXEC` | arm, arm64 (needs `PM_SLEEP_SMP`), x86, powerpc, s390, riscv, mips, loongarch, parisc, m68k, sh |
| `ARCH_SUPPORTS_KEXEC_FILE` | x86 (64-bit), arm64, riscv (64-bit), powerpc (PPC64), s390, loongarch (64-bit), parisc |
| `ARCH_SUPPORTS_KEXEC_PURGATORY` | x86, powerpc, s390, riscv: the kernel builds its own purgatory for `kexec_file_load` |
| `ARCH_SUPPORTS_KEXEC_SIG` | x86, arm64, s390 |
| `ARCH_SUPPORTS_KEXEC_SIG_FORCE` | x86 |
| `ARCH_SUPPORTS_KEXEC_BZIMAGE_VERIFY_SIG` | x86 |
| `ARCH_SUPPORTS_KEXEC_IMAGE_VERIFY_SIG` | arm64 (and `ARCH_DEFAULT_KEXEC_IMAGE_VERIFY_SIG`) |
| `ARCH_SUPPORTS_KEXEC_JUMP` | x86, sh |
| `ARCH_SUPPORTS_KEXEC_HANDOVER` | x86 (64-bit), arm64 |
| `ARCH_SUPPORTS_CRASH_HOTPLUG` | x86, powerpc (PPC64) |

The `ARCH_SELECTS_KEXEC_FILE` blocks on x86, arm64 and riscv also select
`HAVE_IMA_KEXEC` when IMA is enabled. riscv selects `KEXEC_ELF` there, and
riscv's `ARCH_SELECTS_KEXEC` selects `HOTPLUG_CPU` on SMP, because CPUs must
be taken offline before the jump.

Some architecture-specific remarks:

- **x86_64.** It is the most complete platform. `defconfig` has `KEXEC`,
  `CRASH_DUMP` and `CRASH_HOTPLUG` but not `KEXEC_FILE`. Add
  `KEXEC_FILE`, `KEXEC_SIG` and `KEXEC_BZIMAGE_VERIFY_SIG` for Secure Boot
  systems. `EFI_RUNTIME_MAP`, which `EFI` selects when `KEXEC_CORE` is set, exports
  the EFI runtime mappings that the next kernel needs.
- **arm64.** `defconfig` already sets `KEXEC`, `KEXEC_FILE` and
  `CRASH_DUMP`. There is no `KEXEC_JUMP`, no `KEXEC_SIG_FORCE` and no crash
  hotplug. `ARCH_SUPPORTS_KEXEC` depends on `PM_SLEEP_SMP`, because secondary
  CPUs are taken down through CPU hotplug and PSCI. The `kexec_file_load`
  loader accepts only the raw `Image`. Distributions that install a zboot
  `vmlinuz.efi` (`EFI_ZBOOT`) rely on kexec-tools to decompress it
  (Section 2.7).
- **riscv.** The 7.3.7 riscv `defconfig` enables *neither* `KEXEC` nor
  `RELOCATABLE`; both were measured as "not set". Add `KEXEC`, `KEXEC_FILE`,
  `CRASH_DUMP` and `RELOCATABLE` yourself. `kexec_file_load` takes ELF or
  `Image` files on 64-bit only.
- **ppc64 and s390.** These are long-standing kdump platforms. s390 has its
  own signature format and `LOAD_IPL_KEYS` for the platform keyring. It also
  has the stand-alone zfcpdump alternative.

## 3.5 Security-Related Options

These options do not enable kexec, but they decide whether kexec is
*allowed* and which signatures it accepts. Chapter 9 explains the policy.
The companion guide, Chapter 15, explains how to sign kernels and enroll
keys.

| Option | Role for kexec | x86_64 defconfig | Host Ubuntu 22.04 HWE kernel (6.8) |
|---|---|---|---|
| `SECURITY_LOCKDOWN_LSM` | Enforces lockdown. In `integrity` or `confidentiality` mode, `kexec_load` is refused and `kexec_file_load` needs a valid signature, but only if `KEXEC_SIG` is set (Section 9.2.2). It selects `MODULE_SIG` if `MODULES` is set. | not set | y |
| `SECURITY_LOCKDOWN_LSM_EARLY` | Activates lockdown before other LSMs, so that it also covers early boot parameters. | not set | y |
| `LOCK_DOWN_KERNEL_FORCE_NONE`, `_INTEGRITY`, `_CONFIDENTIALITY` | Default lockdown mode, which `lockdown=` on the command line can raise. | n/a | `FORCE_NONE` |
| `LOCK_DOWN_IN_SECURE_BOOT` / `LOCK_DOWN_IN_EFI_SECURE_BOOT` | Distribution patch, not in mainline 7.3.7: lock down automatically when booted with Secure Boot. | n/a | y |
| `MODULE_SIG` | Not used by kexec itself, but lockdown and Secure Boot policies expect it. | not set | y |
| `SYSTEM_TRUSTED_KEYS` | Extra certificates built into the builtin keyring. A kernel signed with one of these keys passes `KEXEC_SIG`. | `""` | `"debian/canonical-certs.pem"` |
| `SECONDARY_TRUSTED_KEYRING` | Keys added at run time (signed by a builtin key). These are also used by `kexec_kernel_verify_pe_sig()` (`VERIFY_USE_SECONDARY_KEYRING`). | not set | (distribution-dependent) |
| `INTEGRITY_PLATFORM_KEYRING` | The `.platform` keyring, filled from UEFI `db` (and MOK on distribution kernels). It is used as a fallback for kexec signatures. Depends on `INTEGRITY_ASYMMETRIC_KEYS` and `SYSTEM_BLACKLIST_KEYRING`. | not set | y |
| `LOAD_UEFI_KEYS` | def_bool y when `INTEGRITY_PLATFORM_KEYRING` and `EFI` are set: loads `db`, `dbx` and MOK into the keyrings. | n/a | y |
| `SIGNED_PE_FILE_VERIFICATION` | Authenticode parser, required by both `*_VERIFY_SIG` options. | not set | y |
| `IMA_KEXEC` | Carries the IMA measurement list across a kexec ("soft boot"), because TPM PCRs are not reset. Depends on `TCG_TPM` and `HAVE_IMA_KEXEC`, so on `KEXEC_FILE`. `IMA_KEXEC_EXTRA_MEMORY_KB` sizes the buffer. | n/a | y |
| `IMA_ARCH_POLICY` | Under Secure Boot, enforces module and kexec signatures at run time (`set_kexec_sig_enforced()`). | n/a | (check your kernel) |

The column for the host was read from the build host's real
`/boot/config-6.8.0-*-generic`. On that host `/sys/kernel/security/lockdown`
reads `none [integrity] confidentiality`: the machine boots with Secure Boot,
and the distribution patch has switched lockdown on.

> **Warning:** If your kexec-ready kernel will run on a Secure Boot machine
> with lockdown, plan the trust chain before you build. The *target* kernel
> must be signed with a key that the *running* kernel trusts: builtin,
> secondary, or platform keyring (UEFI `db` or MOK). A self-built kernel
> signed with your MOK key works when the running kernel has
> `INTEGRITY_PLATFORM_KEYRING` and `LOAD_UEFI_KEYS`. Distribution kernels
> have both. See Chapter 9 and the companion guide, Chapter 15.

## 3.6 Option Sets by Purpose

The four tables below group the options by goal. The repository's fragments
in `configs/fragments/` implement them. They are merged on top of a base
configuration with `merge_config.sh` or `scripts/kernel-build.sh -f`.
Annex C prints them in full.

In the tables, "fragment" in the Value column means that the repository
fragment sets the option; "not in the fragment" marks a recommendation that
you add yourself.

**Fast reboot (kexec only).** Fragment: `configs/fragments/kexec.config`.

| Option | Value | Why |
|---|---|---|
| `KEXEC` | y (fragment) | Classic call: any image format kexec-tools understands, kexec jump. |
| `KEXEC_FILE` | y (fragment) | Kernel-side loading, required with lockdown and for KHO. |
| `RELOCATABLE` | y (fragment) | Lets the kernel run from wherever kexec places it. |
| `KEXEC_JUMP`, `HIBERNATION` | y (fragment, x86 only) | Preserve-context kexec; `KEXEC_JUMP` depends on `HIBERNATION`. Drop both lines on other architectures. |
| `IKCONFIG`, `IKCONFIG_PROC` | y (fragment) | `/proc/config.gz`, read by the preflight checks of the repository scripts. |
| `RANDOMIZE_BASE` | y (optional, not in the fragment) | Compatible with kexec; already set by the x86_64 and arm64 defconfigs. |

**kdump, production kernel side.** Fragment: `configs/fragments/kdump.config`.
It sets `KEXEC` and `KEXEC_FILE` itself, but not the kexec jump options.

| Option | Value | Why |
|---|---|---|
| `KEXEC`, `KEXEC_FILE` | y (fragment) | Needed for `kexec -p`. |
| `CRASH_DUMP` | y (fragment) | Selects `CRASH_RESERVE` (for `crashkernel=`) and `VMCORE_INFO`. |
| `CRASH_HOTPLUG` | y (fragment; x86, ppc64) | No reload on CPU or memory hotplug. |
| `PROC_VMCORE`, `RELOCATABLE` | y (fragment) | The same kernel can serve as capture kernel. |
| `SYSFS` | y (fragment) | `/sys/kernel/kexec_crash_loaded`, `kexec_crash_size` and the other kdump files. |
| `MAGIC_SYSRQ` | y (fragment) | Needed to test with `echo c > /proc/sysrq-trigger`. |
| `DEBUG_INFO_DWARF_TOOLCHAIN_DEFAULT` (not `DEBUG_INFO_REDUCED`), `IKCONFIG_PROC` | y (fragment) | Lets `crash` and `makedumpfile` analyze dumps. Keep the unstripped `vmlinux` (companion Annex F). |
| `DM_CRYPT`, `CRASH_DM_CRYPT` | y (commented out in the fragment) | Dump to a LUKS volume (Section 8.3.5). |
| `PROC_VMCORE_DEVICE_DUMP` | y (optional, not in the fragment) | Device firmware dumps. |
| `PANIC_TIMEOUT`, `SOFTLOCKUP_DETECTOR`, `HARDLOCKUP_DETECTOR` | as desired (not in the fragment) | Decide which hangs become panics and thus dumps (Chapter 8). |

**kdump, capture kernel side.** Fragment:
`configs/fragments/kdump-capture.config`, merged on top of `defconfig`. It
describes a minimal, dedicated capture kernel (Section 3.9). Do not merge it
together with `kdump.config` (they disagree on `CRASH_HOTPLUG`).

| Option | Value | Why |
|---|---|---|
| `KEXEC`, `CRASH_DUMP` | y (fragment) | Reads `elfcorehdr=` and the old memory. |
| `PROC_VMCORE` | y (fragment) | `/proc/vmcore`. |
| `RELOCATABLE` | y (fragment) | Runs from the reserved region. |
| `MODULES` | n (fragment) | Nothing has to be loaded from a root file system that may be damaged. |
| `BLK_DEV_INITRD`, `DEVTMPFS`, `DEVTMPFS_MOUNT` | y (fragment) | Boots from a small initramfs that holds `makedumpfile` and the dump script. |
| Serial console, storage (virtio, NVMe, AHCI, SCSI), file systems (ext4, XFS), network (virtio-net, e1000e) and NFS | y, built in (fragment) | The capture kernel can reach the dump target without modules. Adjust to your hardware. |
| `CRASH_HOTPLUG`, `KEXEC_HANDOVER` | n (fragment) | No nested kdump and no live update in a capture kernel. |
| `SMP` | y, but boot with `nr_cpus=1` (command line) | Saves memory in the crash region. |
| Large subsystems (sound, DRM, wireless, ...) | n (not in the fragment) | Smaller image, fewer drivers that touch hardware the crashed kernel left active. |

**Secure kexec.** Fragment: `configs/fragments/kexec-secure.config`, merged
after `kexec.config`.

| Option | Value | Why |
|---|---|---|
| `KEXEC` | n (not in the fragment) | Removes the call that cannot be verified. The fragment leaves `KEXEC` as `kexec.config` set it; lockdown refuses `kexec_load` anyway. Set `# CONFIG_KEXEC is not set` yourself if you do not need it. |
| `KEXEC_FILE`, `KEXEC_SIG` | y (fragment) | Verified loading. |
| `KEXEC_SIG_FORCE` | y (fragment, x86) | Unsigned images are always refused by `kexec_file_load`, even without lockdown. It does not restrict `kexec_load` (Section 9.4.3). |
| `KEXEC_BZIMAGE_VERIFY_SIG` (x86), `KEXEC_IMAGE_VERIFY_SIG` (arm64) | y (fragment: x86 line; arm64 in a comment) | The format-specific checkers, with `SYSTEM_DATA_VERIFICATION` and `SIGNED_PE_FILE_VERIFICATION`. |
| `SECURITY_LOCKDOWN_LSM`, `SECURITY_LOCKDOWN_LSM_EARLY`, `SECURITYFS` | y (fragment) | Lockdown, chosen at boot with `lockdown=integrity`. The fragment sets `LOCK_DOWN_KERNEL_FORCE_NONE`; use `LOCK_DOWN_KERNEL_FORCE_INTEGRITY` if you want it always on. |
| `SECONDARY_TRUSTED_KEYRING`, `SYSTEM_BLACKLIST_KEYRING`, `INTEGRITY`, `INTEGRITY_SIGNATURE`, `INTEGRITY_ASYMMETRIC_KEYS`, `INTEGRITY_PLATFORM_KEYRING`, `INTEGRITY_MACHINE_KEYRING`, `LOAD_UEFI_KEYS` | y (fragment) | Trust UEFI `db` and MOK keys for kexec, with the full dependency chain (Section 3.7). |
| `MODULE_SIG` | y (fragment) | Lockdown selects it anyway; sign modules too. |
| `IMA_KEXEC` | y (with a TPM; not in the fragment) | Consistent measurements across kexec. |

**Live update.** Fragment: `configs/fragments/kho.config`.

| Option | Value | Why |
|---|---|---|
| `KEXEC_FILE`, `KEXEC_HANDOVER` | y (fragment) | `KEXEC_HANDOVER` selects `KEXEC_FILE`, `MEMBLOCK_KHO_SCRATCH`, `CMA`, `LIBFDT`. |
| `KEXEC_HANDOVER_DEBUGFS` | y (fragment; the default) | Inspection through debugfs. |
| `KEXEC_HANDOVER_DEBUG` | y (fragment; for testing only) | Sanity checks. |
| `KEXEC_HANDOVER_ENABLE_DEFAULT` | n (commented out in the fragment) | Makes `kho=on` the default. |
| `LIVEUPDATE`, `LIVEUPDATE_MEMFD` | y (fragment) | The orchestrator and memfd preservation. |

> **Note:** A fragment only *requests* values. If a dependency is missing,
> `olddefconfig` silently drops the option. `merge_config.sh` reports a
> value it could not apply only when you compare the result. The companion's
> `scripts/kernel-build.sh` warns about it, as in the real run of
> Section 3.7. Always check the final `.config`.

## 3.7 Building a kexec-Ready Kernel

The companion guide covers the general build procedure:

- out-of-tree builds with `O=` (companion Chapter 7);
- fragments and `merge_config.sh` (companion Chapter 5);
- packaging (companion Chapters 10 to 14);
- signing (companion Chapter 15).

This section shows only what kexec adds: a real build of the shared test
kernel used throughout this guide, release `7.3.7-kexec`. It starts from
`x86_64_defconfig`, adds the kernel's own `kvm_guest.config` for QEMU, and
then the test fragment `kexec-test.config`. That fragment requests:

- `KEXEC`, `KEXEC_FILE`, `KEXEC_SIG`, `KEXEC_BZIMAGE_VERIFY_SIG`,
  `KEXEC_JUMP`;
- `KEXEC_HANDOVER`, `KEXEC_HANDOVER_DEBUG`;
- `CRASH_DUMP`, `CRASH_HOTPLUG`, `PROC_VMCORE`, `RELOCATABLE`;
- `SECURITY_LOCKDOWN_LSM`, `SIGNED_PE_FILE_VERIFICATION`,
  `INTEGRITY_PLATFORM_KEYRING`, `LOAD_UEFI_KEYS`;
- `IKCONFIG_PROC`, `MAGIC_SYSRQ`, DWARF debug information and `DEBUG_FS`.

With the companion repository's script:

```sh
scripts/kernel-build.sh -s ~/src/linux-7.3.7 -o ~/build/kexec \
    -c defconfig \
    -f ~/src/linux-7.3.7/kernel/configs/kvm_guest.config \
    -f kexec-test.config \
    -l -kexec -j 12
```

The script records each step in `build.log`. Run by hand, the steps are:

```sh
SRC=~/src/linux-7.3.7 OUT=~/build/kexec
make -C "$SRC" O="$OUT" defconfig
(cd "$OUT" && "$SRC"/scripts/kconfig/merge_config.sh -m -O "$OUT" "$OUT"/.config \
     "$SRC"/kernel/configs/kvm_guest.config kexec-test.config)
"$SRC"/scripts/config --file "$OUT"/.config \
     --set-str LOCALVERSION -kexec --disable LOCALVERSION_AUTO
make -C "$SRC" O="$OUT" olddefconfig
make -C "$SRC" O="$OUT" -j12 all
```

Excerpts of the real log follow. Paths are shortened to `$SRC` and `$OUT`,
and the redefinition messages are trimmed:

```text
### make -C $SRC O=$OUT defconfig
*** Default configuration is based on 'x86_64_defconfig'
Using $OUT/.config as base
Merging $SRC/kernel/configs/kvm_guest.config
Merging kexec-test.config
Value of CONFIG_KEXEC_FILE is redefined by fragment kexec-test.config:
Previous value: # CONFIG_KEXEC_FILE is not set
New value: CONFIG_KEXEC_FILE=y
(...)
Value of CONFIG_SECURITY_LOCKDOWN_LSM is redefined by fragment kexec-test.config:
Previous value: # CONFIG_SECURITY_LOCKDOWN_LSM is not set
New value: CONFIG_SECURITY_LOCKDOWN_LSM=y
(...)
### make -C $SRC O=$OUT olddefconfig
### make -C $SRC O=$OUT -j12 all
(...)
Kernel: arch/x86/boot/bzImage is ready  (#1)
```

The script then compared the requested and the final values and printed
three warnings:

```text
kernel-build.sh: warning: kvm_guest.config: CONFIG_S390_GUEST=y not applied (dependency?)
kernel-build.sh: warning: kexec-test.config: CONFIG_INTEGRITY_PLATFORM_KEYRING=y not applied (dependency?)
kernel-build.sh: warning: kexec-test.config: CONFIG_LOAD_UEFI_KEYS=y not applied (dependency?)
```

The first warning is harmless: it is an s390 option in a generic fragment.
The other two show the pitfall from Section 3.6:

- `INTEGRITY_PLATFORM_KEYRING` depends on `INTEGRITY_ASYMMETRIC_KEYS` (which
  needs `INTEGRITY_SIGNATURE`) and on `SYSTEM_BLACKLIST_KEYRING`. `defconfig`
  enables neither.
- `LOAD_UEFI_KEYS` depends on `INTEGRITY_PLATFORM_KEYRING`.

For the QEMU tests of this guide that does not matter: the test kernel
trusts only its builtin keyring. For a production Secure Boot kernel, add
the missing dependencies to the fragment. `configs/fragments/kexec-secure.config`
does so: it sets `INTEGRITY`, `INTEGRITY_SIGNATURE`,
`INTEGRITY_ASYMMETRIC_KEYS` and `SYSTEM_BLACKLIST_KEYRING` along with
`INTEGRITY_PLATFORM_KEYRING`, `INTEGRITY_MACHINE_KEYRING` and
`LOAD_UEFI_KEYS`. Merged on top of the x86_64 `defconfig`, every one of
these values was applied (Annex C).

`linux-7.3.7/scripts/diffconfig` shows what the fragment changed relative
to the plain `defconfig` + `kvm_guest` build. The output below is from the
real run, with the debug-information and module-signing sub-options
trimmed:

```text
$ $SRC/scripts/diffconfig build-x86/.config kexec/.config
 CMA n -> y
 DEBUG_INFO_DWARF_TOOLCHAIN_DEFAULT n -> y
 DEBUG_INFO_NONE y -> n
 IKCONFIG n -> y
 KEXEC_FILE n -> y
 KEXEC_HANDOVER n -> y
 KEXEC_JUMP n -> y
 LOCALVERSION "" -> "-kexec"
 LOCALVERSION_AUTO y -> n
 MODULE_SIG n -> y
 SECURITYFS n -> y
 SECURITY_LOCKDOWN_LSM n -> y
 SIGNED_PE_FILE_VERIFICATION n -> y
+ARCH_SELECTS_KEXEC_FILE y
+IKCONFIG_PROC y
+KEXEC_BZIMAGE_VERIFY_SIG y
+KEXEC_HANDOVER_DEBUG y
+KEXEC_HANDOVER_DEBUGFS y
+KEXEC_HANDOVER_ENABLE_DEFAULT n
+KEXEC_SIG y
+KEXEC_SIG_FORCE n
+LIBFDT y
+LIVEUPDATE n
+LOCK_DOWN_KERNEL_FORCE_NONE y
+MEMBLOCK_KHO_SCRATCH y
+MODULE_SIG_ALL y
(...)
```

The output shows the select chains at work:

- `KEXEC_HANDOVER` pulled in `CMA`, `LIBFDT` and `MEMBLOCK_KHO_SCRATCH`, and
  `KEXEC_HANDOVER_DEBUGFS` by default.
- `SECURITY_LOCKDOWN_LSM` selected `MODULE_SIG`, which brought module
  signing with an automatically generated key (`certs/signing_key.pem`).
- `KEXEC_SIG` appears as a new symbol because it only becomes visible once
  `KEXEC_FILE` is set.

To install the result, sign it, or turn it into a `.deb`, `.rpm` or
`pacman` package, follow companion Chapters 9 to 15: `-p deb`, `-p rpm` or
`-p pacman` in the same script. For QEMU, the bzImage is used directly by
`scripts/kexec-qemu-test.sh --kernel ~/build/kexec/arch/x86/boot/bzImage`
(Chapter 12).

> **Tip:** For kdump, keep the build directory's `vmlinux`: unstripped,
> with DWARF. `crash` needs exactly the `vmlinux` that matches the crashed
> kernel. Packaging tools usually ship it separately: `-dbg` or `-dbgsym`
> packages on Debian and Ubuntu, `kernel-debuginfo` on Fedora and RHEL.

## 3.8 What the kexec Features Cost in Size

The test kernel and the reference `defconfig` + `kvm_guest` kernel
(release `7.3.7`) were built from the same tree with the same compiler.
The sizes are real:

| Artifact | `defconfig` + `kvm_guest` | + `kexec-test.config` | Difference |
|---|---|---|---|
| `arch/x86/boot/bzImage` | 14,885,888 bytes | 15,000,576 bytes | +114,688 bytes (+0.8%) |
| `vmlinux` text (`size`) | 31,284,505 | 31,416,577 | +132,072 |
| `vmlinux` data | 8,847,910 | 8,958,398 | +110,488 |
| `vmlinux` bss | 1,124,392 | 1,137,724 | +13,332 |
| `vmlinux` file | 53,911,520 bytes | 429,112,768 bytes | DWARF debug information, not code |

The difference also includes lockdown, module signing, `IKCONFIG` (the
compressed `.config` inside the kernel) and CMA. The kexec-related objects
themselves are small. Here is `size` on the test build (text and total
`dec`, in bytes):

| Object | text | total |
|---|---|---|
| `kernel/kexec_core.o` | 8,422 | 9,034 |
| `kernel/kexec.o` (`kexec_load`) | 1,818 | 1,850 |
| `kernel/kexec_file.o` | 6,360 | 6,505 |
| `arch/x86/kernel/kexec-bzimage64.o` | 4,845 | 4,869 |
| `arch/x86/kernel/machine_kexec_64.o` | 4,747 | 4,867 |
| `arch/x86/purgatory/kexec-purgatory.o` (embedded purgatory) | 16,824 | 16,824 |
| `kernel/crash_core.o` + `kernel/crash_reserve.o` | 8,484 | 9,100 |
| `arch/x86/kernel/crash.o` | 2,512 | 2,636 |
| `fs/proc/vmcore.o` | 7,393 | 8,675 |
| `kernel/liveupdate/kexec_handover.o` + `kexec_handover_debugfs.o` | 15,793 | 16,974 |
| `security/lockdown/lockdown.o` | 1,747 | 2,015 |

In total, kexec, kexec_file, kdump and KHO cost well under 100 KiB of
kernel text. Size is not a reason to leave them out. Security can be one:
see the secure set in Section 3.6. The memory cost of kdump lies elsewhere,
in the `crashkernel=` reservation (Chapter 8).

## 3.9 A Dedicated Capture Kernel or the Same Kernel?

kdump needs a capture kernel. There are two options.

**Reuse the production kernel.** This is what every distribution does
today: `kdump-tools`, `kdumpctl` and the SUSE `kdump` service load the
running kernel's own image with a special initramfs and command line
(`nr_cpus=1`, `reset_devices`, `irqpoll`, and others; Chapter 8). This
works because the kernel is relocatable and `CRASH_DUMP` plus `PROC_VMCORE`
are enabled.

- Pros:
  - only one kernel to build, sign, ship and keep in step with the modules;
  - the capture kernel has every driver the machine needs;
  - under Secure Boot, the image is already signed.
- Cons:
  - a large distribution kernel and its initramfs need a larger
    `crashkernel=` reservation, typically 256 MiB to 512 MiB or more on
    big systems;
  - the drivers that crashed the first kernel are loaded again;
  - a bug in the production kernel may also hit the capture kernel.

**Build a dedicated small capture kernel**, for example from
`configs/fragments/kdump-capture.config` merged on top of `defconfig`. It
turns modules off and builds in the console, storage, file system and
network drivers that the capture initramfs needs; trim that list to the
drivers needed to reach your dump target.

- Pros:
  - the image is small, so the reservation can be small;
  - fewer drivers touch hardware that is still active;
  - it is independent of production kernel updates;
  - this was historically the norm on embedded systems and on some
    appliances.
- Cons:
  - it is another kernel to maintain, test (Chapter 12) and, under lockdown,
    sign;
  - it must match the hardware's storage and network drivers;
  - `makedumpfile` must understand the production kernel's VMCOREINFO,
    which is independent of the capture kernel's version but needs a recent
    enough makedumpfile.

As a rule of thumb, use the distribution's approach (same kernel) on
general-purpose servers. Use a dedicated capture kernel on memory-tight or
embedded systems, or when the production kernel is heavily customized.
Whichever you choose, test it with `scripts/kexec-qemu-test.sh --mode kdump`
and then on the real hardware with `scripts/kdump-check.sh --test --yes` in
a maintenance window.

## 3.10 Distribution Kernels

To see what the running kernel supports, read its configuration:

```sh
grep -E 'CONFIG_(KEXEC|CRASH_DUMP|PROC_VMCORE|SECURITY_LOCKDOWN_LSM|IMA_KEXEC)' \
     /boot/config-"$(uname -r)"                                   # most distributions
zgrep -E 'CONFIG_(KEXEC|CRASH_DUMP|PROC_VMCORE)' /proc/config.gz   # Arch, or IKCONFIG_PROC kernels
```

The real result on the build host (Ubuntu 22.04 with the 6.8 HWE kernel) is:

```text
$ grep -E 'CONFIG_(KEXEC|CRASH|PROC_VMCORE)' /boot/config-6.8.0-*-generic
CONFIG_CRASH_CORE=y
CONFIG_KEXEC_CORE=y
CONFIG_KEXEC=y
CONFIG_KEXEC_FILE=y
CONFIG_KEXEC_SIG=y
# CONFIG_KEXEC_SIG_FORCE is not set
CONFIG_KEXEC_BZIMAGE_VERIFY_SIG=y
CONFIG_KEXEC_JUMP=y
CONFIG_CRASH_DUMP=y
CONFIG_CRASH_HOTPLUG=y
CONFIG_CRASH_MAX_MEMORY_RANGES=8192
CONFIG_PROC_VMCORE=y
CONFIG_PROC_VMCORE_DEVICE_DUMP=y
```

`CRASH_CORE` is the 6.8-era name. It was split into `CRASH_RESERVE` and
`VMCORE_INFO` in Linux 6.9 or so, which is why it does not exist in 7.3.7.
The same host has `SECURITY_LOCKDOWN_LSM=y`, `INTEGRITY_PLATFORM_KEYRING=y`,
`LOAD_UEFI_KEYS=y`, `IMA_KEXEC=y` and Ubuntu's `LOCK_DOWN_IN_SECURE_BOOT=y`
(Section 3.5).

The other distributions were not checked on real systems for this guide.
The following is based on their published configurations and packaging
habits; verify it with the commands above:

- **Debian, Fedora, RHEL and its rebuilds, openSUSE/SLES, Arch.** These
  kernels enable `KEXEC`, `KEXEC_FILE`, `CRASH_DUMP` and `PROC_VMCORE`.
  On x86_64, those that support Secure Boot also enable `KEXEC_SIG` and
  `KEXEC_BZIMAGE_VERIFY_SIG`, the platform keyring and the lockdown LSM,
  with a distribution patch that locks down under Secure Boot.
- **`KEXEC_SIG_FORCE`.** Distributions generally leave it off and rely on
  lockdown to require signatures only when Secure Boot is on.
- **RHEL 9 and later.** RHEL is known to use `kexec_file_load` by default
  for kdump on x86_64.
- **Not compiled in.** Some kernels for embedded boards, and some cloud or
  container-optimized kernels, may leave kexec out entirely.
- **`KEXEC_HANDOVER` and `LIVEUPDATE`.** These are new. Expect them only in
  recent distribution kernels, and check before relying on them.

> **Kernel documentation:** [Kconfig targets](https://docs.kernel.org/kbuild/kconfig.html), [Kconfig language](https://docs.kernel.org/kbuild/kconfig-language.html), [kdump configuration](https://docs.kernel.org/admin-guide/kdump/kdump.html), [module signing](https://docs.kernel.org/admin-guide/module-signing.html), [KHO usage](https://docs.kernel.org/admin-guide/mm/kho.html). See Annex E.


# 4. Getting kexec-tools, makedumpfile and crash

Three user-space projects matter for this guide:

- **kexec-tools** provides `kexec` and `vmcore-dmesg`. It is maintained by
  Simon Horman and released on kernel.org under
  `/pub/linux/utils/kernel/kexec/`. Its source lives in the `kexec-tools`
  git repository on git.kernel.org. The latest release is 2.0.32
  (2025-10-16).
- **makedumpfile** filters and compresses `/proc/vmcore`
  (github.com/makedumpfile/makedumpfile). The latest release is 1.8.0
  (2026-10-30); 1.7.9 came out on 2026-04-20.
- **crash** analyzes kernel dumps, using an embedded gdb
  (github.com/crash-utility/crash). The latest release is 9.0.3
  (2026-09-10); 9.0.2 came out on 2026-04-24.

On top of them, each distribution ships the **kdump service** that wires
everything together:

- `kdump-tools` on Debian and Ubuntu;
- `kdump-utils`, with `kdumpctl`, on Fedora and RHEL;
- `kdump` on SUSE.

Chapter 8 covers those services. This chapter only installs the packages
and verifies them.

Figure 4.1 shows the decision: use the distribution package when it is
recent enough, and build from source when you need a newer release, a
static binary for an initramfs, or a cross-compiled binary.

![Figure 4.1: Getting kexec-tools: distribution package or verified source build](diagrams/ch04-kexec-tools-source.svg)

## 4.1 Distribution Packages

The versions below were read from the distributions' package indexes in
December 2026, where that was possible. Package *names* are stable.
Versions move, so check yours with the verify commands at the end of each
subsection.

### 4.1.1 Debian, Ubuntu and Linux Mint

| Package | Contents |
|---|---|
| `kexec-tools` | `kexec`, `vmcore-dmesg`, `/etc/default/kexec`, the `coldreboot` script |
| `kdump-tools` | The kdump service (`kdump-config`, `/etc/default/kdump-tools`), initramfs hooks |
| `makedumpfile` | Dump filtering and compression |
| `crash` | Dump analysis |
| `linux-crashdump` (Ubuntu only) | Metapackage: pulls in `kdump-tools`, `crash`, `makedumpfile` and `kexec-tools`, and adds `crashkernel=` to the boot configuration |

```sh
sudo apt update
sudo apt install kexec-tools                        # kexec only
sudo apt install kdump-tools makedumpfile crash     # kdump on Debian
sudo apt install linux-crashdump                    # kdump on Ubuntu and Mint
apt policy kexec-tools                              # installed and candidate versions
kexec --version
```

| Release | kexec-tools | kdump-tools | makedumpfile |
|---|---|---|---|
| Debian 12 "bookworm" | 1:2.0.25-3+deb12u3 | (check) | (check) |
| Debian 13 "trixie" | 1:2.0.29-2 | (check) | (check) |
| Debian "forky" (testing), sid | 1:2.0.32-3 | (check) | (check) |
| Ubuntu 22.04 LTS "jammy" | 1:2.0.22-2ubuntu2.22.04.2 | 1:1.6.10ubuntu2.2 | 1:1.7.0-1ubuntu0.2 |
| Ubuntu 24.04 LTS "noble" | 1:2.0.28-0ubuntu3 | 1:1.10.3ubuntu2 | 1:1.7.5-1ubuntu1 |
| Ubuntu 26.04 LTS "resolute" | 1:2.0.32-3ubuntu1.1 | 1:1.10.7ubuntu3 | 1:1.7.7-1 |

The Debian versions come from sources.debian.org and the Ubuntu ones from
Launchpad. Linux Mint uses the packages of its Ubuntu base: Mint 22 is based
on noble.

**The debconf questions.** The 2013 article said that installing
`kexec-tools` on Debian or Ubuntu made *every* reboot a kexec reboot. That
was true then, but it has changed twice since:

- Since Debian's 1:2.0.3-2 (January 2013), the question "Should kexec-tools
  handle reboots?" (template `kexec-tools/load_kexec`, written as
  `LOAD_KEXEC` in `/etc/default/kexec`) has defaulted to **No**. Ubuntu 12.04
  still shipped the older 2.0.2 package, which is why the original article
  saw kexec reboots by default.
- From 1:2.0.24-1 (2022), kexec reboots no longer happened automatically
  under systemd even with `LOAD_KEXEC=true`. The changelog says users must
  run `systemctl kexec`.
- In **1:2.0.27-1** (October 2023, first released in Debian 13
  "trixie"), Debian removed the automatic kexec reboot and the `load_kexec`
  question altogether. The package's postinst now deletes a leftover
  `LOAD_KEXEC` line from `/etc/default/kexec`. The `coldreboot` script
  remains; its flag file is now `/no-kexec-reboot` instead of
  `/tmp/no-kexec-reboot` (Section 6.4.2).

The current Debian package (2.0.29 in trixie, 2.0.32 in forky) asks only
one question, and only when `/boot/grub` exists: **"Read GRUB configuration
file to load the kernel?"** (`kexec-tools/use_grub_config`, default
**false**). If it is false, `kexec-load-kernel` and `systemctl kexec` helpers
use `KERNEL_IMAGE`, `INITRD` and `APPEND` from `/etc/default/kexec`. The
defaults are `/vmlinuz`, `/initrd.img` and the current `/proc/cmdline`.
Chapter 6 covers these files and `coldreboot`.

Ubuntu 22.04 (2.0.22) and Debian 12 (2.0.25) still have the old behavior:
the "handle reboots" question, `LOAD_KEXEC` and the `kexec-load` init
script. The changelog gives No as the default, but bookworm's debconf
template still declares `Default: true`, so check `/etc/default/kexec`
(Section 6.4.3). Ubuntu 24.04 (2.0.28) is based on Debian's 1:2.0.27-1 and
no longer has the question; check `debconf-show kexec-tools` on your
release. To review or change the answers:

```sh
sudo debconf-show kexec-tools
sudo dpkg-reconfigure kexec-tools
```

**kdump by default on Ubuntu.** Starting with Ubuntu 24.10, the installer
enables kdump (`kdump-tools`) by default on systems that meet its hardware
requirements, such as enough memory. Manual and upgraded installations
follow the answer to the `kdump-tools` debconf question. To opt out, set
`USE_KDUMP=0` in `/etc/default/kdump-tools` or remove the package.

**Debug symbols.** `crash` needs the `vmlinux` with debug information for
the exact kernel:

- On Ubuntu, it is in `linux-image-$(uname -r)-dbgsym` from the `ddebs`
  archive.
- On Debian, it is in `linux-image-$(uname -r)-dbg` (or the
  `linux-image-amd64-dbg` metapackage).

### 4.1.2 Fedora, RHEL, CentOS Stream, AlmaLinux and Rocky Linux

| Package | Contents |
|---|---|
| `kexec-tools` | `kexec`, `vmcore-dmesg` |
| `kdump-utils` | The kdump service: `kdumpctl`, `kdump.service`, `/etc/kdump.conf`, dracut modules for the kdump initramfs |
| `makedumpfile` | Dump filtering and compression |
| `crash` | Dump analysis |

```sh
sudo dnf install kexec-tools                       # kexec only
sudo dnf install kdump-utils makedumpfile crash    # kdump (Fedora 41+, RHEL 10)
sudo dnf debuginfo-install kernel                  # vmlinux with DWARF for crash
rpm -q kexec-tools kdump-utils makedumpfile
kexec --version
```

Up to Fedora 40 and RHEL 9, a single `kexec-tools` package contained
`kexec`, the kdump service and `makedumpfile`. In 2023, Fedora proposed
splitting it into `kexec-tools`, `kdump-utils` and `makedumpfile`. The split
landed in the Fedora 41 cycle (2024): the bug tracker lists
`kdump-utils-1.0.42-8.fc41` alongside `kexec-tools-2.0.28-8.fc41`. RHEL 10
and its rebuilds follow the split; check with `dnf provides kdumpctl`. On
older releases, `dnf install kexec-tools` still gives you everything. On
RHEL, AlmaLinux and Rocky, the installer (Anaconda) can enable kdump at
installation time, and `kdumpctl` manages `crashkernel=`.

### 4.1.3 openSUSE and SLES

| Package | Contents |
|---|---|
| `kexec-tools` | `kexec`, `vmcore-dmesg` |
| `kdump` | The SUSE kdump service, `/etc/sysconfig/kdump`, `mkdumprd` |
| `makedumpfile` | Dump filtering and compression |
| `crash` | Dump analysis |
| `yast2-kdump` | YaST module that configures `crashkernel=` and the service |

```sh
sudo zypper install kexec-tools
sudo zypper install kdump makedumpfile crash yast2-kdump
rpm -q kexec-tools kdump
kexec --version
```

### 4.1.4 Gentoo

kexec-tools is `sys-apps/kexec-tools`. packages.gentoo.org lists 2.0.32
and 2.0.32-r1, both stable on amd64, x86 and arm64 and in testing on ppc64,
plus the live 9999 ebuild. Its USE flags are:

| USE flag | Meaning | configure option |
|---|---|---|
| `lzma` | LZMA-compressed kernel images | `--with-lzma` / `--without-lzma` |
| `zlib` | gzip-compressed images | `--with-zlib` / `--without-zlib` |
| `zstd` | zstd-compressed images | `--with-zstd` / `--without-zstd` |
| `xen` | Extended Xen support | `--with-xen` / `--without-xen` |
| `booke` | Book-E memory management (PowerPC embedded) | `--with-booke` |
| `selinux` | SELinux policy; set by the SELinux profile | (none) |

```sh
sudo emerge --ask sys-apps/kexec-tools
equery uses sys-apps/kexec-tools     # from app-portage/gentoolkit
kexec --version
```

`crash` is `dev-util/crash` (9.0.1 to 9.0.3, plus 9999). `makedumpfile`
was not found in the main Gentoo tree at the time of writing. Build it from
source (Section 4.3) or look for an overlay. Gentoo has no kdump service.
Chapter 8 shows a manual setup with `kexec -p` and an OpenRC or systemd unit.

### 4.1.5 Arch Linux

As of December 2026, all three tools are in the official `[extra]`
repository, not the AUR: `kexec-tools` 2.0.32, `makedumpfile` 1.8.0 and
`crash` 9.0.3. Arch has no kdump service package. The kdump setup is
manual (Chapter 8) and is described on the ArchWiki.

```sh
sudo pacman -S kexec-tools makedumpfile crash
pacman -Qi kexec-tools | head -3
kexec --version
```

> **Tip:** On Arch, the CPU microcode is often a separate early initramfs
> (`/boot/intel-ucode.img` or `/boot/amd-ucode.img`) that the boot loader
> prepends. kexec accepts one `--initrd`. Either concatenate the files
> (`cat /boot/intel-ucode.img /boot/initramfs-linux.img > /tmp/initrd.kexec`)
> or use mkinitcpio's `microcode` hook, which embeds the microcode in the
> main image.

### 4.1.6 Alpine, Void and NixOS

**Alpine Linux.** `kexec-tools` is in the `main` repository (2.0.32-r2 on
edge). `makedumpfile` is in `community`.

```sh
apk add kexec-tools
```

**Void Linux.** The `kexec-tools` template builds 2.0.32 with `zlib` and
`liblzma`. Its checksum `8f81422a...6710a5d` is identical to the one
verified in Section 4.2.1.

```sh
sudo xbps-install -S kexec-tools
```

**NixOS.** Install the tools declaratively. The `boot.crashDump` module
(`nixos/modules/misc/crashdump.nix`) sets up kdump:

```nix
{
  environment.systemPackages = [ pkgs.kexec-tools ];
  boot.crashDump.enable = true;              # default false
  boot.crashDump.reservedMemory = "256M";    # default "128M"
  # boot.crashDump.kernelParams defaults to [ "1" "boot.shell_on_fail" ]
}
```

When enabled, the module runs this at boot:

```sh
kexec -p /run/current-system/kernel --initrd=/run/current-system/initrd
```

followed by VGA console options. It also turns on the NMI watchdog. The
capture kernel drops into a rescue shell, where you copy `/proc/vmcore`
yourself.

NixOS also uses kexec as an *installation* tool:

- nixpkgs' image builder has a `kexec` image variant, built from
  `nixos/modules/installer/netboot/netboot-minimal.nix`. With recent
  `nixos-rebuild`, the command is
  `nixos-rebuild build-image --image-variant kexec`.
- Tools such as `nixos-anywhere` kexec into such an image on a running
  Linux machine and then install NixOS over it.

Check the NixOS manual of your release for the exact command.

### 4.1.7 Summary

| Distribution | kexec | kdump service | makedumpfile | crash |
|---|---|---|---|---|
| Debian | `kexec-tools` | `kdump-tools` | `makedumpfile` | `crash` |
| Ubuntu, Mint | `kexec-tools` | `kdump-tools` (`linux-crashdump`) | `makedumpfile` | `crash` |
| Fedora 41+, RHEL 10 | `kexec-tools` | `kdump-utils` | `makedumpfile` | `crash` |
| Fedora 40 and older, RHEL 8/9 | `kexec-tools` (includes kdump and makedumpfile) | (same) | (same) | `crash` |
| openSUSE, SLES | `kexec-tools` | `kdump` | `makedumpfile` | `crash` |
| Gentoo | `sys-apps/kexec-tools` | none (manual) | source or overlay | `dev-util/crash` |
| Arch | `kexec-tools` ([extra]) | none (manual) | `makedumpfile` ([extra]) | `crash` ([extra]) |
| Alpine | `kexec-tools` (main) | none | `makedumpfile` (community) | (check) |
| Void | `kexec-tools` | none | (check) | (check) |
| NixOS | `pkgs.kexec-tools` | `boot.crashDump.enable` | `pkgs.makedumpfile` | `pkgs.crash` |

Annex B repeats these names in the distribution cheat sheet.

## 4.2 Building kexec-tools from Source

Build from source when you need any of these:

- a newer release than your distribution ships, for example for UKI or
  zboot support (2.0.32), or a recent fix for your architecture;
- a **static** binary to put into a minimal initramfs, a rescue image or a
  test VM, as done for the QEMU tests of this guide;
- a cross-compiled binary for an embedded target.

Figure 4.2 shows the whole sequence, from the download to the installed
files. The subsections below show each step with the real output of the
build used in this guide.

![Figure 4.2: Sequence of a verified download, static build and installation of kexec-tools](diagrams/ch04-kexec-tools-seq.svg)

### 4.2.1 Download and Verify

A release consists of three files on kernel.org:

- the tarball, `kexec-tools-X.Y.Z.tar.xz` (or `.tar.gz`);
- a detached PGP signature over the *uncompressed* tar, `.tar.sign`;
- the directory-wide `sha256sums.asc`, clearsigned by the kernel.org
  checksum autosigner.

```sh
mkdir -p ~/src/kexec-tools && cd ~/src/kexec-tools
base=https://kernel.org/pub/linux/utils/kernel/kexec
curl -fLO "$base/kexec-tools-2.0.32.tar.xz"
curl -fLO "$base/kexec-tools-2.0.32.tar.sign"
curl -fLO "$base/sha256sums.asc"

# keys: kernel.org autosigner via WKD; the maintainer's key from a keyserver
gpg --auto-key-locate clear,wkd --locate-keys autosigner@kernel.org
gpg --keyserver hkps://keyserver.ubuntu.com \
    --recv-keys E27CD9A1F5ACC2FF4BFE7285D7CF64696A374FBE

gpg --verify sha256sums.asc
sha256sum -c --ignore-missing sha256sums.asc
xz -cd kexec-tools-2.0.32.tar.xz | gpg --verify kexec-tools-2.0.32.tar.sign -
```

The real output (with `LC_ALL=C`) was:

```text
$ gpg --verify sha256sums.asc
gpg: Signature made Tue Apr 14 22:35:09 2026 CEST
gpg:                using RSA key B8868C80BA62A1FFFAF5FDA9632D3A06589DA6B1
gpg: Good signature from "Kernel.org checksum autosigner <autosigner@kernel.org>" [unknown]
gpg: WARNING: This key is not certified with a trusted signature!
gpg:          There is no indication that the signature belongs to the owner.
Primary key fingerprint: B886 8C80 BA62 A1FF FAF5  FDA9 632D 3A06 589D A6B1
$ sha256sum kexec-tools-2.0.32.tar.xz
8f81422a5fd2362cf6cb001b511e535565ed0f32c2f4451fb5eb68fed6710a5d  kexec-tools-2.0.32.tar.xz
$ xz -cd kexec-tools-2.0.32.tar.xz | gpg --verify kexec-tools-2.0.32.tar.sign -
gpg: Signature made Thu Oct 16 10:17:11 2025 CEST
gpg:                using RSA key E27CD9A1F5ACC2FF4BFE7285D7CF64696A374FBE
gpg: Good signature from "Simon Horman <horms@debian.org>" [unknown]
gpg:                 aka "Simon Horman <simon@horms.net>" [unknown]
gpg:                 aka "Simon Horman <horms@verge.net.au>" [unknown]
gpg: WARNING: This key is not certified with a trusted signature!
gpg:          There is no indication that the signature belongs to the owner.
Primary key fingerprint: E27C D9A1 F5AC C2FF 4BFE  7285 D7CF 6469 6A37 4FBE
```

The hash matches the line for `kexec-tools-2.0.32.tar.xz` in
`sha256sums.asc`. The "not certified" warning is normal: it means that you
have not signed these keys yourself. What matters is that the primary key
fingerprint matches a value you have **pinned** from an independent source,
as `scripts/kexec-tools-build.sh` does.

> **Note:** A Web Key Directory lookup for the maintainer's kernel.org
> address returned no key when this guide was written. The maintainer's key
> was fetched from `keyserver.ubuntu.com` and checked against the pinned
> fingerprint above. The autosigner key, in contrast, is served by WKD. The
> companion guide, Chapter 4, explains WKD and the kernel.org signing
> scheme in detail.

### 4.2.2 Build Dependencies

kexec-tools needs only a C toolchain, `make`, and optionally the
compression libraries. If you build from git rather than from a tarball, it
also needs `autoconf`, because `./bootstrap` generates `configure`.

| Distribution | Packages |
|---|---|
| Debian, Ubuntu, Mint | `build-essential zlib1g-dev liblzma-dev libzstd-dev` (+ `libxen-dev` for `--with-xen`, `autoconf` for git) |
| Fedora, RHEL family | `gcc make zlib-devel xz-devel libzstd-devel` (+ `glibc-static zlib-static xz-static` for static builds, where available; `xen-devel` for Xen) |
| openSUSE | `gcc make zlib-devel xz-devel libzstd-devel` (+ `glibc-devel-static` for static builds) |
| Arch | `base-devel zlib xz zstd` |
| Alpine | `build-base zlib-dev xz-dev zstd-dev` (+ `zlib-static xz-static zstd-static` for static builds; musl links statically without trouble) |
| Gentoo | the USE flags of Section 4.1.4 |

A static build needs the *static* archives (`libz.a`, `liblzma.a`,
`libzstd.a`) in addition to the headers. On Debian and Ubuntu, the `-dev`
packages include them. On the build host, `libzstd-dev` was not installed,
so `configure` disabled zstd, as the real output in Section 4.2.4 shows.

### 4.2.3 Configure Options

`./configure --help` in kexec-tools 2.0.32 has no `--enable-*` features.
Everything is a `--with`/`--without` package option or a variable. The
relevant part of the real output is:

```text
$ ./configure --help
(...)
System types:
  --build=BUILD     configure for building on BUILD [guessed]
  --host=HOST       cross-compile to build programs to run on HOST [BUILD]
  --target=TARGET   configure for building compilers for TARGET [HOST]

Optional Packages:
  --with-PACKAGE[=ARG]    use PACKAGE [ARG=yes]
  --without-PACKAGE       do not use PACKAGE (same as --with-PACKAGE=no)
  --with-objdir=<dir>     select directory for object files
  --with-gamecube         enable gamecube support
  --without-zlib          disable zlib support
  --without-lzma          disable lzma support
  --without-zstd          disable zstd support
  --without-xen           disable extended xen support
  --with-booke            build for booke

Some influential environment variables:
  CC          C compiler command
  CFLAGS      C compiler flags
  LDFLAGS     linker flags, e.g. -L<lib dir> if you have libraries in a
              nonstandard directory <lib dir>
  LIBS        libraries to pass to the linker, e.g. -l<library>
  CPPFLAGS    (Objective) C/C++ preprocessor flags, e.g. -I<include dir> if
              you have headers in a nonstandard directory <include dir>
  CPP         C preprocessor
(...)
```

In practice:

- **`--without-zlib`, `--without-lzma`, `--without-zstd`.** By default each
  library is used when its header and library are found. With one of them,
  kexec-tools can load kernels and initrds compressed with that algorithm,
  for example `Image.gz` on arm64 or a zboot payload. Disable one only to
  avoid a dependency.
- **`--without-xen`.** By default, Xen support (`kexec_load` through the
  hypervisor, `--exec-live-update`) is built when `xenctrl.h` is found.
- **`--with-booke`.** For PowerPC Book-E. **`--with-gamecube`** is
  historical.
- **`--with-objdir`.** Builds out of tree.
- **Standard autoconf options** also apply: `--prefix`, `--sbindir`, `--host`
  and `--build`. So do the variables `CC`, `CFLAGS`, `LDFLAGS` (`-static`),
  `BUILD_CC`, `TARGET_CC` and `TARGET_LD` (Section 4.2.6).

### 4.2.4 Native and Static Build

The static build used in this guide's QEMU tests was made with:

```sh
tar -xf kexec-tools-2.0.32.tar.xz && cd kexec-tools-2.0.32
./configure --prefix=/usr --sbindir=/usr/sbin LDFLAGS=-static
make -j8
make DESTDIR="$HOME/kt-root" install
```

Relevant lines of the real `configure` output:

```text
checking for zlib.h... yes
checking for inflateInit_ in -lz... yes
checking for lzma.h... yes
checking for lzma_code in -llzma... yes
checking for zstd.h... no
checking for xenctrl.h... no
checking for memfd_create... yes
configure: creating ./config.status
```

The link line of the real `make` output confirms what went into the binary:

- the UKI and PE-zboot loaders (`kexec/kexec-uki.o`,
  `kexec/kexec-pe-zboot.o`);
- the x86 loaders;
- zlib and LZMA.

The compiler printed four harmless `-Wunused-result` warnings. `make install`
placed five files:

```text
/usr/sbin/kexec
/usr/sbin/vmcore-dmesg
/usr/lib/kexec-tools/kexec_test
/usr/share/man/man8/kexec.8
/usr/share/man/man8/vmcore-dmesg.8
```

```text
$ file kt-root/usr/sbin/kexec
kt-root/usr/sbin/kexec: ELF 64-bit LSB executable, x86-64, version 1 (GNU/Linux), statically linked, (...), with debug_info, not stripped
$ ldd kt-root/usr/sbin/kexec
	not a dynamic executable
$ ls -l kt-root/usr/sbin/
-rwxr-xr-x 1 user user 1952088 Dec  5 15:32 kexec
-rwxr-xr-x 1 user user 1009008 Dec  5 15:32 vmcore-dmesg
```

`strip` reduces `kexec` to 1,373,592 bytes. That binary was copied into a
BusyBox initramfs and successfully loaded and executed a second kernel in
QEMU (Chapter 12).

> **Warning:** Do not `make install` a source build over the distribution's
> `/usr/sbin/kexec`. The package manager would overwrite it, and kdump
> services expect the packaged version. For local use, choose
> `--prefix=/usr/local`. For deployment, build a package (Section 4.2.5).

### 4.2.5 Packaging the Result

Choose one of these options:

- **A tarball of the `DESTDIR` tree.** This is the simplest form for
  initramfs images and test VMs:
  `tar -C "$HOME/kt-root" -czf kexec-tools-2.0.32-static-x86_64.tar.gz .`
- **An RPM.** The tarball contains `kexec-tools.spec` and the Makefile has
  an `rpm` target (`make rpm`). The configure output shows that it looks
  for `rpmbuild`. On Fedora and RHEL, it is usually better to rebuild the
  distribution's source RPM with the new tarball. That keeps the
  distribution's patches and file layout.
- **A `.deb`.** Take the distribution's source package
  (`apt source kexec-tools`), import the new upstream tarball, add a
  changelog entry, and run `dpkg-buildpackage -us -uc`. This keeps the
  Debian integration: `/etc/default/kexec`, `coldreboot`, debconf.
- **Arch, Gentoo, Alpine, Void.** Bump the version in the PKGBUILD, ebuild,
  APKBUILD or template, update the checksum, and rebuild with the
  distribution's tool.

The companion guide, Chapters 10 to 14, covers packaging tools in general.

### 4.2.6 Cross-Compiling for arm64 and riscv

kexec-tools uses standard autoconf cross-compilation. The `INSTALL` file
names the extra variables:

- `BUILD_CC` and `BUILD_CFLAGS`, for tools that run on the build host during
  the build;
- `TARGET_CC`, `TARGET_CCFLAGS` and `TARGET_LD`, for the purgatory and other
  target code.

If not set, `TARGET_CC` defaults to `CC`, and `configure` probes for
`${host}-gcc`. The cross toolchains are not installed on the build host, so
the commands below were not run:

```sh
# arm64 (Debian/Ubuntu: apt install gcc-aarch64-linux-gnu)
./configure --host=aarch64-linux-gnu --build=x86_64-pc-linux-gnu \
    --prefix=/usr --sbindir=/usr/sbin \
    CC=aarch64-linux-gnu-gcc BUILD_CC=gcc LDFLAGS=-static \
    --without-xen --without-zstd
make -j8 && make DESTDIR="$PWD/root-arm64" install

# riscv64 (apt install gcc-riscv64-linux-gnu)
./configure --host=riscv64-linux-gnu --build=x86_64-pc-linux-gnu \
    --prefix=/usr --sbindir=/usr/sbin \
    CC=riscv64-linux-gnu-gcc BUILD_CC=gcc LDFLAGS=-static \
    --without-xen --without-zstd
make -j8 && make DESTDIR="$PWD/root-riscv64" install
```

The compression libraries must be available for the target, in the cross
toolchain's sysroot. Otherwise `configure` disables them; pass `--without-*`
to make that explicit. For static cross builds with musl, a toolchain from
musl.cc or Alpine's cross packages is the easiest choice. The companion
guide, Chapter 19, covers cross toolchains, sysroots and testing foreign
binaries with `qemu-user`.

### 4.2.7 The Repository Script

`scripts/kexec-tools-build.sh` automates Sections 4.2.1 to 4.2.6. It
fetches the release from kernel.org and checks it twice before building:
the clearsigned `sha256sums.asc` must come from the kernel.org autosigner
and list the tarball's SHA-256, and the `.tar.sign` over the decompressed
tar must come from Simon Horman's key. Both fingerprints are **pinned**, and
the keys are fetched into a temporary GnuPG home, so your own keyring is not
touched. It then configures, builds and installs:

```sh
scripts/kexec-tools-build.sh --static --prefix /usr --destdir "$HOME/kt-root"
sudo scripts/kexec-tools-build.sh --version 2.0.32        # installs under /usr/local
scripts/kexec-tools-build.sh --version 2.0.32 --static \
    --cross aarch64-linux-gnu- --prefix /usr --destdir "$PWD/root-arm64"
scripts/kexec-tools-build.sh --version 2.0.32 --static --makedumpfile \
    --prefix /usr --destdir "$HOME/kt-root"
```

The default version is `latest` and the default prefix `/usr/local`;
without `--destdir`, the prefix must be writable. `-w DIR` chooses the
download and build directory, `-j N` the number of make jobs, and
`--no-install` stops after the build. `--makedumpfile` also builds
makedumpfile from its GitHub release tag; upstream publishes no signed
tarball or checksums, so the script prints a warning that this download is
not verified. `--no-verify` skips the kexec-tools checks as well and is
strongly discouraged. Annex A documents every option.

## 4.3 makedumpfile and crash from Source

Build these two from source only when your distribution's package is too
old for your kernel. Both tools must understand the kernel's memory layout:
page flags, `struct page`, the printk ring buffer, and so on. A new kernel
release can break an old makedumpfile or crash. Chapters 8 and 13 list the
known symptoms.

**makedumpfile** (github.com/makedumpfile/makedumpfile, releases 1.7.8 of
2025-10-30, 1.7.9 of 2026-04-20, 1.8.0 of 2026-10-30):

- Dependencies:
  - elfutils (`libelf`, `libdw`), zlib and bzip2;
  - optionally lzo, snappy and zstd for compressed dump formats.
- Debian and Ubuntu packages: `libelf-dev libdw-dev zlib1g-dev libbz2-dev
  liblzo2-dev libsnappy-dev libzstd-dev`.
- Fedora packages: `elfutils-devel zlib-devel bzip2-devel lzo-devel
  snappy-devel libzstd-devel`.
- The Makefile links statically by default. `LINKTYPE=dynamic` links
  dynamically, and `USELZO=on`, `USESNAPPY=on` and `USEZSTD=on` enable the
  compressors.

```sh
curl -fLO https://github.com/makedumpfile/makedumpfile/archive/refs/tags/1.8.0.tar.gz
tar -xf 1.8.0.tar.gz && cd makedumpfile-1.8.0
make LINKTYPE=dynamic USELZO=on USESNAPPY=on USEZSTD=on -j8
sudo make install                  # /usr/sbin/makedumpfile, makedumpfile-R.pl, man pages
makedumpfile --version
```

**crash** (github.com/crash-utility/crash, releases 9.0.1 of 2025-11-20,
9.0.2 of 2026-04-24, 9.0.3 of 2026-09-10):

- crash embeds a patched gdb. The first `make` downloads the gdb source
  tarball, so the build needs network access, `wget` and `patch`.
- Build dependencies, from its README:
  - Debian and Ubuntu: `make gcc g++ libncurses-dev zlib1g-dev
    liblzo2-dev libsnappy-dev bison wget patch texinfo libzstd-dev`;
  - Fedora: the corresponding `-devel` packages plus `gmp-devel` and
    `mpfr-devel`.
- `make target=ARM64` (or `X86_64`, `RISCV64`, `PPC64`, ...) builds a crash
  binary that runs on the host but analyzes dumps of another architecture.
- `make lzo`, `make snappy` and `make zstd` enable the compressed
  kdump formats that makedumpfile produces.

```sh
curl -fLO https://github.com/crash-utility/crash/archive/refs/tags/9.0.3.tar.gz
tar -xf 9.0.3.tar.gz && cd crash-9.0.3
make -j8                           # downloads and builds the embedded gdb
make zstd                          # optional: rebuild with zstd support
sudo make install
crash --version
```

> **Note:** Check that a GitHub tag archive is what the project publishes
> before you rely on it. Unlike kexec-tools, neither project signs its
> releases with PGP in a way this guide could verify. Prefer your
> distribution's package, or pin the tag's commit hash.

## 4.4 Verifying the Installation

First, check the version:

```text
$ kexec --version
kexec-tools 2.0.32
```

`kexec --help` lists the generic options, the image types compiled in
for this architecture, and the architecture options. Here is the real
output of the static x86_64 build, with the per-type option lists trimmed:

```text
$ kexec --help
kexec-tools 2.0.32
Usage: kexec [OPTION]... [kernel]
Directly reboot into a new kernel

 -h, --help           Print this help.
 -v, --version        Print the version of kexec.
 -f, --force          Force an immediate kexec,
                      don't call shutdown.
 -i, --no-checks      Fast reboot, no memory integrity checks.
 -x, --no-ifdown      Don't bring down network interfaces.
 -y, --no-sync        Don't sync filesystems before kexec.
 -l, --load           Load the new kernel into the
                      current kernel.
 -p, --load-panic     Load the new kernel for use on panic.
 -u, --unload         Unload the current kexec target kernel.
                      If capture kernel is being unloaded
                      specify -p with -u.
 -e, --exec           Execute a currently loaded kernel.
     --exec-live-update Execute a currently loaded xen image after
storing the state required to live update.
 -t, --type=TYPE      Specify the new kernel is of this type.
(...)
     --load-preserve-context Load the new kernel and preserve
                      context of current kernel during kexec.
     --load-jump-back-helper Load a helper image to jump back
                      to original kernel.
(...)
 -s, --kexec-file-syscall Use file based syscall for kexec operation
 -c, --kexec-syscall  Use the kexec_load syscall for for compatibility
                      with systems that don't support -s
 -a, --kexec-syscall-auto  Use file based syscall for kexec and fall
                      back to the compatibility syscall when file based
                      syscall is not supported or the kernel did not
                      understand the image (default)
 --hotplug            Do in-kernel update of kexec segments on CPU/Memory
                      hot add/remove events, avoiding the need to reload
                      kdump kernel on online/offline events.
 -d, --debug          Enable debugging to help spot a failure.
 -S, --status         Return 1 if the type (by default crash) is loaded,
                      0 if not.

Supported kernel file types and options: 
multiboot2-x86
(...)
elf-x86_64
(...)
multiboot-x86
(...)
elf-x86
(...)
bzImage64
    --entry-32bit         Use the kernels 32bit entry point.
    --real-mode           Use the kernels real mode entry point.
    --command-line=STRING Set the kernel command line to STRING.
    --append=STRING       Set the kernel command line to STRING.
    --reuse-cmdline       Use kernel command line from running system.
    --initrd=FILE         Use FILE as the kernel's initial ramdisk.
    --ramdisk=FILE        Use FILE as the kernel's initial ramdisk.
bzImage
(...)
beoboot-x86
(...)
nbi-x86

uki
     An UKI image.
Architecture options: 
     --reset-vga               Attempt to reset a standard vga device
     --serial=<port>           Specify the serial port for debug output
     --serial-baud=<baud_rate> Specify the serial port baud rate
     --console-vga             Enable the vga console
     --console-serial          Enable the serial console
     --pass-memmap-cmdline     Pass memory map via command line in kexec on panic case
     --noefi                   Disable efi support
     --reuse-video-type        Reuse old boot time video type blindly
```

Check that the image types you need appear in the list: `uki` here, or
`Image` and `vmlinuz` on arm64. Chapter 5 explains every option.

Next, check the kernel side. The running kernel exposes its kexec state in
sysfs and its policy in sysctl. The files below are defined in
`kernel/kexec_core.c` of 7.3.7:

| File | Present with | Meaning |
|---|---|---|
| `/sys/kernel/kexec_loaded` | `KEXEC_CORE` | `1` if a normal kexec image is loaded |
| `/sys/kernel/kexec_crash_loaded` | `CRASH_DUMP` | `1` if a capture kernel is loaded |
| `/sys/kernel/kexec_crash_size` | `CRASH_DUMP` | Size of the crash reservation in bytes. Writing a smaller value shrinks and releases it. |
| `/sys/kernel/kexec_crash_cma_ranges` | `CRASH_RESERVE` | Ranges reserved with `crashkernel=...,cma` |
| `/sys/kernel/crash_elfcorehdr_size` | `CRASH_HOTPLUG` | elfcorehdr buffer size that kexec-tools should use with `--hotplug` |
| `/sys/kernel/kexec/` | recent kernels | The same attributes without the `kexec_` prefix (`loaded`, `crash_loaded`, `crash_size`, ...). The old names above are kept as compatibility symlinks. |
| `/proc/sys/kernel/kexec_load_disabled` | `KEXEC_CORE` | `1` disables both load calls until the next boot. It cannot be reset to 0. |
| `/proc/sys/kernel/kexec_load_limit_panic`, `kexec_load_limit_reboot` | `KEXEC_CORE` | Remaining number of allowed loads; `-1` (default) means unlimited. Can only be decreased. |
| `/sys/kernel/vmcoreinfo` | `VMCORE_INFO` | Physical address and size of the VMCOREINFO note |
| `/sys/kernel/security/lockdown` | `SECURITY_LOCKDOWN_LSM` | Current lockdown mode in brackets |

```sh
grep -H . /sys/kernel/kexec_* /sys/kernel/crash_elfcorehdr_size 2>/dev/null
ls /sys/kernel/kexec/ 2>/dev/null
sysctl kernel.kexec_load_disabled kernel.kexec_load_limit_panic kernel.kexec_load_limit_reboot
cat /sys/kernel/security/lockdown
sudo kexec -S -l; echo "normal image loaded: $?"     # 1 = loaded
sudo kexec -S -p; echo "capture kernel loaded: $?"
```

On the build host (Ubuntu 22.04, kernel 6.8, Secure Boot), the real values
were:

```text
$ cat /sys/kernel/kexec_loaded /sys/kernel/kexec_crash_size /proc/sys/kernel/kexec_load_disabled
0
0
0
$ ls /sys/kernel/kexec
ls: cannot access '/sys/kernel/kexec': No such file or directory
$ cat /sys/kernel/security/lockdown
none [integrity] confidentiality
```

These values mean:

- nothing is loaded;
- no crash memory is reserved, because there is no `crashkernel=` on the
  command line;
- the loads are allowed by sysctl;
- the `/sys/kernel/kexec/` directory does not exist yet in 6.8;
- lockdown is in `integrity` mode, so only `kexec -s` with a signed kernel
  can work.

`scripts/kexec-reboot.sh --status` and `scripts/kdump-check.sh` perform
the same checks and print PASS, WARN or FAIL with hints. Chapter 5 uses
them before each load.

> **Kernel documentation:** [kdump](https://docs.kernel.org/admin-guide/kdump/kdump.html), [VMCOREINFO](https://docs.kernel.org/admin-guide/kdump/vmcoreinfo.html), [minimal requirements](https://docs.kernel.org/process/changes.html). See Annex E.




# 5. Using kexec

This chapter is the practical core of the guide. It covers every option of the
`kexec` command from kexec-tools 2.0.32 and then works through the everyday tasks:
loading a kernel, checking it, executing it, unloading it, changing the command
line, choosing between the two system calls, and loading compressed images and
Unified Kernel Images (UKIs). Unless a section says otherwise, the transcripts are
real output from QEMU/KVM guests running the 7.3.7 kernels described in
Section 5.3. Chapter 6 covers how distributions wrap these commands in their init
systems, and Chapter 7 explains what the kernel does with them.

The 2013 article showed one command, `kexec -l` followed by `kexec -e`, and that
is still the heart of it. Since then, three things have changed the way you use
the tool:

- a second system call, `kexec_file_load`, which the kernel parses and verifies
  itself;
- kernel lockdown and signature enforcement, which can refuse the classic call;
- systemd's `systemctl kexec`, which turns kexec into an orderly reboot.

Figure 5.1 shows the cycle that the rest of the chapter walks through: load,
check, execute, verify, and unload if you change your mind.

![Figure 5.1: The kexec cycle: load, check, execute (gracefully or directly), verify](diagrams/ch05-kexec-workflow.svg)

## 5.1 Choosing the Target Kernel and Checking the System

### 5.1.1 Which Kernel to Load

Every kexec starts with a choice of kernel, initramfs and command line. Four
choices cover almost every case:

| Target | Kernel and initramfs | Typical use |
|---|---|---|
| The running release | `/boot/vmlinuz-$(uname -r)` and its initramfs | Fast restart after a configuration change (Section 5.6) |
| The newest installed release | The highest version in `/boot`, or the `/vmlinuz` and `/initrd.img` symlinks on Debian and Ubuntu | Applying a kernel update without a firmware reboot (Section 5.7) |
| The default boot entry | The `linux` and `initrd` lines of the default BLS entry in `/boot/loader/entries/`, or `grubby --default-kernel` | Doing what the boot loader would do; this is what `systemctl kexec` loads by itself on UEFI systems (Section 6.2) |
| A UKI | A single `.efi` file in `EFI/Linux/` that contains kernel, initramfs and command line | Systems booted with systemd-boot and UKIs (Section 5.12) |

The command line is the third part of the choice: reuse the current one, change
it, or replace it (Section 5.8). The repository script maps these choices to
options: `scripts/kexec-reboot.sh --release REL`, `--default` (BLS entry, grubby,
or the newest installed kernel; the default selection), `--kernel IMG` or `--uki
FILE`, with `--reuse-cmdline` (the default), `--append` or `--cmdline`. It finds
the initramfs next to the kernel by each distribution's naming scheme; `--initrd
FILE` or `--no-initrd` overrides that. `--file` and `--classic` force `kexec -s` or
`kexec -c`; without them, the script picks `-s` when lockdown, `KEXEC_SIG_FORCE`,
Secure Boot or a UKI requires it.

### 5.1.2 Checking the Running System

kexec needs `CAP_SYS_BOOT`, so in practice it runs as root. Before you load
anything, check four things on the running system:

```sh
# Is kexec built in? These files exist only with CONFIG_KEXEC_CORE.
cat /sys/kernel/kexec_loaded /sys/kernel/kexec_crash_loaded
# Which load interfaces does the running kernel offer?
grep -E '^CONFIG_KEXEC(_FILE|_SIG|_SIG_FORCE)?=' /boot/config-$(uname -r)
# Has an administrator disabled kexec_load / kexec_file_load until reboot?
cat /proc/sys/kernel/kexec_load_disabled
# Is the kernel locked down? (needs securityfs mounted)
cat /sys/kernel/security/lockdown
```

`kexec_load_disabled` is a one-way switch: once set to 1 it cannot be cleared, and
both system calls fail with `EPERM`. The companion sysctls
`kernel.kexec_load_limit_reboot` and `kernel.kexec_load_limit_panic` count down the
number of loads that are still allowed (`-1` means unlimited). All three are
documented in `Documentation/admin-guide/sysctl/kernel.rst` and enforced by
`kexec_load_permitted()` in `kernel/kexec_core.c`. Chapter 3 lists the Kconfig
options, and Chapter 9 covers lockdown and signatures in depth.

The repository script `scripts/kexec-reboot.sh` (Annex A) runs these checks for
you as a preflight step. For example, `scripts/kexec-reboot.sh --default
--load-only -n` prints what it would load without touching the system.

## 5.2 Command-Line Reference (kexec-tools 2.0.32)

This reference was checked against three sources: `kexec --help` from the static
2.0.32 build, the man page `kexec/kexec.8`, and the option tables in the source
(`kexec/kexec.h`, `kexec/kexec.c`, `kexec/arch/x86_64/include/arch/options.h` and
`kexec/arch/arm64/include/arch/options.h`). Where these disagree, the source wins,
and the differences are noted.

### 5.2.1 Actions

Each invocation performs one main action. The action options set internal flags
(`do_load`, `do_exec`, `do_shutdown`, ...) in `main()` of `kexec/kexec.c`. When you
combine them, the last one on the command line usually wins.

| Option | Action | Notes |
|---|---|---|
| `-l`, `--load` | Load a kernel for a later `kexec -e` or `systemctl kexec` | Does not reboot |
| `-p`, `--load-panic` | Load a crash (kdump) kernel into the `crashkernel=` region | Fails with "Memory for crashkernel is not reserved" if there is no reservation (Chapter 8) |
| `-u`, `--unload` | Unload the normal image; with `-p`, unload the crash image | Uses `kexec_file_load` with `KEXEC_FILE_UNLOAD`, or `kexec_load` with zero segments |
| `-e`, `--exec` | Execute the loaded kernel now | Syncs and brings interfaces down, but does not stop services or unmount file systems |
| `-f`, `--force` | Load and execute in one call, without `shutdown` | Equivalent to `-l` followed by `-e` |
| (no action) | Load, then run `/sbin/shutdown -r now` | Relies on the shutdown scripts to call `kexec -e`; see Section 6.1 |
| `-S`, `--status` | Exit with 1 if an image is loaded, 0 if not | Checks the crash image by default; add `-l` to check the normal image |
| `--load-preserve-context` | Load an image that can jump back (kexec jump) | Requires `--mem-max`; `kexec_load` only; needs `CONFIG_KEXEC_JUMP` |
| `--load-jump-back-helper` | Load a helper that returns to the original kernel | Uses `--entry`; refused with `-s` |
| `--load-live-update`, `--exec-live-update` | Xen live update of the hypervisor | Only under Xen |
| `--print-ckr-size` | Print the size of the crash kernel reservation | Prints 0 when nothing is reserved |
| `-v`, `-h` | Version and help | |

The `-S` default surprises people. The man page says it "Return 1 if the type (by
default crash) is loaded", and the code agrees: without `-l`, `--status` checks
`/sys/kernel/kexec_crash_loaded`. To test the normal image, use `kexec -S -l` or
read `/sys/kernel/kexec_loaded`. Section 5.4 shows both.

### 5.2.2 System Call Selection

| Option | Meaning |
|---|---|
| `-s`, `--kexec-file-syscall` | Use only `kexec_file_load` (ignored under Xen) |
| `-c`, `--kexec-syscall` | Use only the classic `kexec_load` |
| `-a`, `--kexec-syscall-auto` | Try `kexec_file_load`, fall back to `kexec_load` (the default) |

Auto mode is the default in 2.0.32 (`do_kexec_file_syscall = 1` and
`do_kexec_fallback = 1` in `main()`). The fallback happens only for the errors
that mean "this kernel cannot do it": `ENOSYS`, `EINVAL`, `ENOEXEC` and `ENOTSUP`.
Signature and policy errors (`EKEYREJECTED`, `ENOKEY`, `EBADMSG`, `EPERM`, ...) are
final, which is what you want on a locked-down system. Figure 5.2 summarizes the
decision, and Section 5.10 shows each branch with real output.

![Figure 5.2: How kexec-tools 2.0.32 chooses between kexec_file_load and kexec_load](diagrams/ch05-syscall-choice.svg)

### 5.2.3 Shutdown Behavior

| Option | Meaning |
|---|---|
| `-x`, `--no-ifdown` | Do not bring network interfaces down before `-e` |
| `-y`, `--no-sync` | Do not call `sync()` before `-e` |

There is no `-z` option in 2.0.32; the option table in `kexec/kexec.h` stops at
`-y`. The "ifdown" step is done by kexec-tools itself (`kexec/ifdown.c`): it walks
the interfaces and clears `IFF_UP` with `ioctl()`. It has nothing to do with the
`ifdown` command of ifupdown.

### 5.2.4 Kernel, Initramfs and Command Line

| Option | Meaning |
|---|---|
| `--initrd=FILE`, `--ramdisk=FILE` | Initramfs for the new kernel |
| `--command-line=STR`, `--append=STR` | Command line for the new kernel |
| `--reuse-cmdline` | Start from the running kernel's `/proc/cmdline` |
| `--reuseinitrd` | Reuse the initrd from the first boot (needs `retain_initrd` on the current command line) |
| `--dtb=FILE` | Device tree blob (arm64; the 32-bit x86 `bzImage` loader; ppc64 as `--devicetreeblob`) |

Despite what the man page says, `--append` and `--command-line` are the same
option on x86_64 and arm64: both map to `OPT_APPEND`. Neither appends to anything
by itself. Text is appended only when you combine it with `--reuse-cmdline`, in
which case the loader calls `concat_cmdline(old, append)`. If you give neither
option, the new kernel gets an empty command line. Section 5.8 explains how
`--reuse-cmdline` cleans the old line.

### 5.2.5 Placement, Type and Diagnostics

| Option | Meaning |
|---|---|
| `--mem-min=ADDR`, `--mem-max=ADDR` | Restrict where kexec-tools places segments (classic call) |
| `--entry=ADDR` | Jump-back address for preserve-context images |
| `-t TYPE`, `--type=TYPE` | Force a loader (`bzImage64`, `elf-x86_64`, `multiboot2-x86`, `Image`, `uki`, ...) |
| `-i`, `--no-checks` | Tell the user-space purgatory to skip its SHA-256 check (classic call) |
| `--hotplug` | Let the kernel update the kdump segments on CPU or memory hotplug (needs `CONFIG_CRASH_HOTPLUG`) |
| `-d`, `--debug` | Print debug output; with `-s` it also sets `KEXEC_FILE_DEBUG`, so the kernel logs its placement decisions |

### 5.2.6 x86_64 Options

The x86_64 build supports these image types, in probe order: `multiboot2-x86`,
`elf-x86_64`, `multiboot-x86`, `elf-x86`, `bzImage64`, `bzImage`, `beoboot-x86`,
`nbi-x86` and `uki`. The architecture and loader options are:

| Option | Applies to | Meaning |
|---|---|---|
| `--real-mode` | bzImage, bzImage64, beoboot | Enter the kernel through its 16-bit real-mode entry point |
| `--entry-32bit` | bzImage64 | Use the 32-bit entry point instead of the 64-bit one |
| `--reset-vga` | all | Try to reset a standard VGA device in purgatory |
| `--console-vga`, `--console-serial` | all | Let purgatory print to VGA or serial |
| `--serial=PORT`, `--serial-baud=RATE` | all | Serial port and speed for purgatory messages |
| `--elf32-core-headers`, `--elf64-core-headers` | `-p` | Format of the ELF core headers for kdump (64-bit is the default on x86_64) |
| `--pass-memmap-cmdline` | `-p` | Pass the memory map to the capture kernel as `memmap=` parameters |
| `--noefi` | all | Do not pass EFI information to the new kernel |
| `--reuse-video-type` | all | Copy the current video type into the new boot parameters |
| `--args-linux`, `--args-elf`, `--args-none` | ELF images | How arguments are passed to an ELF kernel |
| `--module="MOD args"` | multiboot, multiboot2 | Add a boot module, such as a Linux kernel for Xen |
| `--dtb=FILE` | 32-bit bzImage loader only | Not accepted by the `bzImage64` loader |

The `--console-*`, `--serial*` and `--reset-vga` options affect the purgatory
that kexec-tools builds for `kexec_load`. With `kexec_file_load`, the kernel
supplies its own purgatory (`arch/x86/purgatory/`), and these options have no
effect. That purgatory does not print anything.

### 5.2.7 arm64 Options

On arm64, the loaders are `vmlinux` (ELF), `Image`, `uImage` (legacy U-Boot
images only; FIT images are not supported), `vmlinuz` (a PE
"zboot" compressed kernel, `vmlinuz.efi`) and `uki`. The arm64 options are
`--append`/`--command-line`, `--dtb`, `--initrd`/`--ramdisk`, `--reuse-cmdline`
and `--serial=NAME` (the console that purgatory prints to, such as `ttyAMA0`).
All of them are long options only. Section 5.14 explains when `--dtb` matters.

### 5.2.8 Exit Status and Common Messages

These values were observed in the guests and confirmed in the source:

| Situation | Message | Exit status |
|---|---|---|
| Success | (none) | 0 |
| `-s` on a kernel without `KEXEC_FILE` | `syscall kexec_file_load not available.` | 253 |
| A system call failed | `kexec_load failed: ...` or `kexec_file_load failed: ...` | 255 |
| Fatal user-space check (`die()`) | `Nothing has been loaded!`, `Memory for crashkernel is not reserved`, ... | 1 |
| Wrong `-t` type | `Wrong file type elf-x86_64, file matches type bzImage64` | 255 |

## 5.3 The Test Bench: Running the Examples in QEMU

Never experiment with `kexec -e` on a machine you care about. Every transcript in
this chapter, and in Chapter 7, comes from a disposable QEMU/KVM guest that boots
straight into a BusyBox initramfs. The setup is small enough to rebuild in a
minute:

- **Kernel A** (`7.3.7-kexec`): x86_64 with `KEXEC`, `KEXEC_FILE`, `KEXEC_SIG`,
  `KEXEC_JUMP`, `KEXEC_HANDOVER`, `CRASH_DUMP`, the lockdown LSM, `DEBUG_FS` and
  `KPROBE_EVENTS`. It has `FTRACE` but not `FUNCTION_TRACER`, so the traces in
  Chapter 7 use kprobe events.
- **Kernel B** (`7.3.7`): defconfig plus the KVM guest fragment. It has `KEXEC`
  and `CRASH_DUMP` but not `KEXEC_FILE`.
- **The first initramfs** holds a static BusyBox, the static `kexec` 2.0.32 binary
  built in Chapter 4, both kernels, a gzip-compressed copy of kernel A, an
  objcopy-built UKI, and a small second-stage initramfs. Its `/init` mounts `/proc`,
  `/sys`, `/dev` and a tmpfs on `/tmp`, then runs the test named by a `t=`
  parameter on the kernel command line.
- **The second-stage initramfs** prints `uname -r`, `/proc/cmdline`, a few `dmesg`
  lines and the `Kernel code` lines of `/proc/iomem`, then powers off.

The QEMU command line is the usual one for a serial-console kernel:

```sh
qemu-system-x86_64 -enable-kvm -cpu host -m 2048 -smp 2 \
  -nographic -no-reboot \
  -kernel bzImage-kexec -initrd stage1.cpio \
  -append "console=ttyS0 panic=-1 t=basic"
```

`-no-reboot` together with `panic=-1` turns a kernel panic into a QEMU exit, so a
failed kexec ends the run instead of hanging it. Inside the guest, each test runs
commands like this one:

```sh
kexec -l /k/bzImage-kexec --initrd=/initrd2.cpio.gz \
      --reuse-cmdline --append='stage=2'
kexec -e
```

The repository automates the same idea. `scripts/kexec-qemu-test.sh --kernel A
--second-kernel B --mode kexec --file` builds the initramfs, boots kernel A, kexecs
into B and prints PASS or FAIL; `--mode kdump` and `--mode jump` exercise the other
paths (jump mode fails on 7.3.7, Section 5.13), `--classic` switches to
`kexec_load`, and `--kexec` names the static kexec binary to put into the guest.
Chapter 12 covers it in detail, including arm64 guests.

> **Note:** The guests have no firmware boot loader between the two kernels, so
> they show what kexec itself does. On real hardware, the time you save also
> depends on the firmware, the disks and the services that a full reboot would
> restart. Chapter 11 measures that.

## 5.4 Load, Check, Execute, Verify

Figure 5.1 (at the start of this chapter) shows the cycle that every kexec
reboot follows. First, load the kernel and its initramfs, reusing the current
command line and adding one parameter:

```text
# uname -r
7.3.7-kexec
# cat /proc/cmdline
console=ttyS0 panic=-1 t=basic 
# grep -E 'Kernel (code|data)' /proc/iomem
  27e00000-290f0d77 : Kernel code
  29a00000-29cece3f : Kernel data
# cat /sys/kernel/kexec_loaded
0
# kexec -S -l; echo $?
0
# kexec -l /k/bzImage-kexec --initrd=/initrd2.cpio.gz --reuse-cmdline --append='stage=2'
# cat /sys/kernel/kexec_loaded
1
# kexec -S -l; echo $?
1
# kexec -S; echo $?
0
```

The last two commands show the `-S` default described in Section 5.2.1:
`kexec -S -l` reports the normal image (1, loaded), while plain `kexec -S` reports
the crash image (0, nothing loaded). A load prints nothing on success, and the
kernel logs nothing either. Only `kexec_file_load` with `-d` produces kernel
messages (Section 5.10).

Next, execute. In this initramfs there are no services to stop, so `kexec -e` is
safe. On a real system, use `systemctl kexec` instead (Chapter 6):

```text
# kexec -e
[    0.000000] Linux version 7.3.7-kexec (user@host) (gcc (Ubuntu 11.4.0-1ubuntu1~22.04.3) 11.4.0, GNU ld (GNU Binutils) 2.46.1) #1 SMP PREEMPT_DYNAMIC Sat Dec  5 15:37:44 CET 2026
[    0.000000] Command line: console=ttyS0 panic=-1 t=basic  stage=2
```

The first kernel prints nothing more, because its console log level is 1 in this
test. The next line on the serial port already comes from the new kernel. Finally,
verify in the new kernel:

```text
STAGE2: second kernel up
# uname -r
7.3.7-kexec
# cat /proc/cmdline
console=ttyS0 panic=-1 t=basic  stage=2
# grep -E 'Kernel (code|data)' /proc/iomem
  3f400000-406f0d77 : Kernel code
  41000000-412ece3f : Kernel data
```

The new kernel has the extra `stage=2` parameter, and its `Kernel code` region is
at a different physical address (0x3f400000 instead of 0x27e00000). That is KASLR
choosing a new location inside the new kernel's decompressor; Section 7.10 explains
how. On a real system, also check the `systemd-analyze` timings, the presence of
the expected modules, and the hardware that matters to you: network interfaces,
storage and GPUs (Chapter 13).

## 5.5 Unloading

`kexec -u` discards a loaded image and frees its memory. Afterward, `kexec -e`
refuses to run, because kexec-tools checks `/sys/kernel/kexec_loaded` before it
calls `reboot()`:

```text
# kexec -l /k/bzImage-kexec --initrd=/initrd2.cpio.gz --command-line='console=ttyS0'
# cat /sys/kernel/kexec_loaded
1
# kexec -u
# cat /sys/kernel/kexec_loaded
0
# kexec -e; echo $?
Nothing has been loaded!
1
```

An image loaded with one system call can be unloaded with the other. Both calls
replace the same `kexec_image` pointer in the kernel:

```text
# kexec -c -l /k/bzImage-kexec --initrd=/initrd2.cpio.gz --command-line='console=ttyS0'
# kexec -s -u; echo $?
0
# cat /sys/kernel/kexec_loaded
0
```

To unload a crash kernel, add `-p`: `kexec -p -u`. Loading a new image replaces
the previous one atomically, so you do not need to unload before you load again.

## 5.6 Rebooting into the Running Kernel

The most common production use is a quick reboot into the same kernel, for
example after a configuration change or to clear a leak. Point `-l` at the image
that matches `uname -r`, add its initramfs, and reuse the command line:

```sh
kexec -l /boot/vmlinuz-"$(uname -r)" \
      --initrd=/boot/initrd.img-"$(uname -r)" \
      --reuse-cmdline
systemctl kexec
```

The initramfs is named `/boot/initrd.img-REL` on Debian and Ubuntu,
`/boot/initramfs-REL.img` on Fedora, RHEL and Arch, and `/boot/initrd-REL` on
openSUSE. On BLS systems, the paths are in `/boot/loader/entries/*.conf`.
`scripts/kexec-reboot.sh --release "$(uname -r)" --exec --yes` resolves those names
for you. Annex B gives the per-distribution table.

> **Tip:** On systemd 255 and later, `systemctl reboot` performs the kexec by
> itself when an image is loaded (Section 6.2). The first command alone then turns
> the next ordinary reboot into a kexec reboot.

## 5.7 Loading a Different Kernel Version

kexec does not care whether the new kernel matches the running one. In this run,
kernel B (`7.3.7`, without `KEXEC_FILE`) loads and starts kernel A
(`7.3.7-kexec`). Because kernel B lacks `kexec_file_load`, `-s` fails, while the
default auto mode silently falls back to `kexec_load`:

```text
TEST nofile: first kernel 7.3.7
# uname -r
7.3.7
# kexec -s -l /k/bzImage-kexec --initrd=/initrd2.cpio.gz --command-line='console=ttyS0'; echo $?
syscall kexec_file_load not available.
253
# kexec -l /k/bzImage-kexec --initrd=/initrd2.cpio.gz --reuse-cmdline --append='stage=2'; echo $?
0
# kexec -e
STAGE2: second kernel up
# uname -r
7.3.7-kexec
# cat /proc/cmdline
console=ttyS0 panic=-1 t=nofile  stage=2
```

Things to check when you switch versions:

- **Modules.** The new kernel needs `/lib/modules/REL` and an initramfs built for
  it. kexec does not rebuild anything.
- **Old into new, or new into old.** Both directions work as long as each kernel
  can be booted normally. A much older kernel may not understand everything the
  loader passes, such as `setup_data` types it does not know. It ignores them.
- **Downgrades under lockdown.** With `KEXEC_SIG`, the target must be signed by a
  key that the running kernel trusts, whatever its version (Chapter 9).

## 5.8 Command-Line Parameters

You have three ways to give the new kernel a command line:

- `--command-line='...'` (or `--append='...'`) sets the exact line.
- `--reuse-cmdline` copies the running kernel's line.
- `--reuse-cmdline --append='...'` copies it and adds text at the end.

Figure 5.3 shows how `--reuse-cmdline` builds the line inside kexec-tools. The
parser calls `get_command_line()` in `kexec/kexec.c`, which reads `/proc/cmdline`,
strips the trailing newline, and removes two parameters:

- `BOOT_IMAGE=` always. GRUB (and LILO before it) adds `BOOT_IMAGE=/vmlinuz-REL`
  to record the path of the image it loaded. After a kexec, that value would
  describe the old image, not the new one, and tools that read it, such as some
  initramfs and kdump scripts, would be misled. The source comment says it plainly:
  "remove the BOOT_IMAGE from lilo (and others) since that doesn't make sense here
  any more. The kernel could be different even if we reuse the commandline."
- `crashkernel=` only when loading a panic kernel (`-p`), because the capture
  kernel must not try to reserve memory for yet another crash kernel. Every
  `crashkernel=` occurrence is removed, so `crashkernel=X,high` and
  `crashkernel=Y,low` both go.

![Figure 5.3: How --reuse-cmdline builds the next command line from /proc/cmdline](diagrams/ch05-reuse-cmdline-seq.svg)

Everything else is kept, including `root=`, `ro`, `quiet`, `nokaslr` and any
`kexec`-unfriendly parameters such as `initrd=` from an EFI stub boot. Remove those
yourself. If you build the line by hand from `/proc/cmdline`, do what kexec-tools
does:

```sh
# Remove BOOT_IMAGE=..., keep the rest, add one parameter.
CMDLINE=$(sed -e 's/\(^\| \)BOOT_IMAGE=[^ ]*//' /proc/cmdline)
kexec -l /boot/vmlinuz-6.18.4 --initrd=/boot/initrd.img-6.18.4 \
      --command-line="$CMDLINE systemd.unit=rescue.target"
```

Two details from the real runs:

- The new line in Section 5.4 is `t=basic  stage=2`, with two spaces. The running
  line ended with a space, and `concat_cmdline()` adds another before the appended
  text. The kernel does not care.
- With `-p` and `-s`, the kernel itself prepends `elfcorehdr=` to the capture
  kernel's line. The `-d` output in Section 7.9 shows `Final command line is: elfcorehdr=0x69000000 console=ttyS0 ...`, with
  `crashkernel=256M` gone.

The command line is limited to the kernel's `COMMAND_LINE_SIZE` (2048 bytes on
x86_64); `kexec_file_load` rejects a longer one with "Kernel command line too
long". systemd 261 and later can also override the line of an automatically
loaded entry with `systemctl kexec --kernel-cmdline=...` (Section 6.2).

## 5.9 With and Without an Initramfs

The initramfs is optional for kexec, exactly as it is for a firmware boot. Without
`--initrd`, kexec-tools sets `KEXEC_FILE_NO_INITRAMFS`, and the new kernel must find
its root file system with built-in drivers and a `root=` parameter. If you forget
both, the result looks like any other boot without a root:

```text
# kexec -l /k/bzImage-kexec --command-line='console=ttyS0 panic=-1 stage=2'
# kexec -e
[    0.911923] VFS: Cannot open root device "" or unknown-block(0,0): error -19
[    0.911927] Please append a correct "root=" boot option; here are the available partitions:
[    0.911962] Kernel panic - not syncing: VFS: Unable to mount root fs on unknown-block(0,0)
```

In practice:

- **Distribution kernels** load the storage and file-system drivers from the
  initramfs, so always pass the matching `--initrd`, and rebuild it first if you
  changed `/etc/crypttab`, `/etc/fstab` or the module set.
- **Custom kernels** with the root device drivers built in can boot without one;
  pass `root=` explicitly (or reuse it with `--reuse-cmdline`).
- **`--reuseinitrd`** reuses the initramfs that the current kernel was started
  with. It works only if that kernel was booted with `retain_initrd`, which keeps
  the image in memory instead of freeing it. Otherwise kexec-tools stops:

```text
# kexec -l /k/bzImage-kexec --reuseinitrd --command-line='console=ttyS0'; echo $?
unrecoverable error: current boot didn't retain the initrd for reuse.
1
```

## 5.10 `kexec_file_load` (`-s`) versus `kexec_load` (`-c`)

Chapter 2 introduced the two system calls. In practice, the difference is who
parses the image and builds the memory segments:

- With `kexec_load` (`-c`), kexec-tools reads the image, picks addresses, builds
  `boot_params`, relocates its own purgatory, computes the SHA-256 digest and hands
  the kernel a list of raw segments. The kernel only copies them. Because the
  kernel cannot tell what those bytes are, lockdown refuses this call.
- With `kexec_file_load` (`-s`), kexec-tools passes two file descriptors and a
  command line. The kernel parses the image, checks its signature, places the
  segments and adds its own purgatory.

Figure 5.4 follows the `-c` path through kexec-tools, from the file-type probe to
the system call.

![Figure 5.4: Inside kexec-tools: probe, build segments, relocate purgatory, then kexec_load, and later reboot(LINUX_REBOOT_CMD_KEXEC)](diagrams/ch05-kexec-tools-internals-seq.svg)

### 5.10.1 What `-d` Shows

With `-c -d`, kexec-tools prints everything it decided. This is the end of the
output for kernel A and the stage-2 initramfs in a 2 GiB guest (the relocation
lines for purgatory are omitted):

```text
# kexec -d -c -l /k/bzImage-kexec --initrd=/initrd2.cpio.gz --command-line='console=ttyS0 panic=-1 stage=2'
Try gzip decompression.
Try LZMA decompression.
kernel: 0x7f361e8b5010 kernel_size: 0xe4e400
MEMORY RANGES
0000000000000400-000000000009fbff (0)
000000000009fc00-000000000009ffff (1)
00000000000f0000-00000000000fffff (1)
0000000000100000-000000007ffdffff (0)
000000007ffe0000-000000007fffffff (1)
00000000feffc000-00000000feffffff (1)
00000000fffc0000-00000000ffffffff (1)
...
Loaded purgatory at addr 0x7ffd7000
Loaded real_mode_data and command line at 0x7ffd1000
kernel init_size 0x2b59000
Loaded 64bit kernel at 0x7d400000
Loaded initrd at 0x7d22d000 size 0x1d20d6
...
kexec_load: entry = 0x7ffd76b0 flags = 0x3e0000
nr_segments = 5
segment[0].buf   = 0xbc46870
segment[0].bufsz = 0x30
segment[0].mem   = 0x100000
segment[0].memsz = 0x1000
segment[1].buf   = 0x7f361e6e2010
segment[1].bufsz = 0x1d20d6
segment[1].mem   = 0x7d22d000
segment[1].memsz = 0x1d3000
segment[2].buf   = 0x7f361e8ba010
segment[2].bufsz = 0xe49400
segment[2].mem   = 0x7d400000
segment[2].memsz = 0x2b59000
segment[3].buf   = 0xbc4dc90
segment[3].bufsz = 0x505f
segment[3].mem   = 0x7ffd1000
segment[3].memsz = 0x6000
segment[4].buf   = 0xbc46af0
segment[4].bufsz = 0x7198
segment[4].mem   = 0x7ffd7000
segment[4].memsz = 0x9000
```

How to read it:

- The `(0)` and `(1)` ranges are RAM and reserved memory from the firmware map.
- `flags = 0x3e0000` is `KEXEC_ARCH_X86_64` (62) in the upper 16 bits.
- Segment 0 is a 48-byte (0x30) `setup_data` record of type `SETUP_RNG_SEED`: a
  16-byte header followed by 32 random bytes from `getrandom()`, which seed the new
  kernel's random number generator (and its KASLR).
- Segment 1 is the initramfs, segment 2 the protected-mode kernel (`memsz` is the
  bzImage's `init_size`, the room the decompressor needs), segment 3 the
  `boot_params` "zero page" with the command line, and segment 4 the relocated
  purgatory.
- `entry` points into purgatory, not into the kernel. Purgatory checks the digest
  and then jumps to the kernel (Section 7.7).
- Every `bufsz` is no larger than its `memsz`; the kernel zero-fills the rest.

With `-s -d`, user space has little to say (the "Try ... decompression" lines come
from the decompression probe), but kexec-tools sets `KEXEC_FILE_DEBUG`, and the
kernel logs its own decisions:

```text
# kexec -d -s -l /k/bzImage-kexec --initrd=/initrd2.cpio.gz --command-line='console=ttyS0 panic=-1 stage=2'
Try gzip decompression.
Try LZMA decompression.
# dmesg | grep -iE 'kexec|purgatory|segment|Loaded|E820|command line|nr_segments|kernel:' | tail -40
...
[    0.632097] kexec_file: kernel: 000000006959a019 kernel_size: 0xe4e400
[    0.632553] kexec-bzImage64: Loaded purgatory at 0x7ffdb000
[    0.632555] kexec-bzImage64: Loaded boot_param, command line and misc at 0x7ffd9000 bufsz=0x1110 memsz=0x2000
[    0.632556] kexec-bzImage64: Loaded 64bit kernel at 0x7d400000 bufsz=0xe49400 memsz=0x2b59000
[    0.632585] kexec-bzImage64: Loaded initrd at 0x7d22d000 bufsz=0x1d20d6 memsz=0x1d20d6
[    0.632586] kexec-bzImage64: Final command line is: console=ttyS0 panic=-1 stage=2
[    0.632588] kexec-bzImage64: E820 memmap:
[    0.632588] kexec-bzImage64: 0000000000000000-000000000009fbff (1)
[    0.632589] kexec-bzImage64: 000000000009fc00-000000000009ffff (2)
[    0.632590] kexec-bzImage64: 00000000000f0000-00000000000fffff (2)
[    0.632590] kexec-bzImage64: 0000000000100000-000000007ffdffff (1)
[    0.632591] kexec-bzImage64: 000000007ffe0000-000000007fffffff (2)
[    0.632591] kexec-bzImage64: 00000000feffc000-00000000feffffff (2)
[    0.632592] kexec-bzImage64: 00000000fffc0000-00000000ffffffff (2)
[    0.660350] kexec_file: nr_segments = 4
[    0.660352] kexec_file: segment[0]: buf=0x00000000efeb903d bufsz=0x4000 mem=0x7ffdb000 memsz=0x5000
[    0.660356] kexec_file: segment[1]: buf=0x0000000009625fe7 bufsz=0x1110 mem=0x7ffd9000 memsz=0x2000
[    0.660358] kexec_file: segment[2]: buf=0x0000000045bfd197 bufsz=0xe49400 mem=0x7d400000 memsz=0x2b59000
[    0.667918] kexec_file: segment[3]: buf=0x000000004166d53d bufsz=0x1d20d6 mem=0x7d22d000 memsz=0x1d3000
[    0.668326] kexec_file: kexec_file_load: type:0, start:0x7ffdb0f0 head:0x8ed9002 flags:0x8
```

The two calls make the same choices for the big pieces: the kernel at 0x7d400000
and the initramfs at 0x7d22d000, both placed top-down below the end of RAM. The
kernel path needs only four segments, because the RNG seed and the other
`setup_data` records live inside the `boot_params` segment. `flags:0x8` is
`KEXEC_FILE_DEBUG`, and `head:0x8ed9002` is the first indirection page with the
`IND_INDIRECTION` bit (0x2) set, which Section 7.2 explains.

### 5.10.2 What Each Call Fails On

| Situation | `-c` (`kexec_load`) | `-s` (`kexec_file_load`) | Default (auto) |
|---|---|---|---|
| Kernel built without `KEXEC_FILE` | works | `syscall kexec_file_load not available.` | falls back to `-c`, works |
| Kernel locked down (`lockdown=integrity` or Secure Boot) | `EPERM` | works only for an image signed with a trusted key; unsigned gives `EPERM` | same as `-s`, no fallback |
| `CONFIG_KEXEC_SIG_FORCE` (or the IMA architecture policy) | not affected by the option itself; refused under lockdown | signature required | same as `-s` |
| ELF `vmlinux` on x86_64 | works | refused (`Invalid memory segment` in 2.0.32) | refused, see below |
| UKI | refused | works (kexec-tools extracts the kernel) | works |
| `--load-preserve-context`, `--load-jump-back-helper` | works | refused | uses `-c` |
| `--dtb` on arm64 | used | ignored: the kernel builds the DTB | |
| KHO (`kho=on`) | not supported | required | |
| Xen dom0 | used (through hypercalls) | ignored (forced to `-c`) | `-c` |

The lockdown rows, from a guest booted with `lockdown=integrity`:

```text
# mount -t securityfs none /sys/kernel/security; cat /sys/kernel/security/lockdown
none [integrity] confidentiality
# kexec -c -l /k/bzImage-kexec --initrd=/initrd2.cpio.gz --command-line='console=ttyS0'; echo $?
kexec_load failed: Operation not permitted
entry       = 0x7ffd76b0 flags = 0x3e0000
nr_segments = 5
...
255
# kexec -s -l /k/bzImage-kexec --initrd=/initrd2.cpio.gz --command-line='console=ttyS0'; echo $?
kexec_file_load failed: Operation not permitted
255
# kexec -l /k/bzImage-kexec --initrd=/initrd2.cpio.gz --command-line='console=ttyS0'; echo $?
kexec_file_load failed: Operation not permitted
255
```

The kernel log of the same run names the cause. Each refused load, including a
fourth one of the UKI from Section 5.12, left one line (other lines trimmed):

```text
# dmesg | grep -iE 'lockdown|kexec'
...
[    0.000000] Kernel is locked down from command line; see man kernel_lockdown.7
[    0.534650] Lockdown: swapper/0: hibernation is restricted; see man kernel_lockdown.7
[    0.679363] Lockdown: kexec: kexec of unsigned images is restricted; see man kernel_lockdown.7
[    0.694814] Lockdown: kexec: kexec of unsigned images is restricted; see man kernel_lockdown.7
[    0.704531] Lockdown: kexec: kexec of unsigned images is restricted; see man kernel_lockdown.7
[    0.717303] Lockdown: kexec: kexec of unsigned images is restricted; see man kernel_lockdown.7
```

The message is printed with `pr_notice_ratelimited()` in
`security/lockdown/lockdown.c`, so when loads are retried in quick succession some
of them may leave no line. Its console level is "notice": with a quiet console
(`dmesg -n 1`, `quiet`) it reaches only the ring buffer, so look with `dmesg`, not
on the console.

The test kernel is not signed, so `kexec_file_load` also refuses it. In
`kimage_validate_signature()`, a failed signature check is fatal when lockdown is
active (or with `KEXEC_SIG_FORCE`), and is only logged at debug level otherwise.
That is why the same unsigned image loads with `-s` on the same kernel without
`lockdown=`. Chapter 9 signs the image and shows the successful case.

The ELF row is a kexec-tools 2.0.32 quirk worth knowing. The x86_64 kernel only
has a `bzImage64` loader for `kexec_file_load`, so an ELF `vmlinux` must go
through `kexec_load`. In file mode, however, kexec-tools still runs its ELF loader
first, and the loader rejects every segment against a memory map that only the
classic path fills in. The program then exits instead of falling back:

```text
# kexec -s -l /k/vmlinux-nofile --command-line='console=ttyS0'; echo $?
Invalid memory segment 0x1000000 - 0x2bd5fff
1
# kexec -l /k/vmlinux-nofile --command-line='console=ttyS0'; echo $?
Invalid memory segment 0x1000000 - 0x2bd5fff
1
```

With `-c`, the same `vmlinux` loads (as segments at 0x1000000 and 0x2c00000, its
`p_paddr` values). For ELF images, always pass `-c`.

> **Tip:** Use the default auto mode on general-purpose systems, `-s` where
> lockdown or Secure Boot is in effect (it gives the clearest errors), and `-c`
> only for formats or features that need it: ELF, multiboot, kexec jump and Xen.
> `scripts/kexec-reboot.sh` makes the same choice in its `auto` mode.

## 5.11 Compressed Images

An x86 `bzImage` is already compressed: it contains a decompressor and a
compressed payload. Some distributions also compress the file itself, and kexec
images fetched over the network often arrive as `.gz`. kexec-tools handles that in
user space. `slurp_decompress_file()` tries gzip, then LZMA (and zstd if built
with it), and works on the result. With `-s`, it passes the decompressed bytes to
the kernel through a `memfd`, so the kernel never sees the compression:

```text
# kexec -s -l /k/bzImage-kexec.gz --initrd=/initrd2.cpio.gz --command-line='console=ttyS0'; echo $?
0
# kexec -c -l /k/bzImage-kexec.gz --initrd=/initrd2.cpio.gz --command-line='console=ttyS0'; echo $?
0
```

Because the bytes the kernel verifies are the decompressed image, a signed
`bzImage` keeps its signature after `gzip` and `gunzip`. A signature over the
`.gz` file itself, as some update systems use, is a different thing and is not
checked by kexec.

On arm64 the situation differs. The kernel's `kexec_file_load` loader only
accepts the raw `Image`. kexec-tools decompresses `Image.gz` like any other file,
and 2.0.32 also unpacks EFI "zboot" images (`vmlinuz.efi`, a PE file with a
compressed payload) through its `vmlinuz` loader (`kexec/kexec-pe-zboot.c`).
Several distributions now ship zboot kernels on arm64, so use a recent
kexec-tools there (Chapter 4 explains how to check the version).

## 5.12 Unified Kernel Images

A UKI is a single PE/EFI binary that bundles an EFI stub, the kernel (`.linux`),
an initramfs (`.initrd`), a command line (`.cmdline`), `os-release` data and
optionally a DTB and a splash image. systemd's `ukify` builds them today, but on a
host with only the systemd 249 stub you can still build one with `objcopy`, which
is how this test image was made:

```sh
printf 'NAME="Test"\nID=test\nVERSION_ID=1\nPRETTY_NAME="kexec guide test UKI"\n' > os-release
printf 'console=ttyS0 panic=-1 uki=1' > cmdline.txt
objcopy \
  --add-section .osrel=os-release        --change-section-vma .osrel=0x20000 \
  --add-section .cmdline=cmdline.txt     --change-section-vma .cmdline=0x30000 \
  --add-section .linux=bzImage-kexec     --change-section-vma .linux=0x2000000 \
  --add-section .initrd=initrd2.cpio.gz  --change-section-vma .initrd=0x3000000 \
  /usr/lib/systemd/boot/efi/linuxx64.efi.stub uki.efi
objdump -h uki.efi | grep -E 'osrel|cmdline|linux|initrd'
```

```text
  6 .osrel        00000044  0000000000020000  0000000000020000  0000c800  2**2
  7 .cmdline      0000001c  0000000000030000  0000000000030000  0000ca00  2**2
  8 .linux        00e4e400  0000000002000000  0000000002000000  0000cc00  2**2
  9 .initrd       001d20d6  0000000003000000  0000000003000000  00e5b000  2**2
```

The 7.3.7 kernel has no PE or UKI loader of its own for `kexec_file_load`; the
support is in user space. kexec-tools 2.0.32 has a `uki` loader for x86_64 and
arm64 (`kexec/kexec-uki.c`). It finds the `.linux` and `.initrd` sections, writes them to
temporary files in `/tmp` (so `/tmp` must be writable), and hands the extracted
kernel to the normal loader. It works only with `kexec_file_load`:

```text
# kexec -c -l /k/uki.efi --command-line='console=ttyS0'; echo $?
Could not find a free area of memory of 0x1000 bytes...
locate_hole failed
1
# kexec -d -s -l /k/uki.efi --command-line='console=ttyS0 panic=-1 stage=2 from=uki'
Try gzip decompression.
Try LZMA decompression.
# ls -la /tmp
total 33040
drwxrwxrwt    2 0        0              120 Dec  5 14:42 .
drwxrwxr-x   10 1000     1000           240 Dec  5 14:42 ..
-rw-------    1 0        0          1909248 Dec  5 14:42 InitrdJgBdeL
-rw-------    1 0        0          1909248 Dec  5 14:42 Initrdz74Ua8
-rw-------    1 0        0         15000576 Dec  5 14:42 Kernel5QAfI4
-rw-------    1 0        0         15000576 Dec  5 14:42 Kernelswyap2
# cat /sys/kernel/kexec_loaded
1
# kexec -e
STAGE2: second kernel up
# uname -r
7.3.7-kexec
# cat /proc/cmdline
console=ttyS0 panic=-1 stage=2 from=uki
```

Four things to note from this run:

- **The `.cmdline` section is ignored.** kexec-tools 2.0.32 defines the section
  name but never reads it. The new kernel got the `--command-line` given on the
  command line, not `uki=1`. Pass the line yourself, for example with
  `--reuse-cmdline`.
- **The embedded initramfs is used** when you do not pass `--initrd`.
- **Temporary files are left behind**, two per load attempt here (the probe ran
  twice). They are in `/tmp`, readable only by root; clean them up on long-running
  systems.
- **The signature that matters is the inner kernel's.** The kernel verifies the
  extracted `bzImage`, not the UKI's own Authenticode signature, so under lockdown
  the inner kernel must be signed too (it is, in distribution UKIs). Chapter 9
  discusses what this means for the measured-boot guarantees of a UKI.

systemd 261 and later can do the extraction itself when `systemctl kexec` loads a
UKI boot entry (Section 6.2).

## 5.13 Placement, Kexec Jump and Other Advanced Options

**Placement.** `--mem-min` and `--mem-max` restrict where kexec-tools places
segments with `kexec_load`. Here, all five segments land between 512 MiB and
1 GiB:

```text
# kexec -c -d --mem-min=0x20000000 --mem-max=0x3fffffff -l /k/bzImage-kexec --initrd=/initrd2.cpio.gz --command-line='console=ttyS0' 2>&1 | grep -E '^Loaded|^segment.*mem '
Loaded purgatory at addr 0x3fff7000
Loaded real_mode_data and command line at 0x3fff1000
Loaded 64bit kernel at 0x3d400000
Loaded initrd at 0x3d22d000 size 0x1d20d6
segment[0].mem   = 0x20000000
segment[1].mem   = 0x3d22d000
segment[2].mem   = 0x3d400000
segment[3].mem   = 0x3fff1000
segment[4].mem   = 0x3fff7000
```

With `-s`, the kernel decides placement, and `--mem-min` has no effect, although
the load still succeeds.

**Kexec jump.** `--load-preserve-context` loads a kernel that can return to the
current one, the mechanism behind hibernation experiments and firmware-call
helpers (Section 2.6). kexec-tools insists on `--mem-max`, because it must back up
all memory below that limit, and the kernel refuses any load larger than half of
RAM. In a 2 GiB guest, `--mem-max=0x3fffffff` produced a 977 MiB backup segment
and failed with `kexec_load failed: Invalid argument`; `--mem-max=0x1fffffff`
worked:

```text
# kexec -c --load-preserve-context --mem-max=0x1fffffff /k/bzImage-kexec --initrd=/initrd2.cpio.gz --command-line='console=ttyS0'; echo $?
0
# kexec -s -l --load-jump-back-helper /k/bzImage-kexec; echo $?
--load-jump-back-helper not supported with kexec_file_load
1
```

Loading works, but the full round trip does not. In the automated test
(`scripts/kexec-qemu-test.sh --mode jump`, Chapter 12), kernel A loaded B with
`--load-preserve-context` and jumped into it, but B's `kexec -c
--load-jump-back-helper` failed with "Cannot allocate memory" (`kexec: Could not
allocate control_code_buffer` in B's log). kexec-tools passes the helper as one
zero-length segment, which `kimage_is_destination_range()` in 7.3.7 treats as
covering all of memory. Even with a hand-written helper that loaded, A did not
resume in QEMU. Treat kexec jump as broken on 7.3.7 with kexec-tools 2.0.32
(Section 11.4).

**Forcing a type.** `-t` skips the probe. It is useful when two loaders could
match, and it stops early when the file does not match:

```text
# kexec -c -t elf-x86_64 -l /k/bzImage-kexec --command-line='console=ttyS0'; echo $?
Wrong file type elf-x86_64, file matches type bzImage64
255
```

**Skipping the purgatory check.** `-i` sets a `skip_checks` variable in the
purgatory that kexec-tools builds, so the SHA-256 verification is skipped at exec
time. It saves a few milliseconds on huge initramfs images, and it removes your
protection against memory corruption between load and exec. It has no effect with
`-s`, whose purgatory belongs to the kernel.

## 5.14 arm64 Specifics

Most of this chapter applies unchanged to arm64. The differences are about the
image format and the firmware description:

- **Image formats.** The kernel's own `kexec_file_load` loader
  (`arch/arm64/kernel/kexec_image.c`) accepts only the uncompressed `Image` with
  its arm64 header. kexec-tools adds user-space support for `Image.gz` and other
  compressed files, the PE zboot `vmlinuz.efi`, `vmlinux` (ELF) and UKIs, and
  passes a decompressed `Image` to the kernel.
- **The device tree on DT systems.** The new kernel needs a flattened device tree
  (FDT). With `kexec_load`, kexec-tools uses the `--dtb` file, or else reads
  `/sys/firmware/fdt` (the blob the current kernel booted with), falling back to
  `/proc/device-tree`. It then updates `/chosen` with the new `bootargs` and the
  initramfs location. With `kexec_file_load`, `--dtb` is ignored (the debug output
  says `dtb: (ignored)`), and the kernel builds the new FDT from its own boot FDT
  with `of_kexec_alloc_and_setup_fdt()`. To boot a board with a different DTB, use
  `-c --dtb=board.dtb`.
- **EFI and ACPI systems.** Servers boot with ACPI, and the EFI stub creates only a
  minimal FDT whose `/chosen` node points to the UEFI system table and memory map.
  You do not supply a DTB on these machines; both paths carry the stub's FDT over,
  and the new kernel finds ACPI through EFI as usual.
- **Registers at entry.** The new kernel starts with the MMU off and the physical
  address of the DTB in `x0`, exactly as the arm64 boot protocol requires
  (Section 7.8).

```sh
# arm64, DT board: classic call with an explicit DTB
kexec -c -l /boot/Image --initrd=/boot/initrd.img --dtb=/boot/dtbs/board.dtb \
      --reuse-cmdline
# arm64 server (EFI + ACPI) with a compressed or zboot kernel
kexec -s -l /boot/vmlinuz-"$(uname -r)" --initrd=/boot/initramfs-"$(uname -r)".img \
      --reuse-cmdline
```

> **Note:** The host used for this guide had no `qemu-system-aarch64`, so the
> arm64 statements come from the 7.3.7 and kexec-tools 2.0.32 sources, not from a
> run. `scripts/kexec-qemu-test.sh --arch arm64` (Chapter 12) runs the same tests
> on an arm64 guest.

## 5.15 Multiboot, Xen and Other Non-Linux Targets

kexec started as a general boot loader, and kexec-tools still loads more than
Linux. Most of these paths use `kexec_load`, because the kernel only parses
Linux images itself:

- **ELF images** (`elf-x86_64`, `elf-x86`): any statically linked ELF executable
  with physical load addresses, such as test kernels, memtest-style tools or other
  operating systems. `--args-linux`, `--args-elf` and `--args-none` choose how
  arguments are passed.
- **Multiboot and Multiboot2** (`multiboot-x86`, `multiboot2-x86`): kernels that
  follow the GRUB Multiboot specifications, with modules given by `--module`.
  The usual example is booting the Xen hypervisor with a dom0 kernel and an
  initramfs as modules:

```sh
kexec -c -l /boot/xen.gz --command-line="dom0_mem=4G console=com1" \
      --module="/boot/vmlinuz-6.18.4 root=/dev/sda2 ro console=hvc0" \
      --module="/boot/initrd.img-6.18.4"
```

- **Under Xen**, kexec-tools detects the hypervisor and talks to it through
  hypercalls instead of the Linux system calls. `kexec_file_load` is never used,
  and `--load-live-update` and `--exec-live-update` drive Xen's live update.
- **Legacy formats** such as `beoboot-x86` and `nbi-x86` (network boot images)
  remain in the source but are rarely used.

These paths are tested far less than `bzImage64`. Try them in a VM first.

> **Kernel documentation:** [kernel parameters](https://docs.kernel.org/admin-guide/kernel-parameters.html), [x86 boot protocol](https://docs.kernel.org/arch/x86/boot.html), [arm64 booting](https://docs.kernel.org/arch/arm64/booting.html), [RISC-V boot](https://docs.kernel.org/arch/riscv/boot.html), [EFI boot stub](https://docs.kernel.org/admin-guide/efi-stub.html), [bootconfig](https://docs.kernel.org/admin-guide/bootconfig.html), [initramfs](https://docs.kernel.org/filesystems/ramfs-rootfs-initramfs.html). See Annex E.


# 6. kexec and the Init System

`kexec -e` is the fastest way to start a new kernel, and also the most brutal. It
is a reboot without a shutdown: services are not stopped, file systems are not
unmounted, and databases are not told anything. This chapter explains how to get
a clean kexec reboot from the init system instead, and how each major
distribution wires kexec into it in 2026. Many of the 2013 article's Debian
details no longer apply, and Section 6.4 corrects them.

## 6.1 Graceful versus Direct

kexec-tools offers three ways to start a loaded kernel, and the init system adds
two more. They differ in what happens before the `reboot(LINUX_REBOOT_CMD_KEXEC)`
system call:

| Command | Services stopped | File systems | When to use |
|---|---|---|---|
| `kexec -e` | no | `sync()` only; still mounted read-write | initramfs, rescue shells, test VMs, kdump-like tools |
| `kexec -f IMAGE ...` | no | `sync()` only | the same, loading and executing in one call |
| `kexec IMAGE ...` (no action option) | yes, through `/sbin/shutdown -r now` | unmounted by the shutdown scripts | sysvinit-era scripts that call `kexec -e` at the end |
| `systemctl kexec` | yes | unmounted or remounted read-only | systemd systems: the normal choice |
| `systemctl reboot` with an image loaded | yes | unmounted | systemd 255 and later, which kexec automatically |
| `systemctl soft-reboot` | yes | the root may be switched | user-space-only restart, no new kernel |

Before calling `reboot()`, `kexec -e` does only two things: `sync()` (unless
`-y`) and taking the network interfaces down (unless `-x`). The file systems are
still mounted read-write when the old kernel disappears. Journaling file systems
recover, but you lose anything that was still in an application's memory, and
anything a service would have written at shutdown: database checkpoints, the RAID
"clean" flag, state files. Network peers see TCP connections vanish without a FIN.

> **Warning:** On a production system, never run `kexec -e` from a normal shell.
> Use `systemctl kexec` (or your init system's equivalent), which stops services in
> dependency order, unmounts file systems and only then switches kernels.

The kernel itself does part of a clean shutdown in both cases. `kernel_kexec()`
calls the reboot notifiers and `device_shutdown()`, which quiesces devices and
stops their DMA (Section 7.6). What it cannot do is shut down user space; that is
the init system's job.

## 6.2 systemd: `systemctl kexec` and `kexec.target`

On systemd, a kexec reboot is a normal shutdown transaction that ends with a
different final system call. Figure 6.1 shows the sequence:

1. `systemctl kexec` checks whether a kernel is loaded and, if not, tries to load
   one (see below).
2. It starts `kexec.target`. The systemctl(1) man page describes the final step as
   "equivalent to `systemctl start kexec.target --job-mode=replace-irreversibly
   --no-block`".
3. PID 1 stops all units, unmounts file systems and disables swap, exactly as for a
   reboot.
4. `systemd-kexec.service`, pulled in by `kexec.target`, makes PID 1 execute
   `/usr/lib/systemd/systemd-shutdown kexec`.
5. `systemd-shutdown` kills the remaining processes, remounts what is left
   read-only, detaches loop and DM devices, runs the executables in
   `/usr/lib/systemd/system-shutdown/` with the argument `kexec` (with a 90-second
   safety timeout), and finally calls `reboot(LINUX_REBOOT_CMD_KEXEC)`. If that
   call returns, it falls through to a normal reboot.

![Figure 6.1: systemctl kexec, from the user to the new kernel](diagrams/ch06-systemctl-kexec-seq.svg)

systemd.special(7) documents the target and tells applications not to start it
directly: "Applications wanting to reboot the system should not start this unit
directly, but should instead execute `systemctl kexec` (possibly with the
`--no-block` option) or call systemd-logind(8)'s
`org.freedesktop.login1.Manager.RebootWithFlags()` D-Bus method directly."

### 6.2.1 Automatic Loading of the Default Boot Entry

If nothing is loaded, `systemctl kexec` loads a kernel itself. The current man
page (systemd 262) says: "This command will load a kexec kernel if one was not
loaded yet or fail. ... To load a kernel, an enumeration is performed following
the UAPI.1 Boot Loader Specification, and the default boot entry is loaded. For
this step to succeed, the system must be using UEFI and the boot loader entries
must be configured appropriately."

The feature has a history worth knowing, because the version on your system
decides what happens. These facts were checked against the systemd source and
NEWS:

| systemd | Change |
|---|---|
| 236 | `systemctl kexec` loads the default boot entry when nothing is loaded (commit "systemctl: make sure the kernel is loaded before kexec'ing"; not mentioned in NEWS) |
| 239 era (2018) | With `--force`, a failed load falls through to a normal reboot |
| 253 | `systemctl kexec` supports Xen |
| 254 | `--when=` schedules a reboot, poweroff, halt or kexec; `systemctl soft-reboot` added |
| 255 | `systemctl reboot` performs a kexec when an image is already loaded, unless `SYSTEMCTL_SKIP_AUTO_KEXEC=1` is set |
| 261 | `--kernel-cmdline=` overrides the command line; systemctl calls `kexec_file_load()` itself and uses the `kexec` binary only as a fallback, so kexec-tools is no longer needed on most systems; UKI and compressed kernels are extracted when the kernel rejects them; PID 1 can preserve file-descriptor stores across kexec with LUO/KHO |
| 262 | `--kernel-cmdline-reuse` option; a `KExecCount` manager property |

The limits are the same in every version that has the feature. Automatic loading
needs a UEFI boot and Boot Loader Specification entries: Type 1 entries in
`/boot/loader/entries/` or `/efi/loader/entries/`, or Type 2 UKIs in
`EFI/Linux/`. Entries with several initrd lines are refused. On a BIOS machine, or
with plain GRUB menus, you get an error such as "No kexec kernel loaded and
autodetection failed", and you must load the kernel yourself first (Section 5.6).

> **Note:** The 2018 change dates from the systemd 239 development cycle, based on
> the commit date; we did not find it in NEWS. The UKI extraction is in the v261
> and v262 sources but not in NEWS either. Check `systemctl --version` and test on
> your own systems.

### 6.2.2 Useful Options

- `systemctl kexec --force` (`-f`) skips the orderly stop of units: processes are
  killed and file systems are unmounted or remounted read-only, but services do
  not run their stop actions. It also lets the command continue as a normal reboot
  when no kernel can be loaded. Unlike reboot and poweroff, a doubled `-ff` does
  not apply to kexec.
- `systemctl kexec --when=+5min` (254+) schedules the kexec; `--when=show` and
  `--when=cancel` inspect or cancel it.
- `SYSTEMCTL_SKIP_AUTO_KEXEC=1 systemctl reboot` (255+) forces a firmware reboot
  even though an image is loaded. You can also run `kexec -u` first.
- Hooks in `/usr/lib/systemd/system-shutdown/` receive `kexec` as their first
  argument, so they can distinguish a kexec reboot from a cold one.

### 6.2.3 Checking What Will Happen

```sh
cat /sys/kernel/kexec_loaded            # 1 if an image is loaded
systemctl --version | head -1           # 255 or later: reboot auto-kexecs
bootctl list                            # the BLS entries systemctl would use
systemctl list-dependencies kexec.target
```

## 6.3 `systemctl soft-reboot`: Restarting User Space Only

`systemctl soft-reboot` (systemd 254) is often confused with kexec, but it does
not start a new kernel at all. Figure 6.2 shows the sequence. PID 1 runs a normal
shutdown transaction for user space, sends SIGTERM and then SIGKILL to the
remaining processes, switches the root file system to `/run/nextroot/` if that
directory exists, and re-executes itself. The kernel, its uptime, its loaded
modules and its memory stay in place. The systemd-soft-reboot.service(8) man page
lists the drawbacks: "the kernel is not reset", and kernel settings are not reset
either.

![Figure 6.2: systemctl soft-reboot restarts user space; the kernel keeps running](diagrams/ch06-soft-reboot-seq.svg)

Choose by what you need to replace:

| You changed | Use |
|---|---|
| Only user-space packages, or the whole root file system image | `systemctl soft-reboot` |
| The kernel, its command line or kernel-level state | `systemctl kexec` |
| Firmware, microcode that needs a reset, or hardware state | a full reboot |

Since systemd 255, `systemctl reboot` performs a soft-reboot automatically when
`/run/nextroot/` is set up, much as it performs a kexec when a kernel is loaded.

## 6.4 Debian, Ubuntu and Linux Mint

The 2013 article said that installing kexec-tools on Debian or Ubuntu replaced the
ordinary `reboot` with a kexec reboot, configured through `/etc/default/kexec`, and
that `coldreboot` restored a firmware reboot using a `/tmp/no-kexec-reboot` flag.
Most of that is history now.

### 6.4.1 The Package Today

The facts below come from the Debian source package on sources.debian.org.
Versions in December 2026: 1:2.0.32-3 in sid and forky, 1:2.0.29-2 in trixie,
1:2.0.25-3+deb12u3 in bookworm.

- **The automatic kexec reboot is gone.** The 1:2.0.27-1 changelog (October 2023)
  says: "Removed init files. Removed automatic kexec reboot when enabled and
  associated config option (kexec-tools/load_kexec or LOAD_KEXEC in
  /etc/default/kexec). kexec reboot functionality has been integrated into
  systemctl now." Trixie and later therefore never replace `reboot`.
- **A loader script replaces the init scripts.** The package provides
  `kexec-load-kernel`, and the changelog recommends `kexec-load-kernel; systemctl
  kexec` or `kexec-load-kernel; reboot`.
- **There are no systemd units.** The package runs `dh_installsystemd` but ships no
  unit files. Since 1:2.0.32-3, the old sysvinit scripts `kexec` and `kexec-load`
  are back as examples only, installed under `/usr/share/doc/kexec-tools/`
  (Debian bug #1111802); README.debian explains how to copy them into place.
- **One debconf question remains:** `kexec-tools/use_grub_config` ("Read GRUB
  configuration file to load the kernel?"), a boolean whose default is false.

`/etc/default/kexec` is created by the package's `postinst` script, which also
removes any old `LOAD_KEXEC` line:

```ini
# Defaults for kexec-tools
KERNEL_IMAGE="/vmlinuz"
INITRD="/initrd.img"
# If empty, use current /proc/cmdline
APPEND=""
USE_GRUB_CONFIG=false
```

When the system uses `/boot` symlinks (`link_in_boot=yes` in
`/etc/kernel-img.conf`), the paths become `/boot/vmlinuz` and `/boot/initrd.img`.
Snippets in `/etc/default/kexec.d/` are read as well. `kexec-load-kernel` does the
following:

1. It exits if an image is already loaded.
2. If `/no-kexec-reboot` exists, it deletes the file and exits without loading.
3. It reads the variables, or the GRUB default entry when `USE_GRUB_CONFIG=true`.
4. It runs `kexec -l "$KERNEL_IMAGE" --initrd="$INITRD" --append="$REAL_APPEND"`,
   where an empty `APPEND` means the current `/proc/cmdline`.

### 6.4.2 `coldreboot` in 2026

`coldreboot` still exists (it comes from `debian/patches/coldreboot.patch`), but
the flag file moved from `/tmp` to the root directory:

```sh
NOKEXECFILE=/no-kexec-reboot
touch $NOKEXECFILE
/sbin/reboot $*
```

The flag matters only if something calls `kexec-load-kernel` during the shutdown,
such as the example `kexec-load` script on a sysvinit system. On a systemd system
with nothing loaded, `reboot` is already a cold reboot, and README.debian says so:
"On systems with systemd, "reboot" command will by default do a cold reboot. To
kexec a new kernel with systemd, use "systemctl kexec" after loading a kernel."
The one case to watch is a kernel loaded earlier: on systemd 255 and later,
`reboot` then turns into a kexec. Run `kexec -u` (or set
`SYSTEMCTL_SKIP_AUTO_KEXEC=1`) when you need a real firmware reboot.

Figure 6.3 contrasts the two Debian flows: the loader at shutdown, and the
explicit `systemctl kexec`.

![Figure 6.3: Debian's kexec-load-kernel (with the coldreboot flag) and systemctl kexec](diagrams/ch06-debian-vs-systemctl-seq.svg)

### 6.4.3 What Changed, for Readers of the 2013 Article

In bookworm and earlier, the package asked "Should kexec-tools handle reboots?"
(`kexec-tools/load_kexec`, asked at high priority) and stored the answer as
`LOAD_KEXEC` in `/etc/default/kexec`. The 2013 article's claim that installing the
package replaces `reboot` was already out of date when it was written: the
1:2.0.3-2 changelog entry (January 2013) says "Changed the default for kexec to not
be enabled", and 1:2.0.24-1 (2022) repeats that "kexec is disabled by default in
/etc/default/kexec". Oddly, bookworm's debconf template still declares
`Default: true`, so what an installation ended up with depended on whether the
question was shown and how it was answered; check the file rather than assuming. The `kexec-load` init script
loaded the kernel only when a reboot was in progress. On systemd it checked
`systemctl list-jobs reboot.target`, on sysvinit it checked for runlevel 6, and
it honored the `/no-kexec-reboot` flag. Bookworm's 1:2.0.25-3+deb12u1 then masked
`kexec.service` so that the init script would not handle kexec on systemd
systems. If you upgrade a machine that still has `LOAD_KEXEC=true`, the setting
silently stops working; replace it with an explicit `kexec-load-kernel` followed by
`systemctl kexec`.

### 6.4.4 Ubuntu and Linux Mint

Ubuntu 24.04 LTS (1:2.0.28-0ubuntu3) is based on Debian's 1:2.0.27-1, so it has
neither `LOAD_KEXEC` nor the automatic reboot. Ubuntu 25.10 ships 1:2.0.31-1ubuntu2
and 26.04 LTS 1:2.0.32-3ubuntu1. Ubuntu adds a finalrd hook for kexec, and
`crashkernel=` is handled by the kdump-tools package (Chapter 8). Linux Mint uses
Ubuntu's packages. We did not inspect Ubuntu's packaging files in detail; check
`/usr/share/doc/kexec-tools/` on your release.

A clean kexec reboot into the newest installed kernel on Debian or Ubuntu:

```sh
sudo apt install kexec-tools
sudo kexec-load-kernel          # uses /etc/default/kexec
sudo systemctl kexec
```

## 6.5 Fedora, RHEL and Derivatives

Fedora and the RHEL family (CentOS Stream, AlmaLinux, Rocky Linux) never kexec
automatically. The `kexec-tools` package is small: the Fedora rawhide spec
(2.0.32-4) installs `kexec`, `vmcore-dmesg` and their man pages, and no units. The
kdump service moved out: Fedora split `kdump-utils` and `makedumpfile` from
`kexec-tools` in April 2024 (2.0.28-10, first released in Fedora 41), and RHEL 10
uses the same three packages. On RHEL 9 and older, kdump is still part of
`kexec-tools`. Either way, kdump is separate from kexec reboots (Chapter 8).

These systems use BLS entries, managed by `grubby`, so the default entry is easy
to query:

```sh
K=$(grubby --default-kernel)                     # /boot/vmlinuz-REL
I=/boot/initramfs-"${K#/boot/vmlinuz-}".img
kexec -l "$K" --initrd="$I" --reuse-cmdline
systemctl kexec
```

On UEFI systems with systemd 236 or later, a bare `systemctl kexec` can also load
the default BLS entry by itself, as described in Section 6.2.1. That covers Fedora
and RHEL 8 and later booted through UEFI. On BIOS systems, load the kernel first.
With Secure Boot enabled, these distributions lock down the kernel, so loads go
through `kexec_file_load` with signed kernels (Chapter 9).

> **Note:** We could not reach the RHEL 10 documentation directly; the package
> split is confirmed by Red Hat's issue tracker and by the Fedora spec files. Check
> `rpm -q kexec-tools kdump-utils makedumpfile` on your release.

## 6.6 openSUSE and SLES

openSUSE does not use `/etc/sysconfig/kexec`; current Factory packages ship no
sysconfig file for kexec. Instead, `kexec-tools` provides `kexec-load.service`,
which loads the default boot loader entry with `kexec-bootloader` from the
`update-bootloader` package (perl-Bootloader):

```ini
[Unit]
Description=load default kernel into the current kernel
Documentation=man:kexec(8)
DefaultDependencies=no
Before=shutdown.target umount.target final.target

[Service]
Type=oneshot
ExecStart=/usr/sbin/kexec-bootloader

[Install]
WantedBy=kexec.target
```

`kexec-bootloader` "takes the default section of the boot loader configuration
and loads that kernel and initrd with kexec -l", and supports `--dry-run` and
`--debug`. The SUSE documentation for SLES 16.1 describes the current flow: on
UEFI systems with BLS entries, `systemctl kexec` loads the kernel itself;
otherwise, run `kexec-bootloader` first. It also notes that "As long as a kernel is
loaded, every reboot uses Kexec, including a reboot with systemctl reboot." To
reproduce the old SLE behavior of kexec on every reboot, the kexec-bootloader(8)
man page suggests making `reboot.target` an alias of `kexec.target`:

```sh
ln -s /usr/lib/systemd/system/kexec.target /etc/systemd/system/reboot.target
```

Be careful with the `WantedBy=kexec.target` pattern: `systemctl kexec` checks for a
loaded kernel before it starts `kexec.target`. On a non-UEFI or non-BLS system, it
fails before the unit ever runs. The unit is useful together with the
`reboot.target` alias, or with systemctl from before version 236.

## 6.7 Arch Linux

Arch packages kexec-tools without any integration. The ArchWiki "Kexec" page
(revision of 2026-10-28) gives a template unit, enabled per kernel package:

```ini
[Unit]
Description=load %i kernel into the current kernel
Documentation=man:kexec(8)
DefaultDependencies=no
Before=shutdown.target umount.target final.target

[Service]
Type=oneshot
ExecStart=/usr/bin/kexec -l /boot/vmlinuz-%i --initrd=/boot/initramfs-%i.img --reuse-cmdline

[Install]
WantedBy=kexec.target
```

```sh
systemctl enable kexec-load@linux.service     # or kexec-load@linux-lts
systemctl kexec
```

The wiki warns that this unit fails if `/boot` is not on the root file system,
because `/boot` may already be unmounted when the unit runs. It gives an
alternative that loads from `ExecStop=` of a unit started at boot. The same caveat
as for openSUSE applies: with systemd 236 and later, `systemctl kexec` needs a
loaded kernel or a loadable BLS entry before `kexec.target` starts. On systems
with systemd-boot, the default entry is loaded automatically anyway, unless it
lists several initrds (for example a separate microcode image).

## 6.8 Gentoo

Gentoo's `sys-apps/kexec-tools` (2.0.32-r1, stable on amd64, arm64 and x86) has
the most complete integration of the major distributions. It installs:

- an OpenRC script `/etc/init.d/kexec`;
- `/etc/kexec.conf`, with `/etc/conf.d/kexec` as a symlink to it;
- a systemd unit `kexec.service` that runs `kexec-auto-load`.

The variables in `/etc/kexec.conf` are all commented out by default:

| Variable | Meaning |
|---|---|
| `BOOTPART` | Boot partition to mount (default `/boot`) |
| `KNAME` | Kernel or UKI to load; `-` disables kexec |
| `INITRD` | Initramfs |
| `KPARAM` | Kernel parameters (the current command line is reused otherwise) |
| `KEXEC_OPT_ARGS` | Extra options for `kexec` |
| `DONT_MOUNT_BOOT` | Do not mount `BOOTPART` |
| `LOAD_DURING_SHUTDOWN` | OpenRC only: load at shutdown (default yes) |
| `ROOTPART` | OpenRC only: root partition |

The OpenRC script loads the kernel when the service stops during a reboot, with
`kexec ${KEXEC_OPT_ARGS} --reuse-cmdline -l IMAGE --initrd=...`, and unloads it
when the system is halting instead of rebooting. OpenRC's own shutdown then
performs the kexec: `openrc-shutdown --kexec` (`-K`) exists, and openrc-init falls
back to a normal reboot if the kexec fails. To skip kexec once, create `/nokexec`:

```sh
rc-update add kexec default     # the script acts when it stops
touch /nokexec && reboot         # one cold reboot
```

The systemd unit has `ConditionPathExists=!/nokexec`. Its helper reads the
defaults recorded by `installkernel` and understands UKIs.

## 6.9 Alpine Linux

Alpine's `kexec-tools` package (2.0.32-r2 in the community repository) ships only
the binaries, with no OpenRC script. If you need kexec reboots on Alpine, write a
small OpenRC service modeled on Gentoo's, or call `kexec -l` yourself and use
`openrc-shutdown --kexec`. Check that your OpenRC version supports that option.

## 6.10 NixOS

NixOS enables kexec support by default with `boot.kexec.enable`, which defines a
`prepare-kexec` service in `nixos/modules/system/boot/kexec.nix`:

```text
systemd.services.prepare-kexec = {
  wantedBy = [ "kexec.target" ]; before = [ "systemd-kexec.service" ];
  ...
  exec kexec --load "$p/kernel" --initrd="$p/initrd" \
       --append="$(cat "$p/kernel-params") init=$p/init"
```

Here `$p` is the current system profile, so `systemctl kexec` boots the latest
generation without passing through the boot loader menu. The service does nothing
if a kernel is already loaded. The netboot installer modules also build kexec
bundles (`system.build.kexecTree`, a tree with `bzImage`, `initrd.gz` and a
`kexec-boot` script), which are a popular way to install NixOS on rented servers
from any running Linux system (Chapter 10).

## 6.11 Void Linux, sysvinit and BusyBox Systems

**Void Linux (runit).** `/etc/runit/3` runs the scripts in
`/etc/runit/shutdown.d/`. `90-kexec.sh` executes `kexec -e` when the system is
rebooting (`/run/runit/reboot` is executable), kexec is installed, and the system
is not running in a container. So on Void, `kexec -l ...` followed by `reboot` is
a clean kexec reboot.

**sysvinit.** Debian's `/etc/init.d/reboot` has no kexec hook. You can install
Debian's example `kexec` script, which is ordered after `umountroot` and runs
`kexec -e` in runlevel 6 when an image is loaded. sysvinit 3.08 and later also
have `reboot -k` (and `halt -k`), which asks init to kexec and falls back to a
normal reboot.

**BusyBox init and embedded systems.** BusyBox's `init`, `reboot` and `halt` have
no kexec support. Add the kexec step yourself at the end of the shutdown script,
after everything is unmounted or remounted read-only:

```sh
#!/bin/sh
# /etc/init.d/rcK excerpt (BusyBox): final step of a reboot
kill -TERM -1; sleep 2; kill -KILL -1
sync
umount -a -r
mount -o remount,ro /
if [ "$(cat /sys/kernel/kexec_loaded)" = 1 ]; then
    exec kexec -e
fi
```

Initramfs-based tools such as the test bench of Section 5.3, recovery systems and
network installers have nothing to stop, and calling `kexec -e` directly is the
right choice there.

`scripts/kexec-reboot.sh --exec --yes` (Annex A) follows the same rules. When
systemd is PID 1 it runs `systemctl kexec`. On any other init system it refuses to
run `kexec -e`, because that would stop no service, unless you add
`--force-direct`; it then runs `sync` and `kexec -e` immediately. Use
`--force-direct` only in an initramfs or a rescue system, or wire the kexec into
your shutdown scripts as shown above and run the script with `--load-only`.

## 6.12 How Will My Reboot Happen?

Figure 6.4 combines the rules of this chapter into one decision chart. Start from
the command you type and follow the questions: whether systemd is PID 1, whether a
kernel is already loaded, the systemd version, and whether systemctl can load a
BLS entry by itself.

![Figure 6.4: How will my reboot happen? A decision chart for systemd and other init systems](diagrams/ch06-reboot-decision.svg)

The short version for 2026:

- **systemd 255 and later:** if `/sys/kernel/kexec_loaded` is 1, both `systemctl
  reboot` and `systemctl kexec` kexec. If it is 0, `reboot` is a cold reboot and
  `systemctl kexec` tries the default BLS or UKI entry on UEFI machines.
- **systemd before 255:** only `systemctl kexec` kexecs.
- **OpenRC, runit and sysvinit:** kexec happens only if a service or shutdown
  script you enabled calls it.

> **Kernel documentation:** [kernel parameters](https://docs.kernel.org/admin-guide/kernel-parameters.html) (`reboot=`, `init=`, `rdinit=`), [no working init found](https://docs.kernel.org/admin-guide/init.html). See Annex E.


# 7. Inside kexec: How a Kernel Replaces Itself

This chapter follows a kexec reboot through the kernel source, from the system
call that loads the image to the first instruction of the new kernel. It replaces
the internals section of the 2013 article, which described 32-bit x86 and kernels
of the 2.6 era. All code excerpts and function names come from Linux 7.3.7 and
were checked with `grep` in that tree. The traces and `dmesg` lines come from the
QEMU guests of Section 5.3.

## 7.1 What Changed Since the 2013 Description

Several statements in the original article are no longer true, and some were
specific to 32-bit x86 even then:

- **"The kernel runs at a fixed address, so the new kernel must load where the old
  one is."** x86 kernels have been relocatable for years (`CONFIG_RELOCATABLE`),
  and with KASLR (`CONFIG_RANDOMIZE_BASE`) they choose a random physical and
  virtual address at every boot. kexec places the new kernel wherever there is
  room. In Section 5.10 that was 0x7d400000, near the top of a 2 GiB guest, not
  1 MiB.
- **"PAGE_OFFSET is 0xc0000000."** That is the classic 32-bit 3G/1G split. On
  x86_64, the direct map starts at `0xffff888000000000` with 4-level paging (and
  moves with KASLR), and the kernel text is mapped near `0xffffffff80000000`.
- **`struct kimage` with `destination`, `offset` and `reboot_code_pages`.** The
  current structure has `control_code_page`, a `swap_page`, three page lists, a
  type, file-mode fields, KHO fields, crash-hotplug fields and more (Section 7.3).
- **"The stub disables paging and resets CR4."** On x86_64, long mode cannot run
  without paging. The 64-bit `relocate_kernel` switches to an identity-mapped page
  table instead, and the new kernel is entered in 64-bit mode with paging on
  (Section 7.7).
- **"`sys_kexec` copies the segments."** There are now two system calls,
  `kexec_load` and `kexec_file_load`. The second parses and verifies the image in
  the kernel and adds a purgatory that checks a SHA-256 digest before jumping to
  the new kernel.
- **Unsigned only.** With `KEXEC_SIG`, lockdown and Secure Boot, the kernel can
  require a signed image (Chapter 9).

## 7.2 Overview

Figure 7.1 shows the complete path on x86_64 with `kexec_file_load`, as a sequence
between seven actors:

- kexec-tools in user space;
- the system-call layer;
- the generic `kimage` code in `kernel/kexec_core.c`;
- the architecture's `machine_kexec`;
- the relocation stub;
- purgatory;
- the new kernel.

![Figure 7.1: Load and exec on x86_64: from kexec_file_load to the new kernel's entry point](diagrams/ch07-load-exec-seq.svg)

The work is split into two phases with very different constraints:

- **Load** runs in process context, may sleep and allocate memory, and can fail
  cleanly. It copies the new image into kernel memory and prepares everything
  needed later.
- **Exec** is a point of no return. After `machine_kexec()` starts, nothing may
  allocate memory or fail. The comment above the x86_64 function says: "Do not
  allocate memory (or fail in any way) in machine_kexec(). We are past the point of
  no return, committed to rebooting now."

## 7.3 Data Structures

### 7.3.1 `struct kexec_segment`

A segment is a contiguous piece of the new image and the physical address where it
must end up. The structure in `include/linux/kexec.h` now carries a union, because
`kexec_file_load` builds segments from kernel memory:

```c
struct kexec_segment {
	union {
		void __user *buf;
		void *kbuf;
	};
	size_t bufsz;
	unsigned long mem;
	size_t memsz;
};
```

`buf` (user memory, for `kexec_load`) or `kbuf` (kernel memory, for
`kexec_file_load`) holds `bufsz` bytes of data. `mem` is the physical destination
and `memsz` its size; the bytes after `bufsz` are zero-filled. The kernel accepts at
most `KEXEC_SEGMENT_MAX` (16) segments, and `sanity_check_segment_list()` in
`kernel/kexec_core.c` enforces these rules:

- `mem` and `mem + memsz` are page aligned and below
  `KEXEC_DESTINATION_MEMORY_LIMIT`;
- destinations do not overlap;
- `bufsz` is no larger than `memsz`;
- no single segment, and not all segments together, need more than half of RAM;
- for a crash image, every segment lies inside the `crashkernel=` reservation.

The half-of-RAM rule is why the 977 MiB kexec-jump backup segment of Section 5.13
was refused with `EINVAL`.

### 7.3.2 `struct kimage`

A `kimage` describes one loaded image. The kernel keeps two of them: `kexec_image`
for reboots and `kexec_crash_image` for kdump. This excerpt shows the fields that
the rest of the chapter uses:

```c
struct kimage {
	kimage_entry_t head;
	kimage_entry_t *entry;
	kimage_entry_t *last_entry;

	unsigned long start;
	struct page *control_code_page;
	struct page *swap_page;
	void *vmcoreinfo_data_copy; /* locates in the crash memory */

	unsigned long nr_segments;
	struct kexec_segment segment[KEXEC_SEGMENT_MAX];
	struct page *segment_cma[KEXEC_SEGMENT_MAX];

	struct list_head control_pages;
	struct list_head dest_pages;
	struct list_head unusable_pages;

	/* Address of next control page to allocate for crash kernels. */
	unsigned long control_page;

	/* Flags to indicate special processing */
	unsigned int type : 1;
	unsigned int preserve_context : 1;
	/* If set, we are using file mode kexec syscall */
	unsigned int file_mode:1;
	...
	unsigned int no_cma:1;
	...
	struct {
		struct kexec_segment *scratch;
		phys_addr_t fdt;
	} kho;
	...
};
```

What the fields are for:

- **`head`, `entry`, `last_entry`.** The entry list that tells the relocation code
  which page to copy where (Section 7.3.3). `head` is its first word, and `entry`
  points to the next free slot.
- **`start`.** The physical entry point. For an x86_64 `kexec_file_load` image,
  this is purgatory's entry, `0x7ffdb0f0` in the Section 5.10 run.
- **`control_code_page`.** A page that will survive the copy, into which
  `machine_kexec_prepare()` copies the relocation code (Section 7.7). It replaces
  the 2013 article's `reboot_code_pages`.
- **`swap_page`.** A scratch page for kexec jump, where source and destination
  pages are swapped instead of copied, so that the old kernel can be restored.
- **`segment[]`, `nr_segments`.** The segments described above.
  **`segment_cma[]`** and **`no_cma`** support placing segments directly in
  contiguous (CMA) memory, so that no copy is needed at exec time; `kexec_file_load`
  accepts `KEXEC_FILE_NO_CMA` to turn that off.
- **`control_pages`, `dest_pages`, `unusable_pages`.** Lists for the allocator of
  Section 7.6.
- **`control_page`.** For crash images only: the next free address inside the
  crash region.
- **`type`.** `KEXEC_TYPE_DEFAULT` or `KEXEC_TYPE_CRASH`.
  **`preserve_context`** marks a kexec jump image. **`file_mode`** is set for
  `kexec_file_load`.
- **File-mode fields** (with `CONFIG_KEXEC_FILE`): `kernel_buf`, `initrd_buf` and
  `cmdline_buf` hold what the kernel read from the file descriptors; `fops`
  points to the loader (on x86_64, `kexec_bzImage64_ops`); `purgatory_info`
  describes the relocated purgatory; `force_dtb` carries the current DTB over
  (`KEXEC_FILE_FORCE_DTB`).
- **Crash fields.** `hp_action`, `elfcorehdr_index` and `elfcorehdr_updated`
  support CPU and memory hotplug (`CONFIG_CRASH_HOTPLUG`). `elf_headers` and
  `elf_load_addr` describe the ELF core header for `/proc/vmcore`, and
  `dm_crypt_keys_addr` passes dm-crypt keys to the capture kernel.
- **IMA fields.** `ima_buffer` and friends carry the IMA measurement list to the
  next kernel.
- **`kho.scratch`, `kho.fdt`.** The Kexec HandOver scratch segment and the address
  of the KHO FDT (Section 7.11).

### 7.3.3 The Entry List: Indirection Pages

At load time the kernel cannot write the new image to its final addresses,
because the running kernel is probably using that memory. Instead it copies every
page of every segment into a freshly allocated *source* page, and records the copy
operations in a list of `kimage_entry_t` words. Each word is a physical address
with flags in its low bits (`include/linux/kexec.h`):

```c
#define IND_DESTINATION  (1 << IND_DESTINATION_BIT)
#define IND_INDIRECTION  (1 << IND_INDIRECTION_BIT)
#define IND_DONE         (1 << IND_DONE_BIT)
#define IND_SOURCE       (1 << IND_SOURCE_BIT)
```

- `IND_DESTINATION` (0x1) sets the current destination address.
- `IND_SOURCE` (0x8) names a source page. It is copied to the current destination,
  and the destination advances by one page.
- `IND_INDIRECTION` (0x2) continues the list on another page. Each indirection page
  holds 512 entries on a 4 KiB page system.
- `IND_DONE` (0x4) ends the list.

Figure 7.2 draws the list for a kernel segment. `kimage_set_destination()` and
`kimage_add_page()` append entries, and `kimage_terminate()` adds the final
`IND_DONE`. The relocation code walks the list at exec time: `swap_pages` in
`arch/x86/kernel/relocate_kernel_64.S`, and the copy loop of
`arm64_relocate_new_kernel` on arm64. The `head:0x8ed9002` value in the
Section 5.10 debug output is exactly such a word: the address of the first
indirection page with `IND_INDIRECTION` set.

![Figure 7.2: The kimage entry list: indirection pages holding destination, source and done entries](diagrams/ch07-indirection-list.svg)

## 7.4 The Load Path: `kexec_load`

With the classic call, user space has already done the hard work (Section 5.10),
and the kernel only copies. The path, from `kernel/kexec.c` and
`kernel/kexec_core.c`:

1. **`SYSCALL_DEFINE4(kexec_load, ...)`** calls `kexec_load_check()`, which checks,
   in this order:
   - `kexec_load_permitted()`: `CAP_SYS_BOOT`, `kexec_load_disabled` and the load
     limits;
   - `security_kernel_load_data(LOADING_KEXEC_IMAGE)`, so that LSMs and IMA can
     refuse;
   - `security_locked_down(LOCKDOWN_KEXEC)`, which is why lockdown refuses this
     call;
   - the flags and the `KEXEC_SEGMENT_MAX` limit.

   It then copies the segment array from user space with `memdup_array_user()`.
2. **`do_kexec_load()`** takes the kexec lock (`kexec_trylock()`, `EBUSY` if
   another load or exec is running). Zero segments means unload. Otherwise it
   continues with the next steps.
3. **`kimage_alloc_init()`** allocates the `kimage`, runs
   `sanity_check_segment_list()`, and allocates the control code page and, for
   normal images, the swap page with `kimage_alloc_control_pages()`.
4. **`machine_kexec_prepare()`** does the architecture setup. On x86_64 that is the
   identity page table and the copy of the relocation code (Section 7.7).
5. **`kimage_load_segment()`**, once per segment, copies the data:
   `kimage_load_normal_segment()` for reboot images (into source pages, recording
   entries), `kimage_load_crash_segment()` for crash images (directly into the
   reservation), or `kimage_load_cma_segment()` when the segment has CMA backing.
6. **`kimage_terminate()`** appends `IND_DONE`, and `machine_kexec_post_load()`
   runs the architecture's final step. arm64 builds its page tables here.
7. The new image replaces the old one with `xchg()`, and the old one is freed.

A kprobe trace of a real `kexec -c -l` shows the same order. The guest had kprobe
events on these functions; `kimage_alloc_init()` is inlined, so it does not
appear:

```text
# kexec -c -l /k/bzImage-kexec --initrd=/initrd2.cpio.gz --command-line='console=ttyS0'
# grep -v '^#' /sys/kernel/tracing/trace | sed 's/^ *//' | cut -c1-110
kexec-83      [000] .....     0.740244: __x64_sys_kexec_load: (__x64_sys_kexec_load+0x4/0xe0)
kexec-83      [000] .....     0.740248: do_kexec_load: (do_kexec_load+0x0/0x2e0)
kexec-83      [000] .....     0.740249: sanity_check_segment_list: (sanity_check_segment_list+0x4/0x180)
kexec-83      [000] .....     0.740250: kimage_alloc_control_pages: (kimage_alloc_control_pages+0x4/0x2b0)
kexec-83      [000] .....     0.740251: kimage_alloc_control_pages: (kimage_alloc_control_pages+0x4/0x2b0)
kexec-83      [000] .....     0.740252: machine_kexec_prepare: (machine_kexec_prepare+0x4/0x8c0)
kexec-83      [000] .....     0.740252: kimage_alloc_control_pages: (kimage_alloc_control_pages+0x4/0x2b0)
kexec-83      [000] .....     0.740253: kimage_alloc_control_pages: (kimage_alloc_control_pages+0x4/0x2b0)
kexec-83      [000] .....     0.740253: kimage_alloc_control_pages: (kimage_alloc_control_pages+0x4/0x2b0)
kexec-83      [000] .....     0.740278: kimage_load_segment: (kimage_load_segment+0x4/0x680)
kexec-83      [000] .....     0.740278: kimage_load_segment: (kimage_load_segment+0x4/0x680)
kexec-83      [000] .....     0.740763: kimage_load_segment: (kimage_load_segment+0x4/0x680)
kexec-83      [000] .....     0.746649: kimage_load_segment: (kimage_load_segment+0x4/0x680)
kexec-83      [000] .....     0.746651: kimage_load_segment: (kimage_load_segment+0x4/0x680)
kexec-83      [000] .....     0.746655: kimage_terminate: (kimage_terminate+0x4/0x30)
```

Five `kimage_load_segment` calls match the five segments of Section 5.10, and the
6 ms gap is the 14 MiB kernel being copied. The three `kimage_alloc_control_pages`
calls inside `machine_kexec_prepare()` are the page-table pages allocated by
`init_pgtable()`.

To reproduce the trace, mount tracefs and create one kprobe event per function
before you load:

```sh
T=/sys/kernel/tracing
mount -t tracefs none $T
for f in __x64_sys_kexec_load do_kexec_load sanity_check_segment_list \
         kimage_alloc_control_pages machine_kexec_prepare \
         kimage_load_segment kimage_terminate; do
    echo "p:$f $f" >> $T/kprobe_events
done
echo 1 > $T/events/kprobes/enable
```

## 7.5 The Load Path: `kexec_file_load`

`SYSCALL_DEFINE5(kexec_file_load, kernel_fd, initrd_fd, cmdline_len, cmdline_ptr,
flags)` in `kernel/kexec_file.c` does far more, because the kernel builds the
segments itself:

1. **Checks.** `kexec_load_permitted()` and the flags; then `kexec_trylock()`. For
   `KEXEC_FILE_ON_CRASH`, the old crash image is freed first, since the new one will
   reuse its memory.
2. **`kimage_file_alloc_init()`** allocates the `kimage`, sets `file_mode`, and
   calls `kimage_file_prepare_segments()`, which does the following:
   - reads the kernel with `kernel_read_file_from_fd()` (`READING_KEXEC_IMAGE`, so
     IMA can measure and appraise it);
   - runs `arch_kexec_kernel_image_probe()`. By default this is
     `kexec_image_probe_default()`, which tries each entry of the architecture's
     `kexec_file_loaders[]`. On x86_64 that table has a single entry,
     `kexec_bzImage64_ops`. `bzImage64_probe()` requires boot protocol 2.12 or
     later, a 64-bit entry point (`XLF_KERNEL_64`) and `XLF_CAN_BE_LOADED_ABOVE_4G`.
     Anything else, such as an ELF `vmlinux`, fails with `ENOEXEC`;
   - with `CONFIG_KEXEC_SIG`, runs `kimage_validate_signature()`, which calls the
     loader's `verify_sig`, here `kexec_kernel_verify_pe_sig()`. It checks the
     bzImage's PE/Authenticode signature against the built-in, secondary and
     platform keyrings. A failure is fatal with `KEXEC_SIG_FORCE` or under
     lockdown, unless IMA guarantees an appraisal; otherwise it is only logged at
     debug level;
   - reads the initramfs (`READING_KEXEC_INITRAMFS`) unless
     `KEXEC_FILE_NO_INITRAMFS` is set, and copies the command line, which must end
     with a NUL;
   - adds the IMA measurement-list buffer (`ima_add_kexec_buffer()`) and the KHO
     segments (`kho_fill_kimage()`);
   - calls the loader's `load` function through `kexec_image_load_default()`.
3. **`bzImage64_load()`** in `arch/x86/kernel/kexec-bzimage64.c` builds the image:
   - For a crash image, it builds the ELF core headers and prepends
     `elfcorehdr=ADDR` (and `dmcryptkeys=` if needed) to the command line.
   - **`kexec_load_purgatory()`** places the purgatory, an ELF relocatable object
     built from `arch/x86/purgatory/` and embedded in the kernel, at or above
     `MIN_PURGATORY_ADDR` (0x3000). It then applies its relocations with
     `kexec_apply_relocations()` and `arch_kexec_apply_relocations_add()`.
   - It allocates a buffer for `boot_params`, the command line, the EFI memory map
     and the `setup_data` records, and places it at or above 0x3000. The records
     are `SETUP_EFI` (EFI runtime information), `SETUP_RNG_SEED`, `SETUP_IMA`,
     `SETUP_KEXEC_KHO`, and `SETUP_DTB` when a DTB is carried over.
   - It places the protected-mode kernel at or above `max(pref_address, 1 MiB)`
     with room for `init_size`, and the initramfs at or above 16 MiB
     (`MIN_INITRD_LOAD_ADDR`). Every placement goes through `kexec_add_buffer()`
     and `kexec_locate_mem_hole()`, which search System RAM top-down, avoiding
     reserved ranges and the crash region.
   - It fills purgatory's `entry64_regs`: `rsi` = the `boot_params` address,
     `rbx` = 0 (boot CPU), `rsp` = purgatory's stack, and `rip` = kernel load
     address + 0x200, the 64-bit entry point of the compressed kernel.
   - **`setup_boot_parameters()`** copies the hardware subarch, the screen
     information, the E820 map (or the crash kernel's restricted map) and the ACPI
     RSDP address from the running kernel's `boot_params`. `setup_efi_state()`
     passes the EFI system table and runtime mappings, so that the new kernel can
     use EFI runtime services at the same virtual addresses.
4. **Back in the system call:** `machine_kexec_prepare()`, then
   **`kexec_calculate_store_digests()`**, which computes one SHA-256 digest over
   all segments except purgatory itself (and the IMA buffer and the hotplug-updated
   ELF core header). It writes the digest and the list of regions into purgatory's
   `purgatory_sha256_digest` and `purgatory_sha_regions` symbols with
   `kexec_purgatory_get_set_symbol()`.
5. **`kimage_load_segment()`** for each segment, **`kimage_terminate()`**, and
   **`kexec_post_load()`**, which runs IMA's post-load hook and
   `machine_kexec_post_load()`.

The real trace of a `kexec -s -l` in the 7.3.7 guest follows that order exactly.
`kimage_file_alloc_init()`, `kimage_file_prepare_segments()` and
`kimage_validate_signature()` are inlined, so their callees stand in for them:

```text
# kexec -s -l /k/bzImage-kexec --initrd=/initrd2.cpio.gz --command-line='console=ttyS0'
# grep -v '^#' /sys/kernel/tracing/trace | sed 's/^ *//' | cut -c1-110
kexec-78      [000] ..Zff     0.555435: __x64_sys_kexec_file_load: (__x64_sys_kexec_file_load+0x4/0x20)
kexec-78      [000] ..Zff     0.558236: bzImage64_probe: (bzImage64_probe+0x4/0x150)
kexec-78      [000] ..Zff     0.558238: kexec_kernel_verify_pe_sig: (kexec_kernel_verify_pe_sig+0x4/0x20)
kexec-78      [000] ..Zff     0.558607: kho_fill_kimage: (kho_fill_kimage+0x4/0x100)
kexec-78      [000] ..Zff     0.558608: bzImage64_load: (bzImage64_load+0x4/0xb70)
kexec-78      [000] ..Zff     0.558608: kexec_load_purgatory: (kexec_load_purgatory+0x4/0x4b0)
kexec-78      [000] ..Zff     0.558612: kexec_add_buffer: (kexec_add_buffer+0x4/0xe0)
kexec-78      [000] ..Zff     0.558620: kexec_add_buffer: (kexec_add_buffer+0x4/0xe0)
kexec-78      [000] ..Zff     0.558620: kexec_add_buffer: (kexec_add_buffer+0x4/0xe0)
kexec-78      [000] ..Zff     0.558621: kexec_add_buffer: (kexec_add_buffer+0x4/0xe0)
kexec-78      [000] ..Zff     0.558643: sanity_check_segment_list: (sanity_check_segment_list+0x4/0x180)
kexec-78      [000] ..Zff     0.558644: kimage_alloc_control_pages: (kimage_alloc_control_pages+0x4/0x2b0)
kexec-78      [000] ..Zff     0.558644: kimage_alloc_control_pages: (kimage_alloc_control_pages+0x4/0x2b0)
kexec-78      [000] ..Zff     0.558645: machine_kexec_prepare: (machine_kexec_prepare+0x4/0x8c0)
kexec-78      [000] ..Zff     0.558645: kimage_alloc_control_pages: (kimage_alloc_control_pages+0x4/0x2b0)
kexec-78      [000] ..Zff     0.558646: kimage_alloc_control_pages: (kimage_alloc_control_pages+0x4/0x2b0)
kexec-78      [000] ..Zff     0.558646: kimage_alloc_control_pages: (kimage_alloc_control_pages+0x4/0x2b0)
kexec-78      [000] ..Zff     0.558667: kexec_calculate_store_digests: (kexec_calculate_store_digests+0x0/0x22
kexec-78      [000] ..Zff     0.580218: kimage_load_segment: (kimage_load_segment+0x4/0x680)
kexec-78      [000] ..Zff     0.580222: kimage_load_segment: (kimage_load_segment+0x4/0x680)
kexec-78      [000] ..Zff     0.580223: kimage_load_segment: (kimage_load_segment+0x4/0x680)
kexec-78      [000] ..Zff     0.587810: kimage_load_segment: (kimage_load_segment+0x4/0x680)
kexec-78      [000] ..Zff     0.588208: kimage_terminate: (kimage_terminate+0x4/0x30)
```

Three observations from the trace:

- The signature check runs even though the kernel is not locked down; with an
  unsigned image it fails quietly, and the load continues (Section 5.10.2).
- `kexec_add_buffer()` is called four times: for purgatory, `boot_params`, the
  kernel and the initramfs, the four segments of the `-d` output in Section 5.10.
- Hashing 16 MiB with SHA-256 takes about 21 ms in this guest (from
  `kexec_calculate_store_digests` to the first `kimage_load_segment`), the largest
  cost of the load.

### 7.5.1 Purgatory and the Digest

Purgatory is the small program that runs between the two kernels. It exists
because nothing of the old kernel can be trusted once the copy has started, and
because something must check the copy before jumping into it. The x86_64 kernel
version is three files in `arch/x86/purgatory/`:

- `setup-x86_64.S`: `purgatory_start` loads a GDT and a stack and calls the C
  function `purgatory()`, then jumps to `entry64`.
- `purgatory.c`: `purgatory()` calls `verify_sha256_digest()`.
- `entry64.S`: `entry64` loads segment registers and the `entry64_regs` values
  that `bzImage64_load()` stored, then jumps to `rip`.

The check is short:

```c
void purgatory(void)
{
	if (!verify_sha256_digest()) {
		/* loop forever */
		for (;;)
			;
	}
}
```

If any byte of any hashed segment changed between load and exec, for example
because a device did DMA into memory it no longer owned, or a bug overwrote it, the
machine hangs in purgatory instead of booting a corrupted kernel. That hang is
the best possible outcome for a kdump capture kernel, whose memory sits in the
reservation for months: a hung capture is visible, while a silently corrupted one
could write a misleading dump.

There are two exceptions in 7.3.7, both in `kexec_calculate_store_digests()`:

- For reboot images (not crash images), the check is skipped when KHO is enabled,
  or when every segment was placed in CMA memory. In both cases the destinations
  cannot receive stray DMA, and the source comment says so: "KHO scratch can only
  contain early boot allocations and movable allocations."
- The purgatory of kexec-tools, used with `kexec_load`, implements the same check
  in user-built code, and `kexec -i` turns it off (Section 5.13).

## 7.6 Memory Allocation Constraints

Placing a new kernel in memory that the running kernel is still using needs care.
Figure 7.3 shows the layout from the 2 GiB guest: destinations near the top of RAM,
source copies scattered in ordinary memory, the control page, and the separate
crash region.

![Figure 7.3: Physical memory during a kexec load on the test guest: destinations, source pages, control page and crash region](diagrams/ch07-memory-layout.svg)

The rules, from `kernel/kexec_core.c`:

- **Source pages may not clobber each other during the copy.**
  `kimage_alloc_page()` keeps an invariant described in its comment: "a source page
  is either its own destination page, or it is not a destination page at all." If
  the page allocator returns a page that some segment will later overwrite, the
  page goes onto `dest_pages` for reuse (when exactly that destination is wanted)
  or is swapped with an existing source. This is why the copy loop can run in a
  single pass without overwriting data it has yet to copy.
- **Control pages must not be destinations.** `kimage_alloc_normal_control_pages()`
  retries until it gets pages outside every segment, because the relocation code
  runs from them during the copy.
- **Limits per architecture.** `KEXEC_SOURCE_MEMORY_LIMIT`,
  `KEXEC_DESTINATION_MEMORY_LIMIT` and `KEXEC_CONTROL_MEMORY_LIMIT` are all `-1UL`
  (no limit) on x86_64 and arm64. On 32-bit x86, `KEXEC_CONTROL_MEMORY_LIMIT` is
  `TASK_SIZE`, so control pages must be in low memory.
  `KEXEC_CONTROL_PAGE_SIZE` is 4096 on both 64-bit architectures.
- **Crash images live in the reservation.**
  `kimage_alloc_crash_control_pages()` hands out pages from `crashk_res` without
  using the page allocator, and `kimage_load_crash_segment()` writes the segment
  data straight into the reserved memory. No source pages and no copy at exec
  time are needed. On x86_64, `arch_kexec_protect_crashkres()` then unmaps the
  region from the kernel's direct map, so that stray writes from the running
  kernel cannot corrupt the capture kernel (`kexec_mark_crashkres()`).
- **`kexec_file_load` picks free RAM itself.** `kexec_locate_mem_hole()` walks
  System RAM (or, for crash images, the reservation), top-down for bzImage64, and
  skips busy and reserved resources. With CMA available, `kexec_alloc_contig()` may
  place a segment in a contiguous CMA allocation, recorded in `segment_cma[]`. Such
  a segment is already at its destination, so no copy is needed for it.

The physical address map in `/proc/iomem` does not change when you load a normal
image; the source pages are ordinary kernel allocations. It changes with
`crashkernel=`, which adds a `Crash kernel` range at boot. This is from the guest
booted with `crashkernel=256M`, before and after `kexec -p`:

```text
# grep -iE 'crash|Kernel code' /proc/iomem
  0d800000-0eaf0d77 : Kernel code
  69000000-78ffffff : Crash kernel
# cat /sys/kernel/kexec_crash_size /sys/kernel/kexec_crash_loaded
268435456
0
```

After the load, `kexec_crash_loaded` reads 1 and the iomem line is unchanged: the
crash kernel was written inside the existing range (Section 7.9).

## 7.7 The Exec Path

### 7.7.1 From `reboot()` to `machine_kexec()`

`kexec -e` calls `reboot(LINUX_REBOOT_CMD_KEXEC)`. In `kernel/reboot.c`, the
reboot system call checks `CAP_SYS_BOOT` and the magic numbers, and the
`LINUX_REBOOT_CMD_KEXEC` case calls `kernel_kexec()`. Figure 7.4 shows its logic.

![Figure 7.4: kernel_kexec() in kernel/kexec_core.c: normal and preserve-context paths](diagrams/ch07-kernel-kexec-flow.svg)

For a normal image, the sequence is:

```c
	{
		kexec_in_progress = true;
		kernel_restart_prepare("kexec reboot");
		migrate_to_reboot_cpu();
		syscore_shutdown();
		...
		cpu_hotplug_enable();
		pr_notice("Starting new kernel\n");
		machine_shutdown();
	}

	kmsg_dump(KMSG_DUMP_SHUTDOWN);
	machine_kexec(kexec_image);
```

- `liveupdate_reboot()` runs first. It gives the Live Update Orchestrator a last
  chance to serialize state for KHO, and it is a stub when `CONFIG_LIVEUPDATE` is
  off, as in the test kernel.
- `kernel_restart_prepare()` calls the reboot notifier chain with `SYS_RESTART`,
  sets `system_state = SYSTEM_RESTART`, disables the user-mode helper and calls
  `device_shutdown()`, which runs every driver's `shutdown()` callback, child
  devices first. This is where network cards stop DMA and disks flush their caches.
  Drivers with a poor `shutdown()` cause most kexec failures (Chapter 13).
- `migrate_to_reboot_cpu()` moves the task to the reboot CPU (CPU 0 by default)
  and disables CPU hotplug. `syscore_shutdown()` shuts down the core subsystems
  that have no device, such as interrupt controllers and timers.
- `machine_shutdown()` is the architecture hook. On x86_64 it is
  `native_machine_shutdown()`, which stops the other CPUs and disables the local
  APIC and the IO-APIC. On arm64 the generic code takes the other CPUs offline.
- With `preserve_context` (kexec jump), the path follows hibernation instead:
  `freeze_processes()`, `dpm_suspend_start()`, `suspend_disable_secondary_cpus()`,
  `syscore_suspend()`. When the image jumps back, everything is resumed.

The kprobe trace below was printed live to the serial console, because the trace
buffer does not survive a kexec. The guest was booted with `tp_printk`, which
sends trace events to the kernel log, and the console log level was raised just
before `kexec -e`:

```text
# kexec -l /k/bzImage-kexec --initrd=/initrd2.cpio.gz --reuse-cmdline --append='stage=2'
# kexec -e
[    0.591613] __x64_sys_reboot: (__x64_sys_reboot+0x4/0x20)
[    0.591617] kernel_kexec: (kernel_kexec+0x4/0x160)
[    0.591619] kernel_restart_prepare: (kernel_restart_prepare+0x4/0x40)
[    0.591677] device_shutdown: (device_shutdown+0x4/0x240)
[    0.953631] input: ImExPS/2 Generic Explorer Mouse as /devices/platform/i8042/serio1/input/input3
[    0.973877] migrate_to_reboot_cpu: (migrate_to_reboot_cpu+0x4/0x90)
[    0.973949] syscore_shutdown: (syscore_shutdown+0x4/0x80)
[    0.976296] kexec_core: Starting new kernel
[    0.977055] native_machine_shutdown: (native_machine_shutdown+0x4/0x70)
[    0.979282] machine_kexec: (machine_kexec+0x4/0x100)
[    0.000000] Linux version 7.3.7-kexec (user@host) (gcc (Ubuntu 11.4.0-1ubuntu1~22.04.3) 11.4.0, GNU ld (GNU Binutils) 2.46.1) #1 SMP PREEMPT_DYNAMIC Sat Dec  5 15:37:44 CET 2026
[    0.000000] Command line: console=ttyS0 panic=-1 t=trexec tp_printk stage=2
```

Almost all of the 390 ms between `reboot()` and `machine_kexec()` is spent in
`device_shutdown()`; the guest was still finishing its boot, and the PS/2 mouse
probe completed in the middle of it. The last old-kernel line is
`machine_kexec`, and the next line is the new kernel's banner, with its clock back
at zero. The same technique works on real hardware and is the quickest way to find
a driver that hangs in `shutdown()`:

```sh
# on the kernel command line: tp_printk
T=/sys/kernel/tracing
for f in kernel_kexec kernel_restart_prepare device_shutdown \
         migrate_to_reboot_cpu syscore_shutdown native_machine_shutdown machine_kexec; do
    echo "p:$f $f" >> $T/kprobe_events
done
echo 1 > $T/events/kprobes/enable
dmesg -n 8
```

### 7.7.2 x86_64: `machine_kexec()` and `relocate_kernel`

At load time, `machine_kexec_prepare()` in `arch/x86/kernel/machine_kexec_64.c`
did three things:

- built a new page table with `init_pgtable()`;
- prepared a debug IDT with `prepare_debug_idt()`;
- copied the relocation code, everything between `__relocate_kernel_start` and
  `__relocate_kernel_end` (the `.text..relocate_kernel` and `.data..relocate_kernel`
  sections), into the control page, and made the page read-only and executable.

Figure 7.5 shows the page table. It identity-maps (virtual address equals
physical address) all RAM that the kernel maps (`pfn_mapped`), every segment's
destination, the EFI system table, the ACPI tables and an MMIO serial port. It also
maps the kernel virtual address of the relocation code to the control page
(`init_transition_pgtable()`), so that the code can switch page tables while it
runs.

![Figure 7.5: The x86_64 page tables used by relocate_kernel: identity map plus a transition mapping for the control page](diagrams/ch07-identity-pagetable.svg)

At exec time, `machine_kexec()` does the following:

1. It saves the processor state (kexec jump only) and the ftrace state.
2. It disables interrupts, hardware breakpoints and CET. For kexec jump, it also
   puts the IO-APIC back into legacy mode.
3. It computes the address of `relocate_kernel` inside the control page and sets
   two flags: `RELOC_KERNEL_PRESERVE_CONTEXT` and, on platforms whose caches may be
   incoherent because of memory encryption (SME, TDX), `RELOC_KERNEL_CACHE_INCOHERENT`.
4. `load_segments()` reloads the segment registers, before the GDT becomes invalid.
5. It calls
   `relocate_kernel(image->head, virt_to_phys(control_page), image->start, flags)`.

`relocate_kernel` in `arch/x86/kernel/relocate_kernel_64.S` then runs in three
stages:

- **`relocate_kernel`** saves the callee-saved registers (for jump back), loads an
  empty GDT and IDT, switches CR3 to `kexec_pa_table_page`, clears `CR4.PGE` (and
  LASS) so that no stale global TLB entry survives, saves CR0, CR3, CR4 and the
  stack pointer, sets up a stack at the end of the control page, and jumps to the
  identity-mapped copy of `identity_mapped`.
- **`identity_mapped`** pushes a zero return address (purgatory uses it to detect
  kexec jump) and the start address, loads the debug GDT and IDT, sets CR0 and CR4
  to known states (with `X86_CR4_PAE`, and `LA57` when 5-level paging is in use),
  runs `wbinvd` if the cache flag is set, and calls `swap_pages`.
- **`swap_pages`** walks the entry list of Section 7.3.3 and copies each source
  page to its destination with `rep movsq`, 512 quadwords per page. For kexec jump,
  it swaps the pages through the swap page instead, so that the old kernel's memory
  is preserved.

After the copy, `identity_mapped` reloads CR3 as a serializing instruction, clears
every general-purpose register, and executes `ret`. The return address on the stack
is `image->start`, so the CPU "returns" into purgatory. This return trick is the
one part of the 2013 description that is still accurate.

With kexec jump, the code calls the new image instead, and when the image jumps
back, it restores the page tables, swaps the pages back and returns to
`virtual_mapped`, which restores CR0, CR3, CR4 and the registers, and returns into
`machine_kexec()`.

> **Note:** The x86_64 relocation code was reworked substantially during the 6.x
> series. It moved into its own sections (copied as a whole into the control page),
> gained a debug GDT and IDT with exception output on an 8250 serial port, uses
> `kexec_pa_table_page`/`kexec_pa_swap_page` variables instead of the older
> `page_list` array, and replaced the separate preserve-context argument with flags.
> We did not pin each change to a release; compare `relocate_kernel_64.S` in your
> kernel with 6.12 if you need the details. The serial debug output is enabled by
> `earlyprintk=serial,...` (it sets `kexec_debug_8250_port`) and shows where the
> relocation stops if it faults.

### 7.7.3 Purgatory to `startup_64`

In purgatory, `purgatory_start` calls `purgatory()`, which verifies the SHA-256
digest (Section 7.5.1). `entry64` then loads `rsi` with the `boot_params` address
and jumps to the kernel load address + 0x200. At that offset is the 64-bit entry
point, `startup_64` in `arch/x86/boot/compressed/head_64.S`, preceded by
`.org 0x200` and the comment "64bit entry is 0x200 and it is ABI so immutable!".
This is the decompressor's `startup_64`, not the kernel proper's: the new kernel
decompresses itself, picks its KASLR location (Section 7.10), relocates, and
finally reaches `startup_64` in `arch/x86/kernel/head_64.S`, just as after a
firmware boot through the EFI stub or GRUB's 64-bit boot protocol.

The new kernel learns about the machine from the `boot_params` page:

- **The memory map.** `e820_table` comes from the old kernel's firmware map. For a
  crash kernel, it is reduced to the reservation, which the capture kernel's boot
  log shows:

```text
[    0.000000] BIOS-e820: [mem 0x0000000000001000-0x000000000009fbff]  System RAM
[    0.000000] BIOS-e820: [gap 0x0000000000100000-0x0000000069000f1f]
[    0.000000] BIOS-e820: [mem 0x0000000069000f20-0x0000000078ffffff]  System RAM
```

- **ACPI.** `acpi_rsdp_addr` is copied from the old `boot_params`, or taken from
  EFI (`efi.acpi20`, then `efi.acpi`) in `setup_efi_state()`. The new kernel finds
  the RSDP without scanning, which matters on EFI systems where no legacy scan area
  exists. The guest's stage-2 log shows `ACPI: RSDP 0x00000000000F59E0`.
- **EFI.** EFI runtime services were mapped by the first kernel and cannot be set
  up twice (`SetVirtualAddressMap()` works only once per boot). The `SETUP_EFI`
  `setup_data` record therefore passes the old kernel's runtime mappings (the
  `efi_setup_data` structure: system table address, runtime map and SMBIOS
  pointers), and the new kernel reuses them. kexec-tools' `--noefi` option skips
  this with `kexec_load`.
- **Other records:** `SETUP_RNG_SEED`, `SETUP_IMA`, `SETUP_KEXEC_KHO`, and
  `SETUP_DTB` on DT-based x86 platforms.

## 7.8 arm64

The arm64 path has the same shape with different mechanics, as Figure 7.6 shows.
The relocation code is `arm64_relocate_new_kernel` in
`arch/arm64/kernel/relocate_kernel.S`, and the entry convention is the arm64 boot
protocol: MMU off, caches cleaned, and the physical address of the DTB in `x0`.

![Figure 7.6: arm64 exec path: machine_kexec, cpu_soft_restart or arm64_relocate_new_kernel, with the DTB in x0](diagrams/ch07-arm64-exec-seq.svg)

- **At load time**, `machine_kexec_post_load()` in
  `arch/arm64/kernel/machine_kexec.c` prepares everything:
  - If the image needs no relocation, the list head is already `IND_DONE` (a crash
    image, or segments loaded directly into CMA), and it only cleans the segments
    to the point of coherency.
  - Otherwise, it copies the EL2 vectors if the kernel runs at EL1 under a non-VHE
    hypervisor, builds a copy of the linear map with `trans_pgd_create_copy()`
    (`kimage->arch.ttbr1`), copies `arm64_relocate_new_kernel` into the control
    page, and creates an identity map for that page with `trans_pgd_idmap_page()`.
- **At exec time**, `machine_kexec()` checks that only one CPU is online (for a
  crash, it warns instead), prints `Bye!`, masks exceptions, and takes one of two
  routes:
  - **No relocation:** `cpu_install_idmap()` and a call to `cpu_soft_restart()`
    (`arch/arm64/kernel/cpu-reset.S`) with `kimage->start` and
    `kimage->arch.dtb_mem`. `cpu_soft_restart` turns the MMU off and branches to the
    entry with the DTB address as the first argument.
  - **Relocation:** it installs the identity map in TTBR0 and calls the copy in the
    control page. `arm64_relocate_new_kernel` loads everything it needs from the
    `kimage` before it can be overwritten: start, DTB address, zero page, the
    linear-map copy, the list head and the physical offset. It then copies the
    pages with the MMU on, through the linear-map copy, which is much faster than
    copying with caches off. It waits for the writes, turns the MMU off
    (`SCTLR_EL1`), puts the DTB address in `x0` and branches to the entry
    (`br x28`). Under a non-VHE hypervisor, it asks EL2 to do the final jump
    (`HVC_SOFT_RESTART`).
- **Purgatory.** For `kexec_file_load`, arm64 has no kernel purgatory. The comment
  in `machine_kexec()` says: "In kexec_file case, the kernel starts directly without
  purgatory." So there is no SHA-256 check on this path. With `kexec_load`,
  `kimage->start` points to the purgatory built by kexec-tools, which verifies the
  digest and sets `x0` to the DTB before jumping to the kernel.

Copying with the MMU on, through a copy of the linear map, came with the arm64
kexec rework by Pasha Tatashin (copyright 2021 in `relocate_kernel.S`). Earlier
kernels copied with the MMU and caches off, which was slow on large images.

## 7.9 The Crash Path

When the kernel panics and a crash image is loaded, `panic()` calls
`crash_kexec()`, which lets only the first panicking CPU continue into
`__crash_kexec()` in `kernel/crash_core.c`:

```c
	if (kexec_trylock()) {
		if (kexec_crash_image) {
			struct pt_regs fixed_regs;

			crash_setup_regs(&fixed_regs, regs);
			crash_save_vmcoreinfo();
			machine_crash_shutdown(&fixed_regs);
			crash_cma_clear_pending_dma();
			machine_kexec(kexec_crash_image);
		}
		kexec_unlock();
	}
```

The crash path differs from a normal kexec in four ways:

- **No orderly shutdown.** There is no `device_shutdown()`, no reboot notifiers and
  no `syscore_shutdown()`: the kernel is broken and cannot be trusted to run
  drivers. `machine_crash_shutdown()` only stops the other CPUs and saves their
  registers. On x86_64, `native_machine_crash_shutdown()` stops them with an NMI,
  saves each CPU's registers with `crash_save_cpu()`, and disables the IO-APIC and
  the local APIC. Devices may still be doing DMA, which is why the capture kernel
  takes `reset_devices`, `irqpoll` and similar parameters.
- **No copy.** The segments were written into the reservation at load time, so the
  entry list is empty, and `relocate_kernel` finds `IND_DONE` immediately. Nothing
  outside the reservation is touched, which keeps the crashed kernel's memory
  intact for the dump. Purgatory still verifies the digest.
- **A restricted world.** The capture kernel receives an E820 map limited to the
  reservation (Section 7.7.3), and `elfcorehdr=` on its command line points to the
  ELF headers that describe the old kernel's memory. `/proc/vmcore` is built from
  them.
- **CMA-backed reservations.** With `crashkernel=...,cma`, part of the reservation
  is CMA memory that the running kernel uses for movable pages.
  `crash_cma_clear_pending_dma()` waits for in-flight DMA to finish before the
  capture kernel reuses that memory.

The guest booted with `crashkernel=256M` shows the load, with the kernel's debug
output from `-s -d -p`:

```text
# kexec -s -d -p /k/bzImage-kexec --initrd=/initrd2.cpio.gz --reuse-cmdline --append='irqpoll nr_cpus=1 reset_devices stage=2'; echo $?
Try gzip decompression.
Try LZMA decompression.
0
# dmesg | grep -E 'Final command line|Loaded|segment\[|crash'
...
[    0.576087] kexec: Loaded ELF headers at 0x69000000 bufsz=0x1000 memsz=0x1000
[    0.576093] kexec-bzImage64: Loaded purgatory at 0x78ffb000
[    0.576094] kexec-bzImage64: Loaded boot_param, command line and misc at 0x78ff9000 bufsz=0x1140 memsz=0x2000
[    0.576095] kexec-bzImage64: Loaded 64bit kernel at 0x76400000 bufsz=0xe49400 memsz=0x2b59000
[    0.576123] kexec-bzImage64: Loaded initrd at 0x7622d000 bufsz=0x1d20d6 memsz=0x1d20d6
[    0.576124] kexec-bzImage64: Final command line is: elfcorehdr=0x69000000 console=ttyS0 panic=-1 t=crash  irqpoll nr_cpus=1 reset_devices stage=2
[    0.599785] kexec_file: segment[0]: buf=0x00000000734e48e4 bufsz=0x1000 mem=0x69000000 memsz=0x1000
[    0.599787] kexec_file: segment[1]: buf=0x0000000087a6f94a bufsz=0x4000 mem=0x78ffb000 memsz=0x5000
[    0.600003] kexec_file: segment[2]: buf=0x0000000091deb62a bufsz=0x1140 mem=0x78ff9000 memsz=0x2000
[    0.600005] kexec_file: segment[3]: buf=0x000000007effee8f bufsz=0xe49400 mem=0x76400000 memsz=0x2b59000
[    0.607316] kexec_file: segment[4]: buf=0x00000000f1bb187b bufsz=0x1d20d6 mem=0x7622d000 memsz=0x1d3000
# cat /sys/kernel/kexec_crash_loaded /sys/kernel/kexec_loaded
1
0
```

Every segment lies between 0x69000000 and 0x78ffffff, the `Crash kernel` range of
Section 7.6. `--reuse-cmdline` removed `crashkernel=256M`, and the kernel added
`elfcorehdr=0x69000000`, the first segment. After `echo c > /proc/sysrq-trigger`,
the capture kernel booted with that command line (its boot log is the second
kernel output in the same serial log). Chapter 8
covers the rest: sizing the reservation, `makedumpfile` and the distribution
services.

## 7.10 KASLR and the Next Kernel

With `CONFIG_RANDOMIZE_BASE`, the x86 decompressor chooses a random physical
address for the decompressed kernel and, independently, a random virtual offset.
kexec does not change that: the decompressor runs in the new kernel as usual, and
the address that kexec chose is only where the compressed image waits.

- **Entropy.** The decompressor seeds its choice from hardware sources (RDRAND,
  RDTSC) and from `boot_params`. Both kexec paths also add a `SETUP_RNG_SEED`
  record: 32 bytes from the old kernel's random pool (`setup_rng_seed()` in
  `kexec-bzimage64.c`, and the 48-byte segment from kexec-tools in Section 5.10).
- **Where it can land.** The new kernel's decompressor only considers memory that
  the E820 map in `boot_params` lists as RAM, minus the regions in use during the
  boot (the compressed image, the initramfs, the command line). For a crash kernel,
  the map covers only the reservation, so the capture kernel randomizes inside it:
  `Kernel code` was at 0x6c200000 in the capture kernel, inside 0x69000000-0x78ffffff.
  During a KHO kexec, it only considers the KHO scratch areas.
- **Seeing it.** In the runs of Chapter 5, the same kernel image ran at
  0x27e00000, 0x3f400000, 0x45400000, 0x53200000 and 0x5fc00000.
- **`nokaslr`.** With `nokaslr`, the kernel decompresses in place, at the address
  kexec chose. `kexec -s -d --append='nokaslr ...'` loaded the kernel at 0x7d400000,
  and the new kernel's `/proc/iomem` then showed `7d400000-7e6f0d77 : Kernel code`.

`--reuse-cmdline` copies KASLR-related parameters (`nokaslr`, `kaslr`,
`kaslr_seed`-style options on other architectures, `memmap=`, `mem=`) along with
everything else. If you debug with `nokaslr` once, remember to drop it from the
next line, or every following kexec reboot will run unrandomized. On arm64, KASLR
needs a seed in the DTB's `/chosen/kaslr-seed` or from EFI. With
`kexec_file_load`, `of_kexec_alloc_and_setup_fdt()` writes a fresh `kaslr-seed`
(and `rng-seed`) into the new FDT.

## 7.11 Kexec HandOver Internals

Kexec HandOver (KHO) lets the old kernel pass memory, and a description of what is
in it, to the new kernel. It is the base of Live Update, where virtual machines or
device state survive a hypervisor kernel update (Chapter 11). The design is in
`Documentation/core-api/kho/` and the code in `kernel/liveupdate/`. Figure 7.7
shows the flow.

![Figure 7.7: Kexec HandOver: the KHO FDT, preserved pages and scratch regions passed from the old kernel to the new one](diagrams/ch07-kho-handover.svg)

The main pieces are:

- **Enabling it.** Build with `CONFIG_KEXEC_HANDOVER` and boot with `kho=on`
  (`kho_parse_enable()`). The size of the scratch regions comes from `kho_scratch=`,
  for example `kho_scratch=16M,512M,256M`.
- **Scratch regions.** At the first boot, KHO reserves physically contiguous
  regions: one low, one global and one per NUMA node. They are handed to the page
  allocator as CMA, so they only ever hold movable pages. The next kernel, the
  initramfs and every early boot allocation of the new kernel go there, which
  guarantees that the new kernel never overwrites preserved memory. After a KHO
  kexec, the same regions are reused, so KHO kexecs can be chained.
- **Preserving memory.** A subsystem calls `kho_preserve_folio()` or
  `kho_preserve_pages()` to mark memory that must keep its physical address, and
  `kho_add_subtree()` to attach a blob describing its state. The ABI of these
  blobs is in `include/linux/kho/abi/` (for example `memfd.h`, `memblock.h` and
  `luo.h`).
- **The KHO FDT.** A flattened device tree lists the preserved memory and the
  subsystem blobs. It is visible in debugfs under `kho/out/` (`fdt`,
  `scratch_phys`, `scratch_len`, `sub_fdts`).
- **Loading.** `kho_fill_kimage()`, called from `kimage_file_prepare_segments()`,
  fills `image->kho.fdt` and `image->kho.scratch`, and `kexec_locate_mem_hole()`
  places the segments in scratch memory. The bzImage64 loader passes the FDT and
  scratch addresses in a `SETUP_KEXEC_KHO` `setup_data` record (`setup_kho()`).
  KHO requires `kexec_file_load`; the admin guide says "user space kexec tooling
  currently has no support for KHO with the user space based file loader."
- **In the new kernel.** Early boot finds the record, restricts memblock to the
  scratch areas, reserves the preserved pages, and lets subsystems restore their
  state with `kho_restore_folio()` and `kho_restore_pages()`. A small metadata blob
  records the previous kernel's release and a kexec counter.

A KHO kexec in the test guest, booted with `kho=on`:

```text
# mount -t debugfs none /sys/kernel/debug; ls /sys/kernel/debug/kho /sys/kernel/debug/kho/* 2>&1 | head -20
/sys/kernel/debug/kho:
out

/sys/kernel/debug/kho/out:
fdt
scratch_len
scratch_phys
sub_fdts
# kexec -s -l /k/bzImage-kexec --initrd=/initrd2.cpio.gz --reuse-cmdline --append='stage=2'; echo $?
0
# kexec -e
...
[    0.000000] KHO: found kexec handover data.
...
[    0.169019] KHO: exec from: 7.3.7-kexec (count 1)
```

The new kernel found the handover data at its earliest boot stage and logged the
previous release and the kexec count. Nothing else was preserved in this test,
because no KHO user was active. Chapter 11 shows a memfd preserved across a live
update.

## 7.12 Function Map

The table maps each step to the function that performs it in 7.3.7, with its file.
Every name was found with `grep` in the 7.3.7 tree.

| Step | Function | File |
|---|---|---|
| Classic load entry | `SYSCALL_DEFINE4(kexec_load)`, `kexec_load_check()` | `kernel/kexec.c` |
| Classic load body | `do_kexec_load()`, `kimage_alloc_init()` | `kernel/kexec.c` |
| Permission and limits | `kexec_load_permitted()` | `kernel/kexec_core.c` |
| Segment checks | `sanity_check_segment_list()` | `kernel/kexec_core.c` |
| Control pages | `kimage_alloc_control_pages()`, `kimage_alloc_crash_control_pages()` | `kernel/kexec_core.c` |
| Copy segments | `kimage_load_segment()`, `kimage_load_normal_segment()`, `kimage_load_crash_segment()` | `kernel/kexec_core.c` |
| Source page allocation | `kimage_alloc_page()` | `kernel/kexec_core.c` |
| End of list | `kimage_terminate()` | `kernel/kexec_core.c` |
| File load entry | `SYSCALL_DEFINE5(kexec_file_load)`, `kimage_file_alloc_init()` | `kernel/kexec_file.c` |
| Read and probe | `kimage_file_prepare_segments()`, `arch_kexec_kernel_image_probe()`, `kexec_image_probe_default()` | `kernel/kexec_file.c` |
| Signature | `kimage_validate_signature()`, `kexec_kernel_verify_pe_sig()` | `kernel/kexec_file.c` |
| bzImage loader | `bzImage64_probe()`, `bzImage64_load()`, `setup_boot_parameters()`, `setup_efi_state()` | `arch/x86/kernel/kexec-bzimage64.c` |
| Placement | `kexec_add_buffer()`, `kexec_locate_mem_hole()` | `kernel/kexec_file.c` |
| Purgatory load | `kexec_load_purgatory()`, `kexec_apply_relocations()`, `kexec_purgatory_get_set_symbol()` | `kernel/kexec_file.c` |
| Digest | `kexec_calculate_store_digests()` | `kernel/kexec_file.c` |
| x86 prepare | `machine_kexec_prepare()`, `init_pgtable()`, `init_transition_pgtable()` | `arch/x86/kernel/machine_kexec_64.c` |
| Exec entry | `kernel_kexec()` (from `reboot()`) | `kernel/kexec_core.c`, `kernel/reboot.c` |
| Orderly shutdown | `kernel_restart_prepare()`, `device_shutdown()`, `migrate_to_reboot_cpu()`, `syscore_shutdown()` | `kernel/reboot.c`, `drivers/base/` |
| Arch shutdown | `machine_shutdown()`, `native_machine_shutdown()` | `arch/x86/kernel/reboot.c` |
| x86 jump | `machine_kexec()` | `arch/x86/kernel/machine_kexec_64.c` |
| Copy loop | `relocate_kernel`, `identity_mapped`, `swap_pages` | `arch/x86/kernel/relocate_kernel_64.S` |
| Purgatory | `purgatory_start`, `purgatory()`, `verify_sha256_digest()`, `entry64` | `arch/x86/purgatory/` |
| New kernel entry | `startup_64` (offset 0x200) | `arch/x86/boot/compressed/head_64.S` |
| arm64 | `machine_kexec_post_load()`, `machine_kexec()`, `cpu_soft_restart`, `arm64_relocate_new_kernel` | `arch/arm64/kernel/` |
| Crash | `crash_kexec()`, `__crash_kexec()`, `machine_crash_shutdown()`, `native_machine_crash_shutdown()` | `kernel/crash_core.c`, `arch/x86/kernel/` |
| KHO | `kho_fill_kimage()`, `kho_preserve_folio()`, `kho_add_subtree()`, `setup_kho()` | `kernel/liveupdate/`, `arch/x86/kernel/kexec-bzimage64.c` |

> **Kernel documentation:** [x86 boot protocol](https://docs.kernel.org/arch/x86/boot.html), [x86_64 memory map](https://docs.kernel.org/arch/x86/x86_64/mm.html), [arm64 booting](https://docs.kernel.org/arch/arm64/booting.html), [Kexec Handover](https://docs.kernel.org/core-api/kho/index.html), [KHO ABI](https://docs.kernel.org/core-api/kho/abi.html), [kprobe events](https://docs.kernel.org/trace/kprobetrace.html), [ftrace](https://docs.kernel.org/trace/ftrace.html). See Annex E.



# 8. kdump: Capturing Crash Dumps with kexec

The original article mentioned, in one paragraph, that the Linux Kernel Crash Dumps project (LKCD) had used
kexec to build a different way of dumping memory: compress the image of memory into free pages, kexec a
second kernel, and recover the data from disk or the network. LKCD itself is long dead (its SourceForge
site survives only in the Internet Archive), but the idea it pointed to won. Since Linux 2.6.13 (2005) the
mainline answer to "what was the kernel doing when it died?" has been **kdump**: a second kernel, loaded in
advance with kexec into memory that the first kernel never touches, which boots on panic and exposes the
dead kernel's memory as an ELF core file.

This chapter covers kdump end to end on Linux 7.3.7: the reservation, the capture kernel, the
distribution tooling, `makedumpfile`, analysis with `crash` and `gdb`, a real crash captured in QEMU, other
architectures, and troubleshooting. Kernel options are covered in Chapter 3; how a kexec image is built
and started is in Chapter 7; automated QEMU tests are in Chapter 12.

## 8.1 Architecture

kdump involves two kernels and one fixed piece of memory:

- The **production kernel** (also called the system kernel or first kernel) runs the workload. It boots
  with `crashkernel=SIZE` on its command line and reserves that much physical memory very early, before
  the page allocator exists, so that nothing ever lands in it.
- The **capture kernel** (the dump-capture, crash, panic or second kernel) is loaded into that reserved
  region ahead of time by `kexec -p` (the `kexec_load()` system call with `KEXEC_ON_CRASH`) or
  `kexec -s -p` (`kexec_file_load()` with `KEXEC_FILE_ON_CRASH`). Loading only copies data; the capture
  kernel does not run yet. `/sys/kernel/kexec_crash_loaded` changes from 0 to 1.
- When the production kernel panics, `panic()` calls `__crash_kexec()` (`kernel/crash_core.c`). It takes
  the kexec lock, saves the registers of the panicking CPU, writes the `vmcoreinfo` note, calls
  `machine_crash_shutdown()` to stop the other CPUs and quiesce interrupt controllers, and finally calls
  `machine_kexec()` on `kexec_crash_image`:

```c
if (kexec_crash_image) {
        struct pt_regs fixed_regs;

        crash_setup_regs(&fixed_regs, regs);
        crash_save_vmcoreinfo();
        machine_crash_shutdown(&fixed_regs);
        crash_cma_clear_pending_dma();
        machine_kexec(kexec_crash_image);
}
```

- The capture kernel starts through purgatory (which checks the SHA-256 digests of the segments, see
  Chapter 7), runs entirely inside the reserved region, and receives `elfcorehdr=` on its command line.
  That address points to ELF program headers prepared at load time, which describe every range of the old
  kernel's RAM plus one note per CPU.
- `fs/proc/vmcore.c` in the capture kernel turns those headers into **`/proc/vmcore`**, a read-only file
  in ELF core format. Its notes include **VMCOREINFO**, a text block with the kernel release, build ID,
  page size, KASLR offset and the symbol addresses and structure offsets that dump tools need.
- User space in the capture kernel, usually a dedicated initramfs, runs **`makedumpfile`** to filter out
  pages nobody needs (free pages, page cache, zero pages, user data) and compress the rest. It writes the
  result to local disk, NFS or SSH, extracts the kernel log with `vmcore-dmesg` or `makedumpfile
  --dump-dmesg`, and then reboots.

Figure 8.1 shows the whole life cycle, and Figure 8.2 shows what happens between the panic and the saved
file. The key property is that the production kernel's memory is never overwritten: the capture kernel
lives in a hole the production kernel has not used since boot, and the firmware never runs, so RAM is not
cleared. That is exactly what the original article praised in LKCD.

![Figure 8.1: kdump architecture, from the boot-time reservation to the saved dump](diagrams/ch08-kdump-architecture.svg)

![Figure 8.2: Sequence from panic to saved dump](diagrams/ch08-panic-seq.svg)

On x86, `native_machine_crash_shutdown()` in `arch/x86/kernel/crash.c` disables local interrupts, stops the
other CPUs with an NMI (`crash_smp_send_stop()`), disables VMX/SVM and Intel PT, clears the IO-APIC, shuts
down the local APIC, disables the HPET, and saves the current CPU's registers. It does not reset PCI
devices. Devices that were doing DMA when the kernel died may keep doing it, which is why the capture
kernel's command line usually carries `reset_devices` and `irqpoll` (Section 8.3), and why the reserved
region must not be shared with anything the first kernel could have programmed into a device.

By default `__crash_kexec()` runs before the panic notifiers and before `kmsg_dump()`. The
`crash_kexec_post_notifiers` parameter (also writable in `/sys/module/kernel/parameters/`) reverses the
order. Some hypervisor and firmware-logging setups need that, at the cost of running more code in a
broken kernel before the jump.

## 8.2 Reserving memory: `crashkernel=`

### 8.2.1 Syntax

`Documentation/admin-guide/kernel-parameters.txt` and `Documentation/admin-guide/kdump/kdump.rst` in 7.3.7
describe five forms:

| Form | Meaning | Architectures (7.3.7 docs) |
|---|---|---|
| `crashkernel=size[@offset]` | Reserve `size` at `offset`; without `@offset` the kernel picks a place, trying below 4 GiB first and falling back above 4 GiB | All; the below-4G-then-above fallback is documented for x86-64, arm64, RISC-V, LoongArch |
| `crashkernel=range1:size1[,range2:size2,...][@offset]` | Size depends on installed RAM; a range is `start-[end]`, end excluded | All that support `crashkernel=` |
| `crashkernel=size,high` | Allocate from the top of memory, possibly above 4 GiB; ignored if a plain `crashkernel=X` is also given | x86-64, arm64, RISC-V, LoongArch |
| `crashkernel=size,low` | Size of the companion region below 4 GiB when `,high` is used; `0` disables it | x86-64, arm64, RISC-V, LoongArch |
| `crashkernel=size,cma` | Additional reservation taken from CMA, usable by the first kernel for movable and user pages | x86, arm64, RISC-V, PowerPC |

Some examples:

```text
crashkernel=256M                        # 256 MiB anywhere suitable
crashkernel=256M@16M                    # fixed address (rarely needed today)
crashkernel=512M-2G:64M,2G-:128M        # 64 MiB on 512 MiB-2 GiB, 128 MiB above
crashkernel=512M,high                   # high region + automatic low region
crashkernel=512M,high crashkernel=0,low # high region only (no swiotlb/32-bit DMA needs)
crashkernel=256M crashkernel=1G,cma     # classic region + 1 GiB of CMA-backed extra
```

The default low size when `,high` is used and `,low` is not given is platform dependent. The 7.3.7
parameter documentation lists `max(swiotlb_size_or_default() + 8MiB, 256MiB)` for x86 and 128 MiB for
arm64, RISC-V and LoongArch. The low region exists because the capture kernel still needs memory below
4 GiB for the swiotlb bounce buffer and for 32-bit DMA devices.

**`crashkernel=size,cma` does exist in 7.3.7** (it was added in Linux 6.17). Its pages are lent to the production kernel for movable
allocations and user memory, so they are not wasted. The cost is spelled out in the documentation: pages
from the CMA range are not included in the vmcore, and in-flight DMA from the first kernel may corrupt the
capture kernel. A plain `crashkernel=` reservation is still required to hold the kernel and initrd. The
CMA ranges appear in `/sys/kernel/kexec_crash_cma_ranges`, and the new `KEXEC_FILE_NO_CMA` flag of
`kexec_file_load()` keeps the capture kernel's own segments out of them. Treat this option as "a partial
dump is better than none" for machines that cannot spare the memory.

Architecture notes from `kdump.rst`:

- **x86 and x86-64:** `crashkernel=Y[@X]`; the offset is almost never needed.
- **arm64:** `crashkernel=Y[@X]`, with `X` aligned to 2 MiB. Without `@X`, `,high`/`,low` work as on
  x86-64. The low limit is the end of the DMA zone (`arm64_dma_phys_limit`), not a fixed 4 GiB.
- **ppc64:** the document still suggests `crashkernel=128M@32M`; on POWER systems that use fadump the
  reservation semantics differ (Section 8.8).
- **s390x:** `crashkernel=xxM`, sized by what the kdump environment needs rather than by the size of the
  machine. The crash region is swapped with `[0, size]` at dump time, so the capture kernel need not be
  relocatable.
- **32-bit ARM:** the kernel picks a place in the first 512 MiB if no offset is given.

### 8.2.2 How much memory?

The capture kernel has to fit its own image, its initramfs, its page tables and `struct page` array for
the reserved region, the drivers for the dump target, and `makedumpfile`'s working memory. Three facts
drive the size:

1. A distribution kernel with hundreds of built-in or loaded drivers needs more than a lean one.
2. The dump target matters: an NFS or SSH target pulls networking, firmware and userspace tools into the
   initramfs; LUKS adds cryptsetup.
3. `makedumpfile` builds bitmaps proportional to the size of the old system's RAM. That is why every
   distribution uses the range syntax, increasing the reservation with installed memory.

**What we measured.** With the shared test kernel (`7.3.7-kexec`, defconfig plus `kvm_guest.config` plus the
test fragment of Section 3.7, a 15 MB bzImage) and a 1.4 MiB BusyBox capture initramfs, we crashed a QEMU guest with
`crashkernel=` values from 256 MiB down to 48 MiB (Section 8.7). The capture kernel saw this much memory and
completed the dump as follows:

| `crashkernel=` | Guest RAM | Capture kernel `MemTotal` (KiB) | Free in capture (KiB) | Result |
|---|---|---|---|---|
| 256M | 1 GiB | 217,924 | 196,868 | dump OK |
| 128M | 1 GiB | 89,092 | 68,924 | dump OK |
| 96M | 1 GiB | 56,420 | 37,236 | dump OK |
| 80M | 1 GiB | 37,992 | 19,584 | dump OK |
| 64M | 1 GiB | 23,052 | 6,296 | dump OK |
| 64M | 4 GiB | 23,052 | 6,500 | dump OK |
| 60M | 1 GiB | n/a | n/a | `Kernel panic - not syncing: System is deadlocked on memory` |
| 56M | 1 GiB | n/a | n/a | `Kernel panic - not syncing: System is deadlocked on memory` |
| 48M | 1 GiB | n/a | n/a | early oops, then `Kernel panic - not syncing: Attempted to kill the idle task!` |

The sweep loaded the capture kernel with plain `kexec -p` (kexec-tools' default, which used
`kexec_file_load`); 64 MiB with `kexec -c -p` (`kexec_load`) also completed, on both guest sizes.

The minimum that worked for this kernel was **64 MiB**, with only 6 MiB to spare and with a capture user
space that merely copies `/proc/vmcore` with `dd`. Two other test setups on the same kernel agree within
that margin:

- The `kexec-reboot.sh`/`kdump-check.sh` tests (1.5 MiB capture initramfs, `kexec_file_load`) also found
  64 MiB: 48 and 56 MiB panicked in the capture kernel, and 40 MiB or less made `kexec -p` itself fail with
  `Cannot assign requested address`.
- `scripts/kexec-qemu-test.sh -M kdump -C SIZE` (a 2.0 MB capture initramfs that also holds `kexec` and
  `vmcore-dmesg`, QEMU's q35 machine) needed **64 MiB with `kexec_file_load` but 72 MiB with `kexec_load`**:
  at 64 MiB the classic path ran out of memory in the capture kernel. kexec-tools places more in the
  reserved region on that path (its own purgatory and the backup region), and with a 0.6 MB larger initramfs
  the 6 MiB of headroom was gone.

So the exact floor moves by a few MiB with the initramfs size and the load method. That is a floor for a
lab, not a recommendation: a real
capture initramfs runs udev, mounts a file system, and runs `makedumpfile`, and a distribution kernel loads
far more drivers. Use the distribution's estimate and then test.

**Distribution defaults and tools.** Ubuntu's `kdump-tools` ships a range-based default in
`/etc/default/grub.d/kdump-tools.cfg`; Fedora and RHEL compute a default with
`kdumpctl get-default-crashkernel` and check a running system with `kdumpctl estimate`, which reports the
current reservation, the recommended size, and the size of the kdump initramfs and kernel (Section 8.4).
SUSE has `kdumptool calibrate`. `scripts/kdump-check.sh` (Annex A) prints a suggested size from RAM and
compares it with the current reservation. In December 2026, Fedora and RHEL 10 reserve 256 MiB on x86-64 machines with 2 to 64 GiB of RAM and
512 MiB above; Ubuntu reserves from 320 MiB (2 to 4 GiB of RAM) up to 4 GiB (128 GiB and more); arm64 and
ppc64le tables are larger. Check what your distribution generates rather than copying numbers from old blog
posts.

**`crashkernel=auto` is gone.** The `auto` keyword was never accepted by mainline; it was a Red Hat
patch carried in RHEL 6, 7 and 8 kernels, where it selected a size from a built-in table. RHEL 9 dropped it:
the default value now comes from the kdump user-space package (`kdumpctl get-default-crashkernel`), and
`kdumpctl reset-crashkernel` writes it into the boot entries. Mainline parses `auto` as a size, logs `crashkernel: memory
value expected` and reserves nothing, so an old `crashkernel=auto` copied to another distribution quietly
disables kdump.

### 8.2.3 Setting it per distribution

The parameter belongs on the kernel command line of the production kernel. The capture kernel must not
inherit it (the kdump services strip it). Reboot after changing it: the reservation happens only at boot.

**Debian, Ubuntu, Linux Mint (GRUB).** Installing `kdump-tools` drops a snippet into
`/etc/default/grub.d/kdump-tools.cfg` that appends a default `crashkernel=` to `GRUB_CMDLINE_LINUX_DEFAULT`.
Override it in that file (or in `/etc/default/grub` with `GRUB_CMDLINE_LINUX`), then regenerate:

```sh
sudoedit /etc/default/grub.d/kdump-tools.cfg
sudo update-grub
sudo reboot
```

**Fedora, RHEL, CentOS Stream, AlmaLinux, Rocky (BLS + grubby).** Boot entries are BLS snippets under
`/boot/loader/entries/`; edit them with `grubby` or let `kdumpctl` do it:

```sh
sudo kdumpctl reset-crashkernel --kernel=ALL       # distribution default for all kernels
sudo grubby --update-kernel=ALL --args="crashkernel=512M"   # or an explicit value
sudo grubby --info=DEFAULT | grep args
```

Recent kdump-utils also have an `auto_reset_crashkernel` setting in `/etc/kdump.conf` that resets the value
when the kernel package is updated. It applies only to values the tool set itself.

**openSUSE and SLES.** `yast2 kdump` sets the reservation (it also offers high and low sizes), or
edit `GRUB_CMDLINE_LINUX_DEFAULT` in `/etc/default/grub` and run `grub2-mkconfig -o /boot/grub2/grub.cfg`.
On openSUSE releases that use systemd-boot or `sdbootutil`, use the method below.

**systemd-boot and UKIs.** `kernel-install` reads `/etc/kernel/cmdline`. Add the parameter there and
reinstall the kernel entry:

```sh
echo "$(cat /etc/kernel/cmdline) crashkernel=512M" | sudo tee /etc/kernel/cmdline
sudo kernel-install add "$(uname -r)" "/usr/lib/modules/$(uname -r)/vmlinuz"
```

For a signed UKI the command line is embedded in the `.cmdline` section and covered by the signature, so
the UKI must be rebuilt and re-signed (Chapter 9 and the companion guide's Chapter 15).

**Arch Linux.** Add the parameter to `GRUB_CMDLINE_LINUX_DEFAULT` and run
`grub-mkconfig -o /boot/grub/grub.cfg`, or add it to the `options` line of the systemd-boot entry in
`/boot/loader/entries/*.conf` (or to `/etc/kernel/cmdline` for UKIs built by mkinitcpio).

**Gentoo.** With GRUB, the same `/etc/default/grub` edit and `grub-mkconfig`. With `installkernel` and
systemd-boot or UKIs, edit `/etc/kernel/cmdline`.

### 8.2.4 Verifying the reservation

After the reboot, three places must agree. In 7.3.7 on x86 the boot message reads `crashkernel
reserved: ...` (older kernels printed `Reserving ... MB of memory at ... for crashkernel`, so search for
both). From the QEMU guest in Section 8.7, booted with `crashkernel=256M`:

```text
# dmesg | grep -i crashkernel
[    0.000000] Command line: console=ttyS0 crashkernel=256M kdmode=c
[    0.004181] crashkernel reserved: 0x000000002e000000 - 0x000000003e000000 (256 MB)
[    0.014255] Kernel command line: console=ttyS0 crashkernel=256M kdmode=c
# grep -i 'crash kernel' /proc/iomem
  2e000000-3dffffff : Crash kernel
# cat /sys/kernel/kexec_crash_size
268435456
```

With `crashkernel=256M,high` on a 6 GiB guest, the kernel reserved two regions, the low one sized by the
x86 default rule:

```text
[    0.003753] crashkernel low memory reserved: 0xae000000 - 0xbe000000 (256 MB)
[    0.003754] crashkernel reserved: 0x00000001af000000 - 0x00000001bf000000 (256 MB)
  ae000000-bdffffff : Crash kernel
  1af000000-1beffffff : Crash kernel
KD: kexec_crash_size=536870912
```

With the range syntax `crashkernel=512M-2G:64M,2G-:128M` on a 4 GiB guest, the 2 GiB-and-up range applied:

```text
[    0.004285] crashkernel reserved: 0x00000000b6000000 - 0x00000000be000000 (128 MB)
```

`/proc/iomem` addresses are shown as zeros to non-root users. `/sys/kernel/kexec_crash_size` is writable:
writing a smaller value shrinks the reservation and returns the rest to the page allocator
(`crash_shrink_memory()`). It cannot grow it. If `kexec_crash_size` is 0, nothing else in this chapter
can work; Section 8.9 lists the usual causes.

![Figure 8.3: Physical memory of the 1 GiB test guest with crashkernel=256M after kexec -s -p](diagrams/ch08-memory-map.svg)

Figure 8.3 shows where the segments of a loaded capture kernel ended up in our guest, taken from the
`KEXEC_FILE_DEBUG` output of `kexec -s -d -p`:

```text
kexec: Loaded ELF headers at 0x2e000000 bufsz=0x1000 memsz=0x1000
kexec-bzImage64: Loaded purgatory at 0x3dffb000
kexec-bzImage64: Loaded boot_param, command line and misc at 0x3dff9000 bufsz=0x1130 memsz=0x2000
kexec-bzImage64: Loaded 64bit kernel at 0x3b400000 bufsz=0xe49400 memsz=0x2b59000
kexec-bzImage64: Loaded initrd at 0x3b292000 bufsz=0x16d22a memsz=0x16d22a
kexec-bzImage64: Final command line is: elfcorehdr=0x2e000000 console=ttyS0 irqpoll nr_cpus=1 reset_devices panic=-1
...
kexec-bzImage64: 000000002e000f20-000000003dffffff (1)
```

The last line is the e820 "usable RAM" entry handed to the capture kernel: everything in the reservation
after the ELF headers. The old kernel's RAM is not in its memory map at all; it is reachable only through
`/proc/vmcore`. With the classic `kexec -c -p`, kexec-tools builds the same layout in user space, puts the
ELF headers near the top of the region (`elfcorehdr=1015156K` in our run, appended at the end of the command
line together with `acpi_rsdp=`), and adds a backup segment for the first 640 KiB of RAM, which the capture
kernel may reuse.

## 8.3 The capture kernel

### 8.3.1 Same kernel or a dedicated one

Every mainstream distribution now uses **the same kernel image** for both roles. This works because x86-64,
arm64, ppc64, RISC-V and LoongArch kernels are relocatable (`CONFIG_RELOCATABLE`), so one image can run from
wherever the reservation landed, and because `CONFIG_CRASH_DUMP` and `CONFIG_PROC_VMCORE` are harmless in
a production kernel. It also guarantees that the capture kernel has the drivers for the dump target and
is signed by the same key, which matters under lockdown (Chapter 9).

A **dedicated capture kernel** is still useful on embedded and memory-constrained systems: a small kernel
with only the storage or network drivers it needs, built in, and no modules can keep the reservation near
the 64 MiB floor measured in Section 8.2.2. The repository fragment `configs/fragments/kdump-capture.config`
(Annex C) is a starting point for such a kernel. Merged on top of `defconfig` (Section 3.6), it enables
`KEXEC`, `CRASH_DUMP`, `PROC_VMCORE` and `RELOCATABLE`, turns `MODULES` off, and builds in what the capture
initramfs needs: initramfs and devtmpfs support, the 8250 serial console, virtio, NVMe, AHCI and SCSI
storage, ext4 and XFS, virtio-net and e1000e, and NFS. It also turns off `CRASH_HOTPLUG` and
`KEXEC_HANDOVER`, so do not merge it into the same configuration as `kdump.config`. Its comments give the
recommended load command (`kexec -p IMAGE --initrd=... --append="... irqpoll nr_cpus=1 reset_devices"`);
trim the driver list to your dump target. Keep the same architecture
and page size as the production kernel, and make sure `makedumpfile` supports the production kernel's
version (it reads the production kernel's VMCOREINFO, not the capture kernel's).

### 8.3.2 Command line

`kdump.rst` recommends these arch-specific additions when loading the capture kernel:

| Architecture | Recommended options (7.3.7 `kdump.rst`) |
|---|---|
| i386, x86-64 | `1 irqpoll nr_cpus=1 reset_devices` |
| ppc64 | `1 maxcpus=1 noirqdistrib reset_devices` |
| s390x | `1 nr_cpus=1 cgroup_disable=memory` |
| arm | `1 maxcpus=1 reset_devices` |
| arm64 | `1 nr_cpus=1 reset_devices` |

What they do:

- `irqpoll`: polls all interrupt handlers on a timer when an interrupt is not handled, which papers over
  devices whose interrupt routing was left in a strange state by the crashed kernel.
- `nr_cpus=1`: brings up only one CPU and sizes per-CPU data for one CPU, which saves memory. `maxcpus=1`
  limits the CPUs brought online but still allocates for all possible CPUs, so prefer `nr_cpus` where the
  architecture supports it. Raise it if you use `makedumpfile --num-threads`.
- `reset_devices`: tells drivers that support it (several storage and network drivers) to reset the
  hardware during probe instead of assuming firmware left it clean.
- `1`: single-user runlevel, a SysV-era hint that systemd and the kdump initramfs ignore or map to
  `rescue.target`; distribution tools no longer add it.
- `cgroup_disable=memory`: saves the memory cgroup's per-page bookkeeping, which is a noticeable fraction
  of a small reservation.

Distribution tools add more. Typical additions in current `kdump-tools`, `kdump-utils` and SUSE `kdump`
configurations include `systemd.unit=kdump-tools-dump.service` or the dracut kdump hook, `udev.children-max=2`,
`panic=10`, `novmcoredd`, `cma=0`, `hugetlb_cma=0`, `numa=off` on some architectures, `acpi_no_memhotplug`,
`transparent_hugepage=never`, and `nokaslr` on some arm64 setups. (Older guides also mention
`disable_cpu_apicid=` on x86; in 7.3.7 the capture kernel handles this itself, as our log shows: `CPU topo:
Crash kernel detected. Disabling real BSP to prevent machine INIT`.)
Look at what your tool really passes with `kdump-config show` (Debian/Ubuntu) or `kdumpctl showmem` and the
`KDUMP_COMMANDLINE_APPEND` line of `/etc/sysconfig/kdump` (Fedora/RHEL), and do not cargo-cult a list.

Blacklisting drivers that misbehave after a crash is the other common tuning: `rd.driver.blacklist=` or
`module_blacklist=` for dracut-based images, the `KDUMP_CMDLINE_APPEND` variable in kdump-tools, or
`KDUMP_COMMANDLINE_APPEND` on Fedora/RHEL and SUSE. GPU, InfiniBand and some RAID drivers are frequent
candidates; the distribution defaults already exclude several of them.

### 8.3.3 The capture initramfs

The capture kernel's initramfs is not the normal one. It must mount the dump target, run `makedumpfile`,
and reboot, ideally without starting the rest of the system.

- **Fedora/RHEL family:** `kdumpctl` calls `mkdumprd`, a wrapper around **dracut** with the `kdump`
  module (from kdump-utils). The result is `/boot/initramfs-$(uname -r)kdump.img`. It contains only the
  modules for the target listed in `/etc/kdump.conf`, plus `makedumpfile` and `vmcore-dmesg`. The dracut
  `kdump` module adds a `kdump-capture.service` that does the work and then runs the `final_action`.
- **Debian/Ubuntu:** `kdump-tools` builds a capture initramfs with initramfs-tools
  (`/var/lib/kdump/initrd.img` is a symlink to the per-kernel file). In the designs we have seen, the
  capture kernel then mounts the normal root file system and a `kdump-tools-dump.service` unit saves the
  dump early, which needs more memory than Fedora's initramfs-only approach; check your release's
  `kdump-tools` documentation for the exact flow.
- **openSUSE/SLES:** the `kdump` package uses dracut with its own module and saves with
  `kdump-save` (older releases used `kdumptool save_dump`).

When you change the dump target, regenerate the capture initramfs: `kdumpctl rebuild` or
`systemctl restart kdump` on Fedora/RHEL, `kdump-config unload; kdump-config load` on Debian/Ubuntu, and
`systemctl restart kdump` on SUSE.

![Figure 8.4: Boot-time loading of the capture kernel by the distribution service](diagrams/ch08-service-load-seq.svg)

Figure 8.4 shows the boot-time sequence common to all of them: check that memory is reserved, rebuild the
initramfs when it is older than the kernel or the configuration, run `kexec -p` (with `-s` where the tool or its configuration selects `kexec_file_load()`, which is
required under lockdown; check `KEXEC_ARGS` in `/etc/sysconfig/kdump` or `KDUMP_KEXEC_ARGS` in
`/etc/default/kdump-tools`), and verify
`kexec_crash_loaded`.

### 8.3.4 CPU and memory hotplug: `CRASH_HOTPLUG`

The ELF headers describing the old system's CPUs and RAM are built at load time. If a CPU or memory block
is added or removed later, the headers are stale. Before Linux 6.6 the only fix was a udev rule that
reloaded the capture kernel on every hotplug event, which is slow and can race with a crash.

`CONFIG_CRASH_HOTPLUG` (default `y`; in 7.3.7 only x86 and PowerPC select `ARCH_SUPPORTS_CRASH_HOTPLUG`)
lets the kernel update the elfcorehdr segment in place. The load must opt in: `kexec_file_load()` does so automatically, and
`kexec_load()` does so only when kexec-tools passes `KEXEC_UPDATE_ELFCOREHDR`, which it does with
`--hotplug`. Two read-only files report the result, documented in `Documentation/ABI/testing/`:
`/sys/devices/system/cpu/crash_hotplug` and `/sys/devices/system/memory/crash_hotplug` (the latter only
with `CONFIG_MEMORY_HOTPLUG`). `/sys/kernel/crash_elfcorehdr_size` gives the size of the headers. In our
guest:

```text
KD: kexec -c -p rc=0
KD: /sys/devices/system/cpu/crash_hotplug = 0
KD: /sys/kernel/crash_elfcorehdr_size = 3696
KD: kexec -s -p rc=0
KD: /sys/devices/system/cpu/crash_hotplug = 1
KD: /sys/kernel/crash_elfcorehdr_size = 3696
```

So with the classic system call and no `--hotplug`, CPU hotplug is not handled in the kernel; with
`kexec -s -p` it is. Distribution udev rules (for example Fedora's `98-kexec.rules`) check these files and
skip the reload when the kernel handles it (check the rules shipped by your version).

### 8.3.5 Encrypted dump targets: `CRASH_DM_CRYPT`

Saving a dump to a LUKS volume used to require typing the passphrase in the capture kernel, or keeping a
key file in the kdump initramfs. Linux 6.16 added support for kdump with LUKS by reusing the volume keys:
`CONFIG_CRASH_DM_CRYPT`, x86-64 only for now in 7.3.7, which depends on `KEXEC_FILE`, `CRASH_DUMP`,
`DM_CRYPT` and `KEYS`. The production kernel copies selected
`logon` keys into the crash reservation when the capture kernel is loaded with `kexec_file_load()`, and the
capture kernel can restore them to a keyring.

The interface is configfs under `/sys/kernel/config/crash_dm_crypt_keys/` (from
`kernel/crash_dump_dm_crypt.c`):

```sh
# in the production kernel, before loading the capture kernel
mkdir /sys/kernel/config/crash_dm_crypt_keys/7d26b7b4-e342-4d2d-b660-7426b0996720
echo cryptsetup:7d26b7b4-e342-4d2d-b660-7426b0996720 \
    > /sys/kernel/config/crash_dm_crypt_keys/7d26b7b4-e342-4d2d-b660-7426b0996720/description
cat /sys/kernel/config/crash_dm_crypt_keys/count
echo true > /sys/kernel/config/crash_dm_crypt_keys/reuse   # keep keys across hotplug reloads
kexec -s -p ...
# in the capture kernel
echo yes > /sys/kernel/config/crash_dm_crypt_keys/restore
```

> **Note:** The example in 7.3.7's `kdump.rst` writes `description` at the top of the group and uses
> `/sys/kernel/crash_dm_crypt_keys/restore` and `crash_dm_crypt_key/reuse`. In the code, `description` is
> an attribute of each key directory, while `count`, `reuse` and `restore` are attributes of the
> `crash_dm_crypt_keys` group, all under `/sys/kernel/config/`. Trust the code.

The key description must name a key that exists in the `logon` key type (cryptsetup stores volume keys
that way when `--link-vk-to-keyring` is used). Support in distribution tooling is recent; check whether your
`kdumpctl` or `kdump-tools` version uses it before relying on it.

## 8.4 Distribution tooling

Every distribution wraps the same kernel interfaces in a service that reserves memory, builds the capture
initramfs, loads the capture kernel at boot (Figure 8.4), and saves the dump at crash time. The details
differ a lot. The facts below were checked against the packages' upstream sources and documentation in
December 2026. Defaults change between releases, so verify them on your system.

### 8.4.1 Debian, Ubuntu and Linux Mint: kdump-tools

**Install.**

```sh
sudo apt install kdump-tools        # pulls in kexec-tools and makedumpfile
```

On Debian, debconf asks whether kdump should be enabled. Ubuntu enables kdump by default starting with
24.10 ("Oracular Oriole"); on 24.04 and earlier, and on Linux Mint, install the package and check
`USE_KDUMP`. The package installs `/etc/default/grub.d/kdump-tools.cfg`, which appends a tiered
reservation. Since kdump-tools 1:1.8.2ubuntu2 (January 2024) the amd64 value is the same as the one used on
arm64, ppc64el and s390x:

```text
GRUB_CMDLINE_LINUX_DEFAULT="$GRUB_CMDLINE_LINUX_DEFAULT crashkernel=2G-4G:320M,4G-32G:512M,32G-64G:1024M,64G-128G:2048M,128G-:4096M"
```

Older Ubuntu releases used `crashkernel=384M-:128M` and then `512M-:192M` on amd64. Debian's kdump-tools 1.10
added a memory estimator, and `kdump-config show` prints a "crashkernel suggested size" line. Run
`update-grub` and reboot after installing.

**Configuration: `/etc/default/kdump-tools`.**

| Variable | Default | Meaning |
|---|---|---|
| `USE_KDUMP` | `1` | 0 disables loading the capture kernel |
| `KDUMP_KERNEL`, `KDUMP_INITRD` | `/var/lib/kdump/vmlinuz`, `/var/lib/kdump/initrd.img` | Symlinks maintained by the package for the capture kernel and initramfs |
| `KDUMP_COREDIR` | `/var/crash` | Local dump directory |
| `MAKEDUMP_ARGS` | `-c -d 31` (commented) | makedumpfile options; current scripts add `-F` themselves and pipe the stream through the chosen compressor |
| `KDUMP_COMPRESSION` | unset | Extra compression of the saved file (`gzip`, `xz`, `lz4`, `bzip2`) |
| `KDUMP_NUM_DUMPS` | unset | Keep only the last N dumps |
| `KDUMP_FAIL_CMD` | `reboot -f` (commented) | What to do if saving fails |
| `KDUMP_DUMP_DMESG` | unset (dmesg saved) | Set to 0 to skip the `dmesg.*` file |
| `KDUMP_KEXEC_ARGS` | unset | Extra kexec options, for example `-s` on Secure Boot systems |
| `KDUMP_CMDLINE`, `KDUMP_CMDLINE_APPEND` | unset | Replace or extend the capture command line |
| `SSH`, `SSH_KEY`, `HOSTTAG` | unset | Remote dump via `user@host`; subdirectory named by IP or hostname |
| `NFS`, `NFS_TIMEO`, `NFS_RETRANS` | unset, `600`, `3` | Remote dump to an NFS export |

**Commands.**

```sh
kdump-config show        # current settings, reservation, loaded state, kexec command line
kdump-config status      # "current state: ready to kdump" or not
kdump-config test        # dry run: prints the kexec command without executing it
kdump-config load        # (re)load the capture kernel; also unload, reload, propagate (SSH keys)
systemctl status kdump-tools
```

`kdump-config test` does not crash the machine; to test end to end, use `echo c > /proc/sysrq-trigger`.

**Where dumps land.** Each crash creates `/var/crash/YYYYMMDDHHMM/` with `dmesg.YYYYMMDDHHMM` and
`dump.YYYYMMDDHHMM` (with an extension if `KDUMP_COMPRESSION` is set, or `vmcore.YYYYMMDDHHMM` if
makedumpfile was not usable and the script fell back to `cp`). A `dump-incomplete` file marks an
interrupted save. Remote dumps go to a subdirectory prefixed with `HOSTTAG`.

### 8.4.2 Fedora, RHEL, CentOS Stream, AlmaLinux and Rocky: kdump-utils

**Packages.** For years everything lived in the `kexec-tools` RPM. In Fedora 40 (April 2024) it was split
into three packages: `kexec-tools` (the `kexec` binary), `makedumpfile`, and **`kdump-utils`** (`kdumpctl`,
`mkdumprd`, the dracut module, the service), developed at `github.com/rhkdump/kdump-utils`. RHEL 10 and its
rebuilds use the same split; RHEL 9 and its rebuilds still ship the combined `kexec-tools` package.

```sh
sudo dnf install kdump-utils makedumpfile kexec-tools    # Fedora 40+, RHEL 10 family
sudo dnf install kexec-tools                             # RHEL 9 family
sudo kdumpctl reset-crashkernel --kernel=ALL
sudo systemctl enable --now kdump.service                # after the reboot that applies crashkernel=
```

**Default reservation.** `kdumpctl get-default-crashkernel` prints the value that `reset-crashkernel`
writes. Current kdump-utils uses `2G-64G:256M,64G-:512M` on x86-64 and s390x (plus 64 MiB when AMD SME/SEV
memory encryption is active; machines with less than 2 GiB get no reservation), and a larger table on aarch64
and ppc64le. Earlier RHEL 9 releases used `1G-4G:192M,4G-64G:256M,64G-:512M`; the value was raised in 2025
after NFS dump testing showed that 192 MiB was not always enough. `kdumpctl estimate` compares the current
reservation with a recommendation computed from the kdump initramfs, kernel, LUKS volumes and RAM.

**`/etc/kdump.conf`.** One directive per line:

| Directive | Example | Meaning |
|---|---|---|
| `path` | `path /var/crash` | Directory on the target (default `/var/crash`) |
| `core_collector` | `core_collector makedumpfile -l --message-level 7 -d 31` | Default (`-c` instead of `-l` on s390x) |
| `<fstype> <device>` | `xfs UUID=...` | Dump to a local file system other than the root one |
| `raw` | `raw /dev/sdb1` | Write the dump to a raw partition (deprecated) |
| `nfs` | `nfs server:/export/crash` | Dump to NFS |
| `ssh`, `sshkey` | `ssh kdump@dumphost` | Dump over SSH; set up keys with `kdumpctl propagate` |
| `failure_action` | `failure_action shell` | `reboot`, `halt`, `poweroff`, `shell` or `dump_to_rootfs` when saving fails |
| `final_action` | `final_action reboot` | What to do after a successful save |
| `dracut_args` | `dracut_args --omit-drivers "nouveau"` | Extra arguments for the kdump initramfs build |
| `extra_bins`, `extra_modules` | | Add binaries or modules to the kdump initramfs |
| `kdump_pre`, `kdump_post` | | Scripts to run before and after the dump |
| `auto_reset_crashkernel` | `auto_reset_crashkernel yes` | Re-apply the default `crashkernel=` on kernel updates, if the value was set by kdumpctl |
| `force_rebuild`, `force_no_rebuild` | | Control initramfs rebuilds |
| `fence_kdump_nodes`, `fence_kdump_args` | | Cluster fencing integration |

**`/etc/sysconfig/kdump`** holds the kernel-side settings: `KDUMP_COMMANDLINE` (empty means "use the current
command line"), `KDUMP_COMMANDLINE_REMOVE` (parameters dropped, such as `crashkernel`, `hugepages`,
`rd.lvm.lv`), `KDUMP_COMMANDLINE_APPEND` (the capture options of Section 8.3.2), `KEXEC_ARGS` (extra kexec
options), `KDUMP_IMG` and `KDUMP_IMG_EXT`.

**Commands.**

```sh
kdumpctl status                 # "Kdump is operational"
kdumpctl showmem                # reserved memory
kdumpctl estimate               # recommended crashkernel size
kdumpctl rebuild                # rebuild the kdump initramfs
kdumpctl restart                # same as systemctl restart kdump
kdumpctl propagate              # install the SSH key on the dump server
kdumpctl test                   # recent kdump-utils: asks for confirmation, then crashes via sysrq-c
```

`kdumpctl test [--force]` exists in current kdump-utils (added in late 2024). It prints a "DANGER!!!"
prompt, triggers the crash, and after the reboot `kdumpctl status` reports whether a vmcore was created.
Older versions do not have it; use `echo c > /proc/sysrq-trigger`.

**Where dumps land.** `/var/crash/127.0.0.1-YYYY-MM-DD-HH:MM:SS/vmcore` plus `vmcore-dmesg.txt`; for remote
targets the IP is the client's address. The kdump initramfs is
`/boot/initramfs-$(uname -r)kdump.img`.

### 8.4.3 openSUSE and SLES: kdump

**Install and enable.**

```sh
sudo zypper install kdump makedumpfile kexec-tools yast2-kdump
sudo yast2 kdump                       # or edit /etc/sysconfig/kdump
sudo systemctl enable --now kdump
```

YaST's kdump module sets the reservation (including separate high and low sizes), the target, and the dump
format, and updates the boot loader.

**`/etc/sysconfig/kdump`** (from `github.com/openSUSE/kdump`):

| Variable | Default | Meaning |
|---|---|---|
| `KDUMP_CRASHKERNEL` | `auto` | Reservation used when updating the boot loader; `auto` means the value computed by `kdumptool calibrate` (this is SUSE's own keyword, not a kernel parameter value) |
| `KDUMP_UPDATE_BOOTLOADER` | `true` | Let the package write `crashkernel=` into the boot loader configuration |
| `KDUMP_SAVEDIR` | `/var/crash` | Target; also `file://`, `ftp://`, `sftp://`, `ssh://`, `nfs://`, `cifs://` URLs |
| `KDUMP_DUMPLEVEL` | `31` | makedumpfile `-d` |
| `KDUMP_DUMPFORMAT` | `compressed` | `none`, `ELF`, `compressed` (zlib), `lzo`, `snappy`, `zstd`, `raw` |
| `KDUMP_KEEP_OLD_DUMPS` | `0` | Number of old dumps to keep (0 keeps all) |
| `KDUMP_FREE_DISK_SIZE` | `64` | MiB that must remain free after the dump |
| `KDUMP_CPUS` | `4` | CPUs used by the capture kernel (parallel makedumpfile) |
| `KDUMP_COMMANDLINE`, `KDUMP_COMMANDLINE_APPEND` | empty | Capture command line |
| `KDUMP_NETCONFIG` | `auto` | Network setup in the kdump initramfs |
| `KDUMP_SSH_IDENTITY`, `KDUMP_HOST_KEY` | | SSH/SFTP targets |
| `KDUMP_SMTP_SERVER` and friends | | Email notification after a dump |
| `KDUMP_FADUMP` | `false` | Use firmware-assisted dump on POWER |
| `KDUMP_USE_CMA` | `false` | Experimental: also reserve memory with `crashkernel=...,cma` |

**Tools.** The SUSE `kdump` package was largely rewritten in version 1.9: saving is done by a shell-based
`kdump-save` in the kdump initramfs, and of the old C++ `kdumptool` only `kdumptool calibrate` (prints the
recommended low and high reservation) and, since 2.0.19, `kdumptool commandline` remain. Older SLES 12 and
SLES 15 SP releases document `kdumptool save_dump` and friends; check the version you run. Dumps are saved in
a date-stamped subdirectory of `KDUMP_SAVEDIR` (SUSE documentation shows `/var/crash/YYYY-MM-DD-HH:MM/`)
containing `vmcore` and `dmesg.txt` along with a `README.txt`.

### 8.4.4 Arch Linux, Gentoo, Alpine, Void and NixOS

These distributions package `kexec-tools`, and most package `makedumpfile` and `crash` (Arch has
`kexec-tools` in the main repositories and `makedumpfile` and `crash` in the AUR or extra, depending on the
date; Gentoo has `sys-apps/kexec-tools`, `sys-apps/makedumpfile` and `dev-debug/crash`; Alpine has
`kexec-tools`). None of them ships a turnkey kdump service like the three above, so you assemble it
yourself:

1. Make sure the running kernel has `CRASH_DUMP`, `PROC_VMCORE` and kexec support (Chapter 3); Arch's and
   Gentoo's distribution kernels do. Keep a `vmlinux` with debug information for analysis.
2. Add `crashkernel=` (Section 8.2.3).
3. Load the capture kernel at boot with a unit like this (adapt paths; the Arch Wiki's Kdump page shows a
   similar `kdump.service`):

```ini
# /etc/systemd/system/kdump-load.service
[Unit]
Description=Load the kdump capture kernel
After=local-fs.target
ConditionKernelCommandLine=crashkernel

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/bin/kexec -s -p /boot/vmlinuz-linux --initrd=/boot/initramfs-linux.img \
    --append="root=UUID=... rw irqpoll nr_cpus=1 reset_devices systemd.unit=kdump-save.service"
ExecStop=/usr/bin/kexec -p -u

[Install]
WantedBy=multi-user.target
```

4. In the capture kernel, save and reboot. With systemd, a `kdump-save.service` started through
   `systemd.unit=` on the capture command line can run
   `makedumpfile -l -d 31 /proc/vmcore /var/crash/vmcore-$(date +%Y%m%d%H%M)` and then `systemctl reboot`
   (or use `ExecStopPost`). Without systemd, put the same commands in the capture initramfs's init script,
   as Section 8.7 does.
5. On OpenRC (Gentoo, Alpine), the equivalent is a `/etc/init.d/kdump` script with a `start()` function that
   runs the same `kexec -p` command, added with `rc-update add kdump default`. Gentoo's wiki has a kdump page
   with such a script; we did not test it.

**NixOS** has a module, `nixos/modules/misc/crashdump.nix`:

```text
boot.crashDump.enable = true;            # default false
boot.crashDump.reservedMemory = "128M";  # default
boot.crashDump.kernelParams = [ "1" "boot.shell_on_fail" ];   # default
```

It adds `crashkernel=<reservedMemory> nmi_watchdog=panic softlockup_panic=1`, runs `kexec -p` with `irqpoll
maxcpus=1 reset_devices` from `boot.postBootCommands`, and boots the capture kernel into a rescue shell. You
save `/proc/vmcore` by hand from that shell; the module does not run makedumpfile.

**Void Linux** packages `kexec-tools`; use a runit service with the same `kexec -p` line, and a capture
initramfs that saves the dump. We did not test it.

For all of these, `scripts/kexec-qemu-test.sh --mode kdump` is a quick way to check the kernel side before
writing services, and `scripts/kdump-check.sh` reports what is missing.

### 8.4.5 Summary

| | Debian/Ubuntu/Mint | Fedora/RHEL family | openSUSE/SLES | Others |
|---|---|---|---|---|
| Package | `kdump-tools` | `kdump-utils` (Fedora 40+, RHEL 10), `kexec-tools` (RHEL 9) | `kdump`, `yast2-kdump` | `kexec-tools` + own service |
| Config | `/etc/default/kdump-tools` | `/etc/kdump.conf`, `/etc/sysconfig/kdump` | `/etc/sysconfig/kdump` | your unit or init script |
| Service | `kdump-tools.service` | `kdump.service` | `kdump.service` | `kdump-load.service` (example) |
| Main command | `kdump-config` | `kdumpctl` | `yast2 kdump`, `kdumptool calibrate` | `kexec -p` |
| Capture initramfs | initramfs-tools (`/var/lib/kdump/initrd.img`) | dracut via `mkdumprd` | dracut with kdump module | hand-made or the normal initramfs |
| Dump location | `/var/crash/YYYYMMDDHHMM/dump.*` | `/var/crash/127.0.0.1-DATE/vmcore` | `/var/crash/DATE/vmcore` | your choice |
| Built-in test | `kdump-config test` (dry run) | `kdumpctl test` (real crash, recent versions) | none | `echo c > /proc/sysrq-trigger` |

## 8.5 makedumpfile

`/proc/vmcore` is as large as the RAM of the crashed machine (846 MB for our 1 GiB guest, 4.2 GB for the
4 GiB one). Copying it raw is fine in a lab and impractical on a 1 TiB database server. `makedumpfile`,
maintained at `github.com/makedumpfile/makedumpfile` and packaged by every distribution, reads the
VMCOREINFO note to understand the kernel's memory layout, walks the `struct page` array to classify every
page frame, drops the classes you do not want, and compresses what is left. Figure 8.6 shows the pipeline.

![Figure 8.5: Layout of /proc/vmcore in the Section 8.7 run](diagrams/ch08-vmcore-layout.svg)

Figure 8.5 shows the input. In our 1 GiB guest, `readelf -l -n` on the copied vmcore showed one `PT_NOTE`
(two `NT_PRSTATUS` notes, one per CPU, and a 3,188-byte `VMCOREINFO` note) and three `PT_LOAD` segments: the
kernel text mapping and the RAM below and above the crash region. The first lines of VMCOREINFO are plain
text:

```text
OSRELEASE=7.3.7-kexec
BUILD-ID=68bc3a4489f27b3d5a41b9bec1d42cbb80f9f8e7
PAGESIZE=4096
NUMBER(phys_base)=16777216
KERNELOFFSET=27600000
CRASHTIME=1796481609
```

The full format is documented in `Documentation/admin-guide/kdump/vmcoreinfo.rst`, and a running kernel
exposes the physical address and size of its own note in `/sys/kernel/vmcoreinfo` (`0x00000000011ea000
1024` in our guest).

![Figure 8.6: The makedumpfile filtering pipeline](diagrams/ch08-makedumpfile-pipeline.svg)

### 8.5.1 Dump levels

`-d N` is a bit mask of page types to **exclude**:

| Bit | Value | Pages excluded | Typical use |
|---|---|---|---|
| 0 | 1 | Pages filled with zeros | Always safe |
| 1 | 2 | Page cache pages without private data (clean file pages) | Safe for kernel debugging |
| 2 | 4 | Page cache pages with private data (buffers, journaling metadata) | Safe for most kernel bugs |
| 3 | 8 | User process data pages (anonymous memory) | Exclude unless debugging a user-space interaction |
| 4 | 16 | Free pages | Always safe |

`-d 31` (all five) is the usual default for kernel debugging and produces dumps a few percent of RAM in
size. `-d 0` keeps everything. Fedora and RHEL default to `-d 31`; Debian's `kdump-tools` also uses `-d 31`
in its default `MAKEDUMP_ARGS`; SUSE's `KDUMP_DUMPLEVEL` defaults to 31. Some page types (hugetlb pages,
`PG_hwpoison` pages, device memory) are handled specially; see `makedumpfile(8)`.

### 8.5.2 Compression and formats

| Option | Effect |
|---|---|
| `-c` | zlib compression per page (slow, small) |
| `-l` | LZO compression (fast; the usual default) |
| `-p` | snappy compression |
| `-z` | zstd compression (newer releases; good ratio at LZO-like speed) |
| (none) | kdump-compressed format without compression |
| `-E` | write an ELF core instead of the kdump-compressed format (readable by gdb; no per-page compression) |
| `-F` | write the "flattened" format to standard output, for piping over SSH |
| `-R` | rebuild a dump from flattened data on standard input |
| `--split` | write several files in parallel, one process per file; reassemble with `--reassemble` |
| `--num-threads N` | compress with N threads into one file (needs `nr_cpus` greater than 1) |
| `--dump-dmesg` | extract only the kernel log from a vmcore |
| `-x vmlinux` / `-i vmcoreinfo` | use debuginfo or a saved VMCOREINFO when the note is missing or wrong |
| `--mem-usage` | report the page-type breakdown of `/proc/kcore` or a vmcore without dumping |
| `--message-level N` | verbosity; distributions use 7 (progress, common, error messages) |

Which compressors are available depends on build options; `makedumpfile -v` lists them.

Typical invocations:

```sh
# Local file, LZO, filter everything but kernel data
makedumpfile -l --message-level 7 -d 31 /proc/vmcore /var/crash/vmcore

# Over SSH: flattened stream, rebuilt on the server
makedumpfile -F -l -d 31 /proc/vmcore | ssh kdump@dumphost "cat > /var/crash/vmcore.flat"
makedumpfile -R /var/crash/vmcore < /var/crash/vmcore.flat

# Only the log
makedumpfile --dump-dmesg /proc/vmcore /var/crash/vmcore-dmesg.txt

# Large machine: split into 4 files written in parallel, then merge later
makedumpfile --split -l -d 31 /proc/vmcore dump1 dump2 dump3 dump4
makedumpfile --reassemble dump1 dump2 dump3 dump4 vmcore
```

### 8.5.3 The VMCOREINFO dependency

`makedumpfile` does not read `vmlinux` by default. Everything it needs (symbol addresses such as
`mem_section` and `vmemmap`, sizes and offsets of `struct page` fields, page flag bit numbers) comes from
VMCOREINFO, which the production kernel fills from `kernel/vmcore_info.c` and arch code. Two consequences:

- A new kernel that changes `struct page` or page flags needs a `makedumpfile` that understands it. Each
  release declares a supported kernel range; a too-old `makedumpfile` prints a warning about an
  unsupported kernel version and may then fail or produce a dump with wrong filtering. When you run a
  mainline kernel on an LTS distribution, build a current `makedumpfile` (the
  `scripts/kexec-tools-build.sh --makedumpfile` option builds one, Annex A).
- If VMCOREINFO is missing or wrong (for example with a vmcore from a hypervisor or an old kernel), use
  `-x vmlinux` with debuginfo, or `-g` to generate a VMCOREINFO file from `vmlinux` and `-i` to use it.

`vmcore-dmesg` from kexec-tools also uses VMCOREINFO to locate the printk ring buffer; it is the fastest way
to get the panic message out of a vmcore and needs nothing else.

## 8.6 Analyzing a dump

### 8.6.1 crash

The `crash` utility (`github.com/crash-utility/crash`) is the standard tool. It is gdb with kernel
awareness: it understands kernel virtual address translation (including vmalloc'ed stacks and KASLR,
using VMCOREINFO), the kdump-compressed format, the task list, per-CPU data, slab caches, and module
loading. It needs the **exact** `vmlinux` with debug information that matches the crashed kernel:

```sh
crash /usr/lib/debug/lib/modules/6.17.1-300.fc43.x86_64/vmlinux /var/crash/127.0.0.1-2026-12-05-14:39:00/vmcore
crash /usr/lib/debug/boot/vmlinux-6.17.0-8-generic /var/crash/202612051439/dump.202612051439
crash /path/to/build/vmlinux vmcore         # self-built kernel: the build tree's vmlinux
```

(The kernel release strings above are illustrative.) The commands used most:

| Command | Shows |
|---|---|
| `sys` | Kernel release, panic string, uptime, load, CPUs, memory |
| `log` | The kernel ring buffer (same as `vmcore-dmesg`); `log -T` with timestamps |
| `bt` | Backtrace of the panicking task; `bt -a` every CPU; `bt -f` with stack frames; `bt PID` a task |
| `ps` | Task list with state, CPU and memory; `ps -m` with last-run time |
| `kmem -i` | Memory usage summary; `kmem -s` slab caches; `kmem ADDR` what an address belongs to |
| `dis` | Disassembly; `dis -l func` with source lines; `dis -r ADDR` up to an address |
| `mod` | Loaded modules; `mod -S` loads all module debuginfo from the default directory, `mod -s NAME FILE` one module |
| `struct`, `p`, `rd` | Print structures, variables and raw memory, as in gdb |
| `foreach bt` | Backtraces of every task (look for hung `D` state tasks) |
| `files`, `vm`, `net`, `irq`, `timer`, `dev` | Per-task files and memory maps, network devices, interrupts, timers, devices |

A first session usually runs `sys`, `log | tail -60`, `bt`, then `dis -l` on the faulting function and
`struct` on its arguments.

**Matching the debuginfo.** The single most common failure is a `vmlinux` that does not match, which
`crash` reports as "vmlinux and vmcore do not match!" or as nonsense backtraces. Ways to get the right file:

- Fedora/RHEL: `dnf debuginfo-install kernel-$(uname -r)` puts it in
  `/usr/lib/debug/lib/modules/RELEASE/vmlinux`.
- Debian/Ubuntu: install `linux-image-RELEASE-dbgsym` (Ubuntu ddebs repository) or
  `linux-image-RELEASE-dbg` (Debian), which provide `/usr/lib/debug/boot/vmlinux-RELEASE`.
- openSUSE/SLES: `kernel-default-debuginfo` from the debug repositories.
- Self-built kernels: keep the build tree's `vmlinux` for every kernel you deploy, as described in the
  companion guide's Annex F ("The Kernel Symbol Table"), which also explains `System.map`, kallsyms and
  how a stack trace maps back to a source line.

**debuginfod.** VMCOREINFO contains the kernel's `BUILD-ID`, so you can fetch the exact debuginfo from a
debuginfod server without knowing the package name. Fedora, Ubuntu, Debian, Arch and openSUSE run public
servers; `DEBUGINFOD_URLS` is usually preset by the distribution:

```sh
strings -n 6 vmcore | grep -m1 '^BUILD-ID='       # or: readelf -n vmcore
debuginfod-find debuginfo 68bc3a4489f27b3d5a41b9bec1d42cbb80f9f8e7
```

Whether `crash` itself queries debuginfod depends on the version and how it was built; fetching the file
with `debuginfod-find` and passing it explicitly always works.

### 8.6.2 vmcore-dmesg

```sh
vmcore-dmesg /var/crash/vmcore > vmcore-dmesg.txt
```

Fedora and RHEL save this file automatically next to the vmcore; Debian/Ubuntu save `dmesg.TIMESTAMP`.
Read it first: in most cases the panic message and the backtrace answer the question without opening
`crash`.

### 8.6.3 gdb

gdb can open an ELF vmcore directly (not the kdump-compressed format; use `makedumpfile -E` or copy
`/proc/vmcore` raw). It knows nothing about kernel data structures, KASLR or page tables, so:

- load `vmlinux` at the KASLR offset found in VMCOREINFO (`KERNELOFFSET=`), with `symbol-file -o`;
- expect each CPU's registers as a "thread" from its `NT_PRSTATUS` note;
- expect backtraces to stop at vmalloc'ed stacks, because the ELF segments cover the direct map and kernel
  text but not the vmalloc area.

The kernel's `scripts/gdb` helpers (`lx-dmesg`, `lx-ps`, enabled by `CONFIG_GDB_SCRIPTS`) were designed for
live debugging with QEMU's gdbstub; `Documentation/admin-guide/kdump/gdbmacros.txt` has older macros for
vmcores. Section 8.7.5 shows a real gdb session; for anything beyond registers and globals, use `crash`.

## 8.7 Real end-to-end test in QEMU

This section is a real run, not a sketch. It uses the shared test kernel `7.3.7-kexec` (built with the
test fragment of Section 3.7: `KEXEC`, `KEXEC_FILE`, `CRASH_DUMP`, `PROC_VMCORE`, `MAGIC_SYSRQ`, DWARF
debug info), the static `kexec` and `vmcore-dmesg` from kexec-tools 2.0.32, BusyBox, and QEMU 6.2 with KVM
on an Ubuntu 22.04 host. Nothing runs on the host kernel. `scripts/kexec-qemu-test.sh --mode kdump` (Annex
A) automates the same steps: `-C SIZE` sets the `crashkernel=` reservation (default 128M on x86_64),
`--file` or `--classic` chooses the system call, and `-S FILE` copies `/proc/vmcore` out of the guest
through a raw virtio disk, as done by hand below.

### 8.7.1 Two initramfs images

The capture initramfs (1.4 MiB compressed) contains BusyBox, `vmcore-dmesg` and an `/init` script. The
production initramfs contains the same plus `kexec`, the kernel image to load as capture kernel, and the
capture initramfs. One `/init` serves both and decides by the presence of `/proc/vmcore`:

```sh
#!/bin/sh
mount -t proc proc /proc; mount -t sysfs sys /sys; mount -t devtmpfs dev /dev
dmesg -n 1
arg() { tr ' ' '\n' < /proc/cmdline | grep "^$1=" | cut -d= -f2-; }
if [ -e /proc/vmcore ]; then
  echo "KD: capture kernel up: $(uname -r)"
  echo "KD: cmdline: $(cat /proc/cmdline)"
  ls -l /proc/vmcore
  echo "KD: vmcore bytes: $(wc -c < /proc/vmcore)"
  free -k
  vmcore-dmesg /proc/vmcore > /dmesg.txt
  echo "KD: vmcore-dmesg rc=$? lines=$(wc -l < /dmesg.txt)"
  tail -n 25 /dmesg.txt
  if [ -b /dev/vda ]; then
    dd if=/proc/vmcore of=/dev/vda bs=1M 2>&1 | tail -n 1; sync
    echo "KD: copied vmcore to /dev/vda"
  fi
  echo "KD: DONE"
  poweroff -f
fi
echo "KD: production kernel up: $(uname -r)"
dmesg | grep -i crashkernel
grep -i 'crash kernel' /proc/iomem
echo "KD: kexec_crash_size=$(cat /sys/kernel/kexec_crash_size)"
echo "KD: kexec_crash_loaded(before)=$(cat /sys/kernel/kexec_crash_loaded)"
case "$(arg kdmode)" in s) F=-s;; c) F=-c;; *) F=;; esac
APP="console=ttyS0 irqpoll nr_cpus=1 reset_devices panic=-1"
kexec $F -p /bzImage --initrd=/cap.cpio.gz --append="$APP"; echo "KD: kexec $F -p rc=$?"
echo "KD: kexec_crash_loaded(after)=$(cat /sys/kernel/kexec_crash_loaded)"
echo "KD: triggering sysrq-c"
echo c > /proc/sysrq-trigger
```

The guest runs with a raw 1.2 GB virtio disk on which the capture kernel writes the vmcore:

```sh
truncate -s 1200M disk.img
qemu-system-x86_64 -enable-kvm -cpu host -smp 2 -m 1024 -nographic -no-reboot \
  -kernel kbuild/arch/x86/boot/bzImage -initrd prod.cpio.gz \
  -drive file=disk.img,format=raw,if=virtio \
  -append "console=ttyS0 crashkernel=256M kdmode=s"
```

> **Note:** `kexec -p` without `-c` or `-s` uses kexec-tools' default "auto" mode, which tries
> `kexec_file_load()` first and falls back to `kexec_load()` only for errors meaning "not supported" or
> "image not understood". To test a specific system call, always pass `-c` or `-s`.

### 8.7.2 Loading the panic kernel and crashing

With `kexec -s -p` (`kdmode=s`), the production side printed (kernel console noise trimmed):

```text
KD: production kernel up: 7.3.7-kexec
[    0.006987] crashkernel reserved: 0x0000000020000000 - 0x0000000030000000 (256 MB)
  20000000-2fffffff : Crash kernel
KD: kexec_crash_size=268435456
KD: kexec_crash_loaded(before)=0
KD: kexec -s -p rc=0
KD: kexec_crash_loaded(after)=1
KD: triggering sysrq-c
[    0.947269] sysrq: Trigger a crash
[    0.947273] Kernel panic - not syncing: sysrq triggered crash
...
[    0.951956]  sysrq_handle_crash+0x15/0x20
[    0.952423]  __handle_sysrq+0x92/0x180
[    0.952873]  write_sysrq_trigger+0x54/0x70
```

and less than a second later the capture kernel booted:

```text
[    0.000000] Linux version 7.3.7-kexec (user@host) (gcc (Ubuntu 11.4.0-1ubuntu1~22.04.3) 11.4.0, ...
[    0.000000] Command line: elfcorehdr=0x20000000 console=ttyS0 irqpoll nr_cpus=1 reset_devices panic=-1
[    0.004472] CPU topo: Crash kernel detected. Disabling real BSP to prevent machine INIT
...
KD: capture kernel up: 7.3.7-kexec
KD: cmdline: elfcorehdr=0x20000000 console=ttyS0 irqpoll nr_cpus=1 reset_devices panic=-1
-r--------    1 0        0        846815232 Dec  5 14:40 /proc/vmcore
KD: vmcore bytes: 846815232
              total        used        free      shared  buff/cache   available
Mem:         217924       17920      196868        3136        3136      194484
Swap:             0           0           0
KD: vmcore-dmesg rc=0 lines=421
[    0.948523] CPU: 1 UID: 0 PID: 1 Comm: sh Kdump: loaded Not tainted 7.3.7-kexec #1 PREEMPT(lazy)
[    0.949592] Hardware name: QEMU Standard PC (i440FX + PIIX, 1996), BIOS 1.15.0-1 04/01/2014
[    0.950606] Call Trace:
[    0.950924]  <TASK>
[    0.951201]  vpanic+0x391/0x3b0
[    0.951610]  panic+0x56/0x60
[    0.951956]  sysrq_handle_crash+0x15/0x20
...
KD: copied vmcore to /dev/vda
KD: DONE
```

Note the `Kdump: loaded` flag in the oops header: every oops tells you whether a capture kernel was
ready. `/proc/vmcore` is 846,815,232 bytes, which is the 1 GiB of guest RAM minus the 256 MiB reservation,
plus the duplicate kernel text mapping and headers. The capture kernel has 213 MiB of RAM (`MemTotal`
217,924 KiB), all inside the reservation.

The classic system call (`kdmode=c`, `kexec -c -p`) gave the same result. The visible differences are on
the capture command line, where kexec-tools appended the parameters it computed itself:

```text
KD: kexec -c -p rc=0
KD: cmdline: console=ttyS0 irqpoll nr_cpus=1 reset_devices panic=-1  acpi_rsdp=0xf59d0 elfcorehdr=1015156K
```

### 8.7.3 The smallest working reservation

Repeating the run with smaller reservations gave the table in Section 8.2.2: 64 MiB was the smallest size
that completed (on both 1 GiB and 4 GiB guests), 60 and 56 MiB ended with `Kernel panic - not syncing:
System is deadlocked on memory` (the OOM killer found nothing to kill), and at 48 MiB the capture kernel
crashed during early boot. For this 15 MB kernel and this trivial user space, the **minimum is 64 MiB**
with either system call. With the slightly larger initramfs of `scripts/kexec-qemu-test.sh`, `kexec_load`
needed 72 MiB (Section 8.2.2 explains the difference). Production capture environments need several times
that.

### 8.7.4 The vmcore on the host

After the run, the virtio disk holds the raw vmcore. Truncated to the size printed by the guest, it is a
regular ELF core file:

```text
$ truncate -s 846815232 vmcore
$ file vmcore
vmcore: ELF 64-bit LSB core file, x86-64, version 1 (SYSV), SVR4-style
$ readelf -l vmcore
Elf file type is CORE (Core file)
Entry point 0x0
There are 4 program headers, starting at offset 64

Program Headers:
  Type           Offset             VirtAddr           PhysAddr
                 FileSiz            MemSiz              Flags  Align
  NOTE           0x0000000000001000 0x0000000000000000 0x0000000000000000
                 0x0000000000000f54 0x0000000000000f54         0x4
  LOAD           0x0000000000002000 0xffffffffa8600000 0x0000000029600000
                 0x00000000028b7000 0x00000000028b7000  RWE    0x0
  LOAD           0x00000000028b9000 0xffffa1d580100000 0x0000000000100000
                 0x000000002df00000 0x000000002df00000  RWE    0x0
  LOAD           0x00000000307b9000 0xffffa1d5be000000 0x000000003e000000
                 0x0000000001fdd000 0x0000000001fdd000  RWE    0x0
$ readelf -n vmcore | grep -E 'Owner|CORE|VMCOREINFO'
  Owner                Data size 	Description
  CORE                 0x00000150	NT_PRSTATUS (prstatus structure)
  CORE                 0x00000150	NT_PRSTATUS (prstatus structure)
  VMCOREINFO           0x00000c74	Unknown note type: (0x00000000)
```

The `BUILD-ID` in VMCOREINFO matches the build ID of the `vmlinux` in the build tree
(`readelf -n kbuild/vmlinux` prints `Build ID: 68bc3a4489f27b3d5a41b9bec1d42cbb80f9f8e7`), which proves we
have the right debuginfo.

### 8.7.5 Analysis with gdb

The host has neither `crash` nor a package for it, so we used gdb 12.1 on the ELF vmcore, with the KASLR
offset from VMCOREINFO:

```text
$ gdb -batch -nx -ex 'symbol-file -o 0x27600000 vmlinux' -ex 'core-file vmcore' \
      -ex 'info threads' -ex 'info registers rip rsp rbp' -ex 'bt' \
      -ex 'p init_uts_ns.name.release' -ex 'thread 2' -ex 'bt'
[New process 1]
[New LWP 1]
#0  0xffffffffa8f6726f in __uart_port_nbcon_acquire (up=<optimized out>) at .../include/linux/serial_core.h:683
683		while (!nbcon_device_try_acquire(up->cons))
  Id   Target Id         Frame
* 1    process 1         0xffffffffa8f6726f in __uart_port_nbcon_acquire (up=<optimized out>) at .../include/linux/serial_core.h:683
  2    LWP 1             crash_setup_regs (oldregs=0x0, newregs=0xffffb56b80013ca0) at .../arch/x86/include/asm/kexec.h:117
rip            0xffffffffa8f6726f  0xffffffffa8f6726f <serial8250_handle_irq+239>
rsp            0xffffb56b80003ed8  0xffffb56b80003ed8
rbp            0xffffffffaae6d280  0xffffffffaae6d280 <serial8250_ports>
#0  0xffffffffa8f6726f in __uart_port_nbcon_acquire (up=<optimized out>) at .../include/linux/serial_core.h:683
#1  __uart_port_nbcon_acquire (up=0xffffffffaae6d280 <serial8250_ports>) at .../include/linux/serial_core.h:678
#2  uart_port_lock_irqsave (flags=<synthetic pointer>, up=0xffffffffaae6d280 <serial8250_ports>) at .../include/linux/serial_core.h:724
#3  class_uart_port_lock_check_sysrq_irqsave_constructor (l=0xffffffffaae6d280 <serial8250_ports>) at .../include/linux/serial_core.h:1308
#4  serial8250_handle_irq (port=0xffffffffaae6d280 <serial8250_ports>, iir=194) at .../drivers/tty/serial/8250/8250_port.c:1874
Backtrace stopped: Cannot access memory at address 0xffffb56b80003ef0
$1 = "7.3.7-kexec", '\000' <repeats 53 times>
[Switching to thread 2 (LWP 1)]
#0  crash_setup_regs (oldregs=0x0, newregs=0xffffb56b80013ca0) at .../arch/x86/include/asm/kexec.h:117
117			newregs->ip = _THIS_IP_;
#1  __crash_kexec (regs=0x0) at .../kernel/crash_core.c:141
Backtrace stopped: Cannot access memory at address 0xffffb56b80013d60
```

This is real and instructive:

- The two "threads" are the two `NT_PRSTATUS` notes. CPU 0 was interrupted by the crash NMI while in the
  8250 serial driver's interrupt handler (it was printing the panic message to the serial console). CPU 1,
  the one that ran `echo c`, is stopped in `crash_setup_regs()` called from `__crash_kexec()`, exactly the
  code quoted in Section 8.1.
- Global variables work (`init_uts_ns.name.release`), because the kernel image and direct map are in the
  `PT_LOAD` segments.
- Both backtraces stop at addresses like `0xffffb56b80013d60`: those are vmalloc'ed kernel stacks
  (`CONFIG_VMAP_STACK`), which the ELF headers do not map. gdb has no page-table walker for vmcores;
  `crash` does, and would print the full `sysrq_handle_crash` -> `write_sysrq_trigger` -> `ksys_write` chain
  that `vmcore-dmesg` showed.

With `crash` installed, the same analysis would be:

```sh
crash kbuild/vmlinux vmcore
# then, at the crash> prompt:
#   sys
#   log | tail -40
#   bt
#   bt -a
#   ps | grep -v IN
#   kmem -i
#   dis -l sysrq_handle_crash
```

We do not show its output because we did not run it.

## 8.8 kdump on other architectures and platforms

**arm64.** kdump works as on x86-64 with `kexec -p` or `kexec -s -p`. `crashkernel=` without an offset tries
low memory (below the DMA zone limit) first and falls back to high memory; `crashkernel=X,high` plus an
automatic 128 MiB `,low` region is common on servers with large RAM and devices that need low DMA. The
capture kernel receives the memory map through the device tree (`linux,elfcorehdr` and
`linux,usable-memory-range` properties) or through UEFI on ACPI systems. Systems with 64 KiB pages need
larger reservations. `KEXEC_IMAGE_VERIFY_SIG` provides signature checks for the arm64 `Image` format, and
recent kexec-tools load the `zboot` EFI-compressed images that some distributions ship.

**POWER (ppc64le): fadump.** Firmware-assisted dump (`Documentation/arch/powerpc/firmware-assisted-dump.rst`)
replaces the kexec jump with a firmware reboot that preserves memory: on a crash, the platform firmware
(PowerVM via RTAS, or OPAL on bare metal) copies the first part of RAM to a reserved area, resets the
machine, and boots the normal production kernel, which then exports the old memory as `/proc/vmcore`. It
is enabled with `fadump=on` (`fadump=nocma` to keep the reserved memory out of CMA) and sized with
`crashkernel=`; RHEL and SLES support it with their usual tools. Because the hardware is reset, fadump is
more robust against devices in a bad state than kdump, at the cost of a full firmware boot.

**s390x.** Besides kdump (with the crash region swapped to address zero, Section 8.2.1), IBM Z has
**stand-alone dump** tools: `zfcpdump` (a minimal Linux kernel and tool booted from a SCSI disk, see
`Documentation/arch/s390/zfcpdump.rst`, built with `make zfcpdump_defconfig`) and the DASD and tape
stand-alone dumpers installed with `zipl` from s390-tools. The operator starts them from the HMC or z/VM;
they work even when the Linux kernel is too broken to kexec. Many installations configure kdump with a
stand-alone dump as the fallback.

**Xen.** In a Xen dom0, the hypervisor, not Linux, owns the crash path. The `crashkernel=` option goes on
the **Xen** command line, kexec-tools talks to the hypervisor's kexec interface (it detects Xen with
`xen_present()` and calls `xen_kexec_load()`; `kexec -s` is ignored on Xen), and the capture kernel dumps both
the hypervisor and dom0. PV guests (domU) do not use kdump themselves; their memory can be dumped from the
host with `xl dump-core`. HVM and PVH guests can run kdump like any VM.

**Virtual machines in general.** Besides in-guest kdump, the host can dump a guest without its
cooperation: `virsh dump --memory-only --format kdump-lzo` (libvirt), QEMU's `dump-guest-memory` monitor
command, or a pvpanic device that tells the host about a guest panic. These dumps are readable by `crash`.

**Cloud providers.** Public clouds generally support kdump in their Linux images but leave the
reservation and the dump target to you, and they add a way to trigger a crash from outside: AWS's
`aws ec2 send-diagnostic-interrupt` sends an NMI to an instance, Azure and Google Cloud offer a serial
console and NMI through their consoles or APIs. Some Azure and Google images enable kdump by default and
others do not. Instance sizes with little RAM may not leave room for a useful reservation. Check your
provider's current documentation; details change often.

## 8.9 Troubleshooting kdump

Figure 8.7 gives a triage order: check the reservation, then the load, then the capture boot, then the
dump target.

![Figure 8.7: Triage flowchart for a kdump setup that does not produce a dump](diagrams/ch08-troubleshoot.svg)

| Symptom | Likely cause | What to check or do |
|---|---|---|
| `kexec_crash_size` is 0, no `crashkernel reserved` line | Parameter missing or misspelled; `crashkernel=auto` on a non-RHEL kernel (`crashkernel: memory value expected`) | `cat /proc/cmdline`; regenerate GRUB or BLS entries; `kdumpctl reset-crashkernel` |
| dmesg shows `cannot allocate crashkernel (size:0x...)` or `crashkernel reservation failed - memory is in use.` | Not enough contiguous memory at the requested place, offset collides, size larger than RAM | Drop `@offset`; use `,high`; reduce size; check the range syntax |
| `kexec -p` says "Memory for crashkernel is not reserved" | Same as above | As above; this exact message is printed by kexec-tools |
| `kexec_file_load failed: Operation not permitted` when loading the capture kernel | Lockdown (Secure Boot) refuses `kexec_load()` or an unsigned image | Use `kexec -s -p` with a signed kernel (Chapter 9) |
| `kexec_crash_loaded` stays 0 after boot | kdump service failed: initramfs build error, missing target, wrong path | `journalctl -b -u kdump-tools` (Debian/Ubuntu) or `-u kdump` (Fedora/SUSE); `kdump-config show`; `kdumpctl status` |
| Capture kernel prints nothing after the panic | Hang in purgatory or early boot; console not set; firmware interrupt state | Add `earlyprintk=serial` or `earlycon` to the capture cmdline; check `irqpoll`; try `crash_kexec_post_notifiers` off/on; compare `kexec -s` and `-c` |
| Capture kernel hangs or crashes probing a device | DMA still active from the old kernel, IOMMU tables in use | `reset_devices`; blacklist the driver; on Intel/AMD IOMMU systems check that the driver supports kdump (it copies the old translation tables); try `iommu=off` only as a test |
| `System is deadlocked on memory` or OOM in the capture kernel | Reservation too small for kernel, initramfs and makedumpfile | Increase `crashkernel=`; `nr_cpus=1`; fewer drivers; check `kdumpctl estimate` |
| Dump target unreachable | NFS/SSH needs network in the initramfs; DNS; keys not propagated; LUKS volume locked | `kdumpctl propagate` for SSH keys (Fedora/RHEL); test the target from the production system; `CRASH_DM_CRYPT` or an unencrypted dump partition |
| Empty or truncated vmcore | Disk full; makedumpfile killed; watchdog reset during the copy | Check free space; disable hardware watchdogs or raise their timeout; use `-d 31` and compression |
| makedumpfile reports an unsupported kernel version | makedumpfile older than the kernel | Update makedumpfile or build it from source |
| `crash` says vmlinux and vmcore do not match | Wrong debuginfo (rebuilt kernel, different package release) | Compare `BUILD-ID` in VMCOREINFO with `readelf -n vmlinux`; use debuginfod |
| Dump too large or too slow | `-d 0` or no compression; huge RAM | `-d 31`, `-l` or `-z`, `--num-threads` with `nr_cpus=N`, `--split` |
| Nothing happens on a hang (no panic) | No panic means no kdump | Enable `softlockup_panic`, `hung_task_panic`, `panic_on_oops`, NMI watchdog `kernel.panic_on_unrecovered_nmi`, or send an NMI from the BMC or hypervisor |
| Machine reboots instead of dumping | `panic=` timeout with no capture kernel loaded, or a hardware watchdog | Check `Kdump: loaded` in the oops header; verify `kexec_crash_loaded` before testing |

Always test with a deliberate crash (`echo c > /proc/sysrq-trigger`, or `kdumpctl test` / `kdump-config test`
where your version has them) in a maintenance window, and test again after kernel, firmware or storage
changes. `scripts/kdump-check.sh` (Annex A) automates the read-only checks of this table and only crashes the
machine with `--test --yes`. Chapter 13 covers general kexec troubleshooting.

> **Kernel documentation:** [kdump](https://docs.kernel.org/admin-guide/kdump/kdump.html), [VMCOREINFO](https://docs.kernel.org/admin-guide/kdump/vmcoreinfo.html), [kernel parameters](https://docs.kernel.org/admin-guide/kernel-parameters.html) (`crashkernel=`), [arm64 crashkernel](https://docs.kernel.org/arch/arm64/kdump.html), [POWER fadump](https://docs.kernel.org/arch/powerpc/firmware-assisted-dump.html), [s390 zfcpdump](https://docs.kernel.org/arch/s390/zfcpdump.html), [SysRq](https://docs.kernel.org/admin-guide/sysrq.html), [gdb kernel debugging](https://docs.kernel.org/process/debugging/gdb-kernel-debugging.html). See Annex E.


# 9. Security: Signatures, Lockdown and Secure Boot

The original article ended its security section with a warning that is still the heart of the matter:
even if the kernel only accepts signed modules, root can load arbitrary code with kexec and run it. In 2013
that was simply true. In 2026 it is true only on kernels and configurations that allow it. This chapter
explains the threat, the defenses that Linux 7.3.7 offers, how they interact, and how to sign a kernel so
that kexec keeps working on a locked-down system. Every behavior shown in Section 9.4 was observed in
QEMU guests running 7.3.7.

## 9.1 Threat model

`kexec_load()` lets a process with `CAP_SYS_BOOT` place arbitrary bytes in physical memory and jump to them
in ring 0 with interrupts and the MMU in a state of its choosing. That is the purpose of the system call,
and it has consequences:

- **It is a root-to-kernel escalation.** On a system where root is not supposed to be able to change the
  running kernel (signed modules enforced, `/dev/mem` restricted, lockdown), an unrestricted kexec undoes
  all of it: load a patched copy of the same kernel and boot it.
- **It breaks the UEFI Secure Boot chain.** Firmware verifies shim, shim verifies the boot loader and
  kernel, and the chain promises that only signed code runs in ring 0. A signed kernel that will kexec
  anything turns that promise into "signed code, and then whatever root wants". Because no firmware runs
  during kexec, the TPM PCRs are not reset either, so measured-boot state still describes the first
  kernel.
- **It can be used against other operating systems.** The concern that made Secure Boot vendors care was
  not Linux itself: a Microsoft-signed shim plus a Linux kernel that kexecs anything is a generic loader
  that can start a tampered Windows kernel which believes it was securely booted. If such a loader were
  abused, the signing authority could revoke the shim or the distribution's key, harming every user of
  that distribution.
- **It is a persistence and stealth tool.** A rootkit can replace the running kernel without a visible
  reboot (uptime resets, but the firmware log, POST and boot loader screens never appear), or use kexec
  to start a kernel with hooks already in place.

**History.** These concerns are not theoretical, and they shaped today's defenses:

- **Matthew Garrett, "Subverting security with kexec" (December 2013).** The post (linked from the original
  article) and its companion branch `mjg_dummy` of kexec-tools showed a proof of concept that used no
  kernel bug. A new "dummy" kexec file type loaded a tiny purgatory that wrote a chosen value at a chosen
  physical address and returned, so root could, for example, clear the kernel's `sig_enforce` flag and then
  load unsigned modules. LWN summarized it on December 4, 2013, and quoted his point that signed modules
  add no security while kexec is unrestricted. The proposed fix was a new system call that loads only
  verified images; that became `kexec_file_load()` in Linux 3.17 (2014). (The blog itself refused automated
  access when we checked; the summary is based on LWN's coverage, other contemporary reports and the
  `mjg_dummy` branch, which still exists on GitHub.)
- **Kees Cook, "live patching the kernel" (December 10, 2013).** Discussing how root can still change
  kernel memory after `modules_disabled`, Cook called kexec "the other general-purpose vector", noted that
  Chrome OS already disabled kexec, hibernation and MSR writes, and proposed a one-way
  `kexec_disabled` sysctl. It was merged as `kernel.kexec_load_disabled` in Linux 3.14.
- **Secure Boot bypasses.** The same technique was the reason that kernels signed for shim must not kexec
  unsigned code; distributions carried "lockdown" patches from 2013 on, and the lockdown LSM was merged
  upstream in Linux 5.4 (2019) together with `KEXEC_SIG` and `KEXEC_SIG_FORCE`. Later bugs showed how
  fragile the combination is: CVE-2022-21505 (Section 9.7) let kexec defeat lockdown when IMA appraisal was
  in log mode.
- **Rootkits.** The original article also linked a 2013 "Writing Linux Rootkits 301" post that, as far as
  we can tell from contemporary references, focused on writing kernel memory through MSRs after module
  loading is disabled; kexec is the other obvious vector, either to boot a patched kernel or to keep an
  image loaded and waiting for the next `reboot` (on systems where `systemctl kexec` or kexec-based reboot
  is configured, Chapter 6). We could not retrieve that post's full text, so treat it as background.

![Figure 9.1: Why unrestricted kexec defeats Secure Boot and module signing](diagrams/ch09-threat-model.svg)

Figure 9.1 summarizes the attack path and where the defenses of Section 9.2 cut it.

## 9.2 The defenses in Linux 7.3.7

Several independent mechanisms restrict kexec. They are checked in a fixed order, and they differ between
the two system calls (`kexec_load()` in `kernel/kexec.c`, `kexec_file_load()` in `kernel/kexec_file.c`).

### 9.2.1 CAP_SYS_BOOT, `kexec_load_disabled` and the load limits

Both system calls start with `kexec_load_permitted()` in `kernel/kexec_core.c`:

```c
bool kexec_load_permitted(int kexec_image_type)
{
        struct kexec_load_limit *limit;

        /*
         * Only the superuser can use the kexec syscall and if it has not
         * been disabled.
         */
        if (!capable(CAP_SYS_BOOT) || kexec_load_disabled)
                return false;

        /* Check limit counter and decrease it.*/
        limit = (kexec_image_type == KEXEC_TYPE_CRASH) ?
                &load_limit_panic : &load_limit_reboot;
        ...
```

If it returns false, the system call fails with `EPERM`. Three sysctls under `/proc/sys/kernel/` control it (`kexec_load_disabled` since Linux 3.14, the two limits
since Linux 6.3),
documented in `Documentation/admin-guide/sysctl/kernel.rst`:

| Sysctl | Values | Semantics (7.3.7) |
|---|---|---|
| `kexec_load_disabled` | 0 (default), 1 | Disables both `kexec_load()` and `kexec_file_load()`. One-way: the handler accepts only the value 1 (`extra1 = extra2 = SYSCTL_ONE`), so once set it stays set until reboot. An image loaded before setting it can still be executed |
| `kexec_load_limit_reboot` | -1 (default, unlimited) or N | Number of remaining load calls for normal images. Can only be lowered; writing a value greater than or equal to the current limit fails with `EINVAL` |
| `kexec_load_limit_panic` | -1 (default) or N | Same, for crash images (`kexec -p`) |

Two details matter in practice, and both were visible in our test (Section 9.4.4):

- The counter is decremented **before** the load is attempted, so failed loads and **unloads** (`kexec -u`
  is also a call to the same system calls) consume it.
- A typical hardening sequence is: load the kdump kernel at boot, then set `kexec_load_limit_panic=0` (or
  `kexec_load_disabled=1` if no other kexec is ever needed). An attacker with root can then no longer
  replace the capture kernel with a malicious one, while kdump still works. On systems with memory or CPU
  hotplug, prefer kernel-side hotplug updates (Section 8.3.4), because a user-space reload would be refused.

`CAP_SYS_BOOT` is also needed for `reboot(2)`. Containers normally drop it; never grant it to a container
that does not need to reboot the host.

### 9.2.2 Lockdown

The lockdown LSM (`CONFIG_SECURITY_LOCKDOWN_LSM`, merged in Linux 5.4) restricts features that let root
modify (integrity mode) or read (confidentiality mode) the running kernel. It is enabled with
`lockdown=integrity` or `lockdown=confidentiality` on the command line, by
`echo integrity > /sys/kernel/security/lockdown` at run time (one way), or by
`CONFIG_LOCK_DOWN_KERNEL_FORCE_INTEGRITY` or `_CONFIDENTIALITY`. The reasons are listed in
`include/linux/security.h`, ordered so that everything before `LOCKDOWN_INTEGRITY_MAX` is blocked in
integrity mode. `LOCKDOWN_KEXEC` is one of them, so **both lockdown modes restrict kexec**. Its
description in `security/security.c` is `"kexec of unsigned images"`, which produces this log line:

```text
Lockdown: kexec: kexec of unsigned images is restricted; see man kernel_lockdown.7
```

What lockdown does to each system call:

- `kexec_load()` calls `security_locked_down(LOCKDOWN_KEXEC)` unconditionally in `kexec_load_check()`. Under
  lockdown, the classic system call is **always refused with `EPERM`**, whatever the image, because the
  kernel cannot verify a set of segments prepared by user space.
- `kexec_file_load()` checks lockdown **only if signature verification of the image failed**, inside
  `kimage_validate_signature()`:

```c
ret = kexec_image_verify_sig(image, image->kernel_buf,
                             image->kernel_buf_len);
if (ret) {
        if (sig_enforce) {
                pr_notice("Enforced kernel signature verification failed (%d).\n", ret);
                return ret;
        }
        /*
         * If IMA is guaranteed to appraise a signature on the kexec
         * image, permit it even if the kernel is otherwise locked
         * down.
         */
        if (!ima_appraise_signature(READING_KEXEC_IMAGE) &&
            security_locked_down(LOCKDOWN_KEXEC))
                return -EPERM;
        ...
```

So under lockdown, `kexec_file_load()` accepts an image with a valid signature, or an image that IMA is
guaranteed to appraise, and refuses everything else with `EPERM`.

> **Warning:** This function is compiled only with `CONFIG_KEXEC_SIG`. In 7.3.7 nothing else in
> `kexec_file_load()` consults lockdown, and no Kconfig dependency forces `KEXEC_SIG` on when lockdown is
> built. We confirmed in QEMU that a kernel built with `KEXEC_FILE=y`, `KEXEC_SIG=n` and booted with
> `lockdown=integrity` refuses `kexec -c` but **accepts an unsigned image with `kexec -s`** (Section
> 9.4.5). If you rely on lockdown, build with `KEXEC_SIG=y` (and the per-format verifier), or disable
> `KEXEC_FILE`.

**Lockdown and Secure Boot.** Mainline does not lock the kernel down automatically when booted with Secure
Boot; there is no such option in 7.3.7's `security/lockdown/Kconfig`. Fedora, RHEL, Debian, Ubuntu, SUSE and
others carry a patch (traditionally `CONFIG_LOCK_DOWN_IN_EFI_SECURE_BOOT`) that enables integrity lockdown
when the firmware reports Secure Boot. That is why, on a Secure Boot machine running a distribution kernel,
`kexec -c` fails and `kexec -s` works only with a signed image. Check with
`cat /sys/kernel/security/lockdown` and `mokutil --sb-state`. The companion guide's Section 15.4 covers
lockdown in general.

### 9.2.3 Signature verification: `KEXEC_SIG` and friends

The Kconfig symbols in `kernel/Kconfig.kexec`:

| Symbol | Effect |
|---|---|
| `KEXEC_SIG` | `kexec_file_load()` verifies the image signature. Without `KEXEC_SIG_FORCE`, a failure is tolerated unless lockdown or IMA requires it |
| `KEXEC_SIG_FORCE` | A valid signature is mandatory for `kexec_file_load()` (sets `sig_enforce`) |
| `KEXEC_BZIMAGE_VERIFY_SIG` | x86: the bzImage loader provides `verify_sig` (PE/Authenticode); selects `SYSTEM_TRUSTED_KEYRING`, needs `SIGNED_PE_FILE_VERIFICATION` |
| `KEXEC_IMAGE_VERIFY_SIG` | arm64: the same for the `Image` format; needs `EFI` and `SIGNED_PE_FILE_VERIFICATION` |
| s390 | `s390_verify_sig()` checks an appended module-style signature instead of PE |

Without the per-format symbol, the loader has no `verify_sig` callback and `kexec_image_verify_sig()`
returns `-EKEYREJECTED` for every image, which means "unsigned" for the logic above.

`sig_enforce` can also be switched on at boot without `KEXEC_SIG_FORCE`: when IMA's architecture policy
(`CONFIG_IMA_ARCH_POLICY`) detects Secure Boot, `arch_get_ima_policy()` in
`security/integrity/ima/ima_efi.c` calls `set_kexec_sig_enforced()` and `set_module_sig_enforced()`.

> **Note:** The `KEXEC_SIG` help text says that "if there's a signature that we can check, then it must be
> valid". The 7.3.7 code does not do that. Without `sig_enforce` and without lockdown,
> `kimage_validate_signature()` only logs the failure at debug level and continues, so an image signed with
> an untrusted key loads exactly like an unsigned one (Section 9.4.6, first row). Only `KEXEC_SIG_FORCE`,
> the IMA architecture policy or lockdown turn a failed check into a refused load.

**The verifier.** In 7.3.7 both x86 and arm64 use `kexec_kernel_verify_pe_sig()` in `kernel/kexec_file.c`.
(Older kernels had an x86-only `kexec_bzImage64_verify_sig()` in `arch/x86/kernel/kexec-bzimage64.c`; the
logic moved to common code.) The bzImage loader simply points to it:

```c
const struct kexec_file_ops kexec_bzImage64_ops = {
        .probe = bzImage64_probe,
        .load = bzImage64_load,
        .cleanup = bzImage64_cleanup,
#ifdef CONFIG_KEXEC_BZIMAGE_VERIFY_SIG
        .verify_sig = kexec_kernel_verify_pe_sig,
#endif
};
```

and the verifier tries two keyrings:

```c
ret = verify_pefile_signature(kernel, kernel_len,
                              VERIFY_USE_SECONDARY_KEYRING,
                              VERIFYING_KEXEC_PE_SIGNATURE);
if (ret == -ENOKEY && IS_ENABLED(CONFIG_INTEGRITY_PLATFORM_KEYRING)) {
        ret = verify_pefile_signature(kernel, kernel_len,
                                      VERIFY_USE_PLATFORM_KEYRING,
                                      VERIFYING_KEXEC_PE_SIGNATURE);
}
```

Only `-ENOKEY` (no key in the first keyring matches the signer) triggers the fallback; a bad signature from
a known key fails immediately. Figure 9.2 shows the complete path of a `kexec -s` load.

![Figure 9.2: Signature checks performed by kexec_file_load() in 7.3.7](diagrams/ch09-file-load-verify-seq.svg)

### 9.2.4 Which keys are trusted

Four keyrings are involved (Figure 9.3), from `certs/system_keyring.c` and
`security/integrity/platform_certs/`:

| Keyring | Contents | Source | Used for kexec |
|---|---|---|---|
| `.builtin_trusted_keys` | Certificates compiled into the kernel: `CONFIG_SYSTEM_TRUSTED_KEYS` and the module signing key | Kernel build | Yes (via secondary, or directly if there is no secondary keyring) |
| `.secondary_trusted_keys` | Keys added at run time, if signed by a key already trusted; links `.builtin` and `.machine` | `keyctl padd ... %:.secondary_trusted_keys`, `CONFIG_SECONDARY_TRUSTED_KEYRING` | Yes, first |
| `.machine` | Machine Owner Keys (MOK) enrolled through shim, when the kernel trusts them | `mokutil --import`; `CONFIG_INTEGRITY_MACHINE_KEYRING` and shim's `MokListTrustedRT` variable | Yes, through `.secondary` |
| `.platform` | UEFI `db` keys, and MOK keys when they do not go to `.machine` | Firmware, shim (`CONFIG_INTEGRITY_PLATFORM_KEYRING`, `CONFIG_LOAD_UEFI_KEYS`) | Yes, as the fallback |

`VERIFY_USE_SECONDARY_KEYRING` resolves to `.builtin_trusted_keys` when the kernel has no secondary
keyring, which is the case for our test kernel. MOK certificates go to `.machine` only when the kernel is
built with `INTEGRITY_MACHINE_KEYRING` and shim exports `MokListTrustedRT`; otherwise (and for EFI CA
restrictions with `INTEGRITY_CA_MACHINE_KEYRING`) they land in `.platform`. Either way, **a kernel image
signed with your enrolled MOK key is accepted by `kexec -s`**, which is the practical answer for
self-built kernels on Secure Boot machines. List the keyrings with:

```sh
sudo keyctl show %:.builtin_trusted_keys
sudo keyctl show %:.secondary_trusted_keys
sudo keyctl show %:.platform
sudo keyctl show %:.machine
```

![Figure 9.3: Kernel keyrings consulted for kexec image signatures and where their keys come from](diagrams/ch09-keyrings.svg)

### 9.2.5 IMA

The Integrity Measurement Architecture adds measurement and appraisal on top of the signature checks
(`security/integrity/ima/`):

- **Policy hooks.** `func=KEXEC_KERNEL_CHECK` and `func=KEXEC_INITRAMFS_CHECK` match the kernel and initramfs
  read by `kexec_file_load()`, and `func=KEXEC_CMDLINE` measures its command line. Example rules:

```text
measure func=KEXEC_KERNEL_CHECK
measure func=KEXEC_INITRAMFS_CHECK
measure func=KEXEC_CMDLINE
appraise func=KEXEC_KERNEL_CHECK appraise_type=imasig
appraise func=KEXEC_KERNEL_CHECK appraise_type=imasig|modsig
```

  `appraise_type=imasig` requires an IMA signature in the file's `security.ima` extended attribute;
  `modsig` also accepts an appended signature. Built-in policies exist too:
  `CONFIG_IMA_APPRAISE_REQUIRE_KEXEC_SIGS` and the `secure_boot` policy (`ima_policy=secure_boot`) both add
  an appraise rule for `KEXEC_KERNEL_CHECK` with a signature required.
- **The Secure Boot architecture policy.** On EFI systems with Secure Boot, `CONFIG_IMA_ARCH_POLICY` loads
  these rules from `ima_efi.c`: it always measures `KEXEC_KERNEL_CHECK`, adds `appraise func=KEXEC_KERNEL_CHECK
  appraise_type=imasig` when `KEXEC_SIG` is **not** built, and (as said above) enforces kexec and module
  signatures when it is.
- **The classic system call.** `kexec_load()` gives IMA no file to appraise. `ima_load_data()` therefore
  refuses it with `EACCES` and logs `impossible to appraise a kernel image without a file descriptor; try
  using kexec_file_load syscall.` when `KEXEC_SIG` is built and Secure Boot is on, or when IMA appraisal of
  kexec images is enforced.
- **Lockdown interplay.** If the IMA policy guarantees that the kexec image will be appraised with a
  signature (`ima_appraise_signature()`), `kimage_validate_signature()` lets an image with no valid PE
  signature through even under lockdown, because IMA has already checked it.
- **Measurement carry-over.** `CONFIG_IMA_KEXEC` (needs a TPM) copies the IMA measurement list into a
  segment of the new kernel, which restores it at boot. Without it, the new kernel's measurement list
  starts empty while the TPM PCRs still contain the old kernel's extends, and remote attestation fails.
  `CONFIG_IMA_KEXEC_EXTRA_MEMORY_KB` reserves room for measurements taken between load and execute. Crash
  kernels (`KEXEC_FILE_ON_CRASH`) do not get the list.

The companion guide's Section 15.8 introduces IMA and EVM.

### 9.2.6 Other LSMs

Every file that `kexec_file_load()` reads goes through `kernel_read_file()` with the identifiers
`READING_KEXEC_IMAGE` and `READING_KEXEC_INITRAMFS`, and `kexec_load()` calls `security_kernel_load_data()`
with `LOADING_KEXEC_IMAGE`. LSMs use these hooks:

- **SELinux** maps them to the `system` class permissions `kexec_image_load` and `kexec_initramfs_load`
  (`security/selinux/hooks.c`), so policy can say which domain may kexec which file type.
- **LoadPin** can require that kexec images come from the same (read-only, verified) file system as the
  kernel's first loaded file.
- **IPE** (Integrity Policy Enforcement) can require kexec images to come from dm-verity or fs-verity
  protected storage (`op=KEXEC_IMAGE`, `op=KEXEC_INITRAMFS`).

### 9.2.7 Secure Boot and shim: why distribution kernels refuse unsigned kexec

Put together, a distribution kernel booted with Secure Boot on x86-64 typically has: lockdown in integrity
mode (distribution patch), `KEXEC_SIG` and `KEXEC_BZIMAGE_VERIFY_SIG`, the platform and machine keyrings,
and often IMA's architecture policy that sets `sig_enforce`. The result:

- `kexec -c` (and kdump services that still use it) fail with `EPERM` or `EACCES`;
- `kexec -s` of the distribution's own kernels works, because they are signed with a key chained to the
  distribution certificate, which is either built in or in `db` through shim's vendor certificate in the
  platform keyring;
- `kexec -s` of a self-built kernel works only if it is signed with a key in one of the keyrings above,
  typically your MOK key.

That is the policy shim's maintainers and the UEFI CA require from signed distributions: a signed kernel
must not become an unsigned-code loader.

## 9.3 Signing a kernel for kexec

The image format that `KEXEC_BZIMAGE_VERIFY_SIG` checks is a PE/COFF Authenticode signature, the same one
UEFI and shim check. Any x86 bzImage built with `CONFIG_EFI_STUB` is a PE file, so the tool is the same as
for Secure Boot:

```sh
# 1. a key pair (or reuse your MOK key, see the companion guide's Section 15.3)
openssl req -new -x509 -newkey rsa:2048 -nodes -days 3650 -sha256 \
    -subj "/CN=Local kexec signing key/" -keyout signing.key -out signing.crt

# 2. sign the kernel image
sbsign --key signing.key --cert signing.crt \
    --output vmlinuz-signed /boot/vmlinuz-7.3.7-custom
sbverify --cert signing.crt vmlinuz-signed

# 3. make the running kernel trust the certificate (pick one):
#    a) enroll it as a MOK (lands in .machine or .platform)
openssl x509 -in signing.crt -outform DER -out signing.der
sudo mokutil --import signing.der      # confirm in MokManager at the next boot
#    b) or build it into the running kernel: CONFIG_SYSTEM_TRUSTED_KEYS="signing.crt"

# 4. load with kexec_file_load
sudo kexec -s -l vmlinuz-signed --initrd=/boot/initrd.img-7.3.7-custom --reuse-cmdline
```

`pesign` (Fedora/RHEL tooling, with keys in an NSS database) produces the same kind of signature. The
companion guide's `scripts/kernel-sign.sh` has `genkey`, `enroll` and `image` subcommands that perform steps
1 to 3 (its Chapter 15 and Annex A). In this guide's repository, `scripts/kexec-reboot.sh --file` forces
`kexec -s`, and its default `auto` method selects `kexec -s` by itself under lockdown, with
`KEXEC_SIG_FORCE`, with Secure Boot or for a UKI; its preflight also reports whether the image carries a PE
signature.

Points to remember:

- The **initramfs and command line are not signed** by this mechanism. `kexec_file_load()` verifies only
  the kernel image. An attacker who can only kexec signed kernels can still pass any initramfs and command
  line, which is why IMA's `KEXEC_INITRAMFS_CHECK` and `KEXEC_CMDLINE` exist and why UKIs matter (Section
  9.5).
- Sign the kernel **after** any modification: `sbsign` signs the image as it is, and module signing is a
  separate step (companion guide, Chapter 15).
- A signed image from the distribution, or one signed with a revoked key (in `.blacklist` or `dbx`), is
  checked against the blacklist keyring as well.

## 9.4 A real demonstration in QEMU

The demonstration uses four kernels built from the same 7.3.7 tree and configuration:

| Kernel | Difference | Trusted certificates |
|---|---|---|
| `7.3.7-kexec` (shared test kernel) | `KEXEC_SIG`, `KEXEC_BZIMAGE_VERIFY_SIG`, no `KEXEC_SIG_FORCE` | Build-time module signing key only |
| `7.3.7-sig` | Same, plus `CONFIG_SYSTEM_TRUSTED_KEYS` set to a test certificate | Module key + "Test kernel key" |
| `7.3.7-sigforce` | `7.3.7-sig` plus `KEXEC_SIG_FORCE=y` | Same as `7.3.7-sig` |
| `7.3.7-nosig` | `7.3.7-sig` with `KEXEC_SIG` and `KEXEC_BZIMAGE_VERIFY_SIG` off | Same as `7.3.7-sig` |

The second kernel was built out of tree in its own `O=` directory with `make -j8 bzImage` (about four minutes
on the 16-core host); the last two were incremental rebuilds of copies of that directory. The test
certificate is a self-signed RSA certificate with subject `CN=Test kernel key`. The kexec target image is the
shared `7.3.7-kexec` bzImage in three variants:

```sh
cp kbuild/arch/x86/boot/bzImage k2.unsigned
sbsign --key keys/signing.key --cert keys/signing.crt --output k2.signed kbuild/arch/x86/boot/bzImage
openssl req -x509 -newkey rsa:2048 -nodes -keyout other.key -out other.crt -days 30 \
    -subj '/CN=Untrusted test key'
sbsign --key other.key --cert other.crt --output k2.wrongkey kbuild/arch/x86/boot/bzImage
```

```text
$ sbverify --list k2.signed
signature 1
image signature issuers:
 - /CN=Test kernel key
image signature certificates:
 - subject: /CN=Test kernel key
   issuer:  /CN=Test kernel key
$ sbverify --cert keys/signing.crt k2.signed
Signature verification OK
```

A BusyBox initramfs containing the static kexec 2.0.32 and the three images runs, for each image, a load
followed by a print of `/sys/kernel/kexec_loaded` and an unload. Figure 9.4 summarizes the signed path.

![Figure 9.4: From a test key to kexec -s under lockdown](diagrams/ch09-sign-workflow-seq.svg)

### 9.4.1 Lockdown, kernel without the test certificate

Booting the shared kernel with `lockdown=integrity`:

```text
SEC: kernel 7.3.7-kexec cmdline: console=ttyS0 quiet lockdown=integrity
SEC: lockdown: none [integrity] confidentiality
SEC: $ kexec -c -l /k2.unsigned --initrd=/small.cpio.gz --command-line=console=ttyS0
kexec_load failed: Operation not permitted
entry       = 0x3ffd76b0 flags = 0x3e0000
nr_segments = 5
...
SEC: rc=255 kexec_loaded=0 crash_loaded=0
SEC: $ kexec -s -l /k2.unsigned --initrd=/small.cpio.gz --command-line=console=ttyS0
kexec_file_load failed: Operation not permitted
SEC: rc=255 kexec_loaded=0 crash_loaded=0
SEC: $ kexec -s -l /k2.wrongkey --initrd=/small.cpio.gz --command-line=console=ttyS0
kexec_file_load failed: Operation not permitted
SEC: rc=255 kexec_loaded=0 crash_loaded=0
SEC: $ kexec -s -l /k2.signed --initrd=/small.cpio.gz --command-line=console=ttyS0
kexec_file_load failed: Operation not permitted
SEC: rc=255 kexec_loaded=0 crash_loaded=0
SEC: $ kexec -l /k2.unsigned --initrd=/small.cpio.gz --command-line=console=ttyS0
kexec_file_load failed: Operation not permitted
SEC: rc=255 kexec_loaded=0 crash_loaded=0
```

and the kernel log:

```text
[    0.000000] Kernel is locked down from command line; see man kernel_lockdown.7
[    0.596996] Lockdown: kexec: kexec of unsigned images is restricted; see man kernel_lockdown.7
[    0.620159] PEFILE: Unsigned PE binary
[    0.620162] Lockdown: kexec: kexec of unsigned images is restricted; see man kernel_lockdown.7
[    0.633222] Lockdown: kexec: kexec of unsigned images is restricted; see man kernel_lockdown.7
[    0.646799] Lockdown: kexec: kexec of unsigned images is restricted; see man kernel_lockdown.7
[    0.671679] PEFILE: Unsigned PE binary
[    0.671682] Lockdown: kexec: kexec of unsigned images is restricted; see man kernel_lockdown.7
```

Every attempt fails with `EPERM` ("Operation not permitted"): the classic call at the lockdown check, and the
file-based call because the signature did not verify (no signature for `k2.unsigned`, unknown signer for
the other two, since this kernel does not trust the test certificate). The image signed with the test key
is rejected exactly like the one signed with a random key. Note also that kexec-tools' default mode
(`kexec -l` without `-c` or `-s`) did **not** fall back to `kexec_load()` after `EPERM`: it only falls back
for errors that mean "not supported" (`ENOSYS`, `EINVAL`, `ENOEXEC`, `ENOTSUP`).

### 9.4.2 Lockdown, kernel that trusts the test certificate

Booting `7.3.7-sig` with `lockdown=integrity crashkernel=128M`:

```text
SEC: kernel 7.3.7-sig cmdline: console=ttyS0 quiet lockdown=integrity crashkernel=128M sysctltest
SEC: lockdown: none [integrity] confidentiality
069c7422 I------     1 perm 1f0b0000     0     0 keyring   .builtin_trusted_keys: 2
SEC: $ kexec -c -l /k2.unsigned --initrd=/small.cpio.gz --command-line=console=ttyS0
kexec_load failed: Operation not permitted
SEC: rc=255 kexec_loaded=0 crash_loaded=0
SEC: $ kexec -s -l /k2.unsigned --initrd=/small.cpio.gz --command-line=console=ttyS0
kexec_file_load failed: Operation not permitted
SEC: rc=255 kexec_loaded=0 crash_loaded=0
SEC: $ kexec -s -l /k2.wrongkey --initrd=/small.cpio.gz --command-line=console=ttyS0
kexec_file_load failed: Operation not permitted
SEC: rc=255 kexec_loaded=0 crash_loaded=0
SEC: $ kexec -s -l /k2.signed --initrd=/small.cpio.gz --command-line=console=ttyS0
SEC: rc=0 kexec_loaded=1 crash_loaded=0
SEC: $ kexec -s -p /k2.signed --initrd=/small.cpio.gz --command-line=console=ttyS0
SEC: rc=0 kexec_loaded=0 crash_loaded=1
```

with, at boot:

```text
[    0.416845] Loading compiled-in X.509 certificates
[    0.417580] Loaded X.509 cert 'Build time autogenerated kernel key: 9421e0805b988303e61f69b4bf424911eaedd30e'
[    0.417951] Loaded X.509 cert 'Test kernel key: 1213e4a29aa5beba3c7e525954537b13ed6736cc'
```

The `.builtin_trusted_keys` keyring now holds two keys, and the signed image loads under lockdown, both as a
normal kexec image and as a crash kernel. The unsigned and wrongly signed images are still refused. To prove
that the loaded image really runs, a second boot of the same kernel loaded `k2.signed` with an initramfs
whose `/init` prints the running release and lockdown state, then ran `kexec -e`:

```text
SEC: kernel 7.3.7-sig cmdline: console=ttyS0 quiet lockdown=integrity exectest
SEC: lockdown: none [integrity] confidentiality
SEC: load rc=0
STAGE2: signed kernel booted via kexec: 7.3.7-kexec lockdown=none [integrity] confidentiality
```

The second kernel (`7.3.7-kexec`) came up under lockdown because `lockdown=integrity` was in the command
line passed to it. Nothing forces that: as Section 9.3 notes, the command line is not covered by the
signature.

### 9.4.3 `KEXEC_SIG_FORCE` without lockdown

Booting `7.3.7-sigforce` with no lockdown:

```text
SEC: kernel 7.3.7-sigforce cmdline: console=ttyS0 quiet
SEC: lockdown: [none] integrity confidentiality
SEC: $ kexec -c -l /k2.unsigned --initrd=/small.cpio.gz --command-line=console=ttyS0
SEC: rc=0 kexec_loaded=1 crash_loaded=0
SEC: $ kexec -s -l /k2.unsigned --initrd=/small.cpio.gz --command-line=console=ttyS0
kexec_file_load failed: No data available
SEC: rc=255 kexec_loaded=0 crash_loaded=0
SEC: $ kexec -s -l /k2.wrongkey --initrd=/small.cpio.gz --command-line=console=ttyS0
kexec_file_load failed: Required key not available
SEC: rc=255 kexec_loaded=0 crash_loaded=0
SEC: $ kexec -s -l /k2.signed --initrd=/small.cpio.gz --command-line=console=ttyS0
SEC: rc=0 kexec_loaded=1 crash_loaded=0
SEC: $ kexec -l /k2.unsigned --initrd=/small.cpio.gz --command-line=console=ttyS0
kexec_file_load failed: No data available
SEC: rc=255 kexec_loaded=0 crash_loaded=0
```

```text
[    0.560802] PEFILE: Unsigned PE binary
[    0.560805] kexec_file: Enforced kernel signature verification failed (-61).
[    0.571580] kexec_file: Enforced kernel signature verification failed (-126).
```

Three lessons:

1. With `KEXEC_SIG_FORCE`, the errors are the real verification errors, not `EPERM`: `ENODATA` (61, "No data
   available") for an image without a signature and `ENOKEY` (126, "Required key not available") for a
   signature from an unknown key. Other possible values are `EKEYREJECTED`, `EBADMSG` and `ELIBBAD` for
   corrupt or invalid signatures.
2. **`KEXEC_SIG_FORCE` does not restrict `kexec_load()`.** The first line shows an unsigned image loaded with
   `kexec -c`. The classic system call has no image to verify; only lockdown, IMA, an LSM,
   `kexec_load_disabled`, or building without `CONFIG_KEXEC` blocks it. `KEXEC_SIG_FORCE` alone is not a
   defense.
3. kexec-tools' auto mode did not fall back to the classic call after a signature failure, so an
   administrator who types `kexec -l` gets the signature error instead of a silent unsigned load.

### 9.4.4 The sysctls

On `7.3.7-sig` (still under lockdown, loading the signed image):

```text
SEC: limit_reboot=-1 limit_panic=-1 disabled=0
SEC: set limit_reboot=1 rc=0
SEC: $ kexec -s -l /k2.signed --initrd=/small.cpio.gz --command-line=console=ttyS0
SEC: rc=0 kexec_loaded=1 crash_loaded=0
SEC: $ kexec -s -l /k2.signed --initrd=/small.cpio.gz --command-line=console=ttyS0
kexec_file_load failed: Operation not permitted
SEC: rc=255 kexec_loaded=1 crash_loaded=0
sh: write error: Invalid argument
SEC: raise limit_reboot to 5 rc=1 now=0
SEC: set disabled=1 rc=0
SEC: $ kexec -s -p /k2.signed --initrd=/small.cpio.gz --command-line=console=ttyS0
kexec_file_load failed: Operation not permitted
SEC: rc=255 kexec_loaded=1 crash_loaded=0
sh: write error: Invalid argument
SEC: reset disabled=0 rc=1 now=1
```

The limit of 1 allowed exactly one call. The test script unloads after every load (`kexec -u`); that unload
consumed nothing because the limit was already at 0, so it failed silently, which is why
`kexec_loaded` stayed 1 for the rest of the run. Raising the limit back failed with `EINVAL`, and the limit
read 0. After `kexec_load_disabled=1`, even the crash kernel load failed, and writing 0 back was refused with
`EINVAL`.

### 9.4.5 Lockdown without `KEXEC_SIG`

Booting `7.3.7-nosig` with `lockdown=integrity`:

```text
SEC: lockdown: none [integrity] confidentiality
SEC: $ kexec -c -l /k2.unsigned --initrd=/small.cpio.gz --command-line=console=ttyS0
kexec_load failed: Operation not permitted
SEC: rc=255 kexec_loaded=0 crash_loaded=0
SEC: $ kexec -s -l /k2.unsigned --initrd=/small.cpio.gz --command-line=console=ttyS0
SEC: rc=0 kexec_loaded=1 crash_loaded=0
SEC: $ kexec -s -l /k2.wrongkey --initrd=/small.cpio.gz --command-line=console=ttyS0
SEC: rc=0 kexec_loaded=1 crash_loaded=0
SEC: $ kexec -l /k2.unsigned --initrd=/small.cpio.gz --command-line=console=ttyS0
SEC: rc=0 kexec_loaded=1 crash_loaded=0
```

The classic call is refused, but `kexec -s` loads an unsigned image even though the kernel is locked down
in integrity mode, confirming the warning in Section 9.2.2. Distribution kernels that enable lockdown also
enable `KEXEC_SIG`, so this matters mainly for custom kernels. On the shared `7.3.7-kexec` kernel
without lockdown, all loads succeeded, including the unsigned and wrong-key images with `kexec -s`, as
expected from `KEXEC_SIG` without enforcement (only a `PEFILE: Unsigned PE binary` line is logged).

### 9.4.6 Summary of the results

| Kernel and mode | `kexec -c` unsigned | `kexec -s` unsigned | `kexec -s` wrong key | `kexec -s` signed (test key) |
|---|---|---|---|---|
| `7.3.7-kexec`, no lockdown | loaded | loaded | loaded | loaded |
| `7.3.7-kexec`, `lockdown=integrity` | `EPERM` | `EPERM` | `EPERM` | `EPERM` (key not trusted) |
| `7.3.7-sig`, `lockdown=integrity` | `EPERM` | `EPERM` | `EPERM` | loaded, boots with `kexec -e` |
| `7.3.7-sigforce`, no lockdown | **loaded** | `ENODATA` | `ENOKEY` | loaded |
| `7.3.7-nosig`, `lockdown=integrity` | `EPERM` | **loaded** | **loaded** | loaded |

Figure 9.5 turns these rules into a decision chart.

![Figure 9.5: Will this kexec load be allowed? (Linux 7.3.7)](diagrams/ch09-allowed-flowchart.svg)

## 9.5 UKIs and kexec

A Unified Kernel Image is one PE file containing the EFI stub, the kernel, the initramfs, the command line,
and optionally an os-release section and devicetree, signed as a whole (companion guide, Section 15.5).
At a firmware boot this closes the gaps of Section 9.3, because the initramfs and command line are inside
the signed file. With kexec, it closes them only partly:

- kexec-tools 2.0.32 has a UKI loader (`kexec -s -l file.efi`): it extracts the `.linux` and `.initrd`
  sections into temporary files and passes them to `kexec_file_load()`. The kernel verifies the signature of
  the extracted kernel image only, not the UKI's own signature, so the inner kernel must be signed itself
  (`ukify` can sign both the inner kernel and the UKI). The extracted initramfs is not verified by the
  kernel.
- The `.cmdline` section is ignored by kexec-tools 2.0.32 (Section 5.12): the new kernel gets whatever
  `--command-line`, `--append` or `--reuse-cmdline` gives it. `scripts/kexec-reboot.sh --uki` reads the
  `.cmdline` section itself and passes it on, but nothing in the kernel enforces it. Protect the command line
  with IMA's `KEXEC_CMDLINE` rule if it matters.
- Since systemd 236, a bare `systemctl kexec` loads the default boot entry by itself on UEFI systems, and
  since systemd 261 systemctl calls `kexec_file_load()` itself and extracts a UKI's kernel when the running
  kernel rejects the PE file (Section 6.2.1).

On a measured-boot system, systemd-stub also measures the UKI sections into TPM PCR 11 at firmware boot;
with kexec there is no firmware boot, so PCR-sealed secrets that depend on PCR 11 need care. That is
another reason to prefer IMA measurement and `IMA_KEXEC` on systems that attest after kexec.

## 9.6 Hardening checklist

| Measure | How | Notes |
|---|---|---|
| Remove kexec entirely when not needed | `# CONFIG_KEXEC is not set`, `# CONFIG_KEXEC_FILE is not set` | Removes kdump too; `CRASH_DUMP` without kexec is only useful for fadump and similar |
| Keep only the file-based system call | `CONFIG_KEXEC=n`, `CONFIG_KEXEC_FILE=y` | arm64, RISC-V and LoongArch already prefer it; kexec-tools `-s` only |
| Require signatures | `KEXEC_SIG=y` plus `KEXEC_BZIMAGE_VERIFY_SIG` or `KEXEC_IMAGE_VERIFY_SIG`, and `KEXEC_SIG_FORCE=y` or lockdown | `KEXEC_SIG_FORCE` does not cover `kexec_load()`; combine with `KEXEC=n` or lockdown |
| Lockdown | `lockdown=integrity`, or `CONFIG_LOCK_DOWN_KERNEL_FORCE_INTEGRITY`, or distribution Secure Boot lockdown | Also blocks `/dev/mem`, unsigned modules, hibernation; needs `KEXEC_SIG` to protect `kexec_file_load()` |
| Freeze kexec after boot | Load kdump at boot, then `sysctl kernel.kexec_load_limit_panic=0` and `kernel.kexec_load_limit_reboot=0` (or `kernel.kexec_load_disabled=1`) | Put it in `/etc/sysctl.d/` ordered after the kdump service, or in the service unit |
| Limit who has `CAP_SYS_BOOT` | Drop it in containers and services (`CapabilityBoundingSet=~CAP_SYS_BOOT`) | Default for container runtimes |
| IMA | `measure` and `appraise` rules for `KEXEC_KERNEL_CHECK`, `KEXEC_INITRAMFS_CHECK`, `KEXEC_CMDLINE`; `IMA_KEXEC` with a TPM | Covers initramfs and cmdline, which PE signatures do not |
| LSM policy | SELinux `system:kexec_image_load`, LoadPin, IPE | Restrict which domains and which files |
| Audit | `auditctl -a always,exit -F arch=b64 -S kexec_load -S kexec_file_load -k kexec` | The kernel has no dedicated kexec audit record type; syscall auditing gives `SYSCALL` records with the result |
| Monitor | Alert when `/sys/kernel/kexec_loaded` becomes 1 outside a planned reboot, or `/sys/kernel/kexec_crash_loaded` changes after boot | A loaded image waiting for the next `reboot` is a classic persistence trick |
| Protect the kdump configuration | `/etc/kdump.conf`, `/etc/default/kdump-tools` and the capture initramfs are executed as root at panic time | Root-owned, monitored by IMA or file integrity tools |
| Signed UKIs | Boot and kexec UKIs, sign inner kernel and UKI | Avoids unsigned initramfs and cmdline |

The audit rule above uses only standard auditctl syntax; as far as we could find in 7.3.7, there is no
kexec-specific audit message type (`AUDIT_KERN_MODULE` exists for modules but nothing equivalent for
kexec), so syscall auditing is the way to record kexec loads.

## 9.7 CVEs related to kexec and kdump

A few published CVEs show the kinds of problems that occur. They were checked against the CVE records
(cve.org, NVD and the Linux kernel CNA) in December 2026; versions are as stated in those records.

| CVE | Problem | Fixed in (per the record) |
|---|---|---|
| CVE-2022-21505 | With IMA appraisal and `ima_appraise=log` on the command line, lockdown could be defeated with kexec on machines where Secure Boot is disabled or unavailable (the IMA bypass of Section 9.2.5 applied even though IMA was only logging) | Fixed upstream by commit 543ce63b664e in 2022; the record lists Oracle Linux kernels |
| CVE-2023-52576 | `x86/mm, kexec, ima`: use-after-free because `ima_free_kexec_buffer()` freed the IMA kexec buffer with the wrong memblock function | 6.1.56, 6.5.6, 6.6 (affected from 5.13) |
| CVE-2022-49546 | `x86/kexec`: memory leak of the ELF header buffer when reloading or unloading the kdump kernel | 5.10.236, 5.15.46, 5.17.14, 5.18.3, 5.19 (affected from 3.17) |
| CVE-2025-21977 | `hyperv_fb`: hang in the kdump kernel on Hyper-V Gen 2 VMs because of a stale framebuffer address passed through `kexec_file_load()` | 6.12.20, 6.13.8, 6.14 (affected from 6.8) |

Two observations. First, since the kernel CNA started assigning CVEs in 2024, almost every fixed bug gets
one, so the list for kexec, kdump and `crash_*` grows steadily; search the CVE list or the kernel's
`vulns.git` for "kexec" and "kdump" to see current entries. Second, we found no published CVE for a
signature bypass in `kexec_file_load()` itself apart from the IMA/lockdown interaction above; the
configuration gaps shown in Section 9.4 (`KEXEC_SIG_FORCE` not covering `kexec_load()`, lockdown without
`KEXEC_SIG`) are documented behavior, not bugs, which is why the checklist of Section 9.6 matters.

> **Kernel documentation:** [sysctl kernel.*](https://docs.kernel.org/admin-guide/sysctl/kernel.html) (`kexec_load_disabled`, `kexec_load_limit_*`), [kernel parameters](https://docs.kernel.org/admin-guide/kernel-parameters.html) (`lockdown=`, `ima_policy=`), [module signing](https://docs.kernel.org/admin-guide/module-signing.html), [kernel keys](https://docs.kernel.org/security/keys/core.html), [LSM usage](https://docs.kernel.org/admin-guide/LSM/index.html), [IPE](https://docs.kernel.org/admin-guide/LSM/ipe.html), [IMA templates](https://docs.kernel.org/security/IMA-templates.html), [kernel_lockdown(7)](https://man7.org/linux/man-pages/man7/kernel_lockdown.7.html). See Annex E.




# 10. Boot Loaders and Network Boot Built on kexec

The 2013 article ended its practical part with "PXE with kexec": the `pxe-kexec` package and the
`pxkxc` script. They let a running Linux system fetch a kernel from a PXE server and jump into it
without going through firmware. That idea did not die. It moved down the stack. Today, Linux itself,
stored in firmware flash or on the EFI System Partition (ESP), acts as the boot loader on POWER
servers, in hyperscale data centers and on security-focused laptops. kexec is the last step of
every one of these boot paths. This chapter reviews those projects, gives the real status of the
tools the original article cited, and closes with a safe, modern procedure for booting a kernel
fetched over the network.

![Figure 10.1: Where kexec sits in modern boot chains](diagrams/ch10-boot-landscape.svg)

Figure 10.1 shows the two families. In the classic path, the firmware starts an EFI application
or payload (GRUB 2, systemd-boot, shim, U-Boot) that loads the operating system kernel directly. In
the "Linux as the boot loader" path, the firmware starts a small Linux kernel with a userspace boot
menu. That environment scans disks and the network, then uses `kexec_file_load(2)` or
`kexec_load(2)` followed by `reboot(LINUX_REBOOT_CMD_KEXEC)` (Chapter 7) to start the target kernel.

> **Note:** The classic boot loaders are covered in depth in the companion guide, "Building the
> Linux Kernel from Sources": Annex D (Section D.6, "Boot Loaders in Detail") and Annex E
> ("Kernel Configuration for Boot Loaders and Boot-Chain Security"). This chapter only covers the
> loaders that end in kexec, and refers to the companion guide for GRUB, systemd-boot, shim and
> U-Boot.

## 10.1 Why Use Linux as the Boot Loader

A boot loader has to do several things: drive storage and network controllers, read file systems,
parse configuration files, talk to the user, and verify what it loads. GRUB 2 and EDK2 (the
reference UEFI implementation) each contain their own driver stacks for this. Those stacks are
smaller, less tested and slower to gain new hardware support than the Linux kernel. A Linux-based
boot environment reuses:

- **the kernel's drivers:** NVMe, RAID, InfiniBand, 100 GbE NICs, Wi-Fi, USB, TPM;
- **its file systems and network stack:** ext4, XFS, Btrfs, LVM, dm-crypt, IPv6, TLS, VLANs;
- **ordinary userspace tools:** a shell, `curl`, `gpg`, scripting.

The price is a larger firmware image and a second kernel boot. kexec makes that second boot cheap:
it skips the firmware entirely, as Chapter 11 measures.

| Project | Platform | Where the boot kernel lives | Userspace | kexec implementation | Status (December 2026) |
|---|---|---|---|---|---|
| Petitboot | POWER8/9 OpenPOWER (OPAL/skiboot), some others | PNOR flash | C daemon `pb-discover`, ncurses UI | kexec-tools | Maintained at a slow pace; v1.15 is the latest tag; last commit January 2026 |
| LinuxBoot + u-root | x86_64, arm64 servers (UEFI DXE replacement or coreboot payload) | SPI flash | u-root (Go) | Native Go (`kexec_file_load`, or `kexec_load` with `-L`) | Active; u-root v0.16.0 released February 2026 |
| Heads | Laptops and workstations (coreboot), some servers | SPI flash | Shell scripts, GPG, TPM tools | kexec-tools | Active (commits in December 2026) |
| nmbl | Fedora/RHEL proposal (UEFI) | ESP, as a signed UKI | systemd + dracut | kexec via systemd | Proof of concept (Copr repository), not a Fedora default |
| kexec-loader | x86 PCs (BIOS), historical | Floppy, CD or USB | C program | kexec-tools | Historical; code still on GitHub, occasional commits |

: Table 10.1: Boot environments that end in kexec

## 10.2 Petitboot

Petitboot is the oldest kexec-based boot loader still in production. It started on the PlayStation
3 in 2007 (the 2013 article linked its page in Geoff Levand's directory on kernel.org, which is still
online) and became the standard boot loader of OpenPOWER systems. On IBM POWER8 and POWER9 machines
and on Raptor Computing Systems' Talos II and Blackbird, the firmware stack is: hostboot, then
skiboot (OPAL), then a Linux kernel with a Petitboot initramfs stored in the PNOR flash.

Petitboot works as follows:

1. `pb-discover` listens to udev events, mounts every block device it finds, and parses GRUB 2,
   syslinux, yaboot, kboot and BLS configuration files. It also handles DHCP and PXE configuration
   files (including `pxelinux.cfg` paths) for network boot.
2. A user interface (`petitboot-nc` on the console, or a remote client) shows the boot options.
3. When the user chooses an entry, or when the default entry's timeout expires, Petitboot downloads
   or reads the kernel, initrd and device tree, then calls kexec-tools (`kexec -l` followed by
   `kexec -e`).

The project lives at `github.com/open-power/petitboot`. Its latest tag is v1.15 and it still
receives occasional commits; the last push was in January 2026. With POWER10 and later, IBM moved
to a PowerVM-centric firmware, so Petitboot matters mostly for OpenPOWER POWER9 machines and for
people who build their own OPAL firmware.

> **Tip:** Petitboot passes the device tree of the running system to the next kernel. If a kernel
> fails to boot from Petitboot but boots from another path, compare `/proc/device-tree` in both
> environments before you suspect kexec itself.

## 10.3 LinuxBoot and u-root

LinuxBoot is a Linux Foundation project, started at Google and Facebook (now Meta) in 2017-2018, that
replaces most of the UEFI firmware (the DXE phase) or the coreboot payload with a Linux kernel and
an initramfs. Its usual userspace is **u-root**: a set of Unix tools and boot loaders written in Go
that can be compiled into a single "busybox mode" binary.

![Figure 10.2: Boot flow of a LinuxBoot (u-root) or Petitboot environment](diagrams/ch10-linuxboot-seq.svg)

Figure 10.2 shows the sequence. The firmware does the minimum silicon initialization, then jumps to
the Linux kernel stored in flash. The kernel starts u-root's `/init`, which runs a boot command.
That command scans the disks or the network, optionally verifies and measures what it found, then
kexecs into the operating system kernel.

### 10.3.1 u-root's kexec implementation

u-root does not use kexec-tools. Its `kexec` command (`cmds/core/kexec`) and its boot packages
(`pkg/boot`) are written in Go. In the current tree:

- `kexec` defaults to `kexec_file_load(2)`. `-L` (`--loadsyscall`) selects `kexec_load(2)`, for which
  u-root ships its own purgatory images (`-p` lists and picks them). The command also accepts
  `--append`, `--reuse-cmdline`, `--initrd` and `--module` for multiboot kernels.
- `pkg/boot` contains parsers and loaders for `bzImage`, arm64 `Image`, FIT images, multiboot, ESXi,
  GRUB configurations, BLS entries, iPXE and pxelinux scripts. They all end with a kexec.

### 10.3.2 Boot commands and their current names

The boot commands have moved over the years, so check the tree before you copy an old tutorial. As
of u-root v0.16.0:

| Command | Location in the u-root tree | What it does |
|---|---|---|
| `boot` | `cmds/boot/boot` | Finds a `boot/grub/grub.cfg` on the first bootable block device and kexecs the selected entry. Options `-no-load` and `-no-exec` print or load without executing. |
| `pxeboot` | `cmds/boot/pxeboot` | DHCP client plus TFTP/HTTP client. Parses the iPXE script or `pxelinux.cfg` file named by the DHCP boot file, then kexecs the kernel it describes. |
| `fitboot` | `cmds/boot/fitboot` | Boots a FIT (Flattened Image Tree) image. |
| `kexec` | `cmds/core/kexec` | The low-level command. |
| `localboot` | `cmds/exp/localboot` | Older experimental local-disk booter (GRUB configuration parser). It used to live under `cmds/boot`. |
| `netbootxyz`, `fbnetboot`, `systemboot` | `cmds/exp/` | Experimental: the netboot.xyz menu, Facebook's netboot client, and the systemboot boot loader that started the project. |

: Table 10.2: u-root boot commands

A LinuxBoot image with a boot menu is typically built with a command such as `u-root -build=bb core
boot`, which builds the core tools plus everything under `cmds/boot` into one binary. The project
documentation (`u-root.org` and `linuxboot.org`) describes complete images. The `linuxboot/mainboards`
repository contains real board configurations.

## 10.4 Heads

Heads (`github.com/linuxboot/heads`, formerly `osresearch/heads`; the old URL redirects) is a
coreboot or LinuxBoot payload aimed at tamper evidence. It is used by laptop vendors such as
Purism and Nitrokey, and on refurbished ThinkPads. Its boot path is a set of shell scripts whose
names show their role: `kexec-select-boot.sh`, `kexec-parse-boot.sh`, `kexec-parse-bls.sh`,
`kexec-sign-config.sh`, `kexec-seal-key.sh`, `kexec-unseal-key.sh` and `kexec-boot.sh`.

The flow is:

1. Measure the firmware into the TPM. TOTP or HOTP (with a USB security key) shows the user whether
   the firmware was modified.
2. Parse the GRUB or BLS configuration from `/boot`. The user signs the list of boot entries and the
   hashes of the files in `/boot` with a GPG smartcard (`kexec-sign-config.sh`).
3. At every boot, verify that signature and those hashes, optionally unseal a disk-encryption key
   from the TPM, then call `kexec -l` and `kexec -e`.

Heads is a good example of what a Linux boot environment can do that GRUB cannot easily do: real GPG
verification, TPM sealing, and a full shell for recovery, all before the operating system kernel
runs.

## 10.5 coreboot with a LinuxBoot Payload

coreboot's build system has a `LinuxBoot` payload (`payloads/external/LinuxBoot` in the coreboot
tree, next to SeaBIOS, GRUB 2, edk2, iPXE, U-Boot and skiboot). Selecting it builds a Linux kernel and
a u-root initramfs and packs them into the coreboot image. The machine then boots as follows:

```text
coreboot bootblock/romstage/ramstage -> Linux kernel (payload) -> u-root /init -> boot command -> kexec -> OS kernel
```

There is no UEFI in this chain. The OS kernel therefore boots in "legacy" x86 boot protocol mode,
without EFI runtime services, unless the board provides UEFI another way. Some OS features depend on
UEFI: Secure Boot key databases, `efivarfs`, and boot entries managed by `efibootmgr` or `bootctl`.
Plan for that when you deploy, and see Section 13.3 for the EFI-related symptoms.

## 10.6 nmbl and Other "Bootloader-less" Ideas

### 10.6.1 Fedora's nmbl proposal

nmbl ("no more boot loader", pronounced "nimble") was presented by Red Hat engineers at DevConf.cz
and Linux Plumbers 2024. The idea is to replace GRUB with a signed Unified Kernel Image (UKI) that
contains a Linux kernel and a small dracut and systemd initramfs. shim starts it like any EFI
application. It shows a menu, finds the real boot entries (BLS), and kexecs into the chosen kernel.
Like LinuxBoot, it reuses the kernel's drivers. Unlike LinuxBoot, it lives on the ESP, not in flash,
so it works on any UEFI machine.

As of December 2026, nmbl is still a **proof of concept**:

- packages exist in the `mlewando/nmbl-poc` Copr repository (Fedora and EPEL 10 builds);
- there is no accepted Fedora Change. A wiki URL that looks plausible (`fedoraproject.org/wiki/Changes/NoMoreBootloader`) returns 404;
- a more recent Fedora proposal instead describes a minimal UEFI-only GRUB build for booting UKIs.

Treat nmbl as an interesting design to watch, not as something to deploy.

### 10.6.2 systemd and the boot loader

systemd's contributions go in a slightly different direction:

- **systemd-stub and UKIs:** firmware or shim can start the kernel directly (EFI stub), with
  systemd-boot as an optional menu. No kexec is involved.
- **systemctl kexec:** on systems with Boot Loader Specification (BLS) entries on the ESP or the
  XBOOTLDR partition, `systemctl kexec` can load the default entry by itself when no kernel was
  loaded beforehand. Chapter 6 covers this.
- **systemd-soft-reboot:** restarts userspace without restarting the kernel at all (Section 11.5).

> **Note:** kexec-tools 2.0.32 has loaders for UKIs and for PE "zboot" images (compressed arm64 and
> RISC-V kernels in a PE wrapper). That makes `kexec -l` on a UKI possible, which nmbl-style designs
> need.

## 10.7 kexec-loader (Historical)

The 2013 article cited kexec-loader by Daniel Collins (`solemnwarning.net/kexec-loader/`). It was a
small Linux-based boot loader that booted from a floppy disk, CD or USB stick on PCs whose BIOS
could not boot from the disk that held the OS. It read the GRUB legacy menu from that disk and
kexeced the chosen kernel. The original web pages, FAQ, README and the `addmod.sh` helper all still
answer with HTTP 200, and the code is on GitHub (`solemnwarning/kexec-loader`), where a commit in
January 2026 taught it to ignore GRUB 2 `fwsetup` entries. Even so, it is a niche tool for very old
hardware. On anything built after about 2012, use the firmware's own USB or network boot, or one of
the environments above.

## 10.8 Network Boot with kexec: What Happened to pxe-kexec and pxkxc

**pxe-kexec.** Bernhard Walle's `pxe-kexec` read a PXELinux configuration from a TFTP server,
showed its menu, downloaded the kernel and initrd, and kexeced them. The project's home,
`pxe-kexec.berlios.de`, disappeared when the BerliOS hosting service closed in the early 2010s (the
host no longer answers; the Wayback Machine has a 2010 copy). Debian shipped version 0.2.4-3 up to Debian 11 "bullseye". The Debian package
tracker shows the package as removed from testing, and it is not in Debian 12, 13 or unstable. The
Ubuntu "precise" man page linked by the 2013 article returns 404. The bullseye man page is still on
`manpages.debian.org`.

**pxkxc.** Marko Myllynen's `pxkxc` (a Python front end that combined PXE menus and kexec) is dead.
Its 0.1.1 tarball from 2010 can still be downloaded from `myllynen.fedorapeople.org`, but it has
not been maintained since then and targets Python 2 and gPXE-era configurations. Do not use it.

**What replaced them.** u-root's `pxeboot` (Section 10.3) implements the same idea, maintained and
with HTTP support. Petitboot handles PXE as well. For a one-off "boot this kernel from the network"
on a running server, you do not need a PXE client at all: HTTP(S) and the procedure in Section 10.9
are enough.

## 10.9 The Modern Way: Fetch over HTTPS, Verify, then kexec_file_load

The PXE protocol (DHCP plus TFTP) has no integrity protection. A kernel received over TFTP can be
modified by anyone on the path. A modern network kexec must therefore treat the downloaded files as
untrusted until two independent checks pass:

1. **Authenticity of the manifest:** an OpenPGP (or minisign, or X.509) signature over a checksum
   file, verified with a key you **pinned** beforehand. The key must not come from the same server.
2. **Integrity of each file:** its checksum matches the signed manifest.

Then the kernel itself is loaded with `kexec_file_load(2)` (`kexec -s`). Under lockdown or with
`KEXEC_SIG_FORCE`, the running kernel checks the image's own signature against its trusted
keyrings (Chapter 9). This is a third check that a compromised userspace cannot skip.

![Figure 10.3: Secure network kexec: fetch, verify, load with kexec_file_load, execute](diagrams/ch10-network-kexec-seq.svg)

Figure 10.3 shows the sequence. The procedure below implements it for a kernel published together
with a signed `SHA256SUMS` file. Adapt the names to your build system. For distribution kernels, you
can also fetch the signed package and verify it with the package manager.

```sh
#!/bin/sh
# netkexec.sh - fetch a kernel and initrd over HTTPS, verify them, load them with kexec_file_load.
# Run as root. Nothing is executed until the operator runs "systemctl kexec".
set -eu
BASE="https://boot.example.org/kernels/7.3.7-1"   # your server
KEYRING="/etc/netkexec/trusted.gpg"              # pinned public key, installed out of band
WORK=$(mktemp -d /run/netkexec.XXXXXX)
trap 'rm -rf "$WORK"' EXIT

cd "$WORK"
for f in vmlinuz initrd.img SHA256SUMS SHA256SUMS.sig; do
    curl --fail --silent --show-error --proto '=https' --tlsv1.2 -o "$f" "$BASE/$f"
done

# 1. Authenticity: the manifest must be signed by the pinned key.
gpgv --keyring "$KEYRING" SHA256SUMS.sig SHA256SUMS

# 2. Integrity: every file listed in the manifest must match.
sha256sum --check --strict SHA256SUMS

# 3. Optional: check the PE signature before asking the kernel (Secure Boot setups).
# sbverify --cert /etc/netkexec/kernel-signing.crt vmlinuz

# 4. Load with the in-kernel file loader. The kernel verifies the signature when lockdown
#    or KEXEC_SIG_FORCE requires it. --append adds to the current command line.
kexec -s -l vmlinuz --initrd=initrd.img --reuse-cmdline --append="netkexec=7.3.7-1"
cat /sys/kernel/kexec_loaded    # 1 = ready
echo "Loaded. Run 'systemctl kexec' to boot it, or 'kexec -u' to cancel."
```

Points to note:

- `--proto '=https'` refuses a redirect to plain HTTP. TLS protects the transfer, but the GPG step
  is what proves authenticity: a TLS certificate only proves which server you talked to.
- `gpgv` with an explicit keyring is better than `gpg --verify` with the user's whole keyring.
- Execution is a separate, deliberate step. `systemctl kexec` (Chapter 6) stops services and
  unmounts file systems first, so prefer it to `kexec -e`. The repository script
  `scripts/kexec-reboot.sh --kernel vmlinuz --initrd initrd.img --file --append "..." --load-only`
  does the load part with the same preflight checks (Annex A).
- If the files live on removable or network storage, copy them to `/run` (tmpfs) first, as the
  script does. `kexec_file_load` reads them through file descriptors at load time, and a later
  change to the files has no effect on what was loaded.

## 10.10 iPXE or kexec?

iPXE (`ipxe.org`) is the modern open-source PXE firmware. It supports HTTP(S), scripts, VLANs, iSCSI
and AoE, and it can verify code signatures (`imgtrust`, `imgverify`). It runs before any operating
system: as a NIC option ROM, as an EFI application, or chainloaded from the built-in PXE ROM. kexec,
in contrast, needs a Linux system that is already running.

| Criterion | iPXE | kexec from a running Linux |
|---|---|---|
| Needs a running OS | No (firmware level) | Yes |
| Driver coverage | iPXE's own drivers, or UEFI SNP/NII | Every Linux driver: bonding, VLAN, Wi-Fi, InfiniBand, VPNs |
| Protocols | DHCP, TFTP, HTTP(S), iSCSI, AoE, FCoE | Anything userspace can do: HTTPS, S3, NFS, SSH, BitTorrent |
| Verification | `imgtrust` (X.509 code signing) | GPG/minisign in userspace, plus in-kernel `KEXEC_SIG` |
| Secure Boot | Needs a signed iPXE build (shim) | Lockdown policy applies; `kexec -s` with signed kernels |
| Hardware reset | Full, the firmware runs first | None; devices inherit state (Chapter 7) |
| Typical use | Bare-metal provisioning, diskless boot | Reinstalls on running servers, fast kernel switches, rescue |

: Table 10.3: iPXE compared with kexec for network boot

The two combine well: u-root's `pxeboot` parses iPXE scripts, so the same server-side menu can serve
machines that boot iPXE from firmware and LinuxBoot machines that kexec.

## 10.11 Reinstall Tools and Rescue Systems Built on kexec

**nixos-anywhere and nixos-images.** The `nix-community/nixos-images` project publishes kexec
tarballs, for example `nixos-kexec-installer-noninteractive-x86_64-linux.tar.gz`, with releases built
up to December 2026. Unpacked on any running Linux system, its `kexec/run` script kexecs into a NixOS
installer in RAM after a six-second delay, keeping the SSH host keys and authorized keys so that you
can reconnect. `nix-community/nixos-anywhere` automates the whole process over SSH: kexec into the
installer, partition the disks with `disko`, install, reboot. This is the modern form of the use case
described in the 2013 article: "a fresh install on a running system without boot media".

**netboot.xyz.** netboot.xyz is an iPXE-based menu of installers. It does not use kexec itself.
However, u-root has an experimental `netbootxyz` command that fetches the same menu and boots the
selected entry with kexec, from a running Linux system or a LinuxBoot firmware.

**Cloud rescue systems.** Most cloud and hosting providers implement "rescue mode" by changing the
instance's boot source in the hypervisor or in the network boot configuration, not by kexec. The
kexec approach (download an installer or a rescue image and kexec into it) works on any provider
where you have root and the kernel permits kexec. Check two things first: lockdown or Secure Boot
on the instance (use `kexec -s` with a signed image), and the network configuration, because the
new environment must bring up the network with the same addresses.

> **Warning:** kexec-based reinstall tools wipe disks by design. Run them only on machines where
> console access (serial console, VNC, BMC) lets you recover if the new environment does not come
> up on the network.

> **Kernel documentation:** [EFI boot stub](https://docs.kernel.org/admin-guide/efi-stub.html), [x86 boot protocol](https://docs.kernel.org/arch/x86/boot.html), [arm64 booting](https://docs.kernel.org/arch/arm64/booting.html), [powerpc DeviceTree booting](https://docs.kernel.org/arch/powerpc/booting.html), [devicetree usage model](https://docs.kernel.org/devicetree/usage-model.html), [nfsroot](https://docs.kernel.org/admin-guide/nfs/nfsroot.html). See Annex E.


# 11. Use Cases: Fast Reboot, Live Update and Beyond

The 2013 article concluded that kexec "reduces unavailability by minimizing reboots" and "can also
be used to test a kernel configuration". Both statements are still true, and the list has grown.
This chapter measures the fast-reboot case and puts it in a kernel update workflow. It then covers
the newest use, live update with Kexec HandOver (KHO) and the Live Update Orchestrator (LUO), which
we ran in QEMU, and compares kexec with the other ways of changing or restarting a kernel. It ends
with developer, cloud and embedded workflows.

## 11.1 Fast Reboot on Servers

A kexec reboot skips three things: the firmware's power-on self-test (POST), the boot loader, and
the reset of every device. The kernel shutdown and the new kernel's boot remain. How much you save
therefore depends almost entirely on how slow the firmware is.

### 11.1.1 Measurement in QEMU

We measured both paths in a QEMU/KVM guest (QEMU 6.2, 2 vCPUs, 1 GiB) with the shared test
kernel, release `7.3.7-kexec` (defconfig plus `KEXEC`, `KEXEC_FILE`, `KEXEC_SIG`, `KEXEC_JUMP`,
`KEXEC_HANDOVER` and `CRASH_DUMP`), and the static kexec-tools 2.0.32 binary. The approach is the
same as in `scripts/kexec-qemu-test.sh` (Chapter 12): a BusyBox initramfs whose `/init` plays two
roles, chosen by a marker on the kernel command line.

- **Stage 1** (cold boot): load the second kernel, print a marker on the serial console, wait one
  second so the UART drains, then run `kexec -e`.
- **Stage 2** (after kexec): print a marker, wait one second, then run `reboot -f`, which resets the
  virtual machine through the firmware. That boot is stage 1 again, so the guest loops between the
  two paths until the host stops it.

The host timestamps every serial line, and each interval minus the one-second wait gives the time
from the reboot request to the next kernel's `/init`. The `/init` script also prints
`/proc/uptime`, which shows how much of that time the kernel itself needs. The relevant part of
`/init`:

```sh
case "$T:$S" in
timing:1)
  M=$(arg kmode); M=${M:--c}          # -c, -s or -ci, taken from the command line
  kexec $M -l /k2 --initrd=/initrd.cpio.gz --command-line="$K2CL kmode=$M"
  sleep 1; echo "MARK: kexec-start"; sleep 1; kexec -e ;;
timing:2)
  echo "MARK: kexec-done"; sleep 1; echo "MARK: reboot-start"; sleep 1; reboot -f ;;
esac
```

and the QEMU command line, with SeaBIOS (the default) or OVMF (UEFI) firmware:

```sh
qemu-system-x86_64 -enable-kvm -cpu host -m 1G -smp 2 -nographic -nodefaults -serial stdio \
  -kernel bzImage -initrd outer.cpio.gz -append "console=ttyS0 panic=-1 quiet test=timing kmode=-c" \
  -drive if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
  -drive if=pflash,format=raw,file=vars.fd          # the two -drive lines only for OVMF
```

Each run lasted 25 to 60 seconds and produced 7 to 9 cycles of each kind:

| Firmware | Load method | Cold reboot (`reboot -f`) median | kexec reboot (`kexec -e`) median | Kernel start to `/init` |
|---|---|---|---|---|
| SeaBIOS | `kexec -c` (kexec_load) | 0.40 s (0.39-0.43) | 0.52 s (0.48-0.56) | 0.22-0.26 s |
| SeaBIOS | `kexec -s` (kexec_file_load) | 0.41 s (0.39-0.42) | 0.52 s (0.51-0.56) | same |
| SeaBIOS | `kexec -c -i` (no purgatory check) | 0.41 s (0.39-0.42) | 0.40 s (0.38-0.41) | same |
| OVMF (UEFI) | `kexec -c` | 2.53 s (2.44-2.62) | 0.45 s (0.43-0.55) | 0.14-0.21 s |
| OVMF (UEFI) | `kexec -c -i` | 2.47 s (2.46-2.50) | 0.30 s (0.29-0.31) | same |

: Table 11.1: Measured reboot times in a QEMU/KVM guest (kernel 7.3.7-kexec, kexec-tools 2.0.32)

Three lessons come out of these numbers:

1. **With a trivial firmware, kexec gains nothing.** QEMU's SeaBIOS with `-kernel` resets the
   virtual machine and reaches the kernel in about 0.15 s. That is less than kexec's own overhead,
   so the kexec path was about 0.1 s *slower*.
2. **With a real firmware, kexec wins clearly.** Even the virtual UEFI firmware OVMF, which has no
   memory training or option ROMs, costs more than 2 seconds. kexec cut the reboot by a factor of
   5 to 8.
3. **The purgatory's SHA-256 check is the largest part of kexec's own overhead.** Before it jumps
   to the new kernel, the purgatory hashes every loaded segment and compares the result with the
   digest computed at load time (Chapter 7). Here the segments were about 17.5 MB (15 MB kernel and
   2.5 MB initramfs), and the check cost 0.12 to 0.15 s. The purgatory runs without SIMD-accelerated
   hashing; the running kernel computes the same kind of digest at load time in about 21 ms
   (Section 7.5). `kexec -i` (`--no-checks`) skips the check for `kexec_load`, but it also removes your
   protection against memory corruption between load and execute. Use it only for measurements.
   With `kexec_file_load`, the in-kernel purgatory always checks.

> **Note:** `scripts/kexec-qemu-test.sh` prints timings too, and they look different. Over five runs
> per load method on the same kernel with SeaBIOS, the medians were 0.87 s (`-s` runs) and 0.97 s (`-c`
> runs) for a "cold boot", and 1.10 s (`-s`) and 1.03 s (`-c`) for a kexec reboot. They measure other
> intervals. The script's cold boot starts with the QEMU process (process
> start, SeaBIOS, loading `-kernel` and an 18 MB initramfs), not with a `reboot -f` inside a running guest,
> and its kexec interval starts before `kexec -e` and ends when B's `/init` has printed its first line, on
> a q35 machine with a 2 MB stage-2 initramfs. Both sets of runs agree on the conclusion of lesson 1: with
> SeaBIOS and direct kernel boot, kexec is not faster than a cold boot. The speed-up of lesson 2 appears
> only when there is real firmware to skip.

![Figure 11.1: Reboot timelines: cold reboot compared with kexec, measured in QEMU and typical for a physical server](diagrams/ch11-reboot-timeline.svg)

### 11.1.2 Physical servers

Physical servers are where kexec pays off. Firmware POST on a two-socket server with a lot of RAM,
a RAID controller and several NIC option ROMs commonly takes 1 to 3 minutes, and much longer on
large-memory systems because of memory training and testing. Panel B of Figure 11.1 uses
illustrative values: 20 s of service shutdown, 120 s of POST, 5 s of boot loader and 30 s of kernel
and service startup. With them, a reboot drops from about 175 s to about 51 s. The shutdown and
the service startup are the same in both cases, so the only saving is the firmware, but on servers
the firmware is the largest part. Measure your own machines: the BMC's event log or
`systemd-analyze` (its `firmware` and `loader` fields, on UEFI systems) shows how long the firmware
takes.

> **Note:** The fast reboot does not reset the hardware. A device that a driver leaves in a bad state,
> a firmware bug that only a power cycle clears, or a microcode update that must be applied by the
> firmware all need a real reboot. Keep cold reboots in your maintenance plan (Section 11.2).

## 11.2 Kernel Update Workflows

The standard use of a fast reboot is the security update. A new kernel package arrives (on "patch
Tuesday" or from a stable update), the host must boot it, and every minute of downtime counts.

![Figure 11.2: Kernel update with a kexec reboot and a cold-reboot fallback](diagrams/ch11-update-workflow.svg)

Figure 11.2 shows a workflow that keeps the fast path safe:

1. **Install the package** with the distribution's tool. The package manager or `kernel-install`
   generates the initramfs and the boot entry (companion guide, Chapter 9).
2. **Decide whether a reboot is needed.** The tools that answer that question:
   - `needrestart` (Debian, Ubuntu, Arch) compares the running kernel with the newest installed one
     and prints a "pending kernel upgrade" notice. It does not suggest or perform a kexec: its
     source code contains no kexec support. Ubuntu also writes `/run/reboot-required`.
   - `dnf needs-restarting -r` on Fedora and RHEL.
   - `zypper needs-rebooting` on openSUSE and SLES.
3. **Consider a livepatch.** If a livepatch covers the vulnerability (Section 11.5), apply it and
   schedule the real reboot for the next maintenance window.
4. **Drain the node:** load balancer, Kubernetes `cordon`/`drain`, VM live migration.
5. **Load the new kernel and check the result.** `scripts/kexec-reboot.sh --default --load-only`
   finds the default boot entry (BLS, grubby, or the newest installed kernel), picks `-s` when
   lockdown, `KEXEC_SIG_FORCE`, Secure Boot or a UKI requires it, and runs the preflight checks. On
   distributions with their
   own helpers, `kexec-load-kernel` (Debian) and `kexec-bootloader` (openSUSE) do the same job
   (Annex B).
6. **Reboot through systemd:** `systemctl kexec`, or `scripts/kexec-reboot.sh --default --exec
   --yes`, which calls it when systemd is PID 1. Since systemd 236, on UEFI systems with BLS
   entries, `systemctl kexec` can load the default entry by itself when nothing was loaded
   (Section 6.2.1).
7. **Run the health check** (Section 12.5). If it fails, or if the load failed, fall back to a cold
   reboot, choosing the previous kernel in the boot menu if needed.

> **Warning:** A loaded kexec image changes what a plain `reboot` does on some setups. With systemd
> 255 and later, `systemctl reboot` performs a kexec reboot if a kernel is loaded (SUSE documents this
> explicitly). On Void Linux, the shutdown scripts run `kexec -e` when a kernel is loaded. On Debian
> 12 and older, which still have the old packaging, `LOAD_KEXEC=true` in `/etc/default/kexec` lets the
> `kexec-load` init script turn a reboot into a kexec (on systemd systems only if its service is
> active; Section 6.4.3). Run `kexec -u` (unload) before a reboot that must be cold, for example after
> a firmware update.

## 11.3 Live Update: Kexec HandOver and the Live Update Orchestrator

A classic kexec discards everything: the new kernel starts with empty memory, apart from the
segments it was given. For a hypervisor host, this means stopping or migrating every virtual
machine before a kernel update. **Live update** aims to replace the host kernel while the VMs only
pause: guest memory stays where it is, devices assigned to VMs keep running, and the new kernel
picks up the state the old one left behind. Two in-tree pieces make this possible.

### 11.3.1 KHO: memory that survives kexec

Kexec HandOver (`kernel/liveupdate/kexec_handover.c`, merged in Linux 6.16) lets subsystems mark
memory as **preserved**. At kexec time it passes a flattened device tree (the KHO FDT) to the next
kernel, describing the preserved pages and per-subsystem sub-trees. Two details matter in practice:

- **Scratch regions.** The new kernel must boot without touching preserved memory. On the first cold
  boot, KHO reserves physically contiguous **scratch** regions (one global, one per NUMA node, one
  low-memory) that never hold preserved pages. The next kernel is loaded there and uses only that
  memory until its page allocator knows which pages are off limits. Their size is set by
  `kho_scratch=` (for example `kho_scratch=16M,512M,256M`, or a percentage). After a KHO kexec, the
  kernel reuses the same regions, so KHO kexecs can be chained.
- **File loader only.** KHO works with `kexec_file_load` only. The kernel documentation says it
  plainly: use `kexec -s`, because kexec-tools' userspace loader has no KHO support.

The relevant Kconfig symbols in 7.3.7 are `KEXEC_HANDOVER` (which selects `KEXEC_FILE`,
`MEMBLOCK_KHO_SCRATCH`, `LIBFDT` and `CMA`), `KEXEC_HANDOVER_DEBUG`, `KEXEC_HANDOVER_DEBUGFS` and
`KEXEC_HANDOVER_ENABLE_DEFAULT`. KHO is off at boot unless the command line contains `kho=on`, or
the last option is set. `configs/fragments/kho.config` enables them all (Annex C).

### 11.3.2 LUO: the Live Update Orchestrator

LUO (`kernel/liveupdate/luo_*.c`, `CONFIG_LIVEUPDATE`, merged in 6.19 together with memfd
preservation, enabled at boot with `liveupdate=on`) is the userspace-facing layer on top of KHO. In
7.3.7:

- **Device and sessions.** A privileged process opens `/dev/liveupdate` and creates named
  **sessions** with `LIVEUPDATE_IOCTL_CREATE_SESSION`. In each session it preserves file
  descriptors with `LIVEUPDATE_CMD_SESSION_PRESERVE_FD`. After the kexec, it gets them back with
  `RETRIEVE_SESSION` and `SESSION_RETRIEVE_FD`, then calls `SESSION_FINISH`. The ioctl definitions
  are in `include/uapi/linux/liveupdate.h`.
- **File handlers.** A kernel subsystem registers a `struct liveupdate_file_handler` for each file
  type it can preserve (callbacks such as preserve, freeze, unfreeze and retrieve). In 7.3.7 the only
  in-tree handler is **memfd** (`mm/memfd_luo.c`, `CONFIG_LIVEUPDATE_MEMFD`). That is enough to keep
  guest RAM backed by a memfd across the kexec.
- **Reboot hook.** `liveupdate_reboot()` runs in the `reboot()` path when a kexec is in progress. It
  freezes the sessions, and it aborts the handover if a callback fails.
- **systemd integration.** The in-tree uAPI documentation states that systemd, since v261, uses LUO
  to preserve service file descriptor stores (`FileDescriptorStorePreserve=`) across a kexec-based
  live update.
- **Stability.** The same documentation warns that the feature "is still under development" and that
  compatibility between different kernel versions is not guaranteed yet.

![Figure 11.3: Live update of a hypervisor host with KHO and LUO (dotted messages are proposed, not in 7.3.7)](diagrams/ch11-kho-luo-seq.svg)

### 11.3.3 The hypervisor use case: what is upstream and what is proposed

Figure 11.3 shows the target scenario: a VMM preserves guest memory (memfd) through LUO, the host
kexecs into a new kernel, the VMM gets its memfds back, and the vCPUs resume after a pause that
should last seconds or less. The state of each piece in December 2026:

| Piece | Status |
|---|---|
| KHO core, scratch regions, debugfs | In mainline since 6.16; in 7.3.7 |
| LUO core, sessions, `/dev/liveupdate` | In mainline since 6.19; in 7.3.7 |
| memfd preservation | In 7.3.7 (`mm/memfd_luo.c`) |
| reserve_mem regions | In 7.3.7 (`mm/memblock.c`, revived by name after KHO) |
| HugeTLB preservation | Proposed (patch series discussed on LWN, 2026) |
| VFIO device preservation, IOMMU (iommufd) state, PCI core support | Proposed (patch series on LWN, late 2025 and 2026); check your kernel |
| KVM and VMM integration (QEMU, Cloud Hypervisor, vendor VMMs) | Out of tree or vendor-specific |

: Table 11.2: Status of the live update components

Until device preservation lands, a host can preserve guest memory but must still quiesce and
reinitialize passthrough devices. That restricts real deployments to VMs with emulated or virtio
devices, or to vendor kernels that carry the patches.

### 11.3.4 KHO in practice: a real run in QEMU

The shared test kernel has `KEXEC_HANDOVER`, `KEXEC_HANDOVER_DEBUG` and `KEXEC_HANDOVER_DEBUGFS`,
but not `LIVEUPDATE`, so we tested the KHO layer with the simplest in-tree producer: a named
`reserve_mem` region. `reserve_mem=8M:4096:testres` reserves 8 MiB at boot. With KHO enabled, that
reservation is preserved, and the next kernel "revives" it at the same physical address instead of
allocating a new one.

> **Note:** The 7.3.7 debugfs interface has no `finalize` or `abort` file. Earlier KHO versions
> required userspace to finalize the state through debugfs before the kexec. In 7.3.7 the KHO FDT
> is attached to the image when `kexec -s` loads it, and LUO freezes its sessions in the reboot
> path. `/sys/kernel/debug/kho/out/` only shows the state.

The first kernel was booted with `kho=on reserve_mem=8M:4096:testres`. Its `/init` then ran the
following commands (guest serial console):

```text
# ls /sys/kernel/debug/kho /sys/kernel/debug/kho/out /sys/kernel/debug/kho/out/sub_fdts
/sys/kernel/debug/kho:
out
/sys/kernel/debug/kho/out:
fdt           scratch_len   scratch_phys  sub_fdts
/sys/kernel/debug/kho/out/sub_fdts:
kexec-metadata  memblock
# cat /sys/kernel/debug/kho/out/scratch_phys /sys/kernel/debug/kho/out/scratch_len
0x2f800000
0x3cc00000
0x24400000
0xc800000
0x0
0xb400000
# kexec -s -l /k2 --initrd=/initrd.cpio.gz \
    --command-line="console=ttyS0 quiet panic=-1 test=khotest stage=2 kho=on reserve_mem=8M:4096:testres"
# cat /sys/kernel/kexec_loaded
1
# kexec -e
```

The second kernel's log and debugfs show the handover:

```text
[    0.000000] KHO: found kexec handover data.
[    0.007823] Revived memory reservation 'testres' from KHO
[    0.041364] KHO: exec from: 7.3.7-kexec (count 1)
# ls -R /sys/kernel/debug/kho/in
/sys/kernel/debug/kho/in:
fdt
sub_fdts
/sys/kernel/debug/kho/in/sub_fdts:
memblock
```

What worked, and what we learned:

- **The handover works** with the stock `kexec -s` from kexec-tools 2.0.32. No special tool is
  needed: the kernel adds the KHO FDT to the image.
- **The kexec metadata** (`KHO: exec from: <release> (count N)`) records which kernel kexeced into
  this one and how many kexecs happened since the last cold boot. This helps with bugs that only
  appear after a specific kernel transition.
- **The scratch regions are large by default.** With 1 GiB of guest RAM and no `kho_scratch=`, the
  first kernel reported `Memory: 550804K/1048056K available (... 491628K reserved ...)`, compared
  with `63072K reserved` without `kho=on`. The scratch memory is meant to be usable through CMA, but
  on a small guest you should still size it explicitly with `kho_scratch=`.
- **Without LIVEUPDATE we could not test sessions or memfd preservation.** That needs a kernel built
  with `configs/fragments/kho.config` and a userspace test (the kernel's own
  `tools/testing/selftests/liveupdate/` contains `luo_kexec_simple.c` and a `vmtest.sh` that runs it in
  QEMU).

> **Tip:** The kernel tree has a self-contained KHO test: `tools/testing/selftests/kho/vmtest.sh`
> builds a kernel with `TEST_KEXEC_HANDOVER`, boots it in QEMU, kexecs with KHO, and checks for
> "KHO restore succeeded" on the console. It is a good starting point for a CI job (Chapter 12).

## 11.4 kexec Jump and Hibernation: a Short History

`CONFIG_KEXEC_JUMP` ("Jump between original kernel and kexeced kernel", depends on `KEXEC` and
`HIBERNATION`) was merged in Linux 2.6.26 (2008). With `kexec --load-preserve-context`, the first
kernel loads a second one without destroying itself, jumps into it, and the second kernel can jump
back (`--load-jump-back-helper`), with device state saved and restored as for hibernation. The goal
was "kexec-based hibernation": a separate, small kernel would write the hibernation image, keeping
that code out of the main kernel. In-kernel swsusp (`Documentation/power/swsusp.rst`) stayed the
standard method, and kexec jump remained a niche feature. It is used for firmware calls in physical
mode and in a few test setups. kexec-tools refuses `--load-preserve-context` with
`kexec_file_load`. Our test kernel has it enabled, and `scripts/kexec-qemu-test.sh --mode jump`
exercises it, but on Linux 7.3.7 with kexec-tools 2.0.32 the test **fails**. Kernel A loads B with
`kexec -c --load-preserve-context` (kexec-tools requires `--mem-max`, and the kernel refuses a load
larger than half of RAM, so the script uses a quarter) and jumps into it, but B cannot load the
jump-back helper: `load jump back kernel failed: Cannot allocate memory`, with `kexec: Could not
allocate control_code_buffer` in B's log. kexec-tools passes the helper as a single zero-length
segment, and `kimage_is_destination_range()` computes its end as `mstart + memsz - 1`, which wraps
around to cover all of memory, so no control page can be allocated. A scratch helper that passed a
one-page segment loaded fine, and B's `kexec -e` froze tasks and jumped, but A never resumed, with KVM
or TCG and with one or two vCPUs. Whether that last step is a kernel bug or a QEMU limitation was not
determined. Section 5.13 shows the load step by hand.

KHO and LUO revisit the same problem from the other side. Instead of keeping the old kernel alive,
they hand selected state to the new one.

## 11.5 Comparison: kexec, Livepatch, Ksplice, Soft-Reboot and Cold Reboot

| Method | What changes | Downtime | Hardware reset | Process state kept | Typical use | Limits |
|---|---|---|---|---|---|---|
| Cold reboot | Everything: firmware, kernel, userspace | Minutes on servers | Yes | No | Firmware and microcode updates, stuck devices | Slow POST |
| kexec reboot (`systemctl kexec`) | Kernel and userspace | Seconds plus service restarts | No | No | Kernel updates, fast maintenance reboots | Drivers must shut down cleanly; lockdown needs `kexec -s` and signed images |
| kexec with KHO/LUO (live update) | Kernel; selected memory and file descriptors survive | VM pause, aimed at seconds or less | No | Only what LUO preserves (memfd in 7.3.7) | Hypervisor hosts | Experimental; device preservation still proposed |
| Livepatch (kpatch, SUSE Live Patching, Canonical Livepatch) | Individual kernel functions | None | No | Yes | Urgent security fixes | Not every change can be patched; the kernel version string stays the same; schedule a real update later |
| Ksplice (Oracle) | Individual functions, plus some data | None | No | Yes | Oracle Linux | Commercial, Oracle kernels |
| systemd soft-reboot | Userspace only (`systemctl soft-reboot`) | Seconds | No | No (except the file descriptor store) | Updates of the root file system or image | The kernel does not change |

: Table 11.3: Ways to change or restart a kernel

For livepatch internals, building patches with `kpatch-build`, and how livepatching fits in a hardened
update policy, see the companion guide (Chapter 21, "Kernel Hardening", Section 21.15 "Keeping a
Hardened Kernel Patched"). The kernel's own documentation is `Documentation/livepatch/`.

kexec and livepatch work together. A livepatch closes the window until the next maintenance slot, and a
kexec reboot during that slot moves the host to the fixed kernel without a long firmware POST.

## 11.6 Developer Workflows

For kernel developers, kexec turns "boot a new build on real hardware" from minutes into seconds:

- **Fast iteration on hardware.** Build on a fast machine, copy `bzImage` (and an initramfs, or use
  `--reuse-cmdline` with a built-in root driver) to the test box, then run `kexec -s -l bzImage
  --reuse-cmdline` and `systemctl kexec`. The test box never goes through its POST.
- **Bisecting.** `git bisect run` with a script that builds, kexecs and tests each candidate is
  covered in Section 12.7, with a sequence diagram.
- **Kernel CI.** Test labs (KernelCI, vendor labs) boot candidate kernels on boards through
  firmware, network boot or kexec from a known-good "lab kernel". The QEMU-based test of Chapter 12
  is the cheap first stage of such a pipeline.
- **Debugging kexec itself.** Use `kexec -d` (debug output from kexec-tools), the kernel's
  `kexec_file` debug output (`kexec -s -d` enables the kernel side through the `KEXEC_FILE_DEBUG`
  flag on recent kernels), and `earlycon` in the new kernel's command line (Chapter 13).

> **Tip:** Keep the "known-good" kernel loaded as a crash kernel (`kexec -p`) while you test new
> kernels with `kexec -l`. If the new kernel panics early, the system falls back to a kdump kernel
> instead of hanging (Chapter 8).

## 11.7 Cloud and Virtualization

kexec inside a virtual machine works well, because virtual devices are designed to be reset by
their drivers:

- **virtio** devices (virtio-net, virtio-blk, virtio-scsi, virtio-console) have a well-defined
  reset in the virtio specification, and their Linux drivers reset them at shutdown and probe. All
  our QEMU tests used them, or legacy emulated devices, without problems.
- **Emulated devices** (e1000, AHCI, 8250 UART) are equally safe.
- **Paravirtual clocks** (kvm-clock, Hyper-V, Xen) are set up again by the new kernel.

The difficult cases are:

- **Passthrough devices** (VFIO, SR-IOV virtual functions, GPUs). The guest kexec does not reset
  the physical device, and the hypervisor cannot know that the guest kernel changed. A device that
  is still doing DMA into memory that the new kernel reuses corrupts that memory. Unbind the driver
  before the kexec, or prefer a full VM reset.
- **Confidential VMs** (AMD SEV-SNP, Intel TDX). kexec support for SNP and TDX guests arrived in
  recent kernels and depends on the hypervisor and firmware. Memory must be converted back from
  "private" to "shared" or the reverse during the handoff. Check your kernel and provider before
  relying on it.
- **Cloud images with Secure Boot or lockdown** need `kexec -s` and a kernel signed by a key the
  running kernel trusts (Chapter 9).
- **Xen.** In a Xen dom0, kexec goes through the hypervisor (`kexec_load` hypercalls). kexec-tools
  detects Xen and forces the classic syscall: its source disables `kexec_file_load` when
  `xen_present()` is true.

Cloud providers do not need kexec to restart a VM quickly, because a VM reset is already fast
(Table 11.1, SeaBIOS rows). In the cloud, kexec is most useful for kdump inside the guest (Chapter 8)
and for reinstall or rescue tools (Section 10.11).

## 11.8 Embedded Systems

Embedded Linux devices use kexec in three ways:

- **Recovery kernel to main kernel.** A small, rarely updated recovery kernel and initramfs boot
  first (from the boot loader). They check and possibly update the main system, then kexec into the
  main kernel. The recovery kernel acts as a second-stage boot loader with full Linux drivers, as in
  LinuxBoot.
- **A/B updates.** Tools such as RAUC, SWUpdate and Mender write the new image to the inactive slot
  and switch the boot loader's slot variable. After the update, kexec can boot the new slot
  immediately, as long as the system then confirms the boot. If the boot loader's "boot count" or
  "try" logic must run for rollback to work, do a real reboot instead. A kexec bypasses U-Boot's
  `bootcount` and similar counters.
- **kdump on devices with enough RAM** (128 MiB and more) for field crash reports.

On arm64 and other device-tree platforms, kexec-tools passes the running system's DTB by default.
Pass `--dtb` explicitly when the new kernel needs a different one (Chapter 5 and Section 13.3).
U-Boot's own network and storage drivers are often enough for production boots. kexec helps when the
update logic needs Linux features such as TLS, a modern file system or dm-verity before it decides
what to boot.

> **Kernel documentation:** [KHO usage](https://docs.kernel.org/admin-guide/mm/kho.html), [Kexec Handover](https://docs.kernel.org/core-api/kho/index.html), [Live Update Orchestrator](https://docs.kernel.org/core-api/liveupdate.html), [Live Update uAPI](https://docs.kernel.org/userspace-api/liveupdate.html), [memfd preservation](https://docs.kernel.org/mm/memfd_preservation.html), [livepatch](https://docs.kernel.org/livepatch/livepatch.html). See Annex E.


# 12. Testing kexec and kdump in QEMU and CI

kexec bugs are hard to debug on real hardware. When something goes wrong, the screen stays black,
the serial console is silent, and you wait minutes for the firmware. A virtual machine removes all
three problems: the console is a file, the "firmware" takes a fraction of a second, and a crash costs
nothing. This chapter shows how the repository's test script works, the equivalent runs we
performed for this guide, a test matrix, CI configurations, the arm64 case, bisecting, and the checks
to run after every kexec reboot.

> **Warning:** Never run kexec tests on your workstation or on a CI runner's host kernel. A wrong
> `kexec -e` replaces the running kernel immediately: no shutdown, no unmount, no sync of
> unwritten data. Every command in this chapter runs inside a QEMU guest.

## 12.1 How scripts/kexec-qemu-test.sh Works

`scripts/kexec-qemu-test.sh` (Annex A) automates the whole test. Its synopsis is
`kexec-qemu-test.sh --kernel A [options]`, with these options:

| Option | Meaning |
|---|---|
| `-k`, `--kernel A` | First kernel (x86_64 bzImage or arm64 `Image`); required |
| `-K`, `--second-kernel B` | Kernel loaded with kexec; defaults to A |
| `-M`, `--mode MODE` | `kexec` (the default), `kdump`, `jump` or `all` |
| `-s`, `--file` | Load with `kexec_file_load` (`kexec -s`) |
| `-c`, `--classic` | Load with `kexec_load` (`kexec -c`) |
| `-x`, `--kexec BIN` | Statically linked kexec for the guest architecture (default: `kexec` from `PATH`, if static); `vmcore-dmesg` is taken from the same directory |
| `-b`, `--busybox PATH` | Statically linked BusyBox for the guest architecture (default: `busybox` from `PATH`, if static) |
| `-a`, `--arch ARCH` | `x86_64` (the default) or `arm64` (TCG on x86 hosts) |
| `-C`, `--crashkernel SIZE` | `crashkernel=` reservation in kdump mode (default 128M on x86_64, 256M on arm64) |
| `-S`, `--save-vmcore FILE` | In kdump mode, copy `/proc/vmcore` out of the guest through a raw virtio disk |
| `-A`, `--append ARGS` | Extra command-line arguments for both kernels |
| `-m`, `--memory MB` | Guest memory (default 1024) |
| `-p`, `--cpus N` | Guest CPUs (default 2) |
| `-t`, `--timeout SEC` | Timeout per mode (default 120) |
| `--no-kvm` | Force TCG emulation |
| `-l`, `--log FILE` | Keep the serial log; with `--mode all`, `FILE.kexec`, `FILE.kdump` and `FILE.jump` |

: Table 12.1: Options of scripts/kexec-qemu-test.sh

The modes:

- `kexec` boots A, loads B with `kexec -l` (plus `-s` or `-c` if requested), checks
  `/sys/kernel/kexec_loaded`, and runs `kexec -e`. B reports its release, its command line and a
  marker that A passed to it.
- `kdump` boots A with `crashkernel=SIZE`, loads B as the panic kernel with `kexec -p ... irqpoll
  nr_cpus=1 reset_devices`, checks `/sys/kernel/kexec_crash_loaded`, and crashes A with sysrq-c.
  The capture kernel checks `/proc/vmcore` and runs `vmcore-dmesg` on it.
- `jump` tests `KEXEC_JUMP` (x86 only, always with `-c`). It fails on 7.3.7 with kexec-tools 2.0.32
  (Section 11.4), so it is useful mainly to check whether a newer kernel fixes it.
- `all` runs every mode, one QEMU run each (on arm64: kexec and kdump).

Without `--file` or `--classic`, kexec-tools 2.0.32 decides: its default, `-a`, tries
`kexec_file_load` first and falls back to `kexec_load`. The `--kexec` binary must be **statically
linked**, because the test initramfs contains no C library; `scripts/kexec-tools-build.sh --static`
builds one.

The script prints PASS or FAIL per mode, with timings, and exits with 0 when every requested mode
passed, 1 when a mode failed (or the setup failed), and 2 on a usage error, so it can be called
directly from CI. With `--mode all` on 7.3.7 the exit status is therefore 1, because of the jump
mode: in CI, run the modes you need one by one.

![Figure 12.1: What scripts/kexec-qemu-test.sh does in kexec and kdump modes](diagrams/ch12-qemu-test-seq.svg)

Figure 12.1 shows the mechanism. The host builds a BusyBox initramfs that contains the static
`kexec`, `vmcore-dmesg`, the second kernel and a small stage-2 initramfs. The same `/init` script
runs in both kernels and finds its role from a stage marker on the kernel command line. The host only
reads the serial console. It looks for the markers printed by each stage and measures the time
between them.

Typical calls:

```sh
# kexec A -> A with kexec_file_load, 120 s timeout, keep the log
scripts/kexec-qemu-test.sh -k build/arch/x86/boot/bzImage -M kexec --file \
    -x kt-root/usr/sbin/kexec -t 120 -l kexec.log

# kdump with the classic syscall, a 160 MiB reservation, an extra parameter for both
# kernels, and the vmcore saved on the host
scripts/kexec-qemu-test.sh -k bzImage -M kdump --classic -x ./kexec -C 160M \
    -A "loglevel=7" -S /tmp/vmcore

# kexec from an old kernel into a new one, 2 GiB guest, without KVM
scripts/kexec-qemu-test.sh -k old/bzImage -K new/bzImage -M kexec -x ./kexec -m 2048 --no-kvm -t 600
```

`--save-vmcore` writes the dump to a file that you can analyze on the host with `vmcore-dmesg`,
`makedumpfile` or `crash` (Section 8.6). In a real run it produced a 981 MB ELF core file, which
`makedumpfile -c -d 31` reduced to 54 MB in about one second.

## 12.2 The Same Tests, Run by Hand

The runs behind this guide used the same technique as the script. The kernel was the shared
`7.3.7-kexec` test kernel, the kexec binary the static kexec-tools 2.0.32 build, and the guest a
QEMU 6.2 KVM guest. The init script is the one shown in Section 11.1, extended with one `case`
branch per test. A one-line wrapper started QEMU and timestamped the serial output:

```sh
timeout 60 qemu-system-x86_64 -enable-kvm -cpu host -m 1G -smp 2 -nographic -nodefaults \
  -serial stdio -no-reboot -kernel bzImage -initrd outer.cpio.gz \
  -append "console=ttyS0 panic=-1 test=kdump crashkernel=256M" \
  | perl -MTime::HiRes=time -ne 'BEGIN{$|=1;$t0=time} printf("[%8.3f] %s", time-$t0, $_)'
```

`-no-reboot` turns the final `poweroff -f` or a panic into a QEMU exit, so a test never loops.

**kexec test (pass).** The shared smoke test loaded a second kernel with `kexec -l ...
--command-line="console=ttyS0 panic=-1 stage=2"`, read `1` from `/sys/kernel/kexec_loaded`, and the
second kernel printed its new command line after `kexec -e`. The timing runs of Section 11.1 repeated
this 8 or 9 times per configuration, with `-c`, `-s` and `-c -i`.

**kdump test (pass).** The relevant part of the serial log (guest commands shown with the root
prompt):

```text
[    0.003204] crashkernel reserved: 0x000000002d000000 - 0x000000003d000000 (256 MB)
# cat /sys/kernel/kexec_crash_size
268435456
# grep -i crash /proc/iomem
  2d000000-3cffffff : Crash kernel
# kexec -s -p /k2 --initrd=/initrd.cpio.gz \
    --command-line="console=ttyS0 test=kdump stage=2 irqpoll nr_cpus=1 reset_devices"
# echo c > /proc/sysrq-trigger
[    0.560198] sysrq: Trigger a crash
[    0.560201] Kernel panic - not syncing: sysrq triggered crash
[    0.000000] Command line: elfcorehdr=0x2d000000 console=ttyS0 test=kdump stage=2 irqpoll nr_cpus=1 reset_devices
# ls -l /proc/vmcore
-r--------    1 0        0        846827520 Dec  5 14:48 /proc/vmcore
```

The capture kernel received an `elfcorehdr=` parameter added by the kernel (with `kexec_file_load`),
and exposed an 808 MiB `/proc/vmcore` (the crashed kernel's memory as an ELF core file).

**Lockdown test (pass).** A boot with `lockdown=integrity` refused unsigned images with every load
method, then accepted the same kernel signed with `sbsign` and the kernel's build key, and booted it
(Section 13.4 shows the transcript).

**KHO test (pass).** Section 11.3.4.

**The script itself.** On the same test kernel, `kexec-qemu-test.sh -M all` reported
`kexec=PASS kdump=PASS jump=FAIL` and exited with 1 (the jump failure of Section 11.4). With the
defconfig kernel, which has no `KEXEC_FILE`, `--file` failed clearly (`kexec: syscall kexec_file_load
not available.`, reported as "syscall missing in kernel A") and `--classic` passed. Kernel A with
`KEXEC_FILE` also kexeced into the defconfig kernel B with `--file`: the system call used is the
running kernel's, not the target's.

## 12.3 A Test Matrix

A kexec change (new kernel version, new config, new kexec-tools, new distribution release) should be
tested across the dimensions that change the code path. Not every combination is needed: test each
row at least once, and the common ones (marked "core") on every change.

| Dimension | Values | Why it matters | Core? |
|---|---|---|---|
| Architecture | x86_64; arm64; ppc64le, s390x, riscv64 if you ship them | Each has its own `machine_kexec` and purgatory or relocation code (Chapter 7) | x86_64 and arm64 |
| Mode | kexec (`-l`/`-e`), kdump (`-p`, panic), kexec jump (fails on 7.3.7, Section 11.4) | Different kernel paths: `kernel_kexec()` versus `__crash_kexec()` | kexec and kdump |
| Syscall | `-s` (kexec_file_load), `-c` (kexec_load), default `-a` | Different loaders: in-kernel image parsing versus kexec-tools' own | `-s` and `-c` |
| Firmware | SeaBIOS (BIOS), OVMF (UEFI) | EFI runtime services, memory map and `setup_data` handling | Both on x86_64 |
| Lockdown | none, `lockdown=integrity`, `lockdown=confidentiality` | Unsigned images refused; `kexec_load` refused (Chapter 9) | none and integrity |
| Signatures | unsigned, signed with a trusted key, signed with an unknown key, `KEXEC_SIG_FORCE` | The error paths of `kimage_validate_signature()` | Signed and unsigned |
| Initrd | none, small, large (about 100 MiB), compressed with zstd or xz | Memory placement, `crashkernel=` sizing, decompression | Small and large |
| Command line | `--reuse-cmdline`, `--append`, `--command-line` | Which parameters reach the new kernel | One of each |
| Memory | 512 MiB, 4 GiB, more than 4 GiB | `crashkernel=` high/low placement, 64-bit loading | 1 and 4 GiB |
| CPUs | 1, several; CPU hotplug during the test | Offlining CPUs at kexec time; `CRASH_HOTPLUG` | 2 |
| KHO | `kho=on` with a `reserve_mem` region; LUO sessions | Handover FDT, scratch regions | When KHO is enabled |

: Table 12.2: Test matrix for kexec and kdump

## 12.4 Running the Tests in CI

![Figure 12.2: A CI pipeline for kexec and kdump tests](diagrams/ch12-ci-pipeline.svg)

Figure 12.2 shows a pipeline: prepare the runner, build kexec-tools and the kernel in parallel (with
caches), build the test initramfs, run the QEMU tests, and publish the serial logs. The kernel build
itself is covered in the companion guide (Chapter 22, "Reproducible Builds, CI and Build
Acceleration", Section 22.5). Below, only the kexec-specific parts are shown.

### 12.4.1 KVM on GitHub-hosted runners

GitHub's standard Linux runners expose `/dev/kvm`, but the device is not accessible to the runner
user by default. GitHub's changelog (April 2024, "hardware accelerated Android virtualization")
documents a udev rule that makes it accessible. The exact runner behavior may change, so the
workflow below checks for KVM and falls back to TCG:

```yaml
# .github/workflows/kexec-qemu.yml
name: kexec-qemu
on: [push, pull_request]
jobs:
  qemu-test:
    runs-on: ubuntu-24.04
    timeout-minutes: 90
    steps:
      - uses: actions/checkout@v4
      - name: Enable KVM for the runner user
        run: |
          echo 'KERNEL=="kvm", GROUP="kvm", MODE="0666", OPTIONS+="static_node=kvm"' \
            | sudo tee /etc/udev/rules.d/99-kvm4all.rules
          sudo udevadm control --reload-rules
          sudo udevadm trigger --name-match=kvm
          ls -l /dev/kvm || echo "no KVM: tests will use TCG and need a longer timeout"
      - name: Install dependencies
        run: |
          sudo apt-get update
          sudo apt-get install -y qemu-system-x86 busybox-static build-essential bc bison flex \
            libssl-dev libelf-dev gnupg curl xz-utils cpio
      - name: Cache kernel build
        uses: actions/cache@v4
        with:
          path: build
          key: kernel-${{ hashFiles('configs/fragments/*.config') }}-7.3.7
      - name: Build static kexec-tools (verified)
        run: scripts/kexec-tools-build.sh --version 2.0.32 --static --prefix /usr --destdir "$PWD/kt-root"
      - name: Build the kernel
        run: |
          test -f build/arch/x86/boot/bzImage || {
            curl -sSfLO https://cdn.kernel.org/pub/linux/kernel/v7.x/linux-7.3.7.tar.xz
            tar xf linux-7.3.7.tar.xz
            make -C linux-7.3.7 O="$PWD/build" defconfig
            linux-7.3.7/scripts/kconfig/merge_config.sh -m -O build build/.config \
              configs/fragments/kexec.config configs/fragments/kdump.config
            make -C linux-7.3.7 O="$PWD/build" olddefconfig
            make -C linux-7.3.7 O="$PWD/build" -j"$(nproc)" bzImage
          }
      - name: kexec and kdump tests
        run: |
          # the script uses KVM when /dev/kvm is usable, TCG otherwise
          for mode in kexec kdump; do           # jump fails on 7.3.7 (Section 11.4)
            scripts/kexec-qemu-test.sh -k build/arch/x86/boot/bzImage -M "$mode" \
              -x kt-root/usr/sbin/kexec -t 300 -l "qemu.log.$mode" || exit 1
          done
      - name: Keep the serial logs
        if: always()
        uses: actions/upload-artifact@v4
        with:
          name: qemu-logs
          path: qemu.log*
```

> **Note:** In a real workflow, verify the kernel tarball as well (the companion guide, Chapter 4,
> shows how with `sha256sums.asc` and the kernel.org keys). It is omitted above to keep the example
> short. The cache key should also include the compiler version.

### 12.4.2 GitLab CI

On GitLab, KVM is available only on self-managed runners whose executor passes `/dev/kvm` through
(for example the Docker executor with `devices = ["/dev/kvm"]` in the runner configuration). Shared
SaaS runners usually do not offer it. Tag the job so that it lands on a suitable runner:

```yaml
# .gitlab-ci.yml (excerpt)
stages: [build, test]

kernel:
  stage: build
  image: debian:trixie
  script:
    - apt-get update && apt-get install -y build-essential bc bison flex libssl-dev libelf-dev curl xz-utils
    - curl -sSfLO https://cdn.kernel.org/pub/linux/kernel/v7.x/linux-7.3.7.tar.xz && tar xf linux-7.3.7.tar.xz
    - make -C linux-7.3.7 O=$CI_PROJECT_DIR/build defconfig
    - linux-7.3.7/scripts/kconfig/merge_config.sh -m -O build build/.config configs/fragments/kexec.config configs/fragments/kdump.config
    - make -C linux-7.3.7 O=$CI_PROJECT_DIR/build olddefconfig
    - make -C linux-7.3.7 O=$CI_PROJECT_DIR/build -j$(nproc) bzImage
    - scripts/kexec-tools-build.sh --version 2.0.32 --static --prefix /usr --destdir $CI_PROJECT_DIR/kt-root
  artifacts:
    paths: [build/arch/x86/boot/bzImage, kt-root/usr/sbin/]

qemu-kexec:
  stage: test
  image: debian:trixie
  tags: [kvm]            # a self-managed runner that passes /dev/kvm through
  script:
    - apt-get update && apt-get install -y qemu-system-x86 busybox-static cpio
    - scripts/kexec-qemu-test.sh -k build/arch/x86/boot/bzImage -M kexec -x kt-root/usr/sbin/kexec -t 300 -l qemu.log.kexec
    - scripts/kexec-qemu-test.sh -k build/arch/x86/boot/bzImage -M kdump -x kt-root/usr/sbin/kexec -t 300 -l qemu.log.kdump
  artifacts:
    when: always
    paths: [qemu.log*]
```

## 12.5 Validation Checklist after a kexec Reboot

A kexec reboot that reaches a login prompt is not necessarily a good one. Devices that were not
reset can fail later, and the new kernel may have booted with the wrong command line. Run these
checks after every kexec reboot, by hand or from a systemd unit that runs once at boot:

```sh
uname -r                                   # 1. the expected release?
cat /proc/cmdline                          # 2. the expected parameters (no stale crashkernel=, root= OK)?
cat /proc/sys/kernel/tainted               # 3. 0, or only the taint flags you expect
journalctl -k -b -p err --no-pager         # 4. kernel errors in this boot
dmesg | grep -i -E 'dmar|iommu|AMD-Vi|timeout|reset|firmware|DMA' | head -50   # 5. device trouble
systemctl --failed                         # 6. failed units
lspci -k ; ip -br link ; lsblk             # 7. drivers bound, links up, disks present
systemd-analyze                            # 8. boot time (firmware and loader should be absent or 0)
cat /sys/kernel/kexec_crash_loaded         # 9. kdump re-armed (1) if you use kdump
```

| Check | Good result | If not |
|---|---|---|
| `uname -r` | The new release | The load picked the wrong image: check `--default` selection or BLS entries |
| `/proc/cmdline` | Same parameters as a cold boot | `--reuse-cmdline` copied a one-off parameter, or `--append` was missing |
| Taint | `0`, or known flags (for example `O` for out-of-tree modules) | `W` (a warning happened) or `D` (an oops) need investigation |
| Kernel errors | None new | Compare with a cold boot's log; see Table 13.1 |
| Devices | Same `lspci -k` driver list, links up | Driver did not reset the device; see Section 13.6 |
| Failed units | None | Often a device or a mount that did not come back |
| kdump | `kexec_crash_loaded` is 1 | The kdump service must reload after a kexec boot; check it is enabled |

: Table 12.3: Validation after a kexec reboot

> **Tip:** Save the output of the same commands after a cold boot of the same kernel, and compare
> with `diff`. Differences between "cold" and "kexec" boots of an identical kernel point directly to
> devices or firmware state that kexec did not reset.

## 12.6 arm64 under TCG

On an x86_64 host, arm64 guests run under TCG (full emulation), which is roughly 10 to 50 times slower
than KVM. That is still fast enough for a BusyBox initramfs. The commands below were **not tested** for
this guide (no arm64 kernel was built). They show the usual setup:

```sh
# Cross-build an arm64 kernel (see the companion guide, Chapter 19) and a static arm64 kexec
make ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- O=build-arm64 defconfig
scripts/kconfig/merge_config.sh -m -O build-arm64 build-arm64/.config configs/fragments/kexec.config configs/fragments/kdump.config
make ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- O=build-arm64 olddefconfig
make ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- O=build-arm64 -j8 Image
scripts/kexec-tools-build.sh --version 2.0.32 --static --cross aarch64-linux-gnu- --prefix /usr --destdir "$PWD/kt-arm64"

# Run the test with the repository script (all = kexec and kdump on arm64; it also
# needs a static arm64 BusyBox, given with -b) ...
scripts/kexec-qemu-test.sh -a arm64 -k build-arm64/arch/arm64/boot/Image \
    -x kt-arm64/usr/sbin/kexec -b aarch64/busybox -M all -t 900

# ... or by hand: the "virt" machine with a 64-bit CPU model and UEFI-less direct kernel boot
qemu-system-aarch64 -M virt -cpu max -smp 2 -m 1G -nographic -nodefaults -serial stdio -no-reboot \
    -kernel build-arm64/arch/arm64/boot/Image -initrd test-arm64.cpio.gz \
    -append "console=ttyAMA0 panic=-1 crashkernel=256M"
```

Specific points for arm64:

- The serial console is `ttyAMA0` (PL011) on the `virt` machine, and `earlycon` works without
  arguments because the DTB describes the UART.
- kexec-tools passes the DTB of the running system (`/sys/firmware/fdt`) to the new kernel unless
  you give `--dtb`. With `kexec_file_load`, the kernel builds the DTB itself from its own copy and
  adds `/chosen` properties (command line, initrd, `linux,elfcorehdr` and
  `linux,usable-memory-range` for kdump).
- `-cpu max` enables every architecture feature that QEMU supports. If the test kernel was built for an
  older CPU, `-cpu cortex-a57` gives a more conservative model.
- Allow a timeout of several minutes per mode under TCG. The script's default `crashkernel=` on arm64
  is 256M (`-C` changes it).
- `kexec.config` requests `HIBERNATION` and `KEXEC_JUMP`. arm64 has no `KEXEC_JUMP`, and the fragment's
  comment says to drop both lines on other architectures (Annex C).

## 12.7 Bisecting with kexec

When a regression shows up only on one machine, `git bisect` needs to boot about log2(N) kernels on
that machine. For 10,000 commits that is 14 boots. With kexec, each boot costs the kernel's boot time,
not the firmware's.

![Figure 12.3: git bisect run with a kexec-based test loop](diagrams/ch12-bisect-seq.svg)

Figure 12.3 shows the loop. The developer's machine builds each candidate, a test host (or a QEMU
guest) kexecs into it and runs the reproducer, and the result goes back to `git bisect run`. The
script's exit code is the protocol: 0 means good, 1 to 124 means bad, and 125 means "cannot test,
skip this commit".

```sh
#!/bin/sh
# bisect-kexec.sh - run by "git bisect run" on the build host.
# The test host boots a known-good kernel with "kexec_test_host" on its command line and accepts
# root SSH with a key. Each candidate is kexeced, tested, and the host is then kexeced back by a
# timer in the candidate's initramfs or by the BMC (power cycle) if it hangs.
set -u
HOST=testbox
make O=build olddefconfig >/dev/null && make O=build -j8 bzImage >/dev/null || exit 125
scp -q build/arch/x86/boot/bzImage root@$HOST:/run/cand.bzImage || exit 125
ssh root@$HOST 'kexec -s -l /run/cand.bzImage --reuse-cmdline && systemctl kexec' || exit 125
sleep 60                                         # boot time of the candidate
if ssh -o ConnectTimeout=10 root@$HOST /usr/local/bin/reproducer; then
    exit 0                                       # good
else
    exit 1                                       # bad (also: the candidate did not come back)
fi
```

```sh
git bisect start v7.4-rc5 v7.3      # bad, then good
git bisect run ./bisect-kexec.sh
```

The kernel's own documentation has a complete bisection guide, `Documentation/admin-guide/
verify-bugs-and-bisect-regressions.rst`, and the companion guide covers bisection in Chapter 17. Two
cautions specific to kexec:

- **The bug may be in the kexec path itself.** If a regression only appears after a kexec (not after
  a cold boot), bisect with cold boots of the test kernel, or with kexec from a fixed older kernel.
  The KHO kexec metadata (`KHO: exec from: ...`, Section 11.3.4) records which kernel kexeced into
  the current one.
- **Signature requirements.** On a locked-down test host, every candidate must be signed with a
  trusted key. Sign them in the script with `sbsign` (Chapter 9), or use a test host without
  Secure Boot.

> **Kernel documentation:** [testing guide](https://docs.kernel.org/dev-tools/testing-overview.html), [kselftest](https://docs.kernel.org/dev-tools/kselftest.html), [gdb kernel debugging](https://docs.kernel.org/process/debugging/gdb-kernel-debugging.html), [bisecting a regression](https://docs.kernel.org/admin-guide/bug-bisect.html), [serial console](https://docs.kernel.org/admin-guide/serial-console.html). See Annex E.


# 13. Troubleshooting

kexec failures fall into three groups, in the order they occur:

- **The load fails.** `kexec -l`, `-s` or `-p` prints an error. These are the easy cases, because
  you get a message and the system keeps running.
- **The execute step fails.** `kexec -e` or `systemctl kexec` refuses to run, or runs and the machine
  never comes back.
- **The new kernel boots, but something is wrong:** missing devices, a black screen, EFI variables
  that cannot be read.

This chapter gives a diagnostic flowchart, a large symptom table, real error messages reproduced in
QEMU, and dedicated sections for kdump and systemd.

## 13.1 A Diagnostic Flowchart

![Figure 13.1: Diagnostic flowchart for kexec failures](diagrams/ch13-diagnostic-flow.svg)

Figure 13.1 goes through the three groups in order. Each question has one main fix. Table 13.1
gives the detailed causes.

## 13.2 Collect the Facts First

Before changing anything, gather the following. Most entries in Table 13.1 can be identified from
this output alone:

```sh
uname -r; cat /proc/cmdline
kexec --version                                     # kexec-tools version (2.0.32 is current)
cat /sys/kernel/kexec_loaded /sys/kernel/kexec_crash_loaded /sys/kernel/kexec_crash_size
cat /proc/sys/kernel/kexec_load_disabled
cat /proc/sys/kernel/kexec_load_limit_reboot /proc/sys/kernel/kexec_load_limit_panic
cat /sys/kernel/security/lockdown                   # [none], integrity or confidentiality
mokutil --sb-state                                  # Secure Boot state, if mokutil is installed
zcat /proc/config.gz 2>/dev/null | grep -E 'KEXEC|CRASH_DUMP|LOCKDOWN'   # or /boot/config-$(uname -r)
grep -i -E 'crash kernel' /proc/iomem               # crashkernel= reservation (as root)
dmesg | grep -i -E 'kexec|crashkernel|lockdown|PEFILE|KHO'
kexec -d -s -l /boot/vmlinuz-NEW --initrd=/boot/initrd.img-NEW --reuse-cmdline   # debug output (-d also sets KEXEC_FILE_DEBUG)
```

The repository script `scripts/kexec-reboot.sh --status` prints most of this, and
`scripts/kdump-check.sh` covers the kdump side with a FIX hint per distribution (Annex A).

## 13.3 Symptom, Cause and Fix

The messages below are real strings. They come from kexec-tools 2.0.32 (`kexec/kexec.c` and the
architecture loaders), from the 7.3.7 kernel tree, or, where noted, from systemd. Section 13.4 shows
several of them reproduced in QEMU.

| Symptom (message) | Likely cause | Fix |
|---|---|---|
| `kexec_load failed: Operation not permitted` (followed by a dump of the segments) | Not root or no `CAP_SYS_BOOT`; `kernel.kexec_load_disabled=1`; `kexec_load_limit_reboot` or `_panic` exhausted; lockdown (any level) forbids `kexec_load` entirely | Check `/proc/sys/kernel/kexec_load_disabled` (it cannot be reset to 0 without a reboot); under lockdown use `kexec -s` with a signed image; check `dmesg` for `Lockdown: kexec:` |
| `kexec_file_load failed: Operation not permitted` | Same permission checks, or lockdown with an image that failed signature verification (the kernel turns the failure into `-EPERM` when not enforcing `KEXEC_SIG_FORCE`) | `dmesg` shows `PEFILE: Unsigned PE binary` and `Lockdown: kexec: kexec of unsigned images is restricted`; sign the image (Chapter 9) |
| `kexec_file_load failed: Key was rejected by service` | Signature present but rejected (`-EKEYREJECTED`): wrong digest, revoked or blacklisted key, or a loader without signature support | Re-sign with a trusted key; check `sbverify --list`; check the `.blacklist` keyring and `dbx` |
| `kexec_file_load failed: Required key not available` | `-ENOKEY`: the signer is in none of the keyrings tried (`.builtin_trusted_keys`, `.secondary_trusted_keys` with `.machine` (MOK), then `.platform` (UEFI db)) | Enroll the certificate with `mokutil --import` (companion guide, Chapter 15), or sign with the distribution key; `keyctl show %:.platform` lists the platform keys |
| `kexec_file_load failed: No data available` and `Enforced kernel signature verification failed (-61)` in `dmesg` | `KEXEC_SIG_FORCE` (or IMA appraisal) and an unsigned image (`-ENODATA`) | Sign the image; distribution kernels are already signed |
| `Cannot determine the file type of FILE` (often after `Not a PE file`) | The file is not a kernel image that any loader recognizes: wrong path, a compressed `vmlinux`, an empty or truncated file, a UKI with an old kexec-tools | Use `bzImage`/`vmlinuz` (x86), `Image` or `vmlinuz.efi` (arm64); upgrade to kexec-tools 2.0.32 for UKI and zboot images; check `file FILE` |
| `kexec_load failed: Device or resource busy` | Another load is in progress (`kexec_trylock()` failed), for example a kdump service reloading after a CPU or memory hotplug event at the same time | Wait and retry; serialize your scripts with the kdump service |
| `Nothing has been loaded!` | `kexec -e` without a prior successful load, or the load was undone by `kexec -u` or by another tool | Load first; check `/sys/kernel/kexec_loaded` |
| `Memory for crashkernel is not reserved` and `Please reserve memory by passing"crashkernel=Y@X" parameter to kernel` | `kexec -p` without a `crashkernel=` reservation | Add `crashkernel=` (Chapter 8) and reboot |
| `kexec_file_load failed: Cannot assign requested address` (with `-s -p`), or `Could not find a free area of memory of 0x... bytes...` and `locate_hole failed` (with `-c`) | The kernel and initrd do not fit: `crashkernel=` too small, or the initrd too large for the available holes | Increase `crashkernel=`; build a smaller capture initramfs (`kdump-capture.config`, dracut `--hostonly`) |
| Hangs after `kexec_core: Starting new kernel` | No console in the new kernel; purgatory SHA-256 mismatch (memory corrupted between load and exec; the x86 purgatory loops forever); a device doing DMA into the new kernel's memory; wrong entry point with `-c` and an unusual image | Add `earlycon` or `earlyprintk=serial,ttyS0,115200` and `console=ttyS0,115200`; load immediately before exec; unbind DMA-heavy drivers; try the other syscall (`-s` or `-c`) |
| No output at all from the new kernel | `console=` missing from the new command line (`--command-line` replaced it), or the console is on a device that needs a driver not built in | Use `--reuse-cmdline` or `--append`; add `earlycon` (arm64, RISC-V, x86 with ACPI SPCR) or `earlyprintk=` (x86) |
| Black screen after kexec, system otherwise alive (SSH works) | The GPU was not reset: the DRM driver of the new kernel cannot reinitialize a device that the old one left running; EFI framebuffer (`efifb`, `simpledrm`) information is stale | Use the serial console or SSH; try `nomodeset` to stay on the firmware framebuffer, or unload the GPU driver before kexec; proprietary drivers often do not support kexec |
| Devices missing or failing after kexec (NIC down, NVMe timeouts, `DMAR` or `AMD-Vi` faults) | A driver without a working `shutdown()` callback; the device still DMAs or raises interrupts; IOMMU tables left by the old kernel | Add `reset_devices` (drivers that honor it do a full reset); unbind the driver before kexec (`echo DEVICE > /sys/bus/pci/drivers/DRIVER/unbind`); update firmware; report the driver bug |
| EFI runtime services missing (`efivarfs` empty, `efibootmgr` fails) after `kexec -c` | With `kexec_load`, the new kernel needs the EFI runtime memory map exported by the old one (`/sys/firmware/efi/runtime-map`, `CONFIG_EFI_RUNTIME_MAP`) | Enable `EFI_RUNTIME_MAP` in the old kernel or use `kexec -s`; as a test, `efi=noruntime` tells you whether EFI is the problem |
| New kernel crashes early, only after kexec, at random addresses | KASLR placement overlapping memory still in use (rare); a memory corruption bug in the old kernel | Test with `nokaslr`; compare with a cold boot; on 7.x with KHO, the `KHO: exec from:` line names the previous kernel |
| Load fails or the new kernel panics in the initramfs: `Initramfs unpacking failed` or out of memory | Initrd too big for the target (common for kdump), or compression not built into the new kernel | Use host-only initramfs generation; enable the compressor (companion guide, Annex D) |
| arm64: `kexec: Invalid 2nd device tree.` or `kexec: Error: dtb too big.`; the new kernel lacks devices | Wrong `--dtb`, a DTB for another board, or a DTB too large for its slot | Omit `--dtb` to reuse `/sys/firmware/fdt`, or pass the DTB matching the new kernel; with `-s` the kernel builds the DTB itself |
| Xen dom0: `kexec_file_load` options ignored; `failed to open xen control interface.` | Under Xen, kexec goes through the hypervisor; kexec-tools forces the classic path and needs `libxenctrl` support | Build kexec-tools with Xen support; load the dom0 crash kernel through the Xen interface; see the Xen documentation |
| Writing 0 to `kexec_load_disabled` fails: `write error: Invalid argument` | The switch is one-way by design | Reboot (cold or kexec with an already loaded image) |
| kdump: `crashkernel reservation failed - memory is in use.` or `cannot allocate crashkernel (size:0x...)` at boot | Requested size or address not available | Use `crashkernel=SIZE` without `@`, or the `,high` and `,low` forms; reduce the size; see Chapter 8 |
| kdump: service fails, `/sys/kernel/kexec_crash_loaded` is 0 | Service disabled, initramfs build failed, or Secure Boot requires `kexec -s` and the service uses `-c` | Check the service log; Fedora and RHEL switch automatically (`kdump: Secure Boot is enabled. Using kexec file based syscall.`); Debian and Ubuntu: `kdump-config show` |
| kdump: capture kernel hangs or reboots without saving | Reservation too small (OOM in the capture kernel), a driver failing without `reset_devices`, `nr_cpus=1` missing on large systems, dump target unreachable | Increase `crashkernel=`; keep `irqpoll nr_cpus=1 reset_devices`; test with `kdumpctl test` or `kdump-check.sh --test --yes` in a maintenance window |
| systemd: `No kexec kernel loaded and autodetection failed.` | `systemctl kexec` found nothing loaded and could not find a default BLS entry | Load the kernel first (`kexec -l` or `kexec-reboot.sh --load-only`), then `systemctl kexec` |
| systemd: `Cannot automatically load kernel: ESP partition mount point not found.` | No mounted ESP or XBOOTLDR with BLS entries (common on BIOS systems and GRUB-only layouts) | Same: load explicitly; or mount the ESP at `/efi` or `/boot` |
| systemd: `No boot loader entry suitable as default, refusing to guess.` | Several BLS entries and no default (`bootctl set-default`) | Set a default entry with `bootctl set-default`, or load explicitly |

: Table 13.1: kexec troubleshooting: symptom, cause and fix

> **Note:** The systemd messages above come from systemd's `systemctl kexec` code path and were
> collected from distribution bug reports and forum threads. Their wording can differ slightly
> between systemd versions.

## 13.4 Errors Reproduced in QEMU

The transcripts below were produced in a QEMU/KVM guest running the shared `7.3.7-kexec` kernel
with the static kexec-tools 2.0.32. The commands ran from the test initramfs as root. Only the
relevant lines are kept.

**Execute without a load, unknown file, missing reservation:**

```text
# kexec -e
Nothing has been loaded!
# kexec -l /junk --command-line=x
Not a PE file
ERR: optional header is missing
Cannot determine the file type of /junk
# kexec -p /k2 --initrd=/initrd.cpio.gz --command-line=x
Memory for crashkernel is not reserved
Please reserve memory by passing"crashkernel=Y@X" parameter to kernel
Then try to loading kdump kernel
```

`/junk` was 8 KiB of zeros. When we passed a shell script instead, kexec-tools 2.0.32 printed `PE
header offset is not a reasonable value` and then crashed with a segmentation fault (exit status
139). That is harmless, because nothing was loaded, but it shows that the file-type probing does not
handle every bad input gracefully. Check `file` on the image before blaming the kernel.

**The one-way `kexec_load_disabled` switch:**

```text
# echo 1 > /proc/sys/kernel/kexec_load_disabled
# kexec -c -l /k2 --initrd=/initrd.cpio.gz --command-line=x
kexec_load failed: Operation not permitted
entry       = 0x3ffd76b0 flags = 0x3e0000
nr_segments = 5
segment[0].buf   = 0x2147c860
...
# kexec -s -l /k2 --initrd=/initrd.cpio.gz --command-line=x
kexec_file_load failed: Operation not permitted
# echo 0 > /proc/sys/kernel/kexec_load_disabled
sh: write error: Invalid argument
```

**Lockdown, unsigned and signed images.** The kernel was booted with `lockdown=integrity
crashkernel=256M`. A copy of the same `bzImage` was signed on the host with `sbsign --key
certs/signing_key.pem --cert cert.pem`, using the kernel's own build key, which is in
`.builtin_trusted_keys`. `sbverify` reported `Signature verification OK`.

```text
# cat /sys/kernel/security/lockdown
none [integrity] confidentiality
# kexec -c -l /k2 --initrd=/initrd.cpio.gz --command-line=x
kexec_load failed: Operation not permitted
# kexec -l /k2 --initrd=/initrd.cpio.gz --command-line=x
kexec_file_load failed: Operation not permitted
# kexec -s -p /k2 --initrd=/initrd.cpio.gz --command-line=x
kexec_file_load failed: Operation not permitted
# kexec -s -l /k2s --initrd=/initrd.cpio.gz --command-line="console=ttyS0 panic=-1 test=lockdown stage=2 lockdown=integrity"
# cat /sys/kernel/kexec_loaded
1
# dmesg
[    0.915960] Lockdown: kexec: kexec of unsigned images is restricted; see man kernel_lockdown.7
[    0.944458] PEFILE: Unsigned PE binary
[    0.944464] Lockdown: kexec: kexec of unsigned images is restricted; see man kernel_lockdown.7
# kexec -e
[    0.000000] Command line: console=ttyS0 panic=-1 test=lockdown stage=2 lockdown=integrity
[    0.000000] Kernel is locked down from command line; see man kernel_lockdown.7
TEST: signed kernel booted under lockdown=none [integrity] confidentiality
```

Note the second command: without `-s` or `-c`, kexec-tools 2.0.32 tried `kexec_file_load` first
(its `-a` default) and reported that syscall's error. The kernel is built with `KEXEC_SIG` but not
`KEXEC_SIG_FORCE`, so without lockdown the same unsigned image loads normally (and so does an image
signed with an untrusted key, Section 9.4.6). The log shows two `Lockdown: kexec:` lines for three
refused loads: the message is printed with `pr_notice_ratelimited()`, so loads retried in quick
succession do not each leave a line (Section 5.10.2).

**A `crashkernel=` reservation that is too small** (`crashkernel=16M` for a 15 MB kernel plus a
2.5 MB initramfs):

```text
[    0.002349] crashkernel reserved: 0x000000003c000000 - 0x000000003d000000 (16 MB)
# kexec -s -p /k2 --initrd=/initrd.cpio.gz --command-line="console=ttyS0 ..."
kexec_file_load failed: Cannot assign requested address
# kexec -c -p /k2 --initrd=/initrd.cpio.gz --command-line="console=ttyS0 x"
Could not find a free area of memory of 0x2b59000 bytes...
locate_hole failed
```

The two syscalls report the same problem very differently. That is worth knowing when a kdump
service log shows only one of them.

## 13.5 Getting Output from a Silent Kernel

Most "kexec hangs" are really "kexec worked, but the new kernel prints nothing". Before you debug
the handoff, make sure the new kernel has a console as early as possible:

- **x86:** `earlyprintk=serial,ttyS0,115200` (or `earlyprintk=vga` on a VGA text console) plus
  `console=ttyS0,115200`. On ACPI systems with an SPCR table, `earlycon` alone works.
- **arm64 and RISC-V:** `earlycon` (the DTB or ACPI SPCR names the UART) plus `console=ttyAMA0` or the
  board's console.
- **Keep the parameters:** `--reuse-cmdline` copies them from the running kernel, and `--append`
  adds to them. `--command-line` replaces everything, including `console=`.
- **After a successful boot:** `journalctl -k -b -1` shows the previous boot, if the journal is
  persistent. pstore/ramoops (`reserve_mem` plus `ramoops.mem_name=`) can keep the last kernel
  messages across a kexec or a crash.

If there is still nothing, the problem is before the new kernel's first instruction: purgatory or the
relocation code (Chapter 7). On x86 with `kexec_load`, the kexec-tools purgatory can print to a
serial port (`--console-serial`, `--serial=`, `--serial-baud=` options) before the jump, which shows
whether the purgatory ran at all.

## 13.6 Devices after kexec

The firmware normally puts every device in a known state at power-on. With kexec, each device stays as
the old kernel's driver left it. Linux calls each driver's `shutdown()` method in `kernel_kexec()`
(through `device_shutdown()`) before the jump, but:

- some drivers have no `shutdown()` method, or one that only stops part of the device;
- some devices cannot be fully reset by software (certain GPUs, older RAID controllers);
- on kdump, **no** shutdown happens at all: the crashed kernel is not trusted to run driver code.

The tools at your disposal:

- `reset_devices` on the new kernel's command line asks drivers that support it to reset the device
  fully during probe. kdump configurations use it by default.
- **Unbind** the driver before the kexec: `echo 0000:03:00.0 > /sys/bus/pci/drivers/DRIVER/unbind`.
  A clean unbind is often better than the shutdown path.
- **IOMMU:** with an IOMMU, a device that still performs DMA faults instead of corrupting memory.
  You see `DMAR` or `AMD-Vi` fault messages instead of random crashes. That is much easier to debug,
  so keep the IOMMU enabled while testing.
- **Fall back to a cold reboot** for machines with a known-bad device. The update workflow of
  Section 11.2 has that fallback built in.

> **Kernel documentation:** [kernel parameters](https://docs.kernel.org/admin-guide/kernel-parameters.html) (`earlycon`, `ignore_loglevel`), [x86 early printk](https://docs.kernel.org/arch/x86/earlyprintk.html), [x86 IOMMU](https://docs.kernel.org/arch/x86/iommu.html), [ramoops](https://docs.kernel.org/admin-guide/ramoops.html), [dynamic debug](https://docs.kernel.org/admin-guide/dynamic-debug-howto.html), [bug hunting](https://docs.kernel.org/admin-guide/bug-hunting.html). See Annex E.


# 14. References

All links below were checked with `curl` on 2026-12-05, first with a `HEAD` request (`curl -sI`) and
then with a `GET` request that follows redirects. Unless a note says otherwise, the final answer was
HTTP 200. A few sites answer automated clients with 403 or a JavaScript challenge while serving
browsers normally. They are marked "blocks automated checks", and they were verified through a web
search instead.

## 14.1 Kernel Documentation

- kdump (admin guide): <https://docs.kernel.org/admin-guide/kdump/kdump.html>
- VMCOREINFO: <https://docs.kernel.org/admin-guide/kdump/vmcoreinfo.html>
- Kexec HandOver concepts and API: <https://docs.kernel.org/core-api/kho/index.html>
- Kexec HandOver usage: <https://docs.kernel.org/admin-guide/mm/kho.html>
- Live Update Orchestrator: <https://docs.kernel.org/core-api/liveupdate.html>
- Live Update uAPI: <https://docs.kernel.org/userspace-api/liveupdate.html>
- memfd preservation: <https://docs.kernel.org/mm/memfd_preservation.html>
- sysctl `kernel.*` (`kexec_load_disabled`, `kexec_load_limit_panic`, `kexec_load_limit_reboot`):
  <https://docs.kernel.org/admin-guide/sysctl/kernel.html>
- Kernel parameters (`crashkernel=`, `kho=`, `kho_scratch=`, `liveupdate=`, `reset_devices`,
  `earlycon`): <https://docs.kernel.org/admin-guide/kernel-parameters.html>
- Livepatch: <https://docs.kernel.org/livepatch/livepatch.html>
- Bisecting regressions: <https://docs.kernel.org/admin-guide/verify-bugs-and-bisect-regressions.html>
  and <https://www.kernel.org/doc/html/latest/admin-guide/bug-bisect.html>
- Software suspend (background for kexec jump): <https://www.kernel.org/doc/html/latest/power/swsusp.html>
- In the source tree (7.3.7): `Documentation/admin-guide/kdump/`, `Documentation/core-api/kho/`,
  `Documentation/admin-guide/mm/kho.rst`, `kernel/Kconfig.kexec`, `kernel/liveupdate/`,
  `tools/testing/selftests/kho/` and `tools/testing/selftests/liveupdate/`.

## 14.2 kexec-tools, Man Pages and System Calls

- kexec-tools Git repository: <https://git.kernel.org/pub/scm/utils/kernel/kexec/kexec-tools.git/>
- kexec-tools releases (tarballs, `sha256sums.asc`, `.tar.sign`):
  <https://www.kernel.org/pub/linux/utils/kernel/kexec/> (mirror:
  <https://mirrors.edge.kernel.org/pub/linux/utils/kernel/kexec/>)
- kexec(8) on man7.org: <https://man7.org/linux/man-pages/man8/kexec.8.html>
- kexec(8), Debian: <https://manpages.debian.org/testing/kexec-tools/kexec.8.en.html>; Ubuntu 24.04:
  <https://manpages.ubuntu.com/manpages/noble/man8/kexec.8.html>; Arch:
  <https://man.archlinux.org/man/kexec.8>
- kexec_load(2): <https://man7.org/linux/man-pages/man2/kexec_load.2.html>
- kexec_file_load(2): <https://man7.org/linux/man-pages/man2/kexec_file_load.2.html>
  (man7.org documents both system calls on the `kexec_load(2)` page; `kexec_file_load.2` is an alias)
- kernel_lockdown(7): <https://man7.org/linux/man-pages/man7/kernel_lockdown.7.html>
- makedumpfile: <https://github.com/makedumpfile/makedumpfile>
- crash: <https://github.com/crash-utility/crash> and <https://crash-utility.github.io/>

## 14.3 Distribution Documentation

- Debian wiki, kdump: <https://wiki.debian.org/Kdump> (behind a bot challenge: `HEAD` returns 404, a
  normal `GET` returns 200)
- Debian package trackers: <https://tracker.debian.org/pkg/kexec-tools>,
  <https://tracker.debian.org/pkg/pxe-kexec> (shows the removal)
- Ubuntu Server, kernel crash dump:
  <https://documentation.ubuntu.com/server/how-to/software/kernel-crash-dump/> (the old
  `ubuntu.com/server/docs/kernel-crash-dump` URL redirects there)
- Red Hat Enterprise Linux 10, configuring kdump:
  <https://docs.redhat.com/en/documentation/red_hat_enterprise_linux/10/html/managing_monitoring_and_updating_the_kernel/configuring-kdump-on-the-command-line>
  (blocks automated checks: 403 to curl)
- Fedora, kernel crash dump: <https://docs.fedoraproject.org/en-US/quick-docs/kernel-crash-dump/>;
  `kdump-utils` packaging: <https://src.fedoraproject.org/rpms/kdump-utils> and upstream
  <https://github.com/rhkdump/kdump-utils>
- openSUSE, kexec and kdump:
  <https://doc.opensuse.org/documentation/leap/tuning/html/book-tuning/cha-tuning-kexec.html>; SUSE Linux
  Enterprise 16.1, "Using Kexec for Faster Reboots":
  <https://documentation.suse.com/sles/16.1/html/SLES-kexec-rebooting-faster/index.html>; SLES 15 SP6:
  <https://documentation.suse.com/sles/15-SP6/html/SLES-all/cha-tuning-kexec.html>; openSUSE kdump
  tool: <https://github.com/openSUSE/kdump>
- Arch wiki: <https://wiki.archlinux.org/title/Kexec> and <https://wiki.archlinux.org/title/Kdump>
- Gentoo wiki: <https://wiki.gentoo.org/wiki/Kexec> and
  <https://wiki.gentoo.org/wiki/Kernel_Crash_Dumps> (there is no `Kdump` page: 404)
- Alpine package: <https://pkgs.alpinelinux.org/packages?name=kexec-tools> (the Alpine wiki answers
  automated clients with a challenge page)
- Void package template: <https://github.com/void-linux/void-packages/tree/master/srcpkgs/kexec-tools>
- NixOS option `boot.crashDump`: <https://search.nixos.org/options?query=boot.crashDump>

## 14.4 systemd

- systemctl(1) (`kexec`, `soft-reboot`): <https://www.freedesktop.org/software/systemd/man/latest/systemctl.html>
- systemd-kexec.service(8): <https://www.freedesktop.org/software/systemd/man/latest/systemd-kexec.service.html>
- systemd-soft-reboot.service(8): <https://www.freedesktop.org/software/systemd/man/latest/systemd-soft-reboot.service.html>
- kernel-install(8): <https://www.freedesktop.org/software/systemd/man/latest/kernel-install.html>
- systemd.service(5) (`FileDescriptorStorePreserve=`): <https://www.freedesktop.org/software/systemd/man/latest/systemd.service.html>
- File descriptor store: <https://systemd.io/FILE_DESCRIPTOR_STORE/>
- Boot Loader Specification: <https://uapi-group.org/specifications/specs/boot_loader_specification/>

## 14.5 LWN Articles and Blog Posts

- "Reworking kexec for signatures" (2014, kexec_file_load and signed images): <https://lwn.net/Articles/603116/>
- "Kexec handover and the live update orchestrator" (August 2025): <https://lwn.net/Articles/1033364/>
  (LWN rate-limited the first check with 429; a later check returned 200)
- "kexec: introduce Kexec HandOver (KHO)" (patch series posting, 2025): <https://lwn.net/Articles/1017227/>
- "Live Update Orchestrator" (patch series posting): <https://lwn.net/Articles/1039914/>
- "VFIO live update support" (patch series posting): <https://lwn.net/Articles/1042580/>
- "HugeTLB preservation over live update": <https://lwn.net/Articles/1072531/>
- Matthew Garrett, "Subverting security with kexec" (2013): <https://mjg59.dreamwidth.org/28746.html>
  (blocks automated checks: 403 to curl)

## 14.6 Boot Loaders and Network Boot Built on kexec

- Petitboot: <https://github.com/open-power/petitboot>; Raptor's user documentation:
  <https://wiki.raptorcs.com/wiki/Petitboot>
- LinuxBoot: <https://www.linuxboot.org/>, <https://github.com/linuxboot/linuxboot>, board
  configurations: <https://github.com/linuxboot/mainboards>
- u-root: <https://github.com/u-root/u-root>, <https://u-root.org/>; commands:
  <https://github.com/u-root/u-root/tree/main/cmds/core/kexec>,
  <https://github.com/u-root/u-root/tree/main/cmds/boot/pxeboot>,
  <https://github.com/u-root/u-root/tree/main/cmds/exp/localboot>
- Heads: <https://github.com/linuxboot/heads> (redirects from `osresearch/heads`), <https://osresearch.net/>
- coreboot payloads: <https://doc.coreboot.org/payloads.html>
- nmbl proof of concept: <https://copr.fedorainfracloud.org/coprs/mlewando/nmbl-poc/>; Linux Plumbers 2024
  slides: <https://lpc.events/event/18/contributions/1819/attachments/1468/3112/nmbl_plumbers_2024.pdf>
  (`HEAD` returns 400, `GET` returns 200)
- kexec-loader: <https://github.com/solemnwarning/kexec-loader>
- iPXE: <https://ipxe.org/>; netboot.xyz: <https://netboot.xyz/>
- nixos-images (kexec tarballs): <https://github.com/nix-community/nixos-images>; nixos-anywhere:
  <https://github.com/nix-community/nixos-anywhere>
- needrestart: <https://github.com/liske/needrestart>
- Livepatch (Canonical): <https://ubuntu.com/security/livepatch>

## 14.7 CI

- GitHub Actions documentation: <https://docs.github.com/en/actions>
- GitHub changelog, KVM on hosted Linux runners (April 2024):
  <https://github.blog/changelog/2024-04-02-github-actions-hardware-accelerated-android-virtualization-now-available/>
- GitLab CI documentation: <https://docs.gitlab.com/ci/>
- QEMU invocation: <https://www.qemu.org/docs/master/system/invocation.html>

## 14.8 Links from the 2013 Article, Updated

The original article (section 9, "Liens") listed 26 links. Each was checked with the same two
requests. "Alive" means the original URL, or the URL it redirects to, still serves the original
content.

| Original link | Status on 2026-12-05 | Modern replacement |
|---|---|---|
| `kernel.org/pub/linux/kernel/people/geoff/petitboot/kexec-man-11.10.21-g90da2c37.txt` | Alive (200); a 2011 kexec(8) snapshot | kexec(8) on man7.org, or `kexec/kexec.8` in kexec-tools 2.0.32 |
| `manpages.ubuntu.com/manpages/precise/en/man8/kexec.8.html` | Dead (redirect, then 404) | <https://manpages.ubuntu.com/manpages/noble/man8/kexec.8.html> |
| `manpages.ubuntu.com/manpages/precise/en/man8/pxe-kexec.8.html` | Dead (redirect, then 404) | <https://manpages.debian.org/bullseye/pxe-kexec/pxe-kexec.8.en.html> (last Debian release with the package); use u-root `pxeboot` instead |
| `myllynen.fedorapeople.org/pxkxc-0.1.1.tar.gz` | File still served (200), project dead since 2010 | None; see Section 10.8 |
| `doc.fedora-fr.org/wiki/Configuration_d'un_serveur_pour_lancer_des_installations_par_PXE_boot` | Alive (200, French) | iPXE documentation, <https://ipxe.org/> |
| `pxe-kexec.berlios.de` | Dead (host does not answer) | Wayback Machine copy from 2010; u-root `pxeboot` |
| `kernel.org/pub/linux/kernel/people/geoff/petitboot/petitboot.html` | Alive (200), historical page | <https://github.com/open-power/petitboot> |
| `solemnwarning.net/kexec-loader/` | Alive (200) | <https://github.com/solemnwarning/kexec-loader> |
| `solemnwarning.net/kexec-loader/faq` | Alive (200) | Same project |
| `solemnwarning.net/kexec-loader/readme.html` | Alive (200) | Same project |
| `wiki.archlinux.org/index.php/kexec` | Alive (301 to the new URL) | <https://wiki.archlinux.org/title/Kexec> |
| `almesberger.net/cv/papers/ols2k-9.pdf` (Werner Almesberger, bootimg, OLS 2000) | Alive (301 to HTTPS, 200) | Historical background; Chapter 2 |
| `linux-kheops.com/doc/man/manfr/man-html-0.9/man3/exec.3.html` | Unclear: redirects to a JavaScript challenge page | exec(3) on man7.org: <https://man7.org/linux/man-pages/man3/exec.3.html> |
| `web.archive.org/web/20130121033946/http://www.ibm.com/developerworks/linux/library/l-kexec/index.html` | Alive (archived copy, 200) | Chapters 5 and 7 of this guide |
| `archive09.linux.com/feature/1502` | Dead (redirect to linux.com, then 404; no archived copy found) | Chapter 2 of this guide |
| `mjg59.dreamwidth.org/28746.html` | Alive (403 to curl, served to browsers) | Same URL over HTTPS; Chapter 9 |
| `outflux.net/blog/archives/2013/12/10/live-patching-the-kernel/` | Alive (301 to HTTPS, 200) | <https://docs.kernel.org/livepatch/livepatch.html> |
| `turbochaos.blogspot.fr/2013/10/writing-linux-rootkits-301_31.html` | Alive (302 to `.com`, 200) | Chapter 9 (kexec and lockdown) |
| `prefetch.net/blog/index.php/2009/07/06/using-kdump-to-get-core-files-on-fedora-and-centos-hosts/` | Alive (301 to the new path, 200) | Fedora kernel crash dump guide, <https://docs.fedoraproject.org/en-US/quick-docs/kernel-crash-dump/> |
| `solemnwarning.net/kexec-loader/downloads/addmod.sh` | Alive (200) | Same project |
| `github.com/mjg59/kexec-tools/tree/mjg_dummy` | Alive (200) | Historical; signed kexec is now upstream (`kexec_file_load`, `KEXEC_SIG`) |
| `grsecurity.net/~spender/msr32.c` | Alive (200) | Historical; lockdown restricts MSR writes (kernel_lockdown(7)) |
| `xorl.wordpress.com/2010/11/20/grkernsec_hidesym-hide-kernel-symbols/` | Alive (301 to HTTPS, 200) | `kptr_restrict` in the sysctl documentation; companion guide, Annex F |
| `web.archive.org/web/20130116180330/http://lkcd.sourceforge.net/` | Alive (archived copy, 200) | Historical; kdump (Chapter 8) |
| `docs.google.com/file/d/0ByaHyu9Ur1viMm52TFdXTVVNWjg/edit` | Answers 200; content not verifiable without a Google login | None |
| `www-archive.xenproject.org/files/xensummit_santaclara11/aug3/7_DanielK_Kexec_KDump.pdf` | Dead (redirect to xenproject.org, then 404; no archived copy) | Xen documentation; Section 11.7 |

: Table 14.1: Links from the 2013 article, updated

> **Kernel documentation:** [reporting issues](https://docs.kernel.org/admin-guide/reporting-issues.html), [kernel development HOWTO](https://docs.kernel.org/process/howto.html), [submitting patches](https://docs.kernel.org/process/submitting-patches.html). See Annex E.




# Annex A: Repository Scripts

The repository ships four POSIX `sh` scripts in `scripts/`. They follow the conventions of the
companion guide's scripts:

- `set -eu` and no bashisms;
- self-documenting `--help`, printed from the header comment;
- exit status 0 on success, 1 on failure and 2 on a usage error;
- dry runs or explicit `--yes` before any action that changes the system.

All four are clean under `shellcheck`. `make test` runs `tests/selftest.sh`, which exercises them
without root, network or QEMU: it uses a stub `kexec` and a fake `/boot` with a Boot Loader
Specification entry. Every behavior described below was also tested for real in QEMU/KVM guests
running Linux 7.3.7 and a static kexec-tools 2.0.32.

| Script | Purpose | Chapters |
|---|---|---|
| `kexec-reboot.sh` | Choose, preflight, load and optionally execute a kernel with kexec | 5, 6, 9 |
| `kdump-check.sh` | kdump readiness check with distribution-specific fixes and a verdict | 8 |
| `kexec-qemu-test.sh` | kexec, kdump and kexec-jump tests in QEMU, CI friendly | 11, 12 |
| `kexec-tools-build.sh` | Verified download and native, cross or static build of kexec-tools and makedumpfile | 4 |

## A.1 kexec-reboot.sh

`kexec-reboot.sh` turns the manual sequence of Chapter 5 into one command. It works in four steps:

1. **Select a kernel.** It takes `--kernel`, `--release` or `--uki`. With `--default`, it reads Boot
   Loader Specification entries (honoring `loader.conf` and the GRUB `saved_entry`), then tries
   `grubby --default-kernel`, then falls back to the newest installed image.
2. **Find the initramfs.** It follows each distribution's naming scheme:
   - `initrd.img-REL` on Debian;
   - `initramfs-REL.img` on Fedora and Arch;
   - `initrd-REL` on openSUSE;
   - the Gentoo and Alpine variants.
3. **Run the preflight checks:**
   - the running kernel's configuration;
   - the `kexec_load_disabled` and `kexec_load_limit_*` sysctls;
   - lockdown and Secure Boot;
   - the PE signature of the image.

   The script parses the PE file in plain `sh`, so binutils are not required. It then chooses the
   syscall:
   - `-s` under lockdown, with `KEXEC_SIG_FORCE`, with Secure Boot or for a UKI;
   - `-c` for kernels without `KEXEC_FILE` or for an x86_64 ELF `vmlinux`;
   - `-a` otherwise.
4. **Load and, if asked, execute.**
   - The default action is `--load-only`.
   - `--exec --yes` reboots through `systemctl kexec` when PID 1 is systemd, so services stop and
     file systems unmount cleanly.
   - `kexec -e` is used only with `--force-direct`, after a `sync`.

For a UKI, the script reads the command line from the image's `.cmdline` section, because the
kexec-tools UKI loader ignores it (Section 5.12). It also removes the temporary files that loader
leaves in `/tmp`.

![Figure A.1: kexec-reboot.sh flow: select the kernel, preflight, choose kexec -s or -c/-a, load, verify kexec_loaded, then execute through systemctl kexec or a guarded kexec -e](diagrams/annexA-kexec-reboot.svg)

```sh
kexec-reboot.sh --status
kexec-reboot.sh --default -n                     # print the plan only
sudo kexec-reboot.sh --release "$(uname -r)" --append "systemd.unit=rescue.target"
sudo kexec-reboot.sh --uki /efi/EFI/Linux/linux-7.3.7.efi --exec --yes
sudo kexec-reboot.sh --default --exec --yes
```

<!-- include-code: sh ../scripts/kexec-reboot.sh -->

## A.2 kdump-check.sh

`kdump-check.sh` audits a system against Chapter 8. It runs seven groups of checks:

1. the kernel configuration;
2. the `crashkernel=` parameter (every 7.3.7 syntax, including ranges, `,high`/`,low` and `,cma`);
3. the reservation, compared with a recommended size;
4. the capture kernel being loaded, and lockdown;
5. the distribution's kdump service;
6. `makedumpfile` and `crash`, and the free space on the dump target;
7. the panic and SysRq sysctls.

Each line is `PASS`, `WARN`, `FAIL` or `INFO`, followed by `FIX:` commands for the detected
distribution family. The script ends with a `READY` or `NOT READY` verdict and ordered next steps. It
exits 0 when ready and 1 otherwise, so it can gate a deployment.

`--test --yes` crashes the machine on purpose through `/proc/sysrq-trigger` to prove the capture
path. It refuses to run unless it is run as root and the verdict is `READY`, and it waits five
seconds before the crash. Use it only in a maintenance window.

![Figure A.2: kdump-check.sh flow: seven check groups in order, the READY/NOT READY verdict with next steps, and the guarded --test crash](diagrams/annexA-kdump-check.svg)

```sh
kdump-check.sh                       # read-only audit, works as a normal user
kdump-check.sh --target /var/crash --strict
sudo kdump-check.sh --test --yes     # maintenance window only
```

<!-- include-code: sh ../scripts/kdump-check.sh -->

## A.3 kexec-qemu-test.sh

`kexec-qemu-test.sh` is the test bench of Chapter 12. It generates a BusyBox initramfs. That
initramfs contains:

- the static `kexec` and, if present next to it, `vmcore-dmesg`;
- the second kernel;
- a small stage-2 initramfs for the second kernel.

A stage marker on the kernel command line drives one init script through each mode:

- **`kexec`** loads kernel B with `-s`, `-c` or the default, executes it and checks the new command
  line.
- **`kdump`** boots with `crashkernel=`, loads B as the panic kernel and triggers SysRq-c. It then
  checks `/proc/vmcore` and the panic message with `vmcore-dmesg`. `--save-vmcore` copies the dump
  out through a virtio disk.
- **`jump`** exercises kexec jump, which fails on 7.3.7 in QEMU (Sections 5.13 and 11.4).

The script parses the serial console, prints `PASS` or `FAIL` with timings, and never runs kexec on
the host. It uses KVM when it is available (`--no-kvm` forces TCG). Its options are listed in
Table 12.1.

![Figure A.3: kexec-qemu-test.sh in kdump mode, from QEMU start through kexec -p, sysrq-c and the capture kernel to the PASS/FAIL verdict](diagrams/annexA-kexec-qemu-test.svg)

```sh
kexec-qemu-test.sh -k build/arch/x86/boot/bzImage -x /tmp/kt-root/usr/sbin/kexec -M all
kexec-qemu-test.sh -k bzImage -x kexec -M kdump -C 128M -S /tmp/vmcore
kexec-qemu-test.sh -k new/bzImage -K old/bzImage -x kexec -M kexec --classic -l kexec.log
```

<!-- include-code: sh ../scripts/kexec-qemu-test.sh -->

## A.4 kexec-tools-build.sh

`kexec-tools-build.sh` implements Section 4.2:

1. **Resolve the version.** It finds the latest release, or the one given, on kernel.org.
2. **Verify the download.**
   - `sha256sums.asc` must be signed by the kernel.org autosigner,
     `B8868C80BA62A1FFFAF5FDA9632D3A06589DA6B1`.
   - The decompressed tarball must match the `.tar.sign` by Simon Horman,
     `E27CD9A1F5ACC2FF4BFE7285D7CF64696A374FBE`.
   - Both fingerprints are pinned, and the keys are fetched into a throw-away keyring.
3. **Build and install.** It builds natively, cross (`--cross aarch64-linux-gnu-`) or statically
   (`--static`), then installs to a `--destdir`.

`--makedumpfile` also builds makedumpfile from its GitHub tag. Upstream publishes no signed tarball
or checksums, so the script warns that this download is unverified.

![Figure A.4: kexec-tools-build.sh, from version resolution through checksum and pinned-key signature checks to configure, build and install](diagrams/annexA-kexec-tools-build.svg)

```sh
kexec-tools-build.sh --static --prefix /usr --destdir /tmp/kt-root
kexec-tools-build.sh --version 2.0.32 --cross aarch64-linux-gnu- --static --destdir /tmp/kt-arm64
kexec-tools-build.sh --static --makedumpfile --destdir /tmp/kt-root
```

<!-- include-code: sh ../scripts/kexec-tools-build.sh -->


# Annex B: Distribution Cheat Sheet

This annex collects the per-distribution commands from Chapters 5, 6 and 8 in one place. Commands
are shown without output. Package versions and defaults change between releases, so check the
distribution's documentation (Chapter 14) for your release. The portable alternative on every
distribution is the repository scripts: `scripts/kexec-reboot.sh` for fast reboots and
`scripts/kdump-check.sh` to check kdump readiness (Annex A).

## B.1 Overview

| Distribution | kexec package | Fast-reboot helper | kdump packages and service | Default dump location | Secure Boot handling |
|---|---|---|---|---|---|
| Debian, Ubuntu, Linux Mint | `kexec-tools` | `kexec-load-kernel` (Debian 13 and later) then `systemctl kexec`; on Debian 12 and older, the old `LOAD_KEXEC` mechanism; `coldreboot` skips the kexec in both | `kdump-tools` (Ubuntu: `linux-crashdump`), `kdump-tools.service`, `kdump-config` | `/var/crash/<timestamp>/` | `kdump-config` switches to `kexec -s` when Secure Boot is on |
| Fedora, RHEL, CentOS Stream, AlmaLinux, Rocky | `kexec-tools` | None; `kexec -l` with `grubby` data, then `systemctl kexec` | `kdump-utils` (recent Fedora) or `kexec-tools` (older), `kdump.service`, `kdumpctl` | `/var/crash/<ip>-<date>/vmcore` | `kdumpctl` uses `kexec_file_load` automatically |
| openSUSE, SLES | `kexec-tools` | `kexec-bootloader` then `systemctl kexec` | `kdump`, `kdump.service`, `kdumptool`, YaST module | `/var/crash/<date>/` | Check `/etc/sysconfig/kdump` (`KDUMP_*` options) |
| Gentoo | `sys-apps/kexec-tools` | OpenRC `/etc/init.d/kexec` or systemd `kexec.service` (`kexec-auto-load`) | None packaged; manual setup (Gentoo wiki) | Your choice | Manual: `kexec -s` with signed kernels |
| Arch Linux | `kexec-tools` | None; `systemctl kexec` (autoloads with systemd-boot and BLS) | `makedumpfile` in `extra`; no service, a custom unit | Your choice | Manual |
| Alpine | `kexec-tools` (community) | None | None packaged | Your choice | Manual |
| Void | `kexec-tools` | Load, then `reboot`: runit's shutdown script runs `kexec -e` | None packaged | Your choice | Manual |
| NixOS | `kexec-tools` (`boot.kexec.enable`, on by default) | `systemctl kexec` (the `prepare-kexec` service loads the current system) | `boot.crashDump.enable = true` | Manual from the rescue shell (`/proc/vmcore`) | Manual; Lanzaboote for Secure Boot |

: Table B.1: kexec and kdump by distribution

## B.2 Debian, Ubuntu and Linux Mint

**Install.**

```sh
apt install kexec-tools
apt install kdump-tools makedumpfile crash     # kdump; on Ubuntu, linux-crashdump pulls these in
```

**Fast reboot.** Since kexec-tools 1:2.0.27-1 (Debian 13 "trixie" and later), the package no longer
replaces `reboot`. It provides `kexec-load-kernel`, which loads the kernel named in
`/etc/default/kexec` (`KERNEL_IMAGE`, `INITRD`, `APPEND`) or, with `USE_GRUB_CONFIG="true"`, the GRUB
default entry. Then run `systemctl kexec`:

```sh
kexec-load-kernel && systemctl kexec            # default kernel (Debian 13+, recent Ubuntu: check the package version)
kexec -l /boot/vmlinuz-7.3.7-amd64 --initrd=/boot/initrd.img-7.3.7-amd64 --reuse-cmdline && systemctl kexec
scripts/kexec-reboot.sh --release 7.3.7-amd64 --exec --yes      # portable equivalent
```

`coldreboot` still exists in Debian 13: it creates the flag file `/no-kexec-reboot` (it was
`/tmp/no-kexec-reboot` in 2013), which makes `kexec-load-kernel` skip the load. It matters only when
something calls `kexec-load-kernel` during the shutdown (Section 6.4.2).

Debian 12 "bookworm" and older still have the old behavior: the "handle reboots" debconf question,
`LOAD_KEXEC=true` in `/etc/default/kexec`, and a `kexec-load` init script that loads and executes the
configured kernel during a reboot, which `coldreboot` skips (the behavior described in the 2013
article). On systemd systems the init script no longer does this by itself; use `systemctl kexec`
(Section 6.4.3). Ubuntu 24.04 and later are based on Debian's 1:2.0.27-1; Ubuntu 22.04 and Linux Mint
21 have the old packaging. Check `dpkg -s kexec-tools` and
`/usr/share/doc/kexec-tools/README.Debian`.

**Enable kdump.**

```sh
# kdump-tools adds crashkernel= through /etc/default/grub.d/kdump-tools.cfg
# (Debian 1:1.10.9: crashkernel=512M-:192M); adjust it there, then:
update-grub && reboot
kdump-config show                               # "current state: ready to kdump"
systemctl status kdump-tools
```

Ubuntu 24.10 and later enable kdump by default on amd64, s390x and UEFI arm64 installations.
`USE_KDUMP=0` in `/etc/default/kdump-tools` disables it.

**Test kdump** (in a maintenance window; this crashes the machine):

```sh
sysctl -w kernel.sysrq=1
echo c > /proc/sysrq-trigger                    # or: scripts/kdump-check.sh --test --yes
```

**Dumps** go to `/var/crash/<YYYYMMDDHHMM>/` (`dump.<timestamp>` and `dmesg.<timestamp>`).
`KDUMP_COREDIR` in `/etc/default/kdump-tools` changes the directory; NFS and SSH targets are
supported.

**Secure Boot.** Debian and Ubuntu kernels are signed, so `kexec -s` of a distribution kernel works
under lockdown. `kdump-config` detects Secure Boot and uses `kexec -s -p` automatically. Custom
kernels must be signed with a key enrolled in MOK (companion guide, Chapter 15).

## B.3 Fedora, RHEL, CentOS Stream, AlmaLinux and Rocky Linux

**Install.**

```sh
dnf install kexec-tools
dnf install kdump-utils makedumpfile crash       # recent Fedora split kdump into kdump-utils; on RHEL 9, kexec-tools contains it
```

**Fast reboot.** There is no distribution helper. Use `grubby` to find the default entry:

```sh
K=$(grubby --default-kernel)
I=$(grubby --info="$K" | sed -n 's/^initrd="\(.*\)"/\1/p')
kexec -l "$K" --initrd="$I" --reuse-cmdline && systemctl kexec
scripts/kexec-reboot.sh --default --exec --yes   # same, with preflight checks
```

**Enable kdump.**

```sh
kdumpctl reset-crashkernel        # writes the recommended crashkernel= value to the boot entries
reboot
systemctl enable --now kdump
kdumpctl status
kdumpctl estimate                 # recommended reservation for this machine
```

RHEL's default is `crashkernel=` with ranges, for example `2G-64G:256M,64G-:512M` on x86_64 (see the
RHEL documentation for your release). Configuration lives in `/etc/kdump.conf` (target, `core_collector
makedumpfile -l --message-level 7 -d 31`) and `/etc/sysconfig/kdump`.

**Test kdump:** `kdumpctl test` (recent kdump-utils), or `echo c > /proc/sysrq-trigger`.

**Dumps** go to `/var/crash/<ip>-<YYYY-MM-DD-HH:MM:SS>/vmcore` plus `vmcore-dmesg.txt`.

**Secure Boot.** `kdumpctl` switches to `kexec_file_load` when Secure Boot is enabled; the service log
shows `kdump: Secure Boot is enabled. Using kexec file based syscall.` For fast reboots, use `kexec
-s` with the signed distribution kernels.

## B.4 openSUSE and SUSE Linux Enterprise

**Install.**

```sh
zypper install kexec-tools
zypper install kdump makedumpfile crash
```

**Fast reboot.** SUSE's `kexec-tools` package includes `kexec-bootloader`, which loads the boot
loader's default entry. Then call `systemctl kexec`. SUSE also documents that `systemctl reboot`
performs a kexec reboot whenever a kernel is loaded.

```sh
kexec-bootloader && systemctl kexec
kexec -l /boot/vmlinuz --initrd=/boot/initrd --reuse-cmdline && systemctl kexec   # /boot/vmlinuz is the newest kernel
```

**Enable kdump.**

```sh
yast2 kdump                       # interactive; or:
kdumptool calibrate               # suggested crashkernel= sizes
# add crashkernel=... to GRUB_CMDLINE_LINUX_DEFAULT in /etc/default/grub, then:
grub2-mkconfig -o /boot/grub2/grub.cfg && reboot
systemctl enable --now kdump
```

Configuration is in `/etc/sysconfig/kdump` (`KDUMP_SAVEDIR`, `KDUMP_DUMPLEVEL`, `KDUMP_DUMPFORMAT`).

**Test kdump:** `echo c > /proc/sysrq-trigger`.

**Dumps** go to `/var/crash/<YYYY-MM-DD-HH:MM>/` (`vmcore` and `dmesg.txt`).

**Secure Boot.** SUSE kernels are signed. Check whether your version's kdump uses `kexec -s` when
Secure Boot is on (look for a `KDUMP_*` option for the file-based syscall in `/etc/sysconfig/kdump`).

## B.5 Gentoo

**Install.**

```sh
emerge --ask sys-apps/kexec-tools
```

**Fast reboot.** The ebuild installs an OpenRC service, `/etc/init.d/kexec`, configured in
`/etc/conf.d/kexec` (`BOOTPART`, `KNAME`, `INITRD`, `KPARAM`). On systemd, it installs `kexec.service`,
which runs `kexec-auto-load` with `/etc/kexec.conf`. With the service active, a normal `reboot` ends
in kexec. Touch `/nokexec` for a cold reboot.

```sh
/etc/init.d/kexec start && reboot                 # OpenRC, once
rc-update add kexec default                       # OpenRC, every reboot
systemctl enable --now kexec.service && reboot    # systemd
```

**Enable kdump.** There is no packaged kdump service. Follow the Gentoo wiki page "Kernel Crash
Dumps": build the kernel with `configs/fragments/kdump.config` (Annex C), add `crashkernel=` to the
boot loader, and load the capture kernel at boot from `/etc/local.d/kdump.start` (OpenRC) or a unit
(systemd):

```sh
kexec -s -p /boot/vmlinuz-capture --initrd=/boot/initramfs-capture.img \
      --append="irqpoll nr_cpus=1 reset_devices"
```

makedumpfile is not in the main Gentoo repository at the time of writing; build it with
`scripts/kexec-tools-build.sh --makedumpfile`, or copy `/proc/vmcore` with `cp` from the capture
kernel's initramfs.

**Test:** `echo c > /proc/sysrq-trigger`. **Dumps:** wherever your capture initramfs writes them.

**Secure Boot.** Sign your kernels (companion guide, Chapter 15) and use `kexec -s`.

## B.6 Arch Linux

**Install.**

```sh
pacman -S kexec-tools
pacman -S makedumpfile               # in the extra repository
```

**Fast reboot.**

```sh
kexec -l /boot/vmlinuz-linux --initrd=/boot/initramfs-linux.img --reuse-cmdline && systemctl kexec
systemctl kexec                      # alone: autoloads the default entry with systemd-boot and BLS on the ESP
```

The Arch wiki "Kexec" page also shows a `kexec-load@.service` template for loading a given kernel
during shutdown.

**Enable kdump.** There is no packaged service (Arch wiki, "Kdump"):

1. Check that the kernel has `CRASH_DUMP` and `PROC_VMCORE` (`zcat /proc/config.gz`), or build one
   with `kdump.config`.
2. Add `crashkernel=` to the boot loader entry.
3. Create a unit that runs `kexec -s -p ...` at boot, and a capture initramfs that saves
   `/proc/vmcore` with `makedumpfile`.

**Test:** `echo c > /proc/sysrq-trigger`. **Dumps:** wherever your capture setup writes them.

**Secure Boot.** Arch kernels are not signed by default. Sign them yourself (`sbctl` or `sbsign`) to
use kexec under lockdown.

## B.7 Alpine Linux

**Install.**

```sh
apk add kexec-tools                  # community repository
```

**Fast reboot.** BusyBox `reboot` and OpenRC have no kexec integration. Load the kernel, stop the
services and remount the file systems read-only yourself, then execute. These steps were not tested
for this guide:

```sh
kexec -l /boot/vmlinuz-lts --initrd=/boot/initramfs-lts --reuse-cmdline
rc-service --list | xargs -n1 rc-service -q stop 2>/dev/null; sync; mount -o remount,ro /
kexec -e
```

**kdump:** not packaged. Use a custom kernel or check that `linux-lts` has `CRASH_DUMP` set, add
`crashkernel=`, and load a capture kernel from `/etc/local.d/`. **Dumps:** your choice.

**Secure Boot:** manual (signed UKI or kernel, `kexec -s`).

## B.8 Void Linux

**Install.**

```sh
xbps-install -S kexec-tools
```

**Fast reboot.** runit's shutdown stage runs `/etc/runit/shutdown.d/90-kexec.sh`, which calls `kexec
-e` when the machine is rebooting and a kernel is loaded. So:

```sh
kexec -l /boot/vmlinuz-7.3.7_1 --initrd=/boot/initramfs-7.3.7_1.img --reuse-cmdline && reboot
```

Run `kexec -u` before a reboot that must be cold.

**kdump:** not packaged; manual setup as for Arch. **Dumps:** your choice. **Secure Boot:** manual.

## B.9 NixOS

**Install.** `boot.kexec.enable` is on by default where kexec-tools is available. It installs
kexec-tools and a `prepare-kexec` service.

**Fast reboot.**

```sh
systemctl kexec            # prepare-kexec loads /nix/var/nix/profiles/system (the current generation) if nothing is loaded
```

To boot another generation, load it explicitly (`kexec --load <generation>/kernel
--initrd=<generation>/initrd --append="$(cat <generation>/kernel-params) init=<generation>/init"`),
then `systemctl kexec`.

**Enable kdump** in `configuration.nix`, then `nixos-rebuild switch` and reboot:

```text
boot.crashDump.enable = true;            # adds crashkernel=, loads the current kernel with kexec -p
boot.crashDump.reservedMemory = "256M";  # default "128M"
```

**Test:** `echo c > /proc/sysrq-trigger`. **Dumps:** NixOS boots the capture kernel into a rescue
shell (`boot.shell_on_fail`). From there, save `/proc/vmcore` yourself, for example with
`makedumpfile -l -d 31 /proc/vmcore /mnt/vmcore`.

**Secure Boot:** NixOS supports Secure Boot through the Lanzaboote project (signed UKIs). The
`prepare-kexec` service runs `kexec --load` with kexec-tools' default method, which tries
`kexec_file_load` first. Under lockdown, that succeeds only if the kernel image is signed by a key
the running kernel trusts.



# Annex C: Kconfig Fragments

The repository ships five Kconfig fragments in `configs/fragments/`. Each one is a partial `.config`
that holds only the options for one purpose, with comments that explain every choice. Every symbol was
checked against `kernel/Kconfig.kexec`, `kernel/liveupdate/Kconfig`, `security/lockdown/Kconfig`,
`security/integrity/Kconfig` and `arch/x86/Kconfig` of Linux 7.3.7. Each fragment was merged on top of
the x86_64 `defconfig` with GCC 11, and every requested value was applied. Chapter 3 explains the
options themselves.

Merge the fragments with `scripts/kconfig/merge_config.sh`, or with the companion guide's
`kernel-build.sh -f`, which wraps it and reports every value that Kconfig refused (see Section 5.5.2 of
"Building the Linux Kernel from Sources"). The `-f` option can be repeated, and the fragments are merged
in the order given:

```sh
kernel-build.sh -s linux-7.3.7 -o ~/kbuild/kexec -c defconfig \
    -f configs/fragments/kexec.config \
    -f configs/fragments/kdump.config \
    -f configs/fragments/kexec-secure.config --config-only
```

The same merge done by hand:

```sh
cd linux-7.3.7
make O=~/kbuild/kexec defconfig
scripts/kconfig/merge_config.sh -O ~/kbuild/kexec ~/kbuild/kexec/.config \
    ../configs/fragments/kexec.config ../configs/fragments/kdump.config
```

`kernel-build.sh` prints a `not applied (dependency?)` warning for each requested line that is missing
from the final `.config`. With the five fragments below on x86_64, it prints none, whether they are
merged one at a time or together (`kexec`, `kdump`, `kexec-secure` and `kho`).

| Fragment | Purpose | Merge on | Architectures |
|---|---|---|---|
| `kexec.config` | Both kexec system calls, a relocatable image, kexec jump, `/proc/config.gz` | any base | all; the jump lines are x86 only |
| `kdump.config` | System kernel ready for kdump; it can also be its own capture kernel | a production config | all with `ARCH_SUPPORTS_CRASH_DUMP` |
| `kdump-capture.config` | Minimal dedicated capture kernel: no modules, built-in console, storage and network drivers | `defconfig` | x86_64 as written; see the comments for arm64 |
| `kexec-secure.config` | `KEXEC_FILE` with mandatory signatures, keyrings, lockdown LSM | a production config, after `kexec.config` | x86_64 (bzImage); arm64 uses `KEXEC_IMAGE_VERIFY_SIG` |
| `kho.config` | Kexec HandOver and the Live Update Orchestrator | both the old and the new kernel | x86_64, arm64 |

: Kconfig fragments in `configs/fragments/`

> **Note:** `kdump.config` and `kdump-capture.config` are alternatives. The first builds one kernel that
> serves both roles, which is what distributions do. The second builds a separate, smaller capture kernel.
> They disagree on `CRASH_HOTPLUG`, so do not merge both into the same configuration.

> **Tip:** The arm64 variants are documented in the fragment comments but were not merge-tested, because
> no cross toolchain was available. On arm64, drop the `HIBERNATION`/`KEXEC_JUMP` lines (there is no
> `ARCH_SUPPORTS_KEXEC_JUMP`) and the x86-only `KEXEC_BZIMAGE_VERIFY_SIG` and `SERIAL_8250` lines.

## C.1 kexec.config

The baseline for kexec on any machine. It enables `kexec_load` (`kexec -c`) and `kexec_file_load`
(`kexec -s`). See Chapter 5 for their use and Chapter 7 for the internals.

<!-- include-code: text ../configs/fragments/kexec.config -->

## C.2 kdump.config

The system kernel side of kdump (Chapter 8). It covers the `crashkernel=` reservation, loading a panic
kernel, and the debug information that `crash` and `makedumpfile -d` need.

<!-- include-code: text ../configs/fragments/kdump.config -->

## C.3 kdump-capture.config

A dedicated dump-capture kernel, merged on top of `defconfig`. It uses the options from the "Dump-capture
kernel config options" sections of `Documentation/admin-guide/kdump/kdump.rst`. Because it builds in every
driver the capture initramfs needs, it never has to load a module from a possibly damaged root file
system.

<!-- include-code: text ../configs/fragments/kdump-capture.config -->

## C.4 kexec-secure.config

Only signed kernels can be kexec'ed (Chapter 9). The fragment includes the full dependency chain that
`INTEGRITY_PLATFORM_KEYRING` and `LOAD_UEFI_KEYS` need: `INTEGRITY_SIGNATURE`,
`INTEGRITY_ASYMMETRIC_KEYS` and `SYSTEM_BLACKLIST_KEYRING`. Without them, Kconfig silently drops both
options.

<!-- include-code: text ../configs/fragments/kexec-secure.config -->

## C.5 kho.config

Kexec HandOver and the Live Update Orchestrator (Chapter 11). The old and the new kernel both need these
options. KHO stays inactive until `kho=on` is on the command line, unless
`KEXEC_HANDOVER_ENABLE_DEFAULT` is set.

<!-- include-code: text ../configs/fragments/kho.config -->


# Annex D: Glossary

This glossary defines the acronyms, tools and technical terms used in this guide. Definitions describe
the state of things as of December 2026: Linux 7.3.7 (stable), kexec-tools 2.0.32 and systemd 262.
Kconfig options are written without their `CONFIG_` prefix unless the prefix is needed for clarity. A
reference in parentheses points to the chapter or section of this guide where the term is discussed in
most detail. For the upstream documentation of many of these terms, see Annex E.

## Symbols

`.builtin_trusted_keys`
:   The kernel keyring that holds the certificates compiled into the kernel, such as
    `SYSTEM_TRUSTED_KEYS` and the module signing key. `kexec_file_load` checks image signatures against
    it, through `.secondary_trusted_keys` when that keyring exists. (Section 9.2.4)

`.machine`
:   The keyring that receives Machine Owner Keys (MOK) enrolled through shim, when the kernel is built
    with `INTEGRITY_MACHINE_KEYRING` and shim exports `MokListTrustedRT`. It is linked into
    `.secondary_trusted_keys`, so a kernel signed with an enrolled MOK key passes `kexec -s`.
    (Section 9.2.4)

`.platform`
:   The keyring that holds the UEFI `db` keys, and MOK keys when they do not go to `.machine`
    (`INTEGRITY_PLATFORM_KEYRING`). `kexec_file_load` falls back to it only when no key in the
    secondary keyring matches the signer (`-ENOKEY`). (Section 9.2.4)

`.secondary_trusted_keys`
:   A keyring for keys added at run time, which must be signed by a key that is already trusted
    (`SECONDARY_TRUSTED_KEYRING`). It links `.builtin_trusted_keys` and `.machine`, and it is the first
    keyring that the kexec signature verifier consults. (Section 9.2.4)

`/dev/liveupdate`
:   The character device of the Live Update Orchestrator. A privileged process opens it to create
    sessions and to preserve file descriptors across a kexec with ioctls defined in
    `include/uapi/linux/liveupdate.h`. (Section 11.3.2)

`/proc/vmcore`
:   The file through which the capture kernel exports the crashed kernel's memory, as an ELF core
    file built from the elfcorehdr. It is provided by `PROC_VMCORE` and read by `makedumpfile`, `cp`,
    `vmcore-dmesg`, `crash` or `gdb`. (Section 8.1)

`/sys/kernel/kexec_*`
:   sysfs files that report kexec state: `kexec_loaded` (a reboot image is loaded),
    `kexec_crash_loaded` (a capture kernel is loaded), `kexec_crash_size` (size of the crashkernel
    reservation) and `kexec_crash_cma_ranges`. They exist only with `KEXEC_CORE`. (Section 5.1.2)

## A

ACPI (Advanced Configuration and Power Interface)
:   The firmware interface that describes hardware and power management on x86 and arm64 servers.
    A kexec reboot does not re-enter the firmware, so the new kernel reuses the ACPI tables that the
    firmware built at the last cold boot. (Section 2.8)

Authenticode
:   Microsoft's signature format for PE files, stored in the PE certificate table. UEFI Secure Boot
    checks it on EFI binaries, and `KEXEC_SIG` checks it on bzImage and arm64 `Image` files through
    `kexec_kernel_verify_pe_sig()`. (Section 9.2.3)

## B

BLS (Boot Loader Specification)
:   The UAPI Group specification that describes boot entries as drop-in files (Type #1) or UKIs
    (Type #2) on the ESP or the XBOOTLDR partition. `systemctl kexec` follows it to find and load the
    default entry when nothing has been loaded. (Section 6.2.1)

BMC (Baseboard Management Controller)
:   The service processor of a server, which provides remote power control, a serial console and
    hardware monitoring independently of the host. It is the fallback when a kexec reboot hangs, and
    the way to reach a console on physical servers. (Section 11.1.2)

boot_params
:   The x86 boot protocol structure, also called the zero page, that passes the memory map, the
    command line pointer, the initrd location and a chain of `setup_data` records to the kernel. kexec
    builds it for the new kernel, as a boot loader would. (Section 7.7.3)

bzImage
:   The normal compressed x86 kernel image, made of a real-mode setup part and a protected-mode payload,
    wrapped in a PE header when `EFI_STUB` is set. It is the format that the x86_64
    `kexec_file_load` loader (`kexec_bzImage64_ops`) accepts and can verify. (Section 2.7)

## C

`CAP_SYS_BOOT`
:   The Linux capability that allows `reboot(2)`, `kexec_load(2)` and `kexec_file_load(2)`. Both
    kexec calls require it in the initial user namespace, so containers normally cannot use kexec.
    (Section 9.2.1)

capture kernel
:   The kernel that kdump loads with `kexec -p` into the crashkernel reservation and starts when the
    running kernel panics. Also called the dump-capture, panic or crash kernel. It saves the vmcore and
    reboots. (Section 8.3)

CMA (Contiguous Memory Allocator)
:   A memory allocator that lends a reserved, physically contiguous area to movable allocations and
    takes it back on demand. KHO scratch regions are CMA areas, and `crashkernel=size,cma` adds a
    CMA-backed reservation that the production kernel can use. (Section 8.2.1)

coldreboot
:   A Debian `kexec-tools` helper that creates the flag file `/no-kexec-reboot` and then calls
    `reboot`, so that a shutdown-time `kexec-load-kernel` does not turn the reboot into a kexec. On
    systemd systems it rarely matters. (Section 6.4.2)

control page
:   A page allocated by the kexec core that is guaranteed not to be overwritten during the copy of the
    new image. `machine_kexec_prepare()` copies the relocation code into it (`control_code_page` in
    `struct kimage`). (Section 7.3.2)

coreboot
:   An open-source firmware that performs minimal hardware initialization and then starts a payload,
    such as SeaBIOS, GRUB, edk2 or a LinuxBoot kernel with a u-root initramfs that boots the operating
    system with kexec. (Section 10.5)

crash
:   The crash dump analysis tool maintained at `github.com/crash-utility/crash`. It embeds gdb, reads
    kdump-compressed and ELF vmcores, and needs the exact `vmlinux` with debug information of the
    crashed kernel. (Section 8.6.1)

`CRASH_DM_CRYPT`
:   A Kconfig option that lets the production kernel pass dm-crypt keys to the capture kernel, so that
    a vmcore can be written to an encrypted target without asking for a passphrase again. It depends
    on `KEXEC_FILE` and `CRASH_DUMP`. (Section 8.3.5)

`CRASH_DUMP`
:   The Kconfig option that enables kdump support in the running kernel. It selects `CRASH_RESERVE`,
    which provides `crashkernel=`, and `VMCORE_INFO`, which provides VMCOREINFO. (Section 3.2)

`CRASH_HOTPLUG`
:   A Kconfig option, merged in Linux 6.6, that lets the kernel update the loaded capture kernel's
    elfcorehdr in place on CPU or memory hotplug, instead of requiring user space to reload it. It is
    supported on x86 and ppc64. (Section 8.3.4)

crash path
:   What happens on a panic when a capture kernel is loaded: `__crash_kexec()` calls
    `machine_crash_shutdown()` and `machine_kexec()` without running reboot notifiers or device
    shutdown, because the crashed kernel is not trusted. (Section 7.9)

crashkernel reservation
:   Memory set aside at boot for the capture kernel with `crashkernel=`, for example `crashkernel=512M`,
    `crashkernel=1G-4G:192M,4G-:256M`, or `crashkernel=size,high` with `,low`. It appears as
    `Crash kernel` in `/proc/iomem` and its size in `/sys/kernel/kexec_crash_size`. (Section 8.2)

CVE (Common Vulnerabilities and Exposures)
:   The public identifier scheme for security vulnerabilities. The Linux kernel project is a CVE
    numbering authority (CNA) and assigns CVEs to many fixes, including fixes in the kexec and kdump
    code. (Section 9.7)

## D

debuginfo
:   The DWARF debug information of a kernel, usually a separate `vmlinux` file installed from a
    `-debuginfo`, `-dbg` or `-dbgsym` package. `crash` and `gdb` need the debuginfo that matches the
    crashed kernel exactly. (Section 8.6.1)

device tree (DT, DTB, FDT)
:   A data structure that describes hardware on arm64, riscv, POWER and embedded systems; the DTB or
    FDT is its flattened binary form. `kexec_load` takes it from `--dtb`, while `kexec_file_load` builds
    one from the running kernel's tree. (Section 5.14)

`device_shutdown()`
:   The kernel function that calls every driver's shutdown method during a normal reboot or kexec, so
    that devices stop DMA and interrupts before the new kernel starts. It is skipped on the crash
    path. (Section 2.6)

DMA (Direct Memory Access)
:   Transfers that devices make to and from memory without the CPU. A device that is not quiesced
    before a kexec may keep writing into memory that now belongs to the new kernel. (Section 2.8)

dracut
:   The initramfs generator used by Fedora, RHEL, openSUSE and others. kdump-utils and SUSE's kdump use
    it to build a dedicated, smaller capture initramfs with the dump target and `makedumpfile`.
    (Section 8.3.3)

dump level
:   The `makedumpfile -d` bit mask that selects page types to exclude from a dump: zero pages, clean
    and private page cache, user data and free pages. `-d 31` excludes all five and is the usual
    distribution default. (Section 8.5.1)

## E

E820
:   The x86 BIOS memory map, also kept on UEFI systems, that lists RAM and reserved ranges. kexec passes
    an E820 table to the new kernel in `boot_params`; for a capture kernel it describes only the
    crashkernel reservation. (Section 7.10)

EFI stub
:   Kernel code (`EFI_STUB`) that makes the kernel image a PE/COFF EFI application that the firmware
    or shim can start directly. It also gives the image the PE header that `KEXEC_SIG` relies on.
    (Section 10.6.2)

ELF (Executable and Linkable Format)
:   The standard executable format on Linux. The uncompressed `vmlinux`, the vmcore, and the
    elfcorehdr that describes the old kernel's memory all use ELF. (Section 2.7)

elfcorehdr
:   ELF program headers that describe the crashed kernel's memory ranges and per-CPU register notes.
    The kexec core or kexec-tools places them in the crashkernel reservation and passes their address
    to the capture kernel with `elfcorehdr=`. (Section 7.9)

entry list
:   The list of `kimage_entry_t` words that tells the relocation code which source page to copy to
    which destination. Each word carries a flag: `IND_DESTINATION`, `IND_SOURCE`, `IND_INDIRECTION`
    (continue on another page) or `IND_DONE`. (Section 7.3.3)

ESP (EFI System Partition)
:   The FAT partition that UEFI firmware reads boot loaders from. UKIs and BLS entries usually live on
    it or on the XBOOTLDR partition. (Section 10.6.2)

## F

fadump (firmware-assisted dump)
:   The POWER alternative to kdump. On a crash the platform firmware preserves memory, resets the
    machine and boots the production kernel again, which exports the old memory as `/proc/vmcore`.
    It is enabled with `fadump=on`. (Section 8.8)

FIT (Flattened Image Tree)
:   A U-Boot image format that packs kernels, device trees and ramdisks into one device-tree-based
    file. kexec-tools 2.0.32 cannot parse it, while u-root's `fitboot` can. (Section 2.7)

flattened format
:   A `makedumpfile -F` output format written as a stream to standard output, so that a dump can be
    sent over SSH. `makedumpfile -R` rebuilds a normal dump file from it. (Section 8.5.2)

## G

gdb
:   The GNU debugger. It can open an ELF vmcore together with the matching `vmlinux`, and the kernel's
    `scripts/gdb` helpers (`lx-dmesg`, `lx-ps`) add kernel awareness. `crash` is built on it.
    (Section 8.6.3)

grubby
:   The Fedora and RHEL tool that edits boot entries, including their kernel arguments. `grubby
    --update-kernel=ALL --args=crashkernel=...` is the usual way to set the reservation there.
    (Section 8.2.3)

## H

Heads
:   A coreboot or LinuxBoot payload aimed at tamper evidence. It measures the firmware into the TPM,
    verifies GPG-signed hashes of `/boot`, can unseal a disk key, and boots the operating system with
    `kexec`. (Section 10.4)

## I

IMA (Integrity Measurement Architecture)
:   The kernel subsystem that measures files into the TPM and appraises their signatures according to
    a policy. Its `KEXEC_KERNEL_CHECK`, `KEXEC_INITRAMFS_CHECK` and `KEXEC_CMDLINE` hooks cover
    `kexec_file_load`, and it refuses `kexec_load` when appraisal is required. (Section 9.2.5)

`IMA_KEXEC`
:   A Kconfig option that copies the IMA measurement list into a segment of the next kernel, so that
    remote attestation still works after a kexec, when the TPM PCRs have not been reset. It works only
    with `kexec_file_load`. (Section 9.2.5)

indirection page
:   A page of the kexec entry list that holds further entries, chained with an `IND_INDIRECTION`
    entry. On a 4 KiB page system each one holds 512 entries. (Section 7.3.3)

initramfs
:   The compressed cpio archive that the kernel unpacks as its first root file system, passed with
    `--initrd`. kexec can boot a kernel without one; the capture kernel usually needs a dedicated one.
    (Section 5.9)

IOMMU (I/O Memory Management Unit)
:   Hardware (Intel VT-d, AMD-Vi, Arm SMMU) that translates and restricts device DMA. Its tables and
    pending faults can survive a kexec, which causes DMA faults or lost interrupts in the new kernel.
    (Section 13.6)

IPE (Integrity Policy Enforcement)
:   An LSM that allows code only from trusted storage such as dm-verity or fs-verity. Its
    `op=KEXEC_IMAGE` and `op=KEXEC_INITRAMFS` rules apply to the files that `kexec_file_load` reads.
    (Section 9.2.6)

iPXE
:   An open-source network boot firmware that fetches kernels over HTTP(S), iSCSI and other protocols
    and runs boot scripts. It runs before any operating system, as an option ROM or EFI application,
    whereas a kexec-based network boot needs a running Linux system. (Section 10.10)

`irqpoll`
:   A kernel parameter that makes the kernel poll all interrupt handlers when an interrupt is not
    handled. It is commonly added to the capture kernel's command line, because devices are left
    active by the crashed kernel. (Section 8.3.2)

## K

KASLR (Kernel Address Space Layout Randomization)
:   The randomization of the kernel's physical and virtual load addresses at each boot
    (`RANDOMIZE_BASE`). The new kernel's decompressor still randomizes after a kexec, using a seed
    passed by the old kernel, unless `nokaslr` is on its command line. (Section 7.10)

kdump
:   The kexec-based crash dump mechanism, merged in Linux 2.6.13. A capture kernel waits in reserved
    memory, runs when the production kernel panics, and saves the old memory from `/proc/vmcore`.
    (Chapter 8)

kdump-tools
:   The Debian and Ubuntu package that loads the capture kernel at boot and saves the dump with
    `makedumpfile`, configured in `/etc/default/kdump-tools`. `kdump-config` is its command-line tool.
    (Section 8.4.1)

kdump-utils
:   The Fedora and RHEL package, split out of `kexec-tools` around Fedora 41, that provides
    `kdumpctl`, `kdump.service` and the dracut module that builds the capture initramfs. Its
    configuration is `/etc/kdump.conf`. (Section 8.4.2)

kexec
:   The kernel mechanism and the `kexec(8)` command that load a new kernel into memory and start it
    directly from the running kernel, without going through the firmware and the boot loader.
    (Section 1.1)

`KEXEC` (Kconfig)
:   The Kconfig option that provides the `kexec_load` system call. It selects `KEXEC_CORE`, which
    holds the code shared with `KEXEC_FILE`. (Section 3.2)

`KEXEC_BZIMAGE_VERIFY_SIG`, `KEXEC_IMAGE_VERIFY_SIG`
:   The per-format options that give the x86 bzImage loader and the arm64 `Image` loader a
    signature verification callback. Without them, `KEXEC_SIG` treats every image as unsigned.
    (Section 9.2.3)

`KEXEC_FILE` (Kconfig)
:   The Kconfig option that provides the `kexec_file_load` system call, the in-kernel image loaders and
    the kernel's own purgatory. KHO and signature verification depend on it. (Section 3.2)

kexec_file_load(2)
:   The system call, merged in Linux 3.17, that receives file descriptors for the kernel and initrd and
    a command line. The kernel parses the image, builds the segments and purgatory itself, and can
    verify the signature. `kexec -s` forces it. (Section 2.5)

kexec jump
:   A kexec mode, also called preserve-context, in which the original kernel's memory is kept and the
    target can jump back to it. It needs `KEXEC_JUMP` (x86 and sh) and `kexec_load`
    (`kexec --load-preserve-context`). (Section 2.6)

kexec_load(2)
:   The original kexec system call, in which user space passes a list of prepared segments and an entry
    point. The kernel cannot verify what it loads, so lockdown refuses it. `kexec -c` forces it.
    (Section 2.5)

`kexec_load_disabled`
:   A one-way sysctl that disables both kexec system calls until the next reboot once it is set to 1.
    An image loaded before it is set can still be executed. (Section 9.2.1)

`kexec_load_limit_panic`, `kexec_load_limit_reboot`
:   Sysctls, added in Linux 6.3, that limit the number of remaining load calls for crash images and
    for reboot images. They can only be lowered, and unloads and failed loads also consume them.
    (Section 9.2.1)

kexec-loader
:   A historical boot loader by Daniel Collins that booted from removable media on PCs whose BIOS could
    not boot the system disk, read the GRUB legacy menu and kexeced the selected kernel. (Section 10.7)

`KEXEC_SIG`
:   The Kconfig option that makes `kexec_file_load` verify the kernel image's signature. A failed check
    is tolerated unless `KEXEC_SIG_FORCE`, lockdown or the IMA architecture policy requires a valid
    signature. (Section 9.2.3)

`KEXEC_SIG_FORCE`
:   An x86 Kconfig option that makes a valid signature mandatory for `kexec_file_load`, whatever the
    lockdown state. (Section 9.2.3)

kexec-tools
:   The user-space package that provides `kexec(8)` and `vmcore-dmesg`. Release 2.0.32 (October 2025)
    supports both system calls and loads bzImage, ELF, arm64 `Image`, PE zboot and UKI files, among
    others. (Chapter 4)

kexec.target
:   The systemd target that `systemctl kexec` starts. It stops all units and makes `systemd-shutdown`
    call `reboot(LINUX_REBOOT_CMD_KEXEC)` at the end of the shutdown. (Section 6.2)

kexecboot
:   A kexec-based boot loader for embedded devices that showed a menu of kernels found on attached
    storage and booted the chosen one with kexec. (Section 2.2)

KHO (Kexec HandOver)
:   A mechanism, merged in Linux 6.16, that lets a kernel preserve memory regions across a kexec and
    describe them in a flattened device tree that the next kernel reads. It needs `KEXEC_HANDOVER`,
    `kho=on` and `kexec_file_load`. (Section 11.3.1)

KHO FDT
:   The flattened device tree that KHO passes to the next kernel, listing preserved memory and
    per-subsystem sub-trees. On x86 its address travels in a `SETUP_KEXEC_KHO` `setup_data` record,
    and debugfs shows it under `kho/out/`. (Section 7.11)

kimage
:   `struct kimage`, the kernel's representation of a loaded image: segments, entry list, entry point,
    control pages, type and file-mode buffers. The kernel keeps one for reboot (`kexec_image`) and one
    for crash (`kexec_crash_image`). (Section 7.3.2)

`kimage` type
:   The image kind recorded in `struct kimage`: `KEXEC_TYPE_DEFAULT` for a reboot image and
    `KEXEC_TYPE_CRASH` for a capture kernel, which must lie entirely inside the crashkernel
    reservation. (Section 7.3.2)

Ksplice
:   Oracle's commercial technology for applying fixes to a running kernel without a reboot. Like
    livepatch, it keeps processes running, but it cannot change the kernel version. (Section 11.5)

## L

LinuxBoot
:   A Linux Foundation project that replaces most of the UEFI firmware, or the coreboot payload, with a
    Linux kernel and a small user space, usually u-root, which boots the final operating system with
    kexec. (Section 10.3)

livepatch
:   The kernel's mechanism for replacing individual functions of a running kernel (kpatch, SUSE Live
    Patching, Canonical Livepatch). It complements kexec: it closes a security window, and a kexec
    reboot later installs the fixed kernel. (Section 11.5)

LKCD (Linux Kernel Crash Dumps)
:   An out-of-tree crash dump project started around 1999, in which the crashed kernel wrote its own
    memory to a dump device. It was never merged and was made obsolete by kdump. (Section 2.2)

lockdown
:   The lockdown LSM (`SECURITY_LOCKDOWN_LSM`, Linux 5.4), which blocks features that let root modify
    (integrity mode) or read (confidentiality mode) the running kernel. Under lockdown, `kexec_load` is
    refused and `kexec_file_load` needs a valid signature or IMA appraisal. (Section 9.2.2)

`LOCKDOWN_KEXEC`
:   The lockdown reason that covers kexec, described as "kexec of unsigned images". It is blocked in
    both lockdown modes. (Section 9.2.2)

LSM (Linux Security Module)
:   The kernel framework for security policies such as SELinux, AppArmor, LoadPin, IPE and lockdown.
    The kexec system calls go through LSM hooks such as `kernel_read_file` and
    `kernel_load_data`. (Section 9.2.6)

LUO (Live Update Orchestrator)
:   The user-space-facing layer on top of KHO (`LIVEUPDATE`, enabled with `liveupdate=on`). Processes
    create sessions on `/dev/liveupdate` and preserve file descriptors, such as memfds, across a kexec.
    (Section 11.3.2)

## M

`machine_kexec()`
:   The architecture function that performs the final switch: it prepares the page tables and the
    control page, then jumps to the relocation code. It does not return. (Section 7.7)

makedumpfile
:   The tool that copies `/proc/vmcore` to a file while excluding unneeded pages and compressing the
    rest (zlib, LZO, snappy or zstd). It relies on VMCOREINFO and supports flattened and split output.
    (Section 8.5)

memfd
:   An anonymous, memory-backed file created with `memfd_create(2)`. In 7.3.7 it is the only file type
    that LUO can preserve (`LIVEUPDATE_MEMFD`), which is enough to keep VM memory across a live update.
    (Section 11.3.2)

MOK (Machine Owner Key)
:   A key that the machine owner enrolls in shim's database with `mokutil --import`, confirmed at the
    next boot. The kernel imports MOKs into `.machine` or `.platform`, so they can sign kernels for
    `kexec -s`. (Section 9.2.4)

multiboot
:   A boot protocol for kernels such as Xen and some test kernels. kexec-tools loads multiboot and
    multiboot2 images on x86 with `kexec_load` and `--module`. (Section 5.15)

## N

nmbl
:   "No more boot loader", a Red Hat proof of concept in which a signed UKI containing Linux and a small
    initramfs replaces GRUB, shows a menu and kexecs into the chosen kernel. It is not a Fedora feature
    as of December 2026. (Section 10.6.1)

`nr_cpus`
:   A kernel parameter that limits the number of CPUs the kernel brings up. `nr_cpus=1` is the usual
    choice for the capture kernel, to save memory in the crashkernel reservation. (Section 8.3.2)

## O

OPAL, skiboot
:   The OpenPOWER firmware (skiboot implements the OPAL interface) that starts a Linux kernel with a
    Petitboot initramfs on OpenPOWER machines. (Section 10.2)

OVMF (Open Virtual Machine Firmware)
:   The edk2 UEFI firmware build for QEMU and KVM guests. It is used in this guide to measure firmware
    boot time against a kexec reboot. (Section 11.1.1)

## P

PCR (Platform Configuration Register)
:   A TPM register that accumulates hashes of the measured boot chain. PCRs are not reset by a kexec,
    so secrets sealed to them and attestation need care. (Section 9.5)

PE (Portable Executable), PE/COFF
:   The executable format of UEFI applications. An x86 bzImage, an arm64 `Image` with `EFI_STUB`, a PE
    zboot image and a UKI are PE files, which can carry an Authenticode signature. (Section 2.7)

PE zboot
:   A self-decompressing EFI application that wraps a compressed kernel (`EFI_ZBOOT`), shipped by some
    distributions on arm64, riscv and LoongArch. kexec-tools 2.0.32 decompresses it before loading it.
    (Section 5.11)

Petitboot
:   A kexec-based boot loader started on the PlayStation 3 and used on OpenPOWER servers. It discovers
    boot entries on disks and the network, shows a menu, and boots the choice with `kexec -l` and
    `kexec -e`. (Section 10.2)

`PROC_VMCORE`
:   The Kconfig option that provides `/proc/vmcore` in the capture kernel. It depends on `CRASH_DUMP`.
    (Section 3.2)

PSCI (Power State Coordination Interface)
:   The Arm firmware interface for starting and stopping CPUs. arm64 kexec uses PSCI `CPU_OFF` to park
    the secondary CPUs so that the new kernel can bring them up again. (Section 2.8)

pstore, ramoops
:   A kernel facility that keeps the last kernel log in memory or storage that survives a reboot.
    ramoops is its RAM backend, which can use a `reserve_mem` region. (Section 13.5)

purgatory
:   A small relocatable program that runs between the two kernels. It verifies the SHA-256 digest of
    the segments and sets up the entry state. kexec-tools builds it for `kexec_load`; the kernel embeds
    its own for `kexec_file_load`. (Section 7.5.1)

PXE (Preboot Execution Environment)
:   The firmware network boot standard based on DHCP and TFTP. Tools such as pxe-kexec and u-root's
    `pxeboot` read PXE configurations and boot the selected kernel with kexec. (Section 10.8)

pxe-kexec, pxkxc
:   Two historical tools that read PXELinux menus and kexeced the selected kernel. Both are
    unmaintained; pxe-kexec left Debian after Debian 11. (Section 10.8)

## Q

QEMU
:   The machine emulator and virtualizer used with KVM for every kexec and kdump test in this guide,
    with a BusyBox initramfs that contains a static `kexec`. (Section 5.3)

## R

`reboot(2)`
:   The system call that halts, reboots or executes a loaded kexec image. `LINUX_REBOOT_CMD_KEXEC`
    calls `kernel_kexec()`, which shuts devices down and ends in `machine_kexec()`. (Section 2.6)

relocatable kernel
:   A kernel that can run at a physical address other than the one it was linked for
    (`RELOCATABLE`). x86_64 and arm64 kernels are relocatable, so the same kernel can serve as the
    capture kernel. (Section 3.2)

relocation stub
:   The architecture code that copies the staged pages to their final addresses and jumps to the new
    image, after which nothing of the old kernel can be trusted. On x86_64 it is `relocate_kernel` in
    `relocate_kernel_64.S`. (Section 7.7.2)

`reserve_mem`
:   A kernel parameter (`reserve_mem=size:align:label`) that reserves a named memory region at boot.
    With KHO enabled, the region keeps its contents across a kexec; ramoops can use it. (Section 11.3.4)

`reset_devices`
:   A kernel parameter that asks drivers to reset their hardware fully during probe. kdump adds it to
    the capture kernel's command line, because the crashed kernel did not shut devices down.
    (Section 8.3.2)

`--reuse-cmdline`
:   A kexec-tools option that copies the running kernel's command line, from `/proc/cmdline`, without
    `BOOT_IMAGE=`, for the new kernel. `--append` adds parameters to it. (Section 5.8)

running kernel
:   The kernel that loads and executes a kexec image. Also called the first, old or production kernel.
    (Section 2.4)

## S

sbsign, sbverify
:   Tools from the sbsigntools package that add an Authenticode signature to a PE file and verify it
    against a certificate. They sign kernels for `KEXEC_SIG` and Secure Boot. (Section 9.3)

scratch region
:   Physically contiguous memory that KHO reserves at the first boot (one low, one global and one per
    NUMA node). The next kernel boots and allocates only from it until it knows which pages are
    preserved. Its size is set with `kho_scratch=`. (Section 7.11)

Secure Boot
:   The UEFI feature that runs only signed boot code. Distribution kernels usually enable lockdown when
    it is active, so `kexec_load` fails and `kexec_file_load` needs a signed image. (Section 9.2.7)

segment
:   A contiguous piece of a kexec image and its physical destination, described by
    `struct kexec_segment` (`buf` or `kbuf`, `bufsz`, `mem`, `memsz`). Kinds include the kernel,
    initrd, boot parameters, command line, device tree, purgatory, elfcorehdr, IMA buffer and KHO
    data; at most 16 are allowed. (Section 7.3.1)

`setup_data`
:   A linked list of typed records attached to the x86 `boot_params`. kexec uses it to pass, for
    example, EFI data, a random seed (`SETUP_RNG_SEED`) and the KHO FDT (`SETUP_KEXEC_KHO`).
    (Section 7.10)

shim
:   The first-stage UEFI boot loader, signed by Microsoft, that verifies the next stage against
    distribution keys and MOKs. It is how Linux distributions support Secure Boot. (Section 9.2.7)

soft-reboot
:   `systemctl soft-reboot` (systemd 254), which restarts all of user space, optionally into a new
    root file system in `/run/nextroot/`, while the kernel keeps running. It is not a kexec.
    (Section 6.3)

swiotlb
:   The kernel's software bounce buffer for devices that cannot address all memory. It is the main
    reason the capture kernel needs a reservation below 4 GiB when `crashkernel=,high` is used.
    (Section 8.2.1)

sysrq-c
:   The Magic SysRq key `c`, triggered with `echo c > /proc/sysrq-trigger`, which crashes the kernel on
    purpose. It is the standard way to test kdump. (Section 8.7.2)

`systemctl kexec`
:   The systemd command that loads the default boot entry if no kernel is loaded, then shuts the
    system down cleanly and executes the loaded kernel. Since systemd 255, `systemctl reboot` also
    kexecs when an image is loaded. (Section 6.2)

## T

target kernel
:   The kernel that kexec loads and starts. Also called the second or new kernel; with kdump it is the
    capture kernel. (Section 2.4)

TCG (Tiny Code Generator)
:   QEMU's software CPU emulator, used when KVM is not available, for example to run arm64 guests on an
    x86 host. It is much slower than KVM. (Section 12.6)

TPM (Trusted Platform Module)
:   A security chip, or firmware equivalent, that stores measurements in PCRs and seals secrets. IMA
    and measured boot use it, and Heads uses it to show whether the firmware was modified.
    (Section 9.2.5)

## U

u-root
:   A user space written in Go, with boot commands such as `boot`, `pxeboot` and `fitboot` and its own
    `kexec` implementation that does not use kexec-tools. It is the usual user space of LinuxBoot.
    (Section 10.3)

UKI (Unified Kernel Image)
:   A single PE file that contains the systemd EFI stub, the kernel, the initramfs, the command line and
    other sections, signed as a whole. kexec-tools 2.0.32 loads it by extracting its sections; the
    inner kernel must also be signed for lockdown. (Section 9.5)

ukify
:   The systemd tool that builds a UKI from a kernel, an initramfs and other parts, and can sign both
    the inner kernel and the UKI. (Section 9.5)

## V

vmcore
:   The crashed kernel's memory, exported as `/proc/vmcore` in the capture kernel and saved by
    `makedumpfile` as a kdump-compressed or ELF file for later analysis. (Section 8.1)

vmcore-dmesg
:   A kexec-tools program that extracts the kernel log from a vmcore by using VMCOREINFO, without
    debuginfo. It is the fastest way to read the panic message. (Section 8.6.2)

VMCOREINFO
:   A note filled by the running kernel (`VMCORE_INFO`) with symbol addresses, structure sizes and
    offsets, and page flag values. It is exported in `/sys/kernel/vmcoreinfo` and embedded in the
    vmcore, and `makedumpfile`, `crash` and `vmcore-dmesg` rely on it. (Section 8.5.3)

vmlinux
:   The uncompressed ELF kernel produced by the build, with symbols and, if enabled, DWARF debug
    information. It is what `crash` and `gdb` need, not the bootable bzImage. (Section 8.6.1)

VMM (Virtual Machine Monitor)
:   The user-space part of a hypervisor, such as QEMU or Cloud Hypervisor, that owns guest memory and
    devices. In a live update it preserves guest memory through LUO across a host kexec.
    (Section 11.3.3)

## X

XBOOTLDR
:   The extended boot loader partition defined by the Boot Loader Specification, which holds BLS
    entries and UKIs when the ESP is too small. (Section 10.6.2)

Xen
:   A type-1 hypervisor. In a Xen dom0, kexec-tools loads images through the hypervisor's own kexec
    interface, and `crashkernel=` goes on the Xen command line. (Section 8.8)

## Z

zfcpdump
:   An s390 stand-alone dump tool: a minimal Linux kernel and program booted from a SCSI disk that dump
    memory even when the crashed kernel cannot kexec. (Section 8.8)


# Annex E: Map of the Linux Kernel Documentation

This annex maps the kernel's own documentation to the chapters of this guide. Each entry gives the
rendered page on `docs.kernel.org`, the source file in the kernel tree, and one line on why it matters
for kexec or kdump. All source paths were checked in the Linux 7.3.7 tree, under `Documentation/`.
All URLs answered HTTP 200 on 2026-12-05.

Keep two points in mind:

- `docs.kernel.org` is built from the current mainline tree (7.4-rc at the time of writing), not from
  7.3.7. When a detail matters, read the `.rst` file of the exact kernel you run, or build its
  documentation with `make htmldocs`.
- The same pages are also available under `https://www.kernel.org/doc/html/latest/`, with the same
  paths.

A page is listed under the first chapter that needs it. Later chapters list it again only when they
use a different part of it.

## E.1 Chapters 1 and 2: Introduction, Concepts and History

- [Documentation for Kdump - The kexec-based Crash Dumping Solution](https://docs.kernel.org/admin-guide/kdump/kdump.html)
  (`admin-guide/kdump/kdump.rst`): the reference overview of kexec, kdump, the capture kernel and
  `crashkernel=`.
- [Documentation for Kdump (index)](https://docs.kernel.org/admin-guide/kdump/index.html)
  (`admin-guide/kdump/index.rst`): the index of the kdump pages.
- [Kexec Handover Subsystem](https://docs.kernel.org/core-api/kho/index.html)
  (`core-api/kho/index.rst`): KHO concepts, scratch regions and the in-kernel API.
- [Live Update Orchestrator](https://docs.kernel.org/core-api/liveupdate.html)
  (`core-api/liveupdate.rst`): the design of LUO, which builds on KHO.
- [Swap suspend](https://docs.kernel.org/power/swsusp.html) (`power/swsusp.rst`): hibernation, the
  background for kexec jump.

## E.2 Chapter 3: Kernel Configuration for kexec and kdump

- [Configuration targets and editors](https://docs.kernel.org/kbuild/kconfig.html) (`kbuild/kconfig.rst`): the
  configuration targets (`menuconfig`, `olddefconfig`) and how fragments are merged.
- [Kconfig Language](https://docs.kernel.org/kbuild/kconfig-language.html)
  (`kbuild/kconfig-language.rst`): `depends on`, `select` and `default`, needed to read
  `kernel/Kconfig.kexec`.
- [Documentation for Kdump](https://docs.kernel.org/admin-guide/kdump/kdump.html)
  (`admin-guide/kdump/kdump.rst`): the "System kernel config options" and "Dump-capture kernel config
  options" sections.
- [Kernel module signing facility](https://docs.kernel.org/admin-guide/module-signing.html)
  (`admin-guide/module-signing.rst`): the signing key and `SYSTEM_TRUSTED_KEYS`, which also serve
  `KEXEC_SIG`.
- [Kexec Handover Usage](https://docs.kernel.org/admin-guide/mm/kho.html)
  (`admin-guide/mm/kho.rst`): the Kconfig options and boot parameters that enable KHO.
- [Reproducible builds](https://docs.kernel.org/kbuild/reproducible-builds.html)
  (`kbuild/reproducible-builds.rst`): what to fix in a build so that a dedicated capture kernel can be
  rebuilt identically.

## E.3 Chapter 4: Getting kexec-tools, makedumpfile and crash

- [Documentation for Kdump](https://docs.kernel.org/admin-guide/kdump/kdump.html)
  (`admin-guide/kdump/kdump.rst`): the "Install kexec-tools" section, and the tools that read a dump.
- [VMCOREINFO](https://docs.kernel.org/admin-guide/kdump/vmcoreinfo.html)
  (`admin-guide/kdump/vmcoreinfo.rst`): the data that `makedumpfile`, `crash` and `vmcore-dmesg`
  depend on, which is why they must keep up with new kernels.
- [Minimal requirements to compile the Kernel](https://docs.kernel.org/process/changes.html)
  (`process/changes.rst`): the tool versions needed when you build a kernel to go with the tools.

## E.4 Chapter 5: Using kexec

- [The kernel's command-line parameters](https://docs.kernel.org/admin-guide/kernel-parameters.html)
  (`admin-guide/kernel-parameters.rst`, which includes `admin-guide/kernel-parameters.txt`): every
  parameter passed with `--append` or `--command-line`, including `nokaslr`, `panic=` and `console=`.
- [The Linux/x86 Boot Protocol](https://docs.kernel.org/arch/x86/boot.html) (`arch/x86/boot.rst`): the
  bzImage layout, `boot_params` and `setup_data`, which kexec fills in like a boot loader.
- [Booting AArch64 Linux](https://docs.kernel.org/arch/arm64/booting.html)
  (`arch/arm64/booting.rst`): the arm64 `Image` header and the entry conditions that the kexec
  relocation code must meet.
- [RISC-V Kernel Boot Requirements and Constraints](https://docs.kernel.org/arch/riscv/boot.html)
  (`arch/riscv/boot.rst`): the riscv boot requirements, including the kexec notes.
- [Booting Linux/LoongArch](https://docs.kernel.org/arch/loongarch/booting.html)
  (`arch/loongarch/booting.rst`): the LoongArch boot protocol.
- [The EFI Boot Stub](https://docs.kernel.org/admin-guide/efi-stub.html)
  (`admin-guide/efi-stub.rst`): the PE/COFF wrapper used by signed kernels, PE zboot images and UKIs.
- [Boot Configuration](https://docs.kernel.org/admin-guide/bootconfig.html)
  (`admin-guide/bootconfig.rst`): parameters embedded in the initramfs, which a kexec reboot carries
  along with the initrd.
- [Using the initial RAM disk (initrd)](https://docs.kernel.org/admin-guide/initrd.html)
  (`admin-guide/initrd.rst`): how the kernel uses the image given with `--initrd`.
- [Ramfs, rootfs and initramfs](https://docs.kernel.org/filesystems/ramfs-rootfs-initramfs.html)
  (`filesystems/ramfs-rootfs-initramfs.rst`): the initramfs format and its unpacking.

## E.5 Chapter 6: kexec and the Init System

- [The kernel's command-line parameters](https://docs.kernel.org/admin-guide/kernel-parameters.html)
  (`admin-guide/kernel-parameters.rst`): `reboot=`, `init=` and `rdinit=`, which affect how the
  system restarts and what the new kernel starts.
- [Explaining the "No working init found." boot hang message](https://docs.kernel.org/admin-guide/init.html)
  (`admin-guide/init.rst`): what to check when the kexeced kernel cannot start init.

## E.6 Chapter 7: Inside kexec

- [The Linux/x86 Boot Protocol](https://docs.kernel.org/arch/x86/boot.html) (`arch/x86/boot.rst`): the
  `setup_data` types that the in-kernel loader adds, such as `SETUP_RNG_SEED` and `SETUP_KEXEC_KHO`.
- [Memory Management](https://docs.kernel.org/arch/x86/x86_64/mm.html) (`arch/x86/x86_64/mm.rst`):
  the x86_64 virtual memory map that `machine_kexec()` and KASLR work with.
- [General note on [U]EFI x86_64 support](https://docs.kernel.org/arch/x86/x86_64/uefi.html)
  (`arch/x86/x86_64/uefi.rst`): EFI runtime services, which kexec passes on through the runtime map.
- [Kexec Handover ABI](https://docs.kernel.org/core-api/kho/abi.html) (`core-api/kho/abi.rst`): the
  KHO FDT format and the ABI of preserved data.
- [Kexec Handover Subsystem](https://docs.kernel.org/core-api/kho/index.html)
  (`core-api/kho/index.rst`): scratch regions and the preservation API.
- [Linux and the Devicetree](https://docs.kernel.org/devicetree/usage-model.html)
  (`devicetree/usage-model.rst`): how the device tree reaches the kernel, including from kexec.
- [CPU Hotplug and ACPI](https://docs.kernel.org/arch/arm64/cpu-hotplug.html)
  (`arch/arm64/cpu-hotplug.rst`): arm64 CPU bring-up constraints that also apply after a kexec.
- [Kprobe-based Event Tracing](https://docs.kernel.org/trace/kprobetrace.html)
  (`trace/kprobetrace.rst`): the kprobe events used in this guide to trace the load and exec paths.
- [ftrace - Function Tracer](https://docs.kernel.org/trace/ftrace.html) (`trace/ftrace.rst`): the
  tracefs interface and `tp_printk`.
- [Boot-time tracing](https://docs.kernel.org/trace/boottime-trace.html)
  (`trace/boottime-trace.rst`): tracing the early boot of the new kernel.

## E.7 Chapter 8: kdump

- [Documentation for Kdump](https://docs.kernel.org/admin-guide/kdump/kdump.html)
  (`admin-guide/kdump/kdump.rst`): setup, `crashkernel=` per architecture, the capture kernel command
  line and dump analysis. It includes the gdb macros of `admin-guide/kdump/gdbmacros.txt`, which have no
  page of their own.
- [VMCOREINFO](https://docs.kernel.org/admin-guide/kdump/vmcoreinfo.html)
  (`admin-guide/kdump/vmcoreinfo.rst`): every symbol, size and offset exported in the VMCOREINFO note.
- [The kernel's command-line parameters](https://docs.kernel.org/admin-guide/kernel-parameters.html)
  (`admin-guide/kernel-parameters.rst`): `crashkernel=` with `,high`, `,low` and `,cma`, `irqpoll`,
  `reset_devices`, `nr_cpus`, `elfcorehdr=` and `crash_kexec_post_notifiers`.
- [crashkernel memory reservation on arm64](https://docs.kernel.org/arch/arm64/kdump.html)
  (`arch/arm64/kdump.rst`): how arm64 places the low and high crash regions.
- [Firmware-Assisted Dump](https://docs.kernel.org/arch/powerpc/firmware-assisted-dump.html)
  (`arch/powerpc/firmware-assisted-dump.rst`): fadump on POWER, the alternative to kdump.
- [The s390 SCSI dump tool (zfcpdump)](https://docs.kernel.org/arch/s390/zfcpdump.html)
  (`arch/s390/zfcpdump.rst`): the stand-alone dump tool on IBM Z.
- [Linux Magic System Request Key Hacks](https://docs.kernel.org/admin-guide/sysrq.html)
  (`admin-guide/sysrq.rst`): `sysrq-c` and the other keys used to trigger a test crash.
- [Memory Hot(Un)Plug](https://docs.kernel.org/admin-guide/mm/memory-hotplug.html)
  (`admin-guide/mm/memory-hotplug.rst`): the `crash_hotplug` attribute of memory blocks.
- [CPU hotplug in the Kernel](https://docs.kernel.org/core-api/cpu_hotplug.html)
  (`core-api/cpu_hotplug.rst`): the `crash_hotplug` file and the udev rule that avoids reloading the
  capture kernel.
- [ABI testing files](https://docs.kernel.org/admin-guide/abi-testing-files.html)
  (`ABI/testing/sysfs-kernel-kexec-kdump`, `ABI/testing/sysfs-kernel-vmcoreinfo`): the
  `/sys/kernel/kexec_*` files and `/sys/kernel/vmcoreinfo`.
- [Debugging kernel and modules via gdb](https://docs.kernel.org/process/debugging/gdb-kernel-debugging.html)
  (`process/debugging/gdb-kernel-debugging.rst`): the `scripts/gdb` helpers (`lx-dmesg`, `lx-ps`)
  that work on a vmcore too.
- [Bug hunting](https://docs.kernel.org/admin-guide/bug-hunting.html)
  (`admin-guide/bug-hunting.rst`): reading an oops and mapping addresses to source lines.

## E.8 Chapter 9: Security

- [Documentation for /proc/sys/kernel/](https://docs.kernel.org/admin-guide/sysctl/kernel.html)
  (`admin-guide/sysctl/kernel.rst`): `kexec_load_disabled`, `kexec_load_limit_panic` and
  `kexec_load_limit_reboot`.
- [The kernel's command-line parameters](https://docs.kernel.org/admin-guide/kernel-parameters.html)
  (`admin-guide/kernel-parameters.rst`): `lockdown=`, `ima_policy=`, `ima_appraise=` and
  `module.sig_enforce`.
- [Kernel module signing facility](https://docs.kernel.org/admin-guide/module-signing.html)
  (`admin-guide/module-signing.rst`): the built-in trusted keys and signing tools.
- [Kernel Keys](https://docs.kernel.org/security/keys/index.html)
  (`security/keys/index.rst`) and
  [Kernel Key Retention Service](https://docs.kernel.org/security/keys/core.html)
  (`security/keys/core.rst`): keyrings and `keyctl`, used to inspect `.builtin_trusted_keys`,
  `.secondary_trusted_keys`, `.machine` and `.platform`.
- [Linux Security Module Usage](https://docs.kernel.org/admin-guide/LSM/index.html)
  (`admin-guide/LSM/index.rst`): how LSMs are selected and stacked. The kernel tree has no lockdown
  page; see kernel_lockdown(7) in Section E.15.
- [Integrity Policy Enforcement (IPE)](https://docs.kernel.org/admin-guide/LSM/ipe.html)
  (`admin-guide/LSM/ipe.rst`): the `KEXEC_IMAGE` and `KEXEC_INITRAMFS` operations.
- [LoadPin](https://docs.kernel.org/admin-guide/LSM/LoadPin.html) (`admin-guide/LSM/LoadPin.rst`):
  pinning kexec images to the boot file system, and `loadpin.exclude=kexec-image`.
- [IMA Template Management Mechanism](https://docs.kernel.org/security/IMA-templates.html)
  (`security/IMA-templates.rst`): the format of IMA measurements, including those of kexec images.
- [IMA Measurements Export and Delete](https://docs.kernel.org/security/IMA-export-delete.html)
  (`security/IMA-export-delete.rst`): managing the measurement list that `IMA_KEXEC` carries across
  a kexec.
- [Digital Signature Verification API](https://docs.kernel.org/security/digsig.html)
  (`security/digsig.rst`): the in-kernel signature verification used by IMA.
- [Trusted Platform Module documentation](https://docs.kernel.org/security/tpm/index.html)
  (`security/tpm/index.rst`): the TPM support behind IMA and measured boot.
- [Kernel Self-Protection](https://docs.kernel.org/security/self-protection.html)
  (`security/self-protection.rst`): the threat model in which root must not modify the running
  kernel.
- [Linux Security Modules: General Security Hooks for Linux](https://docs.kernel.org/security/lsm.html)
  (`security/lsm.rst`): the hook framework behind `kernel_read_file` and `kernel_load_data`.

## E.9 Chapter 10: Boot Loaders and Network Boot Built on kexec

- [The EFI Boot Stub](https://docs.kernel.org/admin-guide/efi-stub.html)
  (`admin-guide/efi-stub.rst`): how UKIs and EFI-booted kernels start without a boot loader.
- [The Linux/x86 Boot Protocol](https://docs.kernel.org/arch/x86/boot.html) (`arch/x86/boot.rst`):
  what any Linux-based boot loader must provide on x86.
- [Booting AArch64 Linux](https://docs.kernel.org/arch/arm64/booting.html)
  (`arch/arm64/booting.rst`) and
  [RISC-V Kernel Boot Requirements and Constraints](https://docs.kernel.org/arch/riscv/boot.html)
  (`arch/riscv/boot.rst`): the same for arm64 and riscv.
- [DeviceTree Booting](https://docs.kernel.org/arch/powerpc/booting.html)
  (`arch/powerpc/booting.rst`): the device-tree based entry used by Petitboot on POWER.
- [Linux and the Devicetree](https://docs.kernel.org/devicetree/usage-model.html)
  (`devicetree/usage-model.rst`): why kexec-based boot loaders must pass a device tree.
- [Mounting the root filesystem via NFS (nfsroot)](https://docs.kernel.org/admin-guide/nfs/nfsroot.html)
  (`admin-guide/nfs/nfsroot.rst`): `ip=` and `nfsroot=` for network-booted kernels.
- [Boot Configuration](https://docs.kernel.org/admin-guide/bootconfig.html)
  (`admin-guide/bootconfig.rst`): kernel parameters carried inside the initramfs.

## E.10 Chapter 11: Use Cases: Fast Reboot, Live Update and Beyond

- [Kexec Handover Usage](https://docs.kernel.org/admin-guide/mm/kho.html)
  (`admin-guide/mm/kho.rst`): `kho=`, `kho_scratch=` and the debugfs interface.
- [Kexec Handover Subsystem](https://docs.kernel.org/core-api/kho/index.html)
  (`core-api/kho/index.rst`) and
  [Kexec Handover ABI](https://docs.kernel.org/core-api/kho/abi.html) (`core-api/kho/abi.rst`): what
  can be preserved and how.
- [Live Update Orchestrator](https://docs.kernel.org/core-api/liveupdate.html)
  (`core-api/liveupdate.rst`): sessions, file handlers and the reboot hook.
- [Live Update uAPI](https://docs.kernel.org/userspace-api/liveupdate.html)
  (`userspace-api/liveupdate.rst`): `/dev/liveupdate` and its ioctls.
- [Memfd Preservation via LUO](https://docs.kernel.org/mm/memfd_preservation.html)
  (`mm/memfd_preservation.rst`): the only LUO file handler in 7.3.7.
- [Livepatch](https://docs.kernel.org/livepatch/livepatch.html) (`livepatch/livepatch.rst`): the
  alternative for fixes that cannot wait for a kexec reboot.
- [Swap suspend](https://docs.kernel.org/power/swsusp.html) (`power/swsusp.rst`): hibernation, for
  the history of kexec jump.

## E.11 Chapter 12: Testing kexec and kdump in QEMU and CI

- [Kernel Testing Guide](https://docs.kernel.org/dev-tools/testing-overview.html)
  (`dev-tools/testing-overview.rst`): where kexec tests fit among the kernel's test tools.
- [Linux Kernel Selftests](https://docs.kernel.org/dev-tools/kselftest.html)
  (`dev-tools/kselftest.rst`): how to run `tools/testing/selftests/kexec/`, `kho/` and `liveupdate/`.
- [Debugging kernel and modules via gdb](https://docs.kernel.org/process/debugging/gdb-kernel-debugging.html)
  (`process/debugging/gdb-kernel-debugging.rst`): attaching gdb to a QEMU guest.
- [Using kgdb, kdb and the kernel debugger internals](https://docs.kernel.org/process/debugging/kgdb.html)
  (`process/debugging/kgdb.rst`): an in-kernel debugger for hangs during exec.
- [Bisecting a bug](https://docs.kernel.org/admin-guide/bug-bisect.html)
  (`admin-guide/bug-bisect.rst`) and
  [How to verify bugs and bisect regressions](https://docs.kernel.org/admin-guide/verify-bugs-and-bisect-regressions.html)
  (`admin-guide/verify-bugs-and-bisect-regressions.rst`): bisection, which kexec makes faster.
- [Linux Serial Console](https://docs.kernel.org/admin-guide/serial-console.html)
  (`admin-guide/serial-console.rst`): the `console=ttyS0` setup used in every QEMU test.

## E.12 Chapter 13: Troubleshooting

- [The kernel's command-line parameters](https://docs.kernel.org/admin-guide/kernel-parameters.html)
  (`admin-guide/kernel-parameters.rst`): `earlycon`, `earlyprintk`, `ignore_loglevel`, `keep_bootcon`
  and `initcall_debug`.
- [Early Printk](https://docs.kernel.org/arch/x86/earlyprintk.html) (`arch/x86/earlyprintk.rst`): early
  output on x86 when the new kernel stays silent.
- [x86 IOMMU Support](https://docs.kernel.org/arch/x86/iommu.html) (`arch/x86/iommu.rst`): DMA
  remapping faults, a common symptom after a kexec.
- [Ramoops oops/panic logger](https://docs.kernel.org/admin-guide/ramoops.html)
  (`admin-guide/ramoops.rst`): keeping the last log in RAM across a reboot.
- [Dynamic debug](https://docs.kernel.org/admin-guide/dynamic-debug-howto.html)
  (`admin-guide/dynamic-debug-howto.rst`): enabling `pr_debug()` messages in `kernel/kexec*.c`.
- [Tainted kernels](https://docs.kernel.org/admin-guide/tainted-kernels.html)
  (`admin-guide/tainted-kernels.rst`): decoding the taint flags in a crash report.
- [Bug hunting](https://docs.kernel.org/admin-guide/bug-hunting.html)
  (`admin-guide/bug-hunting.rst`): finding the faulting line from an oops.
- [Debugging advice for Linux Kernel developers](https://docs.kernel.org/process/debugging/index.html)
  (`process/debugging/index.rst`): the general debugging index of the kernel documentation.

## E.13 Chapter 14: References

- [Reporting issues](https://docs.kernel.org/admin-guide/reporting-issues.html)
  (`admin-guide/reporting-issues.rst`): how to report a kexec or kdump bug upstream.
- [HOWTO do Linux kernel development](https://docs.kernel.org/process/howto.html)
  (`process/howto.rst`): how kernel development works, for readers who want to follow KHO and LUO.
- [Submitting patches: the essential guide](https://docs.kernel.org/process/submitting-patches.html)
  (`process/submitting-patches.rst`): how to send a fix to the kexec maintainers.

## E.14 Annexes A to C: Scripts and Kconfig Fragments

- [Configuration targets and editors](https://docs.kernel.org/kbuild/kconfig.html) (`kbuild/kconfig.rst`): merging
  the fragments of Annex C into a configuration.
- [Documentation for /proc/sys/kernel/](https://docs.kernel.org/admin-guide/sysctl/kernel.html)
  (`admin-guide/sysctl/kernel.rst`): the sysctls that `kexec-reboot.sh` checks in its preflight.
- [ABI testing files](https://docs.kernel.org/admin-guide/abi-testing-files.html)
  (`ABI/testing/sysfs-kernel-kexec-kdump`): the sysfs files that `kdump-check.sh` reads.

## E.15 Manual Pages

These pages are from the Linux man-pages project and kexec-tools, as published on man7.org. All of
them answered HTTP 200 on 2026-12-05.

- [kexec_load(2)](https://man7.org/linux/man-pages/man2/kexec_load.2.html): both system calls; the
  [kexec_file_load(2)](https://man7.org/linux/man-pages/man2/kexec_file_load.2.html) page points to it.
- [kexec(8)](https://man7.org/linux/man-pages/man8/kexec.8.html): the kexec-tools command (the man7.org
  copy may lag behind 2.0.32; the authoritative text is `kexec/kexec.8` in the source tree).
- [kernel_lockdown(7)](https://man7.org/linux/man-pages/man7/kernel_lockdown.7.html): what lockdown
  restricts, referenced by the kernel's own "see man kernel_lockdown.7" message.
- [reboot(2)](https://man7.org/linux/man-pages/man2/reboot.2.html): `LINUX_REBOOT_CMD_KEXEC` and the
  other reboot commands.
- [memfd_create(2)](https://man7.org/linux/man-pages/man2/memfd_create.2.html): the files that LUO
  preserves.
- [proc(5)](https://man7.org/linux/man-pages/man5/proc.5.html): `/proc/sys/kernel/`, `/proc/iomem`,
  `/proc/cmdline` and `/proc/vmcore`.
