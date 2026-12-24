#!/bin/sh
# ram-only-secrets-install.sh
#
# Fully automates Sections 5.1 (Prerequisites) and 5.2 (One-time setup) of
# ram-only-secrets-pipeline.md. Self-contained -- generates the swap guard,
# the two helper scripts and the systemd unit itself, no other files needed
# alongside it.
#
# The one thing this script cannot and will not automate: your actual
# secret values. It opens nano for exactly that one step and nothing else.
#
# Usage:
#   sudo ./ram-only-secrets-install.sh
#       the guide: a new installation, Telegram reports for an existing one,
#       or recovery from saved values on a new server
#   sudo ./ram-only-secrets-install.sh APP_NAME APP_USER [UID]
#       one new installation, without the questions
#
#   APP_NAME  -- short identifier, e.g. "myapp" (becomes YOUR_APP throughout)
#   APP_USER  -- the unprivileged user that reads the RAM copy (must already exist)
#   UID       -- APP_USER's numeric UID (optional; auto-detected if omitted)
#
# Where to run this from (Section 5.0): if you're keeping this script in a
# version-controlled config repo (Section 7.4 -- the recommended pattern),
# run it from that checkout and it stays there; this script detects a git
# work tree and will not delete itself in that case. If you downloaded it
# as a one-off, run it from /root/ so the automatic cleanup described below
# (and the boot-time/helper-script backstop) can find and remove it. Either
# way, read it before running it as root -- "trust a script you haven't
# read" is not a habit worth starting here.

set -eu

if [ "$(id -u)" -ne 0 ]; then
  echo "Run as root (sudo $0 ...)" >&2
  exit 1
fi

# No plaintext in a core dump of this script or of anything it starts: a
# coredump_filter of 0 leaves memory out of any dump, and every child inherits
# it. Set here, once, before any value is read. A subshell cannot do this for
# itself: its $$ is still this process's.
if [ -e "/proc/$$/coredump_filter" ]; then echo 0 > "/proc/$$/coredump_filter"; fi

# This script reads confirmations and opens nano -- neither works correctly
# piped through something like "curl ... | sudo sh". Worse than just
# failing: a piped invocation can make `read` consume bytes from the same
# stream the shell is still executing script from, producing confusing,
# unpredictable behavior rather than a clean error. Refuse outright instead.
if [ ! -t 0 ]; then
  echo "This script must be run interactively, not piped in -- it asks for" >&2
  echo "confirmations and opens an editor. Save it to a file and run it" >&2
  echo "directly: sudo ./ram-only-secrets-install.sh ..." >&2
  exit 1
fi

# Resolve this script's own absolute path now, before anything else --
# needed later for self-deletion, and $0 alone isn't reliable once the
# working directory might have changed.
case "$0" in
  /*) SELF="$0" ;;
  *)  SELF="$(pwd)/$0" ;;
esac

# The boot unit of an app removes a copy of this script at /root (a backstop, see
# below). When the guide installs a second app, the guard is cut out of this text.
SELF_TEXT=$(cat "$SELF")

echo "== Before anything else =="
printf 'Have you already chosen a password manager (for example Bitwarden or 1Password)? [y/N] '
read -r PM_CHOSEN
case "$PM_CHOSEN" in
  [yY]*) ;;
  *)
    echo
    echo "Choose one first (Bitwarden, 1Password, KeePassXC or pass, for" >&2
    echo "example). What you save there is not an extra" >&2
    echo "copy of the backup -- it IS the backup. If this host is ever lost" >&2
    echo "and nothing was saved to a password manager, the secrets are gone" >&2
    echo "permanently, with no other recovery path. Nothing has been changed yet." >&2
    exit 1
    ;;
esac

name_check() {
# --- name check begin ---
# APP and APP_USER are copied verbatim into generated scripts, a systemd
# unit (where % starts a specifier) and paths, so only characters that need
# no quoting or escaping anywhere are accepted. Letters are spelled out
# rather than written as a-z, which some locales stretch to other letters.
case "$APP" in
  ''|-*|*[!abcdefghijklmnopqrstuvwxyz0123456789_-]*)
    echo "APP_NAME '$APP' is not accepted: use lowercase letters a-z, digits, '-' and '_', not starting with '-'. Nothing has been changed yet." >&2
    exit 1 ;;
esac
case "$APP_USER" in
  ''|-*|*[!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-]*)
    echo "APP_USER '$APP_USER' is not accepted: use letters a-z or A-Z, digits, '.', '-' and '_', not starting with '-'. Nothing has been changed yet." >&2
    exit 1 ;;
esac
if [ "${#APP}" -gt 64 ] || [ "${#APP_USER}" -gt 32 ]; then
  echo "APP_NAME may have at most 64 characters, APP_USER at most 32. Nothing has been changed yet." >&2
  exit 1
fi
if [ -n "${3:-}" ]; then
  case "$3" in
    *[!0123456789]*)
      echo "UID '$3' is not a number. Nothing has been changed yet." >&2
      exit 1 ;;
  esac
fi
# --- name check end ---
}

GUIDE=1 NOTIFY_NAME='' SB_RECOVERED='' FINAL='' RT_STOPPED=0
if [ $# -gt 0 ]; then
  GUIDE=0
  APP="${1:?Usage: $0 [APP_NAME APP_USER [UID]]}"
  APP_USER="${2:?Usage: $0 [APP_NAME APP_USER [UID]]}"
  name_check "$APP" "$APP_USER" "${3:-}"

  APP_UID="${3:-$(id -u "$APP_USER" 2>/dev/null || true)}"

  if [ -z "$APP_UID" ]; then
    echo "Could not determine a UID for '$APP_USER' -- does that user exist yet?" >&2
    echo "Create it first, or pass the UID explicitly as the 3rd argument." >&2
    exit 1
  fi
fi

# --- ros-lib begin ---
# Swap-safety guard for the RAM-only secrets pipeline.
#
# This block is the single source of the swap rules. The installer runs it
# directly (Section 5.1, before anything is changed) and copies it byte for
# byte into /usr/local/sbin/YOUR_APP-secrets-guard, which the boot unit and
# both helper scripts call. tests/run.sh loads the same lines, and checks
# that documentation/COMPONENTS.md Section 4.5 prints them unchanged. The
# rules therefore exist once and cannot drift apart.
#
# The rule: swap is acceptable only when no swapped-out page can reach
# persistent disk. Every active swap area must be a zram device (compressed
# RAM) without a writeback backing device, and kdump must not be armed while
# such swap is on. Whatever this code cannot positively prove safe, it
# refuses. There is no override, by design.
#
# Kernel line numbers are from Linux stable v7.0.14, the source of Ubuntu
# 26.04's 7.0.0-34 kernel:
#   https://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git/plain/<path>?h=v7.0.14
# Documentation/ paths are from mainline v7.0:
#   https://raw.githubusercontent.com/torvalds/linux/v7.0/<path>
# Debian 13 (6.12) and Ubuntu 24.04 (6.8) behave the same for every rule
# used here; COMPONENTS.md Section 4.5 lists the per-version references.

# Files the checks read. Plain assignments on purpose, never
# ${VAR:-default}: no environment variable can point a real run at other
# files, because that would be an override flag under another name.
# tests/run.sh changes them after loading this block, to point at fixtures.
ROS_SWAPS=/proc/swaps
ROS_DEVICES=/proc/devices
ROS_MOUNTINFO=/proc/self/mountinfo
ROS_OSRELEASE=/proc/sys/kernel/osrelease
ROS_SYS_BLOCK=/sys/dev/block
ROS_SYS_KERNEL=/sys/kernel
ROS_SYS_POWER=/sys/power

ros_me=${0##*/}
ros_say() { printf '%s: %s\n' "$ros_me" "$*" >&2; }
ros_info() { printf '%s: %s\n' "$ros_me" "$*"; }

# The only seven operations a test cannot fake without root: asking whether
# a path is a block device, reading its device number, mounting a noswap
# tmpfs, mounting a ramfs, umount, comparing this process's mount
# namespace with PID 1's, and making a directory root-only. tests/run.sh
# replaces exactly these seven, plus ros_pause so the tests don't wait;
# everything else runs as is.
ros_is_blockdev() { [ -b "$1" ]; }
# stat prints a device node's major and minor number in hex, lowercase and
# without "0x", and -L follows a symlink to the node. GNU coreutils does,
# and so do the Rust uutils that Ubuntu 26.04 installs as coreutils by
# default: uutils 0.8.0 src/uu/stat/src/stat.rs:1133,1136 (major()/minor()
# of st_rdev), :683-697 (hex output), :975 (-L). coreutils is already
# required (sha256sum, base64 -w0, shred).
ros_stat_devnum() { stat -L -c '%t %T' -- "$1" 2>/dev/null; }
# 0 only if this process shares PID 1's mount namespace, i.e. a mount made
# here is the host's mount. Reading /proc/1/ns/mnt needs root (proc(5),
# /proc/pid/ns/); anything unreadable counts as "not the same". Inside a
# container PID 1 is the container's init, so the check passes there and
# the kernel's own refusal of the noswap mount (see below) takes over.
ros_same_mount_ns() {
  ros_ns_self=$(readlink /proc/self/ns/mnt 2>/dev/null) || return 1
  ros_ns_init=$(readlink /proc/1/ns/mnt 2>/dev/null) || return 1
  [ -n "$ros_ns_self" ] && [ "$ros_ns_self" = "$ros_ns_init" ]
}
ros_pause() { sleep 1; }
# size=4m: one systemd credential may be up to 1 MiB (CREDENTIAL_SIZE_MAX,
# systemd v259 src/shared/creds-util.h:12), and while YOUR_APP-secrets-open
# compares, the edit tmpfs holds up to three copies of a bundle that size
# (the edit copy, the running-only lines, and those lines again appended
# below the marker). tmpfs takes RAM only for what is written. mode=0700
# keeps the directory root-only until the unit's next ExecStart= line
# hands it to YOUR_APP_USER, the same step that ran before this mount
# existed (on a ramfs, that line keeps root as the owner instead; see
# below).
ros_mount_noswap() {
  mount -t tmpfs -o noswap,size=4m,nr_inodes=16,mode=0700,nosuid,nodev,noexec tmpfs "$1"
}
# ramfs where noswap is unavailable (kernel older than 6.4, or the noswap
# mount refused). Its pages are never swapped: ramfs_get_inode() marks every
# mapping unevictable (fs/ramfs/inode.c, mapping_set_unevictable()), which
# is why systemd falls back to ramfs for $CREDENTIALS_DIRECTORY too. ramfs
# ignores every option but mode and has no size limit, so "only root (or a
# trusted user) should be allowed write access to a ramfs mount"
# (Documentation/filesystems/ramfs-rootfs-initramfs.rst). On a ramfs the
# unit therefore keeps root as the owner of the directory and .env, with
# read-only access for group YOUR_APP_USER. nosuid,nodev,noexec are
# generic mount flags.
ros_mount_ramfs() {
  mount -t ramfs -o mode=0700,nosuid,nodev,noexec ramfs "$1"
}
ros_umount() { umount "$1"; }
# Hands a directory to root alone. chown comes first: the owner of a
# directory can write to it whatever its mode says, so while the application
# user still owned it, it could swap entries under root's feet.
ros_lock_dir() { chown root:root -- "$1" && chmod 0700 -- "$1"; }

# zram registers one dynamic block major named "zram"
# (drivers/block/zram/zram_drv.c:3286, register_blkdev(0, "zram")), listed
# under "Block devices:" in /proc/devices. That number, not a device name,
# identifies a zram device below: a device node can be called anything.
# Prints nothing if the zram module isn't loaded.
ros_zram_major() {
  [ -r "$ROS_DEVICES" ] || return 0
  ros_zm_block=0
  while read -r ros_zm_a ros_zm_b; do
    if [ "$ros_zm_a" = Block ]; then ros_zm_block=1; continue; fi
    if [ "$ros_zm_block" = 1 ] && [ "$ros_zm_b" = zram ]; then
      # Digits only, so a garbled line can never compare as a match below.
      case "$ros_zm_a" in ''|*[!0-9]*) return 0 ;; esac
      printf '%s\n' "$ros_zm_a"
      return 0
    fi
  done < "$ROS_DEVICES"
  return 0
}

ros_swap_remedy() {
  ros_say "Fix: swapoff '$1', then remove it from /etc/fstab or its systemd swap unit (systemctl list-units --type=swap --all) so it does not come back at boot. zram swap without a writeback device is accepted instead; see documentation/COMPONENTS.md Section 4.5."
}

# ros_check_one_swap FILENAME TYPE: one line of /proc/swaps.
ros_check_one_swap() {
  ros_f=$1 ros_t=$2

  # The kernel prints "partition" for a block device and "file" for
  # anything else (mm/swapfile.c:3002). A swap file sits on a filesystem,
  # so its pages land on disk by definition.
  if [ "$ros_t" != partition ]; then
    if [ "$ros_t" = file ]; then
      ros_say "swap file '$ros_f' is active. A swap file lives on a filesystem, so swapped-out pages land on disk. Refusing."
    else
      ros_say "swap area '$ros_f' has type '$ros_t', which is not a block device. Refusing."
    fi
    ros_swap_remedy "$ros_f"
    return 1
  fi

  # Names are printed with space, tab, newline and backslash escaped as
  # \ooo (seq_file_path, mm/swapfile.c:2998), so a deleted node shows up as
  # "...\040(deleted)". A zram node never needs escaping: refuse rather
  # than guess what an escaped name points at.
  case "$ros_f" in
    *\\*)
      ros_say "swap device name '$ros_f' contains escaped characters (a deleted node, or unusual characters in the path). Refusing."
      ros_swap_remedy "$ros_f"
      return 1 ;;
  esac
  # Also refuses a node this mount namespace cannot see (e.g. a private /dev).
  if ! ros_is_blockdev "$ros_f"; then
    ros_say "swap device '$ros_f' is not a block device visible from here. Refusing."
    ros_swap_remedy "$ros_f"
    return 1
  fi

  # Exactly two hex words, "MAJOR MINOR"; anything else is refused.
  ros_dn=$(ros_stat_devnum "$ros_f") || ros_dn=
  ros_h1=${ros_dn%% *} ros_h2=${ros_dn#* }
  case "$ros_dn" in *" "*) ;; *) ros_h1= ;; esac
  case "$ros_h1:$ros_h2" in
    :*|*:|*:*:*|*[!0-9a-fA-F:]*)
      ros_say "cannot read the device number of '$ros_f' (got '$ros_dn'; is stat from coreutils installed?). Refusing."
      return 1 ;;
  esac
  ros_maj=$((0x$ros_h1)) ros_min=$((0x$ros_h2))

  if [ -z "$ros_zmaj" ] || [ "$ros_maj" -ne "$ros_zmaj" ]; then
    ros_say "swap device '$ros_f' ($ros_maj:$ros_min) is not a zram device. Swap on a disk partition, LVM volume, loop device or any other real block device can put swapped-out secrets on disk. Refusing."
    ros_swap_remedy "$ros_f"
    return 1
  fi

  # /sys/dev/block/MAJ:MIN is the device's own sysfs directory
  # (Documentation/ABI/testing/sysfs-dev), where zram keeps its attributes.
  ros_sys=$ROS_SYS_BLOCK/$ros_maj:$ros_min
  if [ -e "$ros_sys/backing_dev" ]; then
    # "none" when unset, otherwise the backing partition's path
    # (zram_drv.c:709-712). With a backing device set, a write to
    # /sys/block/zramN/writeback moves pages onto that partition
    # (Documentation/admin-guide/blockdev/zram.rst, "writeback"); without
    # one, writeback_store() returns -ENODEV (zram_drv.c:1258-1259), and the
    # writeback path is the only place zram submits a write bio to anything.
    #
    # The answer cannot change while the device stays swapped on:
    # backing_dev can only be set before disksize (-EBUSY afterwards,
    # zram_drv.c:743-745), a reset is refused while the device is open
    # (zram_drv.c:2951), and swapon holds it open exclusively until swapoff
    # (mm/swapfile.c:3372). Adding a backing device means swapoff, reset,
    # set, swapon, and the next check sees it.
    if ! ros_bd=$(cat "$ros_sys/backing_dev" 2>/dev/null); then
      ros_say "cannot read $ros_sys/backing_dev for zram swap '$ros_f'. Refusing."
      return 1
    fi
    if [ "$ros_bd" != none ]; then
      ros_say "zram swap '$ros_f' has writeback backing device '$ros_bd'. zram can move swapped-out pages, secrets included, onto that partition. Refusing."
      ros_say "Fix: swapoff '$ros_f', drop the backing device (zram-generator: remove writeback-device= from zram-generator.conf; otherwise stop writing /sys/block/zramN/backing_dev), then set the device up again. Pages written back earlier stay on that partition: wipe it."
      return 1
    fi
  elif [ -e "$ros_sys/disksize" ]; then
    # A zram device with no backing_dev attribute at all: the kernel was
    # built with CONFIG_ZRAM_WRITEBACK=n, which compiles the attribute and
    # the whole writeback path out (zram_drv.c:3001-3003, 3025-3027).
    :
  else
    ros_say "no zram attributes for '$ros_f' under $ros_sys. Refusing."
    return 1
  fi
  return 0
}

# ros_swap_is_ram_only: 0 if there is no active swap, or if every active
# swap area is a zram device without a writeback backing device. Sets
# ros_swap_count and ros_swap_summary for the caller.
ros_swap_is_ram_only() {
  ros_swap_count=0
  ros_swap_summary="no active swap"
  ros_zmaj=

  # /proc/swaps exists only in kernels built with CONFIG_SWAP
  # (mm/swapfile.c:3041). Missing while the rest of /proc is there: this
  # kernel cannot swap at all. Missing along with it: /proc isn't mounted
  # and nothing can be proven.
  if [ ! -e "$ROS_SWAPS" ]; then
    if [ -e "$ROS_DEVICES" ]; then
      ros_swap_summary="kernel built without swap support"
      return 0
    fi
    ros_say "cannot find $ROS_SWAPS or $ROS_DEVICES; is /proc mounted? Refusing."
    return 1
  fi
  # The check this replaces skipped itself when the file was unreadable,
  # i.e. it failed open. An unreadable swap list proves nothing: refuse.
  # Read the file with one read(2) and parse the copy. /proc/swaps is a
  # seq_file: whenever a read(2) finds the seq_file buffer empty, the
  # kernel restarts the listing at the saved record number
  # (fs/seq_file.c:226), and swap_start() finds that record by counting
  # the swap areas in use at that moment, holding swapon_mutex only until
  # that read(2) returns (mm/swapfile.c:2936-2955). A shell's read builtin
  # issues many small read(2) calls, so a swapoff between two of them
  # could shift the count and skip the next entry. cat asks for far more
  # than the file holds, and one read(2) then fills every record that fits
  # in the one-page buffer in a single pass (fs/seq_file.c:255-280) -- all
  # of them, unless dozens of long-named swap areas are active.
  if [ ! -r "$ROS_SWAPS" ] || ! ros_swaps=$(cat "$ROS_SWAPS" 2>/dev/null); then
    ros_say "cannot read $ROS_SWAPS, so active swap cannot be ruled out. Refusing."
    return 1
  fi

  ros_zmaj=$(ros_zram_major)
  ros_ok=
  # The here-document feeds the copy to the loop without a subshell, so
  # the counters survive. Expanded text is not rescanned for backslashes,
  # so escaped names like "\040" reach the check below unchanged. Every
  # refusal inside returns from the function; the only way the group
  # itself can fail is a here-document the shell could not set up (older
  # bash writes it to a temporary file), and then nothing was checked.
  {
    # Fixed header line (mm/swapfile.c:2990). Anything else means the
    # format changed and this parser can no longer be trusted.
    IFS= read -r ros_line || ros_line=
    case "$ros_line" in
      Filename*) ;;
      *) ros_say "unexpected first line in $ROS_SWAPS: '$ros_line'. Refusing."
         return 1 ;;
    esac
    # "|| [ -n ... ]" still checks a last line without a trailing newline.
    while read -r ros_file ros_type _ || [ -n "$ros_file" ]; do
      [ -n "$ros_file" ] || continue
      ros_swap_count=$((ros_swap_count + 1))
      ros_check_one_swap "$ros_file" "$ros_type" || return 1
      ros_ok="$ros_ok $ros_file"
    done
  } <<ROS_SWAPS_EOF || { ros_say "could not parse the copy of $ROS_SWAPS. Refusing."; return 1; }
$ros_swaps
ROS_SWAPS_EOF

  if [ "$ros_swap_count" -gt 0 ]; then
    ros_swap_summary="active swap is zram only, without a writeback device:$ros_ok"
  fi
  return 0
}

# ros_kdump_armed: 0 if a crash kernel is loaded, or memory is reserved for
# one (kdump-tools loads it later in boot than this unit runs).
#
# Why it matters once zram is on: after a panic, the capture kernel saves
# memory to /var/crash (kdump-tools' KDUMP_COREDIR default). Its default
# filter, makedumpfile -d 31, drops page cache and process memory, but
# zram's compressed pool is kernel memory and is kept, and the crash
# utility can decompress zram-swapped pages from such a dump (crash
# diskdump.c try_zram_decompress). That puts swapped-out secrets in a file
# on disk. (Read from makedumpfile's source, not tested on a real dump.)
#
# 7.0 has /sys/kernel/kexec/crash_{loaded,size}
# (Documentation/ABI/testing/sysfs-kernel-kexec-kdump) plus best-effort
# compat links /sys/kernel/kexec_crash_* (kernel/kexec_core.c:1332-1333);
# 6.8 and 6.12 have only the latter. Neither present: kernel built without
# CONFIG_CRASH_DUMP, so no kdump. Present but unreadable or not a number:
# treated as armed (fail closed).
#
# crash_size fails with EBUSY while another task holds the kexec lock, for
# example while kdump-tools loads the crash kernel
# (kernel/crash_core.c:352-364, passed on by kernel/kexec_core.c:1271-1279).
# One retry after a second keeps such an overlap from turning into a
# refusal; a second failure still counts as armed.
ros_kdump_armed() {
  if [ -e "$ROS_SYS_KERNEL/kexec/crash_loaded" ] || [ -e "$ROS_SYS_KERNEL/kexec/crash_size" ]; then
    ros_kl=$ROS_SYS_KERNEL/kexec/crash_loaded ros_ks=$ROS_SYS_KERNEL/kexec/crash_size
  elif [ -e "$ROS_SYS_KERNEL/kexec_crash_loaded" ] || [ -e "$ROS_SYS_KERNEL/kexec_crash_size" ]; then
    ros_kl=$ROS_SYS_KERNEL/kexec_crash_loaded ros_ks=$ROS_SYS_KERNEL/kexec_crash_size
  else
    return 1
  fi
  ros_kload=$(cat "$ros_kl" 2>/dev/null) || return 0
  if ! ros_ksize=$(cat "$ros_ks" 2>/dev/null); then
    ros_pause
    if ! ros_ksize=$(cat "$ros_ks" 2>/dev/null); then
      ros_say "cannot read $ros_ks (the kernel answers EBUSY while a crash kernel is being loaded; try again in a moment). Counted as armed."
      return 0
    fi
  fi
  case "$ros_kload" in 0|1) ;; *) return 0 ;; esac
  case "$ros_ksize" in ''|*[!0-9]*) return 0 ;; esac
  [ "$ros_kload" = 1 ] && return 0
  [ "$ros_ksize" -gt 0 ] && return 0
  return 1
}

# ros_hibernation_note: information only, never a refusal.
# The kernel writes a hibernation image only to an ACTIVE swap area
# (kernel/power/swap.c:343-346 -> swap_type_of()/find_first_swap(), which
# skip anything not swapped on, mm/swapfile.c:1994-2036). After the checks
# above that can only be zram, which is RAM and gone at power-off. A
# resume device on a disk is harmless while that disk is not swapped on,
# but it shows this host is set up to hibernate to disk.
ros_hibernation_note() {
  # "disk" is listed only while hibernation is possible at all
  # (kernel/power/main.c:762-763).
  ros_pstate=$(cat "$ROS_SYS_POWER/state" 2>/dev/null) || return 0
  case " $ros_pstate " in *" disk "*) ;; *) return 0 ;; esac
  # MAJ:MIN of the resume device, "0:0" when none is set
  # (kernel/power/hibernate.c:1284).
  ros_resume=$(cat "$ROS_SYS_POWER/resume" 2>/dev/null) || return 0
  case "$ros_resume" in ''|0:0) return 0 ;; esac
  ros_rzmaj=$(ros_zram_major)
  if [ -n "$ros_rzmaj" ] && [ "${ros_resume%%:*}" = "$ros_rzmaj" ]; then
    return 0
  fi
  ros_say "note: hibernation is enabled and resume device $ros_resume is configured. It is not an active swap area (the check above would have refused it), so no image can be written there now. If it is ever swapped on again, hibernating writes all of RAM, these secrets included, to that disk. Consider nohibernate on the kernel command line and AllowHibernation=no in a systemd sleep.conf.d drop-in."
  return 0
}

# tmpfs "noswap" arrived in Linux 6.4 (commit 2c6efe9cf2d7, "shmem: add
# support to ignore swap"; Documentation/filesystems/tmpfs.rst). Ubuntu
# 24.04 (6.8), Debian 13 (6.12) and Ubuntu 26.04 (7.0) all have it.
ros_kernel_has_tmpfs_noswap() {
  ros_rel=$(cat "$ROS_OSRELEASE" 2>/dev/null) || return 1
  ros_kmaj=${ros_rel%%.*}
  ros_krest=${ros_rel#*.}
  ros_kmin=${ros_krest%%[!0-9]*}
  case "$ros_kmaj:$ros_kmin" in *[!0-9:]*|:*|*:) return 1 ;; esac
  [ "$ros_kmaj" -gt 6 ] && return 0
  [ "$ros_kmaj" -eq 6 ] && [ "$ros_kmin" -ge 4 ] && return 0
  return 1
}

ros_has_opt() {
  case ",$2," in *",$1,"*) return 0 ;; esac
  return 1
}

# ros_mounts_at DIR: sets ros_mcount (how many mounts sit exactly at DIR),
# plus ros_mfs and ros_mopts (filesystem type and superblock options of the
# last one) from /proc/self/mountinfo. Superblock options come after the
# " - " separator; tmpfs lists ",noswap" there (mm/shmem.c:4955-4956).
ros_mounts_at() {
  ros_mcount=0 ros_mfs='' ros_mopts=''
  [ -r "$ROS_MOUNTINFO" ] || return 1
  while read -r _ _ _ _ ros_mp ros_rest; do
    [ "$ros_mp" = "$1" ] || continue
    case "$ros_rest" in *" - "*) ;; *) continue ;; esac
    ros_tail=${ros_rest#* - }       # FSTYPE SOURCE SUPEROPTIONS
    ros_mfs=${ros_tail%% *}
    ros_tail=${ros_tail#* }         # SOURCE SUPEROPTIONS
    ros_mopts=${ros_tail#* }
    ros_mopts=${ros_mopts%% *}
    ros_mcount=$((ros_mcount + 1))
  done < "$ROS_MOUNTINFO"
  return 0
}

# ros_unswappable_mount: 0 if the one mount ros_mounts_at found is a
# noswap tmpfs or a ramfs, the two filesystems whose pages are never
# swapped; ros_mdesc then names which.
ros_unswappable_mount() {
  if [ "$ros_mfs" = tmpfs ] && ros_has_opt noswap "$ros_mopts"; then
    ros_mdesc='noswap tmpfs'
    return 0
  fi
  if [ "$ros_mfs" = ramfs ]; then
    ros_mdesc=ramfs
    return 0
  fi
  return 1
}

# ros_mount_secrets_dir DIR: make DIR its own tmpfs with "noswap", so the
# decrypted file in it can never be paged out, whatever swap gets switched
# on after the check ran. shmem_writeout() puts noswap pages straight back
# (mm/shmem.c:1601) and their mapping is unevictable (mm/shmem.c:3106-3107).
# The boot unit uses it for /run/YOUR_APP-secrets, and both the installer
# and YOUR_APP-secrets-open for /run/YOUR_APP-secrets-edit, where the
# plaintext edit copy lives.
#
# Idempotent, because YOUR_APP-secrets-commit restarts the unit: a noswap
# tmpfs or ramfs already at DIR is reused as is. It never stacks a second tmpfs on
# top (that would hide the old plaintext, not free it) and never remounts
# (noswap cannot be added on remount, mm/shmem.c:4850-4855). It needs
# CAP_SYS_ADMIN in the initial user namespace (mm/shmem.c:4693-4698) and
# PID 1's mount namespace, and refuses in any other: a mount made in a
# private namespace is invisible to the application, and the check below
# would vouch for a directory the application never sees. systemd gives a
# unit its own namespace for many settings (PrivateTmp=, ProtectSystem=,
# ProtectHome=, ReadOnlyPaths=, PrivateDevices= and more; systemd v259
# src/core/execute.c:259-346, exec_needs_mount_namespace()), so keep all
# of them off the unit that runs this.
#
# Where noswap is not available (kernel older than 6.4, or the mount is
# refused), it mounts a ramfs instead (ros_mount_ramfs above). Only if that
# is refused too, e.g. in an unprivileged container, it warns and leaves
# DIR a plain directory on /run, the layout this pipeline always used. The
# swap check stays the gate then, as it always was; the only swap it lets
# through is zram, which is RAM. What it never does is let a file land in
# a mount it cannot vouch for.
ros_mount_secrets_dir() {
  ros_dir=$1
  case "$ros_dir" in
    /?*) ;;
    *) ros_say "mount: need an absolute directory, got '$ros_dir'."; return 2 ;;
  esac
  if ! ros_same_mount_ns; then
    ros_say "this process does not run in PID 1's mount namespace (or cannot compare the two; that needs root), so a mount made here would not be the one the application sees. A drop-in probably gives the unit a private namespace (systemctl cat on the unit shows it; see the list in COMPONENTS.md Section 4.2). Refusing; nothing was written to $ros_dir."
    return 1
  fi
  if ! ros_mounts_at "$ros_dir"; then
    ros_say "cannot read $ROS_MOUNTINFO. Refusing; nothing was written to $ros_dir."
    return 1
  fi
  if [ "$ros_mcount" -gt 1 ]; then
    ros_say "$ros_dir has $ros_mcount mounts stacked on it. Refusing; nothing was written to it. Unmount them (umount $ros_dir until it is a plain directory) and try again."
    return 1
  fi
  if [ "$ros_mcount" -eq 1 ]; then
    if ros_unswappable_mount; then
      ros_info "$ros_dir is already a $ros_mdesc; reusing it."
      return 0
    fi
    ros_say "$ros_dir is already a mount point ($ros_mfs: $ros_mopts) but neither a noswap tmpfs nor a ramfs. Refusing; nothing was written to it. Unmount it (umount $ros_dir) and try again."
    return 1
  fi

  # Moving from the old layout: a .env left in the plain directory sits on
  # /run's shared, swappable tmpfs. It holds plaintext, so it is shredded,
  # like every plaintext file here, before the new mount hides it, where it
  # would linger unseen until reboot. (The edit directory never holds a
  # .env, so there this does nothing.) That directory belongs to the
  # application user, who can put anything at the .env path, and this runs
  # as root: shred follows a symlink and would overwrite its target. Only a
  # regular file is shredded; anything else (a symlink, which holds no
  # plaintext) is just unlinked. And the application user could swap .env
  # between the check and the shred, so the directory goes to root first
  # (/run is root's, so the directory itself cannot be swapped); the unit's
  # next ExecStart= line hands it back, as it does after a fresh mount.
  if [ -d "$ros_dir" ] && ! ros_lock_dir "$ros_dir"; then
    ros_say "cannot make $ros_dir root-only. Refusing; nothing was written to it."
    return 1
  fi
  if [ -f "$ros_dir/.env" ] && [ ! -L "$ros_dir/.env" ]; then
    shred -u -- "$ros_dir/.env"
  else
    rm -f -- "$ros_dir/.env"
  fi
  if [ ! -d "$ros_dir" ] && ! mkdir -m 0700 -- "$ros_dir"; then
    ros_say "cannot create $ros_dir. Refusing; nothing was written to it."
    return 1
  fi

  if ros_kernel_has_tmpfs_noswap; then
    if ros_mount_noswap "$ros_dir"; then
      if ! ros_mounts_at "$ros_dir" || [ "$ros_mcount" -ne 1 ] ||
         [ "$ros_mfs" != tmpfs ] || ! ros_has_opt noswap "$ros_mopts"; then
        ros_umount "$ros_dir" 2>/dev/null || true
        ros_say "the new tmpfs on $ros_dir does not report noswap in $ROS_MOUNTINFO. Unmounted it again. Refusing; nothing was written to it."
        return 1
      fi
      ros_info "mounted a noswap tmpfs on $ros_dir."
      return 0
    fi
    if ! ros_mounts_at "$ros_dir" || [ "$ros_mcount" -ne 0 ]; then
      ros_say "mount failed but something is mounted at $ros_dir now. Refusing; nothing was written to it."
      return 1
    fi
    ros_say "warning: could not mount a noswap tmpfs on $ros_dir (see mount's error above). Trying ramfs instead."
  else
    ros_info "kernel '$(cat "$ROS_OSRELEASE" 2>/dev/null)' predates tmpfs noswap (Linux 6.4); using ramfs for $ros_dir instead."
  fi

  if ros_mount_ramfs "$ros_dir"; then
    if ! ros_mounts_at "$ros_dir" || [ "$ros_mcount" -ne 1 ] || [ "$ros_mfs" != ramfs ]; then
      ros_umount "$ros_dir" 2>/dev/null || true
      ros_say "the new ramfs on $ros_dir does not show up as ramfs in $ROS_MOUNTINFO. Unmounted it again. Refusing; nothing was written to it."
      return 1
    fi
    ros_info "mounted a ramfs on $ros_dir (never swapped)."
    return 0
  fi
  if ! ros_mounts_at "$ros_dir" || [ "$ros_mcount" -ne 0 ]; then
    ros_say "mount failed but something is mounted at $ros_dir now. Refusing; nothing was written to it."
    return 1
  fi
  ros_say "warning: could not mount a ramfs on $ros_dir either (see mount's error above). It stays a plain directory on /run's shared tmpfs, whose pages the kernel may swap; the swap check remains the only protection."
  return 0
}

# ros_noswap_status DIR: report, never refuse, whether DIR is a noswap
# tmpfs or a ramfs. When the boot unit falls back to the plain directory, it
# says so only in the journal; YOUR_APP-secrets-open and -commit call this,
# so the fallback also shows up where the operator is looking.
ros_noswap_status() {
  if ! ros_mounts_at "$1"; then
    ros_say "warning: cannot read $ROS_MOUNTINFO, so whether $1 is a noswap tmpfs or a ramfs is unknown."
    return 0
  fi
  if [ "$ros_mcount" -eq 1 ] && ros_unswappable_mount; then
    ros_info "$1 is a $ros_mdesc."
    return 0
  fi
  if [ "$ros_mcount" -eq 0 ]; then
    ros_say "warning: $1 is a plain directory on /run's shared tmpfs, neither a noswap tmpfs nor a ramfs. Files in it can be swapped out; while the swap check passes, only into zram. The journal of the unit that mounts it (journalctl -b) says why; restarting that unit tries the mount again."
  else
    ros_say "warning: $1 has $ros_mcount mount(s) on it, not a single noswap tmpfs or ramfs. Files in it can be swapped out; while the swap check passes, only into zram."
  fi
  return 0
}

# ros_guard: the single gate for the installer, the boot unit and both
# helper scripts.
ros_guard() {
  ros_swap_is_ram_only || return 1
  if [ "$ros_swap_count" -gt 0 ] && ros_kdump_armed; then
    ros_say "zram swap is active and kdump is armed (a crash kernel is loaded, or memory is reserved for one via crashkernel=). After a kernel panic, the dump written to /var/crash keeps zram's compressed pool, swapped-out secrets included. Refusing."
    ros_say "Fix, one of: switch zram swap off; or switch kdump off for good by removing crashkernel= from the kernel command line (Ubuntu: /etc/default/grub.d/kdump-tools.cfg, then update-grub and reboot). USE_KDUMP=0 alone keeps the memory reserved and is still refused. Until the next boot only: kdump-config unload, then echo 0 > /sys/kernel/kexec/crash_size (/sys/kernel/kexec_crash_size before Linux 7.0)."
    return 1
  fi
  ros_hibernation_note
  ros_info "swap check passed: $ros_swap_summary."
  return 0
}

# ros_render_guard NAME SOURCE: print the standalone guard script, i.e.
# this block cut out of SOURCE (the installer) between its two marker
# lines, plus a header and the call to ros_main. Used by the installer and
# by tests/run.sh; never called inside the installed guard itself.
ros_render_guard() {
  printf '#!/bin/sh\n'
  printf '# %s -- generated by ram-only-secrets-install.sh\n' "$1"
  printf '# from the ros-lib block below. Rules and references:\n'
  printf '# documentation/COMPONENTS.md Section 4.5.\n'
  printf '# Usage: %s check | %s mount DIRECTORY | %s status DIRECTORY\n' "$1" "$1" "$1"
  sed -n '/^# --- ros-lib begin ---$/,/^# --- ros-lib end ---$/p' "$2"
  # shellcheck disable=SC2016 # "$@" is meant literally, for the new script
  printf 'ros_main "$@"\n'
}

ros_usage() { ros_say "usage: $ros_me check | $ros_me mount DIRECTORY | $ros_me status DIRECTORY"; }

# ros_main: entry point of the installed guard. No flags beyond these three
# subcommands, and none that weakens a check.
ros_main() {
  case "${1:-check}" in
    check)
      if [ $# -gt 1 ]; then ros_usage; return 2; fi
      if ros_guard; then return 0; fi
      ros_say "No override exists. Nothing was changed."
      return 1 ;;
    mount)
      if [ $# -ne 2 ]; then ros_usage; return 2; fi
      ros_mount_secrets_dir "$2" ;;
    status)
      if [ $# -ne 2 ]; then ros_usage; return 2; fi
      ros_noswap_status "$2" ;;
    *)
      ros_usage
      return 2 ;;
  esac
}
# --- ros-lib end ---
# The guide says in one line what is running; warnings and errors stay.
if [ "$GUIDE" -eq 1 ]; then ros_info() { :; }; fi
made() { [ "$GUIDE" -eq 1 ] || echo "$@"; }

[ "$GUIDE" -eq 1 ] || echo "== Checking this server =="

# Swap is accepted only when it cannot put anything on persistent disk.
# tmpfs (where the RAM-only .env file will live, Section 3) is swappable
# like any other memory: with a swap partition or swap file active, the
# kernel can page decrypted secrets out to it under memory pressure --
# exactly the plaintext-on-disk exposure this pipeline exists to prevent,
# just relocated. zram is the one exception, since it swaps into
# compressed RAM; ros_guard (the ros-lib block above) accepts it only
# without a writeback backing device and only while kdump is off, and
# refuses everything else. A hard requirement, not a tunable: there is no
# override flag for this check.
if ! ros_guard; then
  echo >&2
  echo "SWAP CHECK FAILED -- refusing to install." >&2
  echo >&2
  echo "Active swap on this host:" >&2
  cat /proc/swaps >&2 || true
  echo >&2
  echo "Swap is accepted only as zram without a writeback device, and only" >&2
  echo "while kdump is off. Anything else can put decrypted secrets on disk." >&2
  echo "See documentation/ABOUT.md Section 2 and documentation/COMPONENTS.md" >&2
  echo "Section 4.5 for the full reasoning." >&2
  echo >&2
  echo "There is no override flag for this check. Nothing has been changed yet." >&2
  exit 1
fi

FAIL=0

if ! command -v systemd-creds >/dev/null 2>&1; then
  # systemd-creds and LoadCredentialEncrypted= arrived in systemd 250. Below
  # that, a package upgrade within the same release does not get there.
  SD_VER=$(systemctl --version 2>/dev/null | sed -n '1s/^systemd \([0-9][0-9]*\).*/\1/p')
  if [ -n "$SD_VER" ] && [ "$SD_VER" -lt 250 ]; then
    echo "MISSING: systemd-creds -- systemd $SD_VER found, 250 or newer required" >&2
    echo "  (systemd-creds and LoadCredentialEncrypted=). Upgrading packages within" >&2
    echo "  this release will not get there; upgrade the release itself:" >&2
    echo "  Ubuntu 22.04: sudo do-release-upgrade   (to 24.04)" >&2
    echo "  Debian 11:    upgrade to Debian 12 or 13 (see the Debian release notes)" >&2
  else
    echo "MISSING: systemd-creds (part of the systemd package)" >&2
    echo "  Debian/Ubuntu: sudo apt update && sudo apt install --only-upgrade systemd" >&2
    echo "  Fedora/RHEL:   sudo dnf upgrade systemd" >&2
  fi
  FAIL=1
fi

for tool in shred base64 od cut tr cat sha256sum install stat readlink timeout getent systemctl awk dd; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "MISSING: $tool" >&2
    FAIL=1
  fi
done

if [ "$FAIL" -ne 0 ]; then
  echo "Install what's missing above, then re-run this script. Nothing has been changed yet." >&2
  exit 1
fi

# Home directory from the passwd database; no eval of the argument. Resolved
# only now, after the loop above has confirmed getent exists; nothing uses it
# before the unit file is written.
app_account() {
APP_HOME="$(getent passwd "$APP_USER" | cut -d: -f6)"
# /nonexistent says "no home, on purpose" (the notifier's own account has it).
if [ -z "$APP_HOME" ] || { [ ! -d "$APP_HOME" ] && [ "$APP_HOME" != /nonexistent ]; }; then
  echo "Warning: resolved home directory '$APP_HOME' for '$APP_USER' does not exist." >&2
  echo "The boot-time history-cleanup line will simply skip files under it -- harmless, but check APP_USER is right." >&2
  # No passwd entry yet (UID given as 3rd argument): never let the cleanup
  # paths become /.bash_history. /nonexistent must not exist (Debian policy).
  APP_HOME="${APP_HOME:-/nonexistent}"
fi

# Local account list read by the group check below (tests point it at a fixture).
ROS_PASSWD_FILE=/etc/passwd
# --- group check begin ---
# On a ramfs (kernel older than 6.4, or the noswap mount refused) the unit
# keeps root as the owner of .env and lets group ${APP_USER} read it
# (ros_mount_ramfs explains why), so there the application user reads its
# secrets through that group. On a noswap tmpfs .env stays owned by
# ${APP_USER}, mode 0600, as before.
# The unit passes -g ${APP_USER} to install on every kernel, so without
# that group it could never write .env.
if ! getent group "$APP_USER" >/dev/null; then
  echo "MISSING: a group named '$APP_USER'. The unit gives /run/${APP}-secrets to that group, on every kernel." >&2
  echo "Create it and add the user (groupadd $APP_USER; usermod -aG $APP_USER $APP_USER), then log that user out and in again or restart user@${APP_UID}.service, and re-run this script. Nothing has been changed yet." >&2
  exit 1
fi
if ! id "$APP_USER" >/dev/null 2>&1; then
  echo "Warning: user '$APP_USER' does not exist yet, so its membership in group '$APP_USER' cannot be checked." >&2
elif ! id -Gn "$APP_USER" | tr ' ' '\n' | grep -qxF -- "$APP_USER"; then
  if ! ros_kernel_has_tmpfs_noswap; then
    echo "This kernel predates tmpfs noswap, so .env will live on a ramfs, owned by root and readable only by group '$APP_USER' -- but '$APP_USER' is not a member of that group." >&2
    echo "Add it (usermod -aG $APP_USER $APP_USER), then log that user out and in again or restart user@${APP_UID}.service, and re-run this script. Nothing has been changed yet." >&2
    exit 1
  fi
  echo "Warning: '$APP_USER' is not a member of group '$APP_USER'. Fine on this kernel (.env on a noswap tmpfs belongs to '$APP_USER'), but should the noswap mount ever be refused, the ramfs fallback makes .env readable only through that group." >&2
fi
# Where .env lands on a ramfs, every other account in that group can read it.
# Accounts with it as their primary group are read from the local passwd
# file: enumerating a directory service (getent passwd without a name) can
# be slow, or switched off, as SSSD does by default.
if getent group "$APP_USER" >/dev/null; then
  ROS_GID=$(getent group "$APP_USER" | cut -d: -f3)
  ROS_OTHERS=$( { getent group "$APP_USER" | cut -d: -f4 | tr ',' '\n'; awk -F: -v g="$ROS_GID" '$4 == g {print $1}' "$ROS_PASSWD_FILE"; } | grep -vxF -- "$APP_USER" | sort -u | tr '\n' ' ')
  if [ -n "${ROS_OTHERS# }" ]; then
    echo "Warning: group '$APP_USER' also contains: $ROS_OTHERS. Where .env lands on a ramfs (kernel older than 6.4), they can read it too." >&2
  fi
fi
# --- group check end ---
}
if [ "$GUIDE" -eq 0 ]; then app_account; fi

# the guide says it in one line; a failed check above keeps its full text
if [ "$GUIDE" -eq 1 ]; then
  echo "This server is ready."
else
  echo "Prerequisites OK:"
  systemctl --version | head -1
  if systemd-creds has-tpm2 >/dev/null 2>&1; then
    echo "This server has a security chip (TPM2). It is not used here: your secrets are"
    echo "encrypted with this server's own key file."
  else
    echo "This server has no security chip (TPM2). That is fine: the secrets are"
    echo "encrypted with this server's own key file."
  fi
fi

# The one-time setup of one app, in the parts the guide needs separately. They
# read APP, APP_USER, APP_UID and APP_HOME.
install_files() {
ros_src=$SELF
if [ ! -f "$ros_src" ]; then
  ros_src=/run/ros-installer-src
  printf '%s\n' "$SELF_TEXT" > "$ros_src"
fi
# --- 0. Shared swap guard (Section 4.5) ---
# The ros-lib block above, copied out of this very file, so the boot unit
# and both helper scripts run the exact rules this installer just checked.
GUARD="/usr/local/sbin/${APP}-secrets-guard"
ros_render_guard "${APP}-secrets-guard" "$ros_src" > "$GUARD"
if ! grep -q '^ros_main()' "$GUARD" || ! sh -n "$GUARD"; then
  rm -f "$GUARD"
  echo "Could not copy the swap guard out of $SELF -- run this installer from" >&2
  echo "a saved file, not a pipe or process substitution. Aborting." >&2
  exit 1
fi
chmod 750 "$GUARD"
made "Installed $GUARD"
PLAIN_LIB=$(sed -n '/^# --- plain lib begin ---$/,/^# --- plain lib end ---$/p' "$ros_src")
MENU="/usr/local/sbin/${APP}-secrets-menu"
{
  printf '#!/bin/sh\n# Written by ram-only-secrets-install.sh: the dialog of sudo %s-secrets-open.\nset -eu\nAPP=%s\n' "$APP" "$APP"
  sed -n '/^# --- values lib begin ---$/,/^# --- values lib end ---$/p' "$ros_src"
  sed -n '/^# --- menu lib begin ---$/,/^# --- menu lib end ---$/p' "$ros_src"
  printf 'menu_main\n'
} > "$MENU"
chmod 750 "$MENU"
made "Installed $MENU"
if [ "$ros_src" != "$SELF" ]; then rm -f "$ros_src"; fi

# --- 1. Helper scripts ---
cat > "/usr/local/sbin/${APP}-secrets-open" <<SCRIPT_EOF
#!/bin/sh
# Prepares an editable plaintext copy of the current secrets bundle in RAM,
# on a noswap tmpfs of its own, or a ramfs where noswap is unavailable.
set -eu
umask 077

EDIT_DIR=/run/${APP}-secrets-edit
EDIT_FILE=/run/${APP}-secrets-edit/env.edit
OLD_EDIT_FILE=/dev/shm/${APP}-env.edit
RUNNING_ENV=/run/${APP}-secrets/.env
BLOB=/etc/credstore.encrypted/${APP}-env
GUARD=/usr/local/sbin/${APP}-secrets-guard
INSTALLER=/root/ram-only-secrets-install.sh
# Same string in ${APP}-secrets-commit, which drops this line and all below it.
MARK='#### ${APP}-secrets-open: everything from this line down is NOT committed ####'

if [ "\$(id -u)" -ne 0 ]; then
  echo "Run as root (sudo \$0)" >&2
  exit 1
fi

# No plaintext in a core dump of this script or of anything it starts.
# ulimit -c 0 is not enough: with a pipe in kernel.core_pattern, which is
# how apport runs on Ubuntu, the kernel ignores RLIMIT_CORE
# (fs/coredump.c:979-998 in Linux 7.0.14). A coredump_filter of 0 leaves
# the process's memory mappings, heap and stack included, out of any dump
# (Documentation/filesystems/proc.rst, section 3.4), and every child
# inherits it across fork and exec (kernel/fork.c:1103-1110). No such file
# means a kernel built without ELF core dumps (fs/proc/base.c:3392-3393).
# If the write fails, set -e stops the script before it touches any
# plaintext.
if [ -e /proc/\$\$/coredump_filter ]; then echo 0 > /proc/\$\$/coredump_filter; fi

# Hard requirement, not a tunable -- the shared swap guard refuses any swap
# that could put secrets on disk (documentation/COMPONENTS.md Section 4.5,
# documentation/ABOUT.md Section 2). No override flag.
# On a terminal only a failed check is said.
if [ -t 0 ] && [ -t 1 ]; then
  /usr/local/sbin/${APP}-secrets-guard check >/dev/null || exit 1
else
  /usr/local/sbin/${APP}-secrets-guard check || exit 1
fi

# Earlier versions kept the edit copy in /dev/shm, which systemd mounts
# without noswap. Don't start a new edit while an old one sits there.
if [ -e "\$OLD_EDIT_FILE" ]; then
  echo "An edit from an earlier version of this script is still at \$OLD_EDIT_FILE," >&2
  echo "on swappable /dev/shm. Copy what you still need from it, then remove it:" >&2
  echo "  shred -u \$OLD_EDIT_FILE" >&2
  exit 1
fi

# On a terminal: the dialog, no editor needed. Without one: as before. The
# dialog inherits this process's core dump setting.
if [ -t 0 ] && [ -t 1 ] && [ -x /usr/local/sbin/${APP}-secrets-menu ]; then
  exec /usr/local/sbin/${APP}-secrets-menu
fi

if [ -f "\$EDIT_FILE" ]; then
  echo "An edit is already in progress at \$EDIT_FILE -- finish it with ${APP}-secrets-commit, or discard it: shred -u \$EDIT_FILE" >&2
  exit 1
fi

# The edit copy gets what the .env gets: its own root-only tmpfs with
# noswap, or a ramfs where that is unavailable (documentation/COMPONENTS.md
# Section 4.4). Only if both mounts are refused, the guard warns and this
# stays a root-only directory on /run.
"\$GUARD" mount "\$EDIT_DIR" || exit 1
install -d -m 0700 "\$EDIT_DIR"

# Start from the blob, not from the running .env: whatever was written into
# the running .env since the last commit (an application saving its own
# settings there, for example) must not slip into the next commit unseen.
if [ -f "\$BLOB" ]; then
  systemd-creds decrypt --name=${APP}-env "\$BLOB" "\$EDIT_FILE"
else
  : > "\$EDIT_FILE"
fi
chmod 600 "\$EDIT_FILE"

# Report what differs between the running .env and the blob, by NAME only.
# Values go neither to the screen nor onto a command line, where any local
# user can read them in /proc/PID/cmdline (proc(5)): grep reads the blob's
# lines as patterns from the file. The running .env's lines are appended
# below MARK; what is moved above MARK gets committed, the rest is dropped
# by ${APP}-secrets-commit.
${PLAIN_LIB}
RUN_SNAP="\$EDIT_DIR/running"
if ros_copy_running "\$RUN_SNAP"; then RUN_RC=0; else RUN_RC=\$?; fi
if [ "\$RUN_RC" -eq 1 ]; then echo "\$ROS_NOT_PLAIN" >&2; fi
if [ "\$RUN_RC" -eq 0 ]; then
  RAM_ONLY="\$EDIT_DIR/ram-only"
  grep -Fxv -f "\$EDIT_FILE" "\$RUN_SNAP" | grep -v -e '^[[:space:]]*#' -e '^[[:space:]]*\$' > "\$RAM_ONLY" || true
  env_names() { sed -n 's/^[[:space:]]*\(export[[:space:]][[:space:]]*\)\{0,1\}\([A-Za-z_][A-Za-z0-9_]*\)=.*/\2/p' "\$1" | sort -u; }
  has_name() { grep -q "^[[:space:]]*\(export[[:space:]][[:space:]]*\)\{0,1\}\$1=" "\$2"; }
  ADDED="" CHANGED="" MISSING=""
  for n in \$(env_names "\$RAM_ONLY"); do
    if has_name "\$n" "\$EDIT_FILE"; then CHANGED="\$CHANGED \$n"; else ADDED="\$ADDED \$n"; fi
  done
  for n in \$(env_names "\$EDIT_FILE"); do
    if ! has_name "\$n" "\$RUN_SNAP"; then MISSING="\$MISSING \$n"; fi
  done
  if [ -n "\$ADDED\$CHANGED\$MISSING" ]; then
    echo
    echo "The running .env differs from the blob (changed since the last commit):"
    if [ -n "\$ADDED" ]; then echo "  only in the running .env:        \$ADDED"; fi
    if [ -n "\$CHANGED" ]; then echo "  different value in the running:  \$CHANGED"; fi
    if [ -n "\$MISSING" ]; then echo "  not in the running .env (kept):  \$MISSING"; fi
  fi
  if [ -s "\$RAM_ONLY" ]; then
    # The marker must start a line of its own: appended to a last line
    # without a newline, ${APP}-secrets-commit would not find it.
    if [ -s "\$EDIT_FILE" ] && ! tail -c 1 "\$EDIT_FILE" | grep -q '^\$'; then
      echo >> "\$EDIT_FILE"
    fi
    {
      echo "\$MARK"
      echo "# Lines from the running .env that are not in the blob. To keep one,"
      echo "# move it ABOVE the marker line; ${APP}-secrets-commit drops the rest."
      cat "\$RAM_ONLY"
    } >> "\$EDIT_FILE"
    echo "  Their full lines are at the end of the copy, below the marker line."
    echo "  Move what you want to keep above it -- the rest is dropped on commit."
  fi
  shred -u "\$RAM_ONLY"
fi
if [ -e "\$RUN_SNAP" ]; then shred -u "\$RUN_SNAP"; fi

# A warning, never a refusal, if the running .env is on neither a noswap
# tmpfs nor a ramfs.
"\$GUARD" status "/run/${APP}-secrets" || true

# Backstop cleanup: if a standalone copy of the installer is still sitting
# at the standard path, and it is NOT part of a kept git checkout (Section
# 7.4), remove it. Every helper-script run and every boot (Section 4.2) all
# perform this same check, so a missed self-delete gets caught quickly
# either way, without any of them needing to know an arbitrary path.
if [ -e "\$INSTALLER" ] && ! git -C "\$(dirname "\$INSTALLER")" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  rm -f "\$INSTALLER"
fi

echo "Edit the copy now, with core dumps of the editor switched off the same way:"
echo "  sudo sh -c 'echo 0 > /proc/\\\$\\\$/coredump_filter && exec nano \$EDIT_FILE'"
echo "Then run: sudo ${APP}-secrets-commit"
echo "The copy lives in RAM (\$EDIT_DIR) and is removed automatically on commit."
SCRIPT_EOF

cat > "/usr/local/sbin/${APP}-secrets-commit" <<SCRIPT_EOF
#!/bin/sh
# Re-encrypts the edited bundle, refreshes the running RAM copy, wipes the
# temp edit file, and prints a fresh backup blob + its checksum.
set -eu
umask 077

EDIT_DIR=/run/${APP}-secrets-edit
EDIT_FILE=/run/${APP}-secrets-edit/env.edit
BLOB=/etc/credstore.encrypted/${APP}-env
GUARD=/usr/local/sbin/${APP}-secrets-guard
INSTALLER=/root/ram-only-secrets-install.sh
HOOK_DIR=/etc/ram-only-secrets/commit.d
HOOK_OWNER=0
# Same string as in ${APP}-secrets-open.
MARK='#### ${APP}-secrets-open: everything from this line down is NOT committed ####'

if [ "\$(id -u)" -ne 0 ]; then
  echo "Run as root (sudo \$0)" >&2
  exit 1
fi

# Same core dump protection as in ${APP}-secrets-open (see the comment
# there); here it covers systemd-creds encrypt, which reads the plaintext.
if [ -e /proc/\$\$/coredump_filter ]; then echo 0 > /proc/\$\$/coredump_filter; fi

say() { printf '%s\n' "\$*"; logger -t ${APP}-secrets-commit -- "\$*" 2>/dev/null || true; }

# After a successful commit, every executable file in HOOK_DIR is called as
#   HOOK committed APP
# (documentation/COMPONENTS.md Section 4.4). Same rules as the drift hooks:
# a hook must be root's alone, as must the directory, because anyone who
# could change a hook would run code as root. A hook gets no values and no
# names, and no terminal input. The commit has already happened, so a
# hook that fails is reported and never undoes anything.
HOOKS_RAN=0 HOOKS_FAILED=0
run_hooks() {
  [ -d "\$HOOK_DIR" ] || return 0
  if [ "\$(stat -c %u "\$HOOK_DIR")" != "\$HOOK_OWNER" ] || [ -n "\$(find "\$HOOK_DIR" -maxdepth 0 -perm /022)" ]; then
    say "not running hooks: \$HOOK_DIR is not root-owned, or others can write to it"
    HOOKS_FAILED=\$((HOOKS_FAILED + 1))
    return 0
  fi
  for h in "\$HOOK_DIR"/*; do
    [ -f "\$h" ] || continue
    [ -x "\$h" ] || continue
    if [ "\$(stat -c %u "\$h")" != "\$HOOK_OWNER" ] || [ -n "\$(find "\$h" -perm /022)" ]; then
      say "skipping hook \$h: not root-owned, or others can write to it"
      HOOKS_FAILED=\$((HOOKS_FAILED + 1))
      continue
    fi
    HOOKS_RAN=\$((HOOKS_RAN + 1))
    # SIGTERM after 60 seconds, SIGKILL 10 seconds later: a hook that
    # ignores SIGTERM must not hold up the hooks after it.
    if timeout -k 10 60 "\$h" "\$@" </dev/null; then
      if [ -n "\${ROS_HOOKS_OUT:-}" ]; then printf '%s\n' "\$h" >> "\$ROS_HOOKS_OUT"; fi
    else
      say "hook \$h failed (exit \$?)"
      HOOKS_FAILED=\$((HOOKS_FAILED + 1))
    fi
  done
}

# Whatever stops this script before the shred below, say where the
# plaintext still is.
trap 'if [ -e "\$EDIT_FILE" ]; then echo "The plaintext edit copy is still at \$EDIT_FILE. Fix the problem above and run ${APP}-secrets-commit again, or discard the edit: shred -u \$EDIT_FILE" >&2; fi' EXIT

# Hard requirement, not a tunable -- the shared swap guard refuses any swap
# that could put secrets on disk (documentation/COMPONENTS.md Section 4.5,
# documentation/ABOUT.md Section 2). No override flag.
/usr/local/sbin/${APP}-secrets-guard check || exit 1

if [ ! -s "\$EDIT_FILE" ]; then
  echo "No edit found at \$EDIT_FILE (or it's empty) -- run ${APP}-secrets-open first." >&2
  exit 1
fi

# Drop the marker line ${APP}-secrets-open appended and everything below
# it: running-.env lines only get committed once moved above the marker.
MARK_LINE=\$(grep -n -F -x -- "\$MARK" "\$EDIT_FILE" | head -n 1 | cut -d: -f1)
if [ -n "\$MARK_LINE" ]; then
  sed "\${MARK_LINE},\\\$d" "\$EDIT_FILE" > "\$EDIT_DIR/env.cut"
  cat "\$EDIT_DIR/env.cut" > "\$EDIT_FILE"
  shred -u "\$EDIT_DIR/env.cut"
  if [ ! -s "\$EDIT_FILE" ]; then
    echo "Nothing above the marker line in \$EDIT_FILE -- refusing to commit an empty bundle." >&2
    exit 1
  fi
elif grep -q -F -- "\$MARK" "\$EDIT_FILE"; then
  # The marker shares a line with other text. Committing the whole file
  # would take in the running-.env lines below it unseen.
  echo "The marker line in \$EDIT_FILE has other text on the same line -- refusing to commit." >&2
  echo "Put the marker on a line of its own (or delete it and everything below it), then run ${APP}-secrets-commit again." >&2
  exit 1
fi

# One line per name. With two, which value applies is up to whatever reads
# the .env, and ${APP}-secrets-drift could not tell from the names which
# one is running. Names only in the message, never values.
DUP_NAMES=\$(sed -n 's/^[[:space:]]*\(export[[:space:]][[:space:]]*\)\{0,1\}\([A-Za-z_][A-Za-z0-9_]*\)=.*/\2/p' "\$EDIT_FILE" | sort | uniq -d | tr '\n' ' ')
if [ -n "\$DUP_NAMES" ]; then
  echo "More than one line in \$EDIT_FILE sets: \${DUP_NAMES% } -- refusing to commit." >&2
  echo "Keep one line per name, then run ${APP}-secrets-commit again." >&2
  exit 1
fi

systemd-creds encrypt --name=${APP}-env "\$EDIT_FILE" "\$BLOB"
shred -u "\$EDIT_FILE"
# Drop the edit tmpfs. On the plain-directory fallback there is nothing to
# unmount, and a busy mount (a shell still inside it) stays until reboot,
# empty; neither is an error.
umount "\$EDIT_DIR" 2>/dev/null || true
rmdir "\$EDIT_DIR" 2>/dev/null || true

systemctl restart "${APP}-secrets.service"
"\$GUARD" status "/run/${APP}-secrets" || true

# The new values are in RAM now: let the user's own steps use them, for
# example restarting a container that reads its values only at start.
run_hooks committed "${APP}"

# Same backstop cleanup as -secrets-open -- see the comment there.
if [ -e "\$INSTALLER" ] && ! git -C "\$(dirname "\$INSTALLER")" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  rm -f "\$INSTALLER"
fi

# Called from the dialog, which says what happened itself.
if [ -n "\${ROS_FROM_OPEN:-}" ]; then exit 0; fi

echo
echo "Committed. Blob re-encrypted and the RAM copy has been refreshed."
if [ "\$HOOKS_RAN" -gt 0 ]; then
  echo "Ran \$HOOKS_RAN hook(s) from \$HOOK_DIR."
else
  echo "Remember to restart any already-running service that reads its values only when it starts, or let a hook in \$HOOK_DIR do it (Section 4.4)."
fi
if [ "\$HOOKS_FAILED" -gt 0 ]; then
  echo "WARNING: \$HOOKS_FAILED hook problem(s), see above. The commit itself succeeded." >&2
fi
echo
echo "New blob checksum (sha256) -- for the verification step in Section 6:"
sha256sum "\$BLOB"
echo
echo "Credstore blob (base64) -- it replaces the one in your password manager."
echo "Nothing else you saved changes (Section 7.5)."
echo "Keep your saved plain values current too (Section 8.1). Never put the blob"
echo "into a repository. Copy this ENTIRE line into your password manager now:"
base64 -w0 "\$BLOB"; echo
echo

printf 'Have you saved the Credstore blob above in your password manager and verified it per Section 6? [y/N] '
read -r CONFIRM
case "\$CONFIRM" in
  [yY]*)
    echo
    echo "Good. Now run these in YOUR OWN shell (not this script) -- a script"
    echo "cannot clear a parent shell's live history for you:"
    echo '  bash: history -c && history -w'
    echo '  zsh:  history -c && fc -W'
    echo "Terminal scrollback (best-effort, not every terminal honors this):"
    printf "  printf '"
    printf '\\033[3J'
    echo "'"
    ;;
  *)
    echo
    echo "Not clearing history yet -- but save that blob first, not after."
    echo "It's the only thing that survives losing this host."
    echo "Re-run this reminder any time; nothing above was destructive."
    ;;
esac
SCRIPT_EOF

chmod 750 "/usr/local/sbin/${APP}-secrets-open" "/usr/local/sbin/${APP}-secrets-commit"
made "Installed /usr/local/sbin/${APP}-secrets-open and /usr/local/sbin/${APP}-secrets-commit"

# --- 2. systemd unit ---
cat > "/etc/systemd/system/${APP}-secrets.service" <<UNIT_EOF
[Unit]
Description=Decrypt ${APP} secrets into RAM
DefaultDependencies=no
# Check swap only after the host has switched its swap on. Swap units
# (fstab, zram-generator, gpt-auto) are ordered Before=swap.target
# (systemd.swap(5)). Three packaged services run swapon themselves and are
# ordered before nothing: zram-tools' zramswap.service, Ubuntu's
# zram-config.service and dphys-swapfile.service. After= on a unit that is
# not installed does nothing. Swap that anything else switches on later
# is caught only by the next ${APP}-secrets-open or -commit.
After=swap.target zramswap.service zram-config.service dphys-swapfile.service
# The guard lives under /usr/local; wait for it if that is a mount of its own.
RequiresMountsFor=/usr/local/sbin/${APP}-secrets-guard
Before=user@${APP_UID}.service

[Service]
Type=oneshot
RemainAfterExit=yes
LoadCredentialEncrypted=${APP}-env:/etc/credstore.encrypted/${APP}-env
# Keeps the memory of every process in this unit, install copying the
# credential included, out of core dumps (systemd.exec(5); the helper
# scripts explain why ulimit -c 0 would not do).
CoredumpFilter=0
# Hard requirement, not a tunable -- see documentation/COMPONENTS.md Sections
# 4.2 and 4.5 for why. No override: if any active swap could put secrets on
# disk, this unit never writes the .env file, rather than start with the
# guarantee broken. (systemd has already decrypted the credential by then,
# into its own credentials directory on a noswap tmpfs or ramfs.)
ExecStartPre=/usr/local/sbin/${APP}-secrets-guard check
# Give /run/${APP}-secrets its own tmpfs with "noswap" (Linux >= 6.4), or a
# ramfs where that is unavailable, so the decrypted file can never be paged
# out, whatever swap is switched on later. Reused as is on restart; only if
# both mounts are refused it warns and keeps the plain directory.
ExecStart=/usr/local/sbin/${APP}-secrets-guard mount /run/${APP}-secrets
# In the sh -c lines below, every \$ meant for the shell is written \$\$:
# systemd.service(5) turns \$\$ into one literal \$ before sh runs.
# On a noswap tmpfs (capped at 4 MiB) the directory and .env go to
# ${APP_USER}, 0750 and 0600, as always. On a ramfs, which has no size
# limit, root keeps both and ${APP_USER} reads .env through its group
# (0750 and 0440), so it cannot fill RAM there (ros_mount_ramfs in the guard).
ExecStart=/bin/sh -c 'o="${APP_USER}" m="0600"; if grep -qE "^[^ ]+ [^ ]+ [^ ]+ [^ ]+ /run/${APP}-secrets .* - ramfs " /proc/self/mountinfo; then o="root" m="0440"; fi; install -d -m 0750 -o "\$\$o" -g "${APP_USER}" "/run/${APP}-secrets" && install -m "\$\$m" -o "\$\$o" -g "${APP_USER}" "\$\$CREDENTIALS_DIRECTORY/${APP}-env" "/run/${APP}-secrets/.env"'
ExecStartPost=/bin/sh -c 'for f in "/root/.bash_history" "/root/.zsh_history" "${APP_HOME}/.bash_history" "${APP_HOME}/.zsh_history"; do [ -e "\$\$f" ] && : > "\$\$f"; done; true'
ExecStartPost=/bin/sh -c 'i=/root/ram-only-secrets-install.sh; if [ -e "\$\$i" ] && ! git -C "\$\$(dirname "\$\$i")" rev-parse --is-inside-work-tree >/dev/null 2>&1; then rm -f "\$\$i"; fi; true'

[Install]
WantedBy=multi-user.target
UNIT_EOF
made "Installed /etc/systemd/system/${APP}-secrets.service"

# --- 2b. Drift check (Section 4.6) ---
cat > "/usr/local/sbin/${APP}-secrets-drift" <<SCRIPT_EOF
#!/bin/sh
# Compares the running .env with the encrypted bundle and reports drift by
# NAME only: names only in the running .env, with a different value there,
# or missing there. ${APP}-secrets-drift.path starts it whenever the running
# .env changes, ${APP}-secrets-drift.timer hourly as a backstop. New drift,
# its end and any failure are logged and handed to every hook in HOOK_DIR
# as: HOOK EVENT APP ADDED CHANGED MISSING (Section 4.6). Values are never
# printed, logged or passed on.
set -eu
umask 077

APP=${APP}
BLOB=/etc/credstore.encrypted/${APP}-env
RUNNING_ENV=/run/${APP}-secrets/.env
GUARD=/usr/local/sbin/${APP}-secrets-guard
HOOK_DIR=/etc/ram-only-secrets/drift.d
HOOK_OWNER=0
STATE=/run/ram-only-secrets-drift/${APP}

if [ "\$(id -u)" -ne 0 ]; then
  echo "Run as root (sudo \$0)" >&2
  exit 1
fi

# Same core dump protection as in ${APP}-secrets-open; here it covers
# systemd-creds decrypt and the grep and sed that read its output.
if [ -e /proc/\$\$/coredump_filter ]; then echo 0 > /proc/\$\$/coredump_filter; fi

# Started by the .path unit: let a burst of writes settle first.
if [ "\${1:-}" = --wait ]; then sleep "\${2:-15}"; fi

say() { printf '%s\n' "\$*"; logger -t ${APP}-secrets-drift -- "\$*" 2>/dev/null || true; }

# Hooks must be root's alone: a hook anyone else could change would run as
# root. The directory is checked the same way.
run_hooks() {
  [ -d "\$HOOK_DIR" ] || return 0
  if [ "\$(stat -c %u "\$HOOK_DIR")" != "\$HOOK_OWNER" ] || [ -n "\$(find "\$HOOK_DIR" -maxdepth 0 -perm /022)" ]; then
    say "not running hooks: \$HOOK_DIR is not root-owned, or others can write to it"
    return 0
  fi
  for h in "\$HOOK_DIR"/*; do
    [ -f "\$h" ] && [ -x "\$h" ] || continue
    if [ "\$(stat -c %u "\$h")" != "\$HOOK_OWNER" ] || [ -n "\$(find "\$h" -perm /022)" ]; then
      say "skipping hook \$h: not root-owned, or others can write to it"
      continue
    fi
    # SIGTERM after 60 seconds, SIGKILL 10 seconds later: a hook that
    # ignores SIGTERM must not hold up the hooks after it.
    timeout -k 10 60 "\$h" "\$@" || say "hook \$h failed (exit \$?)"
  done
}

fail() {
  say "error: \$*"
  run_hooks error "\$APP" "" "" ""
  exit 1
}

# Hard requirement, as everywhere else: no plaintext while swap could take
# it (Section 4.5).
"\$GUARD" check >/dev/null 2>&1 || fail "the swap guard refuses (run \$GUARD check)"
[ -f "\$BLOB" ] || fail "no blob at \$BLOB"
${PLAIN_LIB}
# A snapshot, in RAM, root-only: the app's user can replace the file itself.
RUN_SNAP="\${STATE%/*}/\${APP}.running"
mkdir -p "\${STATE%/*}"
trap 'rm -f "\$RUN_SNAP"' EXIT
if ros_copy_running "\$RUN_SNAP"; then :; else
  if [ "\$?" -eq 1 ]; then fail "\$ROS_NOT_PLAIN"; fi
  fail "no running .env at \$RUNNING_ENV"
fi

names() { sed -n 's/^[[:space:]]*\(export[[:space:]][[:space:]]*\)\{0,1\}\([A-Za-z_][A-Za-z0-9_]*\)=.*/\2/p' | sort -u; }
blob() { systemd-creds decrypt --name=${APP}-env "\$BLOB" - 2>/dev/null; }
# The running .env's lines that are not in the blob. The blob's lines reach
# grep as patterns on a pipe (-f -), never on a command line, where any
# local user can read them in /proc/PID/cmdline (proc(5)).
extra() { blob | grep -Fxv -f - "\$RUN_SNAP" | grep -v -e '^[[:space:]]*#' -e '^[[:space:]]*\$' || true; }
# The blob's lines that are not in the running .env, the running .env's
# lines as patterns from the file. A name can still be there with another
# of its values: a blob with KEY=old and KEY=new against a running KEY=old.
gone() { blob | grep -Fxv -f "\$RUN_SNAP" | grep -v -e '^[[:space:]]*#' -e '^[[:space:]]*\$' || true; }

# A failed decrypt would hand grep no patterns and make every line look new.
blob > /dev/null || fail "cannot decrypt \$BLOB"

BLOB_NAMES=\$(blob | names | tr '\n' ' ')
RUN_NAMES=\$(names < "\$RUN_SNAP" | tr '\n' ' ')
ADDED="" CHANGED="" MISSING=""
# A name in both files whose lines differ has a different value there. A
# name only in the blob is missing (below), one only in the running .env
# is added.
for n in \$( { extra; gone; } | names); do
  case " \$BLOB_NAMES " in
    *" \$n "*)
      case " \$RUN_NAMES " in
        *" \$n "*) CHANGED="\$CHANGED \$n" ;;
      esac ;;
    *) ADDED="\$ADDED \$n" ;;
  esac
done
for n in \$BLOB_NAMES; do
  case " \$RUN_NAMES " in
    *" \$n "*) ;;
    *) MISSING="\$MISSING \$n" ;;
  esac
done
ADDED=\${ADDED# } CHANGED=\${CHANGED# } MISSING=\${MISSING# }

mkdir -p "\${STATE%/*}"
LAST=\$(cat "\$STATE" 2>/dev/null || true)
if ! { extra; gone; } | grep -q .; then
  if [ -n "\$LAST" ]; then
    rm -f "\$STATE"
    say "in sync again: the running .env matches the blob"
    run_hooks resolved "\$APP" "" "" ""
  fi
  exit 0
fi

# One hash of what differs: the differing lines of both files, so a second
# change to the same name counts as new, and the missing names. Kept in
# RAM, root-only, only to tell new drift from drift already reported.
SUM=\$( { extra; echo "gone:"; gone; echo "missing: \$MISSING"; } | sha256sum | cut -d' ' -f1)
if [ "\$SUM" = "\$LAST" ]; then exit 0; fi
printf '%s\n' "\$SUM" > "\$STATE"
say "changed: only in the running .env: \${ADDED:--}; different value there: \${CHANGED:--}; missing there: \${MISSING:--}"
run_hooks drift "\$APP" "\$ADDED" "\$CHANGED" "\$MISSING"
SCRIPT_EOF
chmod 750 "/usr/local/sbin/${APP}-secrets-drift"

cat > "/etc/systemd/system/${APP}-secrets-drift.service" <<UNIT_EOF
[Unit]
Description=Compare the running ${APP} .env with its encrypted bundle (names only)
After=${APP}-secrets.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/${APP}-secrets-drift --wait 15
# Same reasoning as in ${APP}-secrets.service (Section 4.2).
CoredumpFilter=0
# Where the last reported drift is remembered, in RAM. Kept between runs.
RuntimeDirectory=ram-only-secrets-drift
RuntimeDirectoryMode=0700
RuntimeDirectoryPreserve=yes
UNIT_EOF

cat > "/etc/systemd/system/${APP}-secrets-drift.path" <<UNIT_EOF
[Unit]
Description=Watch the running ${APP} .env for changes
# The watch has to be set on the noswap tmpfs ${APP}-secrets.service mounts
# over /run/${APP}-secrets, not on the directory underneath it.
After=${APP}-secrets.service

[Path]
PathChanged=/run/${APP}-secrets/.env
Unit=${APP}-secrets-drift.service

[Install]
WantedBy=multi-user.target
UNIT_EOF

cat > "/etc/systemd/system/${APP}-secrets-drift.timer" <<UNIT_EOF
[Unit]
Description=Hourly backstop for ${APP}-secrets-drift

[Timer]
OnBootSec=10min
OnUnitActiveSec=1h
Unit=${APP}-secrets-drift.service

[Install]
WantedBy=timers.target
UNIT_EOF

# Shared by every instance; hooks are root's own (Section 4.6).
install -d -m 0755 /etc/ram-only-secrets/drift.d /etc/ram-only-secrets/commit.d
made "Installed /usr/local/sbin/${APP}-secrets-drift and its .service, .path and .timer"

# --- 3. credstore directory ---
install -d -m 0755 /etc/credstore.encrypted
}

# --- 4. First-ever encrypt: the one genuinely interactive step ---
# The plaintext goes into its own noswap tmpfs, like the .env
# (ros_mount_secrets_dir above), never into /dev/shm, which systemd mounts
# without noswap. From here on this shell and everything it starts (nano,
# systemd-creds) keep their memory out of core dumps; the generated
# ${APP}-secrets-open explains why ulimit -c 0 is not enough.
# systemd says on most servers that the key file is not on an encrypted disk.
# That is expected here; every other message of systemd-creds still shows.
creds_encrypt() { # NAME IN OUT
  if ce_err=$(systemd-creds encrypt --name="$1" "$2" "$3" 2>&1); then ce_rc=0; else ce_rc=$?; fi
  [ -z "$ce_err" ] || printf '%s\n' "$ce_err" | grep -v 'is not located on encrypted media, using anyway' >&2 || true
  return "$ce_rc"
}

first_encrypt() {
EDIT_DIR="/run/${APP}-secrets-edit"
EDIT_FILE="$EDIT_DIR/env.edit"
if [ -e "/proc/$$/coredump_filter" ]; then echo 0 > "/proc/$$/coredump_filter"; fi
if ! ros_mount_secrets_dir "$EDIT_DIR"; then
  echo "Could not prepare $EDIT_DIR for the plaintext. Nothing was encrypted." >&2
  exit 1
fi
install -d -m 0700 "$EDIT_DIR"
trap 'if [ -e "$EDIT_FILE" ]; then echo "The plaintext is still at $EDIT_FILE -- remove it: shred -u $EDIT_FILE" >&2; fi' EXIT
# Ctrl-C takes the plaintext with it.
trap drop_edit INT TERM HUP

echo
echo "Type your secrets one by one. A value is not shown while you type or paste it."
(umask 077; : > "$EDIT_FILE")
while :; do
  if add_secret "Name of your first secret (for example API_KEY): "; then break; fi
  if [ -z "$as_name" ] && ! [ -t 0 ]; then exit 1; fi
  echo "At least one secret is needed (Ctrl+C stops)."
done
while :; do
  printf 'Another one? [y/N] '
  read -r ed_more || ed_more=
  case $ed_more in y | Y | yes) add_secret "Name: " || true ;; *) break ;; esac
done

printf 'Have you saved each value you just typed in your password manager? [y/N] '
read -r VALUES_SAVED
case "$VALUES_SAVED" in
  [yY]*) ;;
  *) echo "Not blocking on this -- but these values always work when this server" >&2
     echo "is lost, with or without anything else. Save them now." >&2 ;;
esac

# umask 077: the blob gets the same mode here as after -secrets-commit.
(umask 077; creds_encrypt "${APP}-env" "$EDIT_FILE" "/etc/credstore.encrypted/${APP}-env")
shred -u "$EDIT_FILE"
umount "$EDIT_DIR" 2>/dev/null || true
rmdir "$EDIT_DIR" 2>/dev/null || true
trap - EXIT INT TERM HUP
}
drop_edit() {
  trap '' INT TERM HUP
  if [ "${GUIDE:-0}" -eq 1 ]; then exec >&3 2>&3; fi
  for f in "$EDIT_FILE" "$EDIT_FILE.new"; do [ ! -e "$f" ] || shred -u "$f" || true; done
  umount "$EDIT_DIR" 2>/dev/null || true
  rmdir "$EDIT_DIR" 2>/dev/null || true
  echo
  echo "Stopped. The plaintext is removed from RAM; no bundle was written."
  exit 130
}

# The same for values the guide has asked for itself: no editor. printf is a
# shell builtin, so no value is in a command line.
seal_values() { # KEY=value lines
EDIT_DIR="/run/${APP}-secrets-edit"
EDIT_FILE="$EDIT_DIR/env.edit"
if [ -e "/proc/$$/coredump_filter" ]; then echo 0 > "/proc/$$/coredump_filter"; fi
if ! ros_mount_secrets_dir "$EDIT_DIR"; then
  echo "Could not prepare $EDIT_DIR for the plaintext. Nothing was encrypted." >&2
  exit 1
fi
install -d -m 0700 "$EDIT_DIR"
trap 'if [ -e "$EDIT_FILE" ]; then shred -u "$EDIT_FILE"; fi' EXIT
trap drop_edit INT TERM HUP
(umask 077; printf '%s\n' "$@" > "$EDIT_FILE")
(umask 077; creds_encrypt "${APP}-env" "$EDIT_FILE" "/etc/credstore.encrypted/${APP}-env")
shred -u "$EDIT_FILE"
umount "$EDIT_DIR" 2>/dev/null || true
rmdir "$EDIT_DIR" 2>/dev/null || true
trap - EXIT INT TERM HUP
}

# --- 5-6. Enable, start, verify ---
start_app() {
systemctl daemon-reload
systemctl enable --now "${APP}-secrets.service"
systemctl enable --now "${APP}-secrets-drift.path" "${APP}-secrets-drift.timer"
if [ "$GUIDE" -eq 1 ] && systemctl is-active --quiet "${APP}-secrets.service"; then
  echo "Installed and running: ${APP}-secrets.service."
else
  systemctl status "${APP}-secrets.service" --no-pager || true
  ls -l "/run/${APP}-secrets/.env"
fi
# Own tmpfs with noswap (Section 4.5)? A warning here means the plain
# directory; the unit's journal says why: journalctl -u ${APP}-secrets.service
if [ "$GUIDE" -eq 1 ]; then
  "/usr/local/sbin/${APP}-secrets-guard" status "/run/${APP}-secrets" >/dev/null
else
  "/usr/local/sbin/${APP}-secrets-guard" status "/run/${APP}-secrets"
fi
if systemctl is-active --quiet "${APP}-secrets-drift.path" && systemctl is-active --quiet "${APP}-secrets-drift.timer"; then
  [ "$APP" = "$NOTIFY_NAME" ] || echo "The watcher is on: a change to your secrets is noted."
else
  echo "WARNING: the watcher is not running: systemctl status ${APP}-secrets-drift.path" >&2
fi
}

# The bundle is written before the service starts, so a failure here must still
# reach the save screen. Not to be called in an "if": set -e would be off.
try_start() {
  set +e
  (set -e; start_app)
  SA_RC=$?
  set -e
  [ "$SA_RC" -eq 0 ] || echo "${APP}-secrets did not start: systemctl status ${APP}-secrets.service
Your secrets are encrypted. Save what follows, then fix the cause." >&2
}

# --- 7. Remaining steps, then what to save ---
remaining_steps() { # APP...
[ $# -gt 0 ] || return 0
echo
echo "== Setup complete. Remaining steps this script does NOT do for you: =="
if [ $# -eq 1 ]; then
  echo "  - Symlink your app's own .env file:"
else
  echo "  - Symlink each app's own .env file:"
fi
for rs_app in "$@"; do
  echo "      ln -s /run/${rs_app}-secrets/.env /path/to/your/app/.env"
done
echo "  - Clear this session's shell history now:"
echo "      bash: history -c && history -w"
echo "      zsh:  history -c && fc -W"
# the hint only where no hook delivers the reports anywhere yet
for rs_hook in /etc/ram-only-secrets/drift.d/*; do
  [ ! -x "$rs_hook" ] || return 0
done
echo "  - Changes to your secrets are noted in this server's log only."
echo "    For Telegram messages as well, run the installer again and choose 2."
}

# --- save block begin ---
# What to keep, and what each part is good for. Which key encrypted a blob is in
# its first 16 bytes once decoded (systemd v259, src/shared/creds-util.h). The
# "scoped" host IDs belong to per-user credentials, which this installer never
# makes: such a blob also needs the same user name and UID to open.
# --- values lib begin ---
# What is saved, and how it is shown and checked. The save screen uses this, and
# YOUR_APP-secrets-menu uses these lines too, so both work the same way.
KEY_FILE=/var/lib/systemd/credential.secret
MID_FILE=/etc/machine-id
CRED_DIR=/etc/credstore.encrypted
# The key is shown only to a person at a terminal: never into a pipe or a file.
on_terminal() { [ -t 0 ] && [ -t 1 ]; }

# Without line mode, a backspace arrives as a character: apply each one.
no_backspaces() { # LINE -- Ctrl-H counts as one too
  nb=$(printf '%s' "$1" | tr '\010' '\177') nb_del=$(printf '\177')
  while case $nb in *"$nb_del"*) true ;; *) false ;; esac; do
    nb_a=${nb%%"$nb_del"*} nb_b=${nb#*"$nb_del"}
    nb=${nb_a%?}$nb_b
  done
  printf '%s' "$nb"
}
# Typed or pasted, not shown, in no command line, and longer than a terminal's
# line mode takes (the key has 5484 characters), so line mode is off meanwhile.
# PASTE is exactly what was entered. 1 if more than one line came.
read_hidden() { # PROMPT
  rh_rc=0 RH_EOF=0
  PASTE=$(
    rh_tty=
    if rh_tty=$(stty -g 2>/dev/null); then
      trap 'stty "$rh_tty"' EXIT
      trap 'exit 130' INT TERM HUP
      stty -echo -icanon min 1 time 0
    fi
    printf '%s' "$1" >&2
    rh_eof=0
    IFS= read -r rh_line || { [ -n "$rh_line" ] || rh_eof=1; rh_line=; }
    rh_rest=
    if [ -n "$rh_tty" ]; then
      stty min 0 time 3
      rh_rest=$(dd bs=4096 2>/dev/null) || rh_rest=
    fi
    rh_line=$(no_backspaces "$rh_line")
    printf '%s' "${rh_line%"$(printf '\r')"}"
    [ -z "$rh_rest" ] || exit 3
    [ "$rh_eof" -eq 0 ] || exit 4
  ) || rh_rc=$?
  echo
  # 4: the input ended (not a line left empty): the caller must not ask again
  if [ "$rh_rc" -eq 4 ]; then RH_EOF=1 rh_rc=0; fi
  [ "$rh_rc" -eq 0 ]
}
# the same for a saved value: blanks a paste brings along are dropped
paste_line() { # PROMPT
  read_hidden "$1" || PASTE=
  PASTE=$(printf '%s' "$PASTE" | tr -d ' \t\r')
}

# Is PASTE what FILE holds? The machine ID is compared as text, the key and a
# blob by what their base64 decodes to. printf is a shell builtin.
matches() { # FILE
  if [ "$1" = "$MID_FILE" ]; then
    [ "$PASTE" = "$(cat "$1")" ]
  else
    [ "$(printf '%s' "$PASTE" | base64 -d 2>/dev/null | sha256sum)" = "$(sha256sum < "$1")" ]
  fi
}

# Which saved value is PASTE? Prints its name, 1 if it is none of this server's.
value_of() {
  [ -n "$PASTE" ] || return 1
  for f in "$MID_FILE" "$KEY_FILE" "$CRED_DIR"/*-env; do
    { [ -r "$f" ] && matches "$f"; } || continue
    case $f in
      "$MID_FILE") echo "the machine ID" ;;
      "$KEY_FILE") echo "the Secret Encrypting Key" ;;
      *) va=${f##*/}; echo "the Credstore blob of ${va%-env}" ;;
    esac
    return 0
  done
  return 1
}

not_it() {
  case $PASTE in
    *[!0-9a-f]*) ;;
    ????????????????????????????????????????????????????????????????)
      echo "   Not correct: that is a checksum, not the value."
      return ;;
  esac
  if ni_is=$(value_of); then
    echo "   Not correct: that is $ni_is."
  else
    echo "   Not correct. Save the whole line under SAVE THIS LINE, not a checksum of it."
  fi
}

show_key() {
  echo "   SAVE THIS LINE, the Secret Encrypting Key:"
  base64 -w0 "$KEY_FILE" || echo "   could not read $KEY_FILE"
  echo
}

# paste back what was just shown; 1 if it was not confirmed. With a second
# argument (the key, the machine ID) an empty line is not a skip: without them no
# recovery is possible. Only the input ending, Ctrl-C or a closed window stop it.
confirm() { # FILE [must]
  on_terminal || return 1
  cf_ask="   Copy it from your password manager and paste it here (Enter skips): "
  [ -z "${2:-}" ] || cf_ask="   Copy it from your password manager and paste it here: "
  while :; do
    paste_line "$cf_ask"
    if [ -z "$PASTE" ]; then
      if [ -n "${2:-}" ] && [ "$RH_EOF" -eq 0 ]; then
        echo "   Without it no recovery is possible. Paste it to go on, or close the window to stop."
        continue
      fi
      echo "   Not checked."
      return 1
    fi
    if matches "$1"; then PASTE=; echo "   Correct."; return 0; fi
    not_it
  done
}

# A blob that was shown but not pasted back: only its checksum is noted, so the
# dialog can say so the next time.
UNSAVED_DIR=/var/lib/ram-only-secrets
mark_unsaved() { # BLOB
  install -d -m 0700 "$UNSAVED_DIR"
  (umask 077; sha256sum < "$1" > "$UNSAVED_MARK")
}
# The same for the Secret Encrypting Key: one per server, so one mark. It holds a
# checksum, never the key. It stays until the key was pasted back correctly.
KEY_MARK=$UNSAVED_DIR/secret-key.unsaved
mark_key() {
  install -d -m 0700 "$UNSAVED_DIR"
  (umask 077; sha256sum < "$KEY_FILE" > "$KEY_MARK")
}
key_unsaved_now() { [ -r "$KEY_MARK" ] && [ "$(cat "$KEY_MARK")" = "$(sha256sum < "$KEY_FILE" 2>/dev/null)" ]; }

# systemd-creds writes the file as base64 text (systemd creds.c verb_encrypt), so
# decode it before reading those bytes.
blob_kind() {
  case $(base64 -d "$1" 2> /dev/null | od -An -v -tx1 -N16 | tr -d ' \n') in
    5a1c6a86df9d4096b1d5a65e0862f19a | 55b9ed1d38594d43a8319d2ebb332ac6) echo host ;;
    93a894094874449090caf2fc93cab553 | ef4ac13679a9480ea7db68897f9f165d | \
    af4950a849134eb1a73846304ff30c05 | adbc4ca3efb64201ba881b6f2e4095ea) echo host+tpm2 ;;
    0c7cc07b117645919c4b0bea08bc20fe | faf7eb9341e3412ca1a436f95a29362f) echo tpm2 ;;
    058469daf6f54324800549da0f8ea2fb) echo null ;;
    *) echo unknown ;;
  esac
}

# --- plain lib begin ---
# The running .env lives in a directory the app's user owns, so that user can
# replace the file with a link to any other file root can read. Never read it
# by its path: copy it once, through a descriptor opened here, and only if
# that descriptor is the file at exactly this path (so not a link's target)
# and is a regular file. Where there is no /proc (the tests on a Mac), a link
# is refused by the plain test. 0 copied, 1 not a plain file, 2 not there.
# DEST - writes it to standard output.
ros_copy_running() { # DEST
  [ -e "$RUNNING_ENV" ] || [ -L "$RUNNING_ENV" ] || return 2
  if [ -L "$RUNNING_ENV" ] || [ ! -f "$RUNNING_ENV" ]; then return 1; fi
  (
    exec 8< "$RUNNING_ENV" || exit 2
    if [ -d /proc/self/fd ]; then
      [ "$(readlink /proc/self/fd/8)" = "$RUNNING_ENV" ] && [ -f /proc/self/fd/8 ] || exit 1
    fi
    if [ "$1" = - ]; then cat <&8; else cat <&8 > "$1"; fi
  ) 2> /dev/null
}
ROS_NOT_PLAIN="The running .env is not a plain file. Nothing was read."
# --- plain lib end ---
# --- values lib end ---
RESTORE_URL=https://github.com/cknyco-dev/ram-only-secrets-pipeline/blob/main/documentation/DISASTER-RECOVERY.md

# sb_each FUNCTION BLOB APP APP_USER [BLOB APP APP_USER ...]
sb_each() {
  se_fn=$1
  shift
  while [ $# -ge 3 ]; do
    "$se_fn" "$1" "$2" "$3"
    shift 3
  done
}
sb_what() { # APP
  if [ "$1" = "${NOTIFY_NAME:-}" ]; then echo "your Telegram bot token and chat ID"; else echo "the app's secrets"; fi
}
sb_blob_lines() { # BLOB APP APP_USER
  echo
  if [ "$sb_count" -gt 1 ]; then echo "   $2 -- $(sb_what "$2")"; fi
  echo "   SAVE THIS LINE, the Credstore blob of $2:"
  base64 -w0 "$1" || echo "   could not read $1"
  echo
  UNSAVED_MARK=$UNSAVED_DIR/$2.unsaved-blob
  if confirm "$1"; then rm -f "$UNSAVED_MARK"; else unsaved "the blob of $2"; fi
}
sb_command_lines() { # BLOB APP APP_USER
  # one app's own secrets need no label; anything else says what it is for
  if [ "$sb_count" -gt 1 ] || [ "$2" = "${NOTIFY_NAME:-}" ]; then echo "   $2 -- $(sb_what "$2"):"; fi
  echo "   sudo $2-secrets-open"
}
sb_who() { sb_apps="$sb_apps${sb_apps:+, }$2 (user $3)"; }
# noted as not confirmed before the first question; a correct paste takes it away
sb_mark() {
  UNSAVED_MARK=$UNSAVED_DIR/$2.unsaved-blob
  if on_terminal; then mark_unsaved "$1"; fi
}
# an app that was here before these: its owner may have saved the key already
other_bundle() { # the arguments of save_block
  for f in "$CRED_DIR"/*-env; do
    [ -e "$f" ] || continue
    case " $* " in *" $f "*) ;; *) return 0 ;; esac
  done
  return 1
}
unsaved() { SB_UNSAVED="$SB_UNSAVED${SB_UNSAVED:+, }$1"; }
sb_key() { # the arguments of save_block
  if [ "$sb_kind" != host ]; then
    echo "   nothing to save: a copy would not open this blob anywhere else."
    return 0
  fi
  if [ ! -r "$KEY_FILE" ]; then
    echo "   $KEY_FILE is not there or cannot be read: nothing to save."
    return 0
  fi
  echo "   Without it, no saved blob opens on a new server: you would have to type every"
  echo "   value in again."
  if ! on_terminal; then
    echo "   Not shown, because this output does not go to a terminal."
    unsaved "the Secret Encrypting Key"
    return 0
  fi
  if other_bundle "$@"; then
    echo "   Another app of this server has secrets already, so you may have saved the key."
    paste_line "   Paste your saved key to check it (Enter shows the key on this screen): "
    if [ -n "$PASTE" ] && matches "$KEY_FILE"; then
      PASTE=
      rm -f "$KEY_MARK"
      echo "   Correct: your saved key is this server's key. It is not shown."
      return 0
    fi
    [ -z "$PASTE" ] || not_it
  else
    echo "   It will be visible on this screen."
  fi
  show_key
  if confirm "$KEY_FILE" must; then rm -f "$KEY_MARK"; else unsaved "the Secret Encrypting Key"; fi
}
# the last lines of all, when something was not confirmed
not_finished() {
  [ -n "${SB_UNSAVED:-}" ] || return 0
  echo
  echo "NOT FINISHED: not confirmed as saved: $SB_UNSAVED."
  echo "When your password manager is open, run:  sudo ${SB_CHECK}-secrets-open  and choose d."
}

# save_block BLOB APP APP_USER [BLOB APP APP_USER ...]. Nothing here goes to a file, a log or a command
# argument: base64 and sha256sum get file names, and the output goes to this
# terminal.
save_block() {
  sb_blob=$1 sb_app=$2
  sb_kind=$(blob_kind "$sb_blob")
  sb_apps='' sb_count=$(($# / 3))
  SB_UNSAVED='' SB_CHECK=$sb_app
  # Ctrl-C here leaves values unconfirmed: say so last
  trap 'echo; unsaved "what was not confirmed yet"; not_finished; exit 130' INT TERM HUP
  sb_each sb_mark "$@"
  if [ "$sb_kind" = host ] && [ -r "$KEY_FILE" ]; then mark_key; fi
  sb_each sb_who "$@"
  # "a, b and c"
  case $sb_apps in *", "*) sb_apps="${sb_apps%, *} and ${sb_apps##*, }" ;; esac
  echo
  if [ -n "${SB_RECOVERED:-}" ]; then
    echo "These values are NEW: the key, the machine ID and every blob belong to THIS server."
    echo "Keep the old entries until the old server is gone, then replace them."
    echo
  fi
  echo "================== Save these in your password manager =================="
  case $sb_kind in
    host)
      echo "With these you can open this app's secrets again, on this server or on"
      echo "another one. The Secret Encrypting Key and the Credstore blob together"
      echo "decrypt every secret: keep them in your password manager, never in a"
      echo "repository." ;;
    host+tpm2 | tpm2)
      echo "This server has a TPM2 chip, and the blob is locked to it: it does NOT"
      echo "open on another server, whatever you save. Never put the blob into a"
      echo "repository." ;;
    null)
      echo "WARNING: this blob is encrypted with an EMPTY key: anyone who has it can"
      echo "read your secrets. Do not copy it anywhere, and check systemd-creds on"
      echo "this server (systemd-creds setup)." ;;
    *)
      echo "Could not tell which key encrypted the blob. Do not count on key and blob"
      echo "to open your secrets elsewhere." ;;
  esac
  echo "Your plain KEY=value lines always work, on any server: keep them too."
  echo
  echo "1) Secret Encrypting Key -- one per server, the same for every app on it,"
  echo "   never changes by itself"
  sb_key "$@"
  echo
  if [ $# -gt 3 ]; then
    echo "2) Credstore blob (base64) -- one for each instance, changes every time you save a change"
  else
    echo "2) Credstore blob (base64) -- changes every time you save a change"
  fi
  sb_each sb_blob_lines "$@"
  echo
  if [ "$sb_kind" = host ]; then
    echo "3) Machine ID -- SAVE THIS LINE, a restored key is accepted only with it:"
    if [ -r "$MID_FILE" ]; then
      cat "$MID_FILE"
      confirm "$MID_FILE" must || unsaved "the machine ID"
    else
      echo "   $MID_FILE cannot be read."
    fi
  else
    echo "3) Machine ID -- not needed: this blob opens on this server only."
  fi
  echo
  echo "4) To change a value later, or to check or see these again:"
  sb_each sb_command_lines "$@"
  echo
  echo "To restore $sb_apps on a new server, read:"
  echo "   $RESTORE_URL"
  echo "=========================================================================="
  if on_terminal; then
    echo "Your values are still visible above."
    echo "Save all three now, if you haven't yet."
    echo
    echo "Then press Enter. This window will be cleared, so nobody can read them."
    read -r _ || :
    printf '\033[3J\033[H\033[2J'
  fi
  trap - INT TERM HUP
}
# --- save block end ---
# --- menu lib begin ---
# The dialog of "sudo YOUR_APP-secrets-open" on a terminal, and of the first
# secrets in the installer. Values are read without being shown, are kept in a
# file on the noswap tmpfs only, and reach programs on standard input or in
# files, never in an argument.
MARK="#### ${APP:-}-secrets-open: everything from this line down is NOT committed ####"

VAL=''
name_ok() {
  case $1 in
    '' | [0123456789]* | *[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_]*) return 1 ;;
  esac
}
# Long, or small letters, capitals and digits mixed: likely a value, not a name.
# 40 is a choice, not measured.
looks_like_value() {
  [ ${#1} -le 40 ] || return 0
  case $1 in *[abcdefghijklmnopqrstuvwxyz]*) ;; *) return 1 ;; esac
  case $1 in *[ABCDEFGHIJKLMNOPQRSTUVWXYZ]*) ;; *) return 1 ;; esac
  case $1 in *[0123456789]*) return 0 ;; *) return 1 ;; esac
}
# The lines of FILE that get saved: everything above the marker line.
upper() { awk -v m="$MARK" '$0 == m {exit} {print}' "$1"; }
names_of() { upper "$1" | sed -n 's/^[[:space:]]*\(export[[:space:]][[:space:]]*\)\{0,1\}\([A-Za-z_][A-Za-z0-9_]*\)=.*/\2/p' | awk '!seen[$0]++'; }
# Is LINE the line of NAME? Sets VAL to what follows the "=".
line_of() { # LINE NAME
  lo=${1#"${1%%[![:space:]]*}"}
  case $lo in export[[:space:]]*) lo=${lo#export}; lo=${lo#"${lo%%[![:space:]]*}"} ;; esac
  case $lo in "$2="*) VAL=${lo#*=} ;; *) return 1 ;; esac
}
value_in() { # FILE NAME -- VAL is its value; 1 if the name is not there
  vi_found=1 vi_val=
  while IFS= read -r vi_line || [ -n "$vi_line" ]; do
    [ "$vi_line" != "$MARK" ] || break
    if line_of "$vi_line" "$2"; then vi_found=0 vi_val=$VAL; fi
  done < "$1"
  VAL=$vi_val
  return "$vi_found"
}
# Does VAL, the value of NAME, go on in the next lines? Only if it opens a quote
# that stays open and a later line closes it: a value typed here may well start
# with a quote.
quotes_odd() { [ $(($(printf '%s' "$VAL" | tr -dc "$1" | wc -c) % 2)) -eq 1 ]; }
several_lines() { # NAME
  case $VAL in \"*) sl_q='"' ;; \'*) sl_q="'" ;; *) return 1 ;; esac
  quotes_odd "$sl_q" || return 1
  awk -v m="$MARK" -v n="$1" -v q="$sl_q" '
    $0 == m { exit }
    f && gsub(q, q) % 2 { t = $0; sub(/[[:space:]]+(#.*)?$/, "", t); if (substr(t, length(t)) == q) { r = 1; exit } }
    { l = $0; sub(/^[[:space:]]*/, "", l); sub(/^export[[:space:]]+/, "", l) }
    index(l, n "=") == 1 { f = 1 }
    END { exit !r }' "$EDIT_FILE"
}
# Sets NAME to VAL, or removes it (no second argument), keeping every other line
# and the order.
rewrite() { # NAME [keep]
  rw_done=0
  (umask 077; : > "$EDIT_FILE.new")
  while IFS= read -r rw_line || [ -n "$rw_line" ]; do
    [ "$rw_line" != "$MARK" ] || break
    rw_val=$VAL
    if line_of "$rw_line" "$1"; then
      VAL=$rw_val
      if [ -n "${2:-}" ] && [ "$rw_done" -eq 0 ]; then
        printf '%s%s=%s\n' "${rw_line%%"$1="*}" "$1" "$VAL" >> "$EDIT_FILE.new"
        rw_done=1
      fi
    else
      VAL=$rw_val
      printf '%s\n' "$rw_line" >> "$EDIT_FILE.new"
    fi
  done < "$EDIT_FILE"
  if [ -n "${2:-}" ] && [ "$rw_done" -eq 0 ]; then printf '%s=%s\n' "$1" "$VAL" >> "$EDIT_FILE.new"; fi
  # the lines from the marker on stay where they are
  awk -v m="$MARK" '$0 == m {f=1} f' "$EDIT_FILE" >> "$EDIT_FILE.new"
  cat "$EDIT_FILE.new" > "$EDIT_FILE"
  shred -u "$EDIT_FILE.new"
}

# VAL is what was typed or pasted, not shown. 1 (with the reason) if unusable.
read_secret() {
  if read_hidden "Value (not shown): "; then :; else
    echo "That was more than one line. Values with several lines go in with e) (the editor)."
    VAL=
    return 1
  fi
  VAL=$PASTE PASTE=
  if [ -z "$VAL" ]; then
    echo "An empty value is not saved."
    return 1
  fi
  if [ -n "$(printf '%s' "$VAL" | tr -d '\t' | LC_ALL=C tr -dc '[:cntrl:]')" ]; then
    echo "That had control characters (arrow keys or Ctrl keys). Type it again."
    VAL=
    return 1
  fi
}

# Ask for one secret and put it into EDIT_FILE. 0 added or changed, 1 not.
add_secret() { # PROMPT
  printf '%s' "$1"
  read -r as_name || as_name=
  [ -n "$as_name" ] || return 1
  if ! name_ok "$as_name"; then
    echo "A name has letters, digits and _ only, and does not start with a digit: API_KEY."
    return 1
  fi
  if looks_like_value "$as_name"; then # not repeated on the screen
    printf 'That looks like a value, not a name. Use it as a name anyway? [y/N] '
    read -r as_yes || as_yes=
    case $as_yes in y | Y | yes) ;; *) return 1 ;; esac
  fi
  as_did=Added
  if value_in "$EDIT_FILE" "$as_name"; then
    if several_lines "$as_name"; then
      echo "$as_name has several lines: change it with e) (the editor)."
      return 1
    fi
    printf '%s exists already. Replace it? [y/N] ' "$as_name"
    read -r as_yes || as_yes=
    case $as_yes in y | Y | yes) ;; *) VAL=; return 1 ;; esac
    as_did=Changed
  fi
  VAL=
  read_secret || return 1
  rewrite "$as_name" keep
  as_unit=characters
  [ "${#VAL}" -ne 1 ] || as_unit=character
  echo "$as_did: $as_name (${#VAL} $as_unit)"
  VAL=
}

# What differs between the saved secrets and the working copy, names only.
changes() { # sets ADDED CHANGED REMOVED OTHER COUNT
  ADDED='' CHANGED='' REMOVED='' OTHER=0 COUNT=0
  for n in $(names_of "$EDIT_FILE"); do
    value_in "$EDIT_FILE" "$n"
    new=$VAL
    if ! value_in "$ORIG" "$n"; then ADDED="$ADDED $n"; COUNT=$((COUNT + 1))
    elif [ "$VAL" != "$new" ]; then CHANGED="$CHANGED $n"; COUNT=$((COUNT + 1)); fi
  done
  for n in $(names_of "$ORIG"); do
    if ! value_in "$EDIT_FILE" "$n"; then REMOVED="$REMOVED $n"; COUNT=$((COUNT + 1)); fi
  done
  VAL='' new=''
  if [ "$COUNT" -eq 0 ] && [ "$(upper "$EDIT_FILE" | sha256sum)" != "$(upper "$ORIG" | sha256sum)" ]; then
    OTHER=1 COUNT=1
  fi
}

# A closed terminal sends more than one signal. The cleanup ignores the further
# ones (shred inherits that), so it is not cut off between two files.
menu_end() { # shred what is left and unmount
  trap '' INT TERM HUP
  for f in "$EDIT_DIR"/*; do
    [ ! -f "$f" ] || shred -u "$f" 2>/dev/null || true
  done
  umount "$EDIT_DIR" 2>/dev/null || true
  rmdir "$EDIT_DIR" 2>/dev/null || true
}
UNCHANGED="Nothing was changed. Your saved secrets are in use."
# Also in the middle of saving: say what is true by then.
menu_stop() {
  menu_end # before anything is written: the terminal may be gone
  if [ -n "${SAVE_FROM:-}" ] && [ "$(sha256sum < "$BLOB")" != "$SAVE_FROM" ]; then
    [ "$CONFIRMED" -eq 1 ] || mark_unsaved "$BLOB"
    echo
    echo "Your changes are saved. You stopped before the steps that follow were done."
    echo "Look at the service: sudo systemctl status $APP-secrets.service"
    echo "Then restart your app, the way you normally do it."
    [ "$CONFIRMED" -eq 1 ] || say_unsaved
  else
    echo
    echo "$UNCHANGED"
  fi
  exit 130
}
say_unsaved() {
  echo "NOT FINISHED: the new blob is not confirmed as saved."
  echo "When your password manager is open, run:  sudo $APP-secrets-open  and choose d."
}
ask_line() { # PROMPT -- ANSWER; Ctrl-D stops like Ctrl-C
  printf '%s' "$1"
  read -r ANSWER || menu_stop
}

# Encrypt and restart through YOUR_APP-secrets-commit, then say what happened.
save_changes() {
  dup=$(upper "$EDIT_FILE" | sed -n 's/^[[:space:]]*\(export[[:space:]][[:space:]]*\)\{0,1\}\([A-Za-z_][A-Za-z0-9_]*\)=.*/\2/p' | sort | uniq -d | tr '\n' ' ')
  if [ -n "$dup" ]; then
    echo "More than one line sets: ${dup% }. Keep one line per name (choice e)."
    return 1
  fi
  old_blob=$(sha256sum < "$BLOB" 2>/dev/null || true)
  SAVE_FROM=$old_blob CONFIRMED=0
  HOOKS_OUT=/run/ros-hooks.$APP
  : > "$HOOKS_OUT"
  # 9>&-: a hook that leaves a program running must not keep the dialog's lock
  if out=$(ROS_FROM_OPEN=1 ROS_HOOKS_OUT=$HOOKS_OUT "$COMMIT" 2>&1 9>&-); then rc=0; else rc=$?; fi
  if [ "$(sha256sum < "$BLOB")" = "$old_blob" ]; then
    printf '%s\n' "$out"
    echo "Nothing was saved (see above)."
    rm -f "$HOOKS_OUT"
    SAVE_FROM=
    return 1
  fi
  mark_unsaved "$BLOB" # first: a closed terminal can end this at any line below
  echo
  echo "Encrypted and saved."
  if [ "$rc" -eq 0 ] && running_is_saved; then
    echo "Our service $APP-secrets.service was restarted. The new values are in RAM."
  else
    printf '%s\n' "$out"
    echo "WARNING: $APP-secrets.service did not come back with the new values. Look with:"
    echo "  sudo systemctl status $APP-secrets.service"
    echo "  What runs still has whatever it read before."
  fi
  echo
  echo "SAVE THIS LINE, it replaces the old Credstore blob of $APP in your password manager:"
  base64 -w0 "$BLOB"
  echo
  if confirm "$BLOB"; then CONFIRMED=1; rm -f "$UNSAVED_MARK"; fi
  echo "The Secret Encrypting Key and the machine ID stay the same."
  echo
  ran=$(sed 's|.*/||' "$HOOKS_OUT" | tr '\n' ' ')
  rm -f "$HOOKS_OUT"
  case $out in *"hook "*" failed"* | *"skipping hook"* | *"not running hooks"*) printf '%s\n' "$out" | grep -i 'hook' ;; esac
  if [ -n "$ran" ]; then
    echo "Ran after saving: ${ran% }"
  else
    echo "Most apps read their secrets only when they start."
    echo ">>> Restart your app now, the way you normally do it. <<<"
  fi
  if unsaved_now; then
    echo
    say_unsaved
  fi
  SAVE_FROM=
}
running_is_saved() {
  # compared by checksum through pipes: after a commit the edit folder is gone
  systemctl is-active --quiet "$APP-secrets.service" &&
    ros_copy_running /dev/null &&
    [ "$(ros_copy_running - | sha256sum)" = "$(systemd-creds decrypt --name="$APP-env" "$BLOB" - 2>/dev/null | sha256sum)" ]
}
unsaved_now() { [ -r "$UNSAVED_MARK" ] && [ "$(cat "$UNSAVED_MARK")" = "$(sha256sum < "$BLOB")" ]; }

# b) c) d) e) of the menu
remove_secret() {
  [ -n "$(names_of "$EDIT_FILE")" ] || { echo "There is no secret to remove."; return 0; }
  echo "Names: $(names_of "$EDIT_FILE" | tr '\n' ' ')"
  ask_line "Which one do you want to remove? "
  [ -n "$ANSWER" ] || return 0
  rs=$ANSWER
  if ! name_ok "$rs" || ! value_in "$EDIT_FILE" "$rs"; then echo "There is no secret of that name."; return 0; fi
  if several_lines "$rs"; then echo "$rs has several lines: remove it with e) (the editor)."; VAL=; return 0; fi
  VAL=
  ask_line "Remove $rs? [y/N] "
  case $ANSWER in y | Y | yes) rewrite "$rs"; echo "Removed: $rs" ;; esac
}
check_saved() {
  if ! read_hidden "Paste one saved value (not shown), then Enter: "; then echo "That was more than one line."; PASTE=; return 0; fi
  [ -n "$PASTE" ] || return 0
  cs_raw=$PASTE
  for n in $(names_of "$ORIG"); do
    if value_in "$ORIG" "$n" && [ "$VAL" = "$cs_raw" ]; then echo "   Correct: that is the secret $n."; PASTE='' VAL='' cs_raw=''; return 0; fi
  done
  VAL='' cs_raw=''
  PASTE=$(printf '%s' "$PASTE" | tr -d ' \t\r')
  if cs_is=$(value_of); then
    echo "   Correct: that is $cs_is."
    [ "$cs_is" != "the Secret Encrypting Key" ] || rm -f "$KEY_MARK"
  else echo "   No match: that is none of the saved values of this server."; fi
  PASTE=
}
show_to_save() {
  echo "The key, the blob and the machine ID will be visible on this screen."
  ask_line "Show them? [y/N] "
  case $ANSWER in y | Y | yes) ;; *) return 0 ;; esac
  case $(blob_kind "$BLOB") in
    host) show_key; if confirm "$KEY_FILE" must; then rm -f "$KEY_MARK"; fi ;;
    *) echo "The blob of this server opens on this server only: there is no key to save." ;;
  esac
  echo "SAVE THIS LINE, the Credstore blob of $APP:"
  base64 -w0 "$BLOB"
  echo
  if confirm "$BLOB"; then rm -f "$UNSAVED_MARK"; fi
  if [ "$(blob_kind "$BLOB")" = host ]; then
    echo "SAVE THIS LINE, the machine ID:"
    cat "$MID_FILE"
    confirm "$MID_FILE" must || true
  fi
}
open_editor() {
  if ! command -v nano >/dev/null 2>&1; then
    echo "nano is not installed (apt install nano), so there is no editor. The other choices work."
    return 0
  fi
  # a terminal type this server does not know (common over SSH) must not end
  # the dialog with changes not yet saved
  nano "$EDIT_FILE" || TERM=xterm nano "$EDIT_FILE" ||
    echo "The editor did not start. Your changes are kept; the other choices work."
}

# Finding drift: the running .env differs from the saved secrets. Names only.
drift_names() { # sets D_NEW D_OTHER D_MISSING D_SUM
  D_NEW='' D_OTHER='' D_MISSING='' D_SUM=''
  RUN_SNAP=${EDIT_FILE%/*}/running
  if ros_copy_running "$RUN_SNAP"; then dn_rc=0; else dn_rc=$?; fi
  if [ "$dn_rc" -eq 1 ] && [ -z "${RUN_SAID:-}" ]; then echo "$ROS_NOT_PLAIN"; RUN_SAID=1; fi
  [ "$dn_rc" -eq 0 ] || return 0
  for n in $(names_of "$RUN_SNAP"); do
    value_in "$RUN_SNAP" "$n"
    new=$VAL
    if ! value_in "$ORIG" "$n"; then D_NEW="$D_NEW $n"
    elif [ "$VAL" != "$new" ]; then D_OTHER="$D_OTHER $n"; fi
  done
  for n in $(names_of "$ORIG"); do
    value_in "$RUN_SNAP" "$n" || D_MISSING="$D_MISSING $n"
  done
  VAL='' new=''
  [ -z "$D_NEW$D_OTHER$D_MISSING" ] || D_SUM=$(sha256sum < "$RUN_SNAP")
}
# 0 when keeping NAME is one line for one line. A quoted value that goes on over
# several lines, in the running secrets or in the saved ones, is not copied by
# its first line alone: that would join the new start with the old rest.
keep_one_line() { # NAME
  value_in "$RUN_SNAP" "$1"
  ko_run=$VAL
  case $VAL in \"*) ko_q='"' ;; \'*) ko_q="'" ;; *) ko_q= ;; esac
  if [ -n "$ko_q" ] && quotes_odd "$ko_q"; then return 1; fi
  if value_in "$EDIT_FILE" "$1" && several_lines "$1"; then return 1; fi
  VAL=$ko_run
}
# the running lines that the saved ones do not have, below the marker line
show_in_editor() { # FILE of the lines above the marker
  { echo "$MARK"
    echo "# Lines of the running secrets that differ. To keep one, move it ABOVE the"
    echo "# marker line; everything below the marker is left out."
    upper "$1" | grep -Fxv -f - "$RUN_SNAP" || true
  } >> "$EDIT_FILE"
  open_editor
}
# 1: go on to the menu without asking anything more; 0: done.
handle_drift() {
  drift_names
  while [ -n "$D_SUM" ]; do
    hd_sum=$D_SUM
    echo
    echo "The running secrets of $APP differ from your saved ones:"
    [ -z "$D_NEW" ] || echo "  New:          $D_NEW"
    [ -z "$D_OTHER" ] || echo "  Other value:  $D_OTHER"
    [ -z "$D_MISSING" ] || echo "  Missing:      $D_MISSING"
    echo "Did you expect this change?"
    echo "  k) Keep    save it with your secrets"
    echo "  u) Undo    go back to your saved secrets"
    echo "  l) Look    open the editor first"
    ask_line "k, u or l: "
    case $ANSWER in k | u | l) ;; *) continue ;; esac
    drift_names
    if [ "$D_SUM" != "$hd_sum" ]; then echo "The running secrets changed again meanwhile."; continue; fi
    case $ANSWER in
      k)
        hd_multi=''
        for n in $D_NEW $D_OTHER; do
          if keep_one_line "$n"; then rewrite "$n" keep; else hd_multi="$hd_multi $n"; fi
        done
        VAL=''
        if [ -n "$hd_multi" ]; then
          echo "These have several lines, so they are not copied here:$hd_multi"
          echo "Their lines are in the editor, below the marker line. Move them above it to keep them."
          show_in_editor "$EDIT_FILE"
          return 0
        fi
        [ -z "$D_MISSING" ] || echo "Missing in the running secrets, kept in your saved ones:$D_MISSING"
        ask_line "Do you want to change something yourself now? [y/N] "
        case $ANSWER in y | Y | yes) return 0 ;; esac
        save_changes || return 0
        menu_end
        exit 0 ;;
      u)
        systemctl reset-failed "$APP-secrets.service" 2>/dev/null || :
        if systemctl restart "$APP-secrets.service" && running_is_saved; then
          echo "$UNCHANGED"
        else
          echo "Could not write the running secrets again: sudo systemctl status $APP-secrets.service"
        fi
        ask_line "Do you want to change something yourself now? [y/N] "
        case $ANSWER in y | Y | yes) return 0 ;; esac
        menu_end
        exit 0 ;;
      l)
        show_in_editor "$ORIG"
        return 0 ;;
    esac
  done
}

menu_main() {
  umask 077
  LC_ALL=C
  export LC_ALL
  [ "$(id -u)" -eq 0 ] || { echo "Run as root: sudo $APP-secrets-open" >&2; exit 1; }
  if [ -e "/proc/$$/coredump_filter" ]; then echo 0 > "/proc/$$/coredump_filter"; fi
  EDIT_DIR=/run/$APP-secrets-edit
  EDIT_FILE=$EDIT_DIR/env.edit
  ORIG=$EDIT_DIR/saved
  BLOB=$CRED_DIR/$APP-env
  RUNNING_ENV=/run/$APP-secrets/.env
  COMMIT=/usr/local/sbin/$APP-secrets-commit
  UNSAVED_MARK=/var/lib/ram-only-secrets/$APP.unsaved-blob
  # one window at a time: a second one would work on the same copy
  if command -v flock >/dev/null 2>&1; then
    exec 9> "/run/ros-open.$APP.lock"
    flock -n 9 || { echo "$APP-secrets-open is already open in another window. Finish there first."; exit 1; }
  fi
  "/usr/local/sbin/$APP-secrets-guard" mount "$EDIT_DIR" >/dev/null || exit 1
  install -d -m 0700 "$EDIT_DIR"
  trap menu_stop INT TERM HUP
  trap menu_end EXIT
  resume=0
  if [ -f "$EDIT_FILE" ]; then
    echo "An unfinished change is there."
    echo "  e) Edit    go on with it"
    echo "  c) Cancel  forget it; your saved secrets stay"
    ANSWER=
    while [ "$ANSWER" != e ] && [ "$ANSWER" != c ]; do ask_line "e or c: "; done
    if [ "$ANSWER" = e ]; then resume=1; else shred -u "$EDIT_FILE"; echo "$UNCHANGED"; fi
  fi
  systemd-creds decrypt --name="$APP-env" "$BLOB" "$ORIG"
  [ "$resume" -eq 1 ] || cp "$ORIG" "$EDIT_FILE"
  [ "$resume" -eq 1 ] || handle_drift
  while :; do
    changes
    echo
    echo "Secrets of $APP:  $(names_of "$EDIT_FILE" | tr '\n' ' ')"
    [ "$COUNT" -eq 0 ] || echo "Not saved yet: $COUNT $([ "$COUNT" -eq 1 ] && echo change || echo changes)"
    if unsaved_now; then echo "The newest Credstore blob is not confirmed as saved: choose d."; fi
    if key_unsaved_now; then echo "The Secret Encrypting Key is not confirmed as saved: choose d."; fi
    echo "What would you like to do?"
    echo "  a) Add or change a secret"
    echo "  b) Remove a secret"
    echo "  c) Check a saved value"
    echo "  d) Show what to save (key, blob, machine ID)"
    echo "  e) Open everything in the editor"
    echo "  f) Exit"
    ask_line "a, b, c, d, e or f: "
    [ -f "$EDIT_FILE" ] || { echo "The change was saved or cancelled somewhere else. Start again."; return 1; }
    case $ANSWER in
      a) add_secret "Name: " || true ;;
      b) remove_secret ;;
      c) check_saved ;;
      d) show_to_save ;;
      e) open_editor ;;
      f)
        changes
        [ "$COUNT" -gt 0 ] || return 0
        [ -z "$ADDED" ] || echo "Added:  $ADDED"
        [ -z "$CHANGED" ] || echo "Changed:$CHANGED"
        [ -z "$REMOVED" ] || echo "Removed:$REMOVED"
        [ "$OTHER" -eq 0 ] || echo "Other lines changed (comments or order)."
        ANSWER=
        while [ "$ANSWER" != y ] && [ "$ANSWER" != n ]; do ask_line "Save these changes? [y/n] "; done
        if [ "$ANSWER" = n ]; then echo "$UNCHANGED"; return 0; fi
        if save_changes; then return 0; fi ;;
    esac
  done
}
# --- menu lib end ---
# --- recovery lib begin ---
# The checks on what is pasted at a recovery, and what systemd's answers mean.
# A host key file is 16 bytes of machine ID and 4096 of key: 5484 characters in
# base64 (systemd v259, src/shared/creds-util.c).
key_decode() { # PASTE OUTFILE
  if [ "${#1}" -ne 5484 ]; then
    echo "That is not the whole key: it has ${#1} characters, the key has 5484. Paste it again."
    return 1
  fi
  # printf is a shell builtin: the value is in no command line.
  if ! printf '%s' "$1" | base64 -d > "$2" 2>/dev/null || [ "$(wc -c < "$2" | tr -d ' ')" != 4112 ]; then
    rm -f "$2"
    echo "That is not the saved key line. Paste it again."
    return 1
  fi
  chmod 400 "$2"
}
blob_decode() { # PASTE OUTFILE
  if printf '%s' "$1" | base64 -d > "$2" 2>/dev/null && [ -s "$2" ]; then return 0; fi
  rm -f "$2"
  echo "That is not the whole blob. Paste it again."
  return 1
}
mid_ok() {
  [ "${#1}" -eq 32 ] || return 1
  case $1 in *[!0123456789abcdef]*) return 1 ;; esac
}
# explain_decrypt APP ERRFILE KEYCOPY -- after a decrypt that failed. Status 10:
# key and machine ID do not fit; 11: key or blob wrong; 12: wrong app name; 13:
# blob cut off. systemd deletes a key file whose machine ID is another one, so a
# copy that is gone says so on every version.
explain_decrypt() {
  if [ ! -e "$3" ]; then
    echo "This key and this machine ID do not belong together. Check both: the machine ID"
    echo "is that of the OLD server."
    return 10
  fi
  ed_err=$(cat "$2")
  case $ed_err in
    unshare:* | *"mount:"*)
      echo "The private mount for this one command did not work:"
      echo "  $ed_err"
      echo "Nothing is wrong with your values. Use the manual way, in DISASTER-RECOVERY.md."
      return 14 ;;
    *"Embedded credential name '"*)
      ed_name=${ed_err#*"Embedded credential name '"}
      ed_name=${ed_name%%"'"*}
      echo "This blob is for the app \"${ed_name%-env}\", not \"$1\". Use that name."
      return 12 ;;
    *"too short"*)
      echo "That is not the whole blob. Paste it again."
      return 13 ;;
    *)
      echo "This blob does not open with this key. Either the blob is from another server,"
      echo "or one of the two is damaged. If both are right: the manual way, in DISASTER-RECOVERY.md."
      echo "  systemd says: $ed_err"
      return 11 ;;
  esac
}
# --- recovery lib end ---

# The notifier's sender, carried inside this file so that one download is enough.
# It is notify/telegram.sh, unchanged (tests/run.sh checks that).
write_sender() { # FILE
  cat > "$1" <<'SENDER_EOF'
#!/bin/sh
# notify/telegram.sh -- send the drift check's reports to Telegram as well as the
# journal (documentation/NOTIFICATIONS.md, Section 10). Installed as
# /usr/local/sbin/ram-only-secrets-telegram. The installer
# (ram-only-secrets-install.sh) carries a copy of this file and does it for you.
#
#   sudo sh telegram.sh install [NAME]        user, sender and drift hook (safe to repeat);
#                                             NAME is the instance, "guardian" without it
#   sudo sh telegram.sh install NAME --replace   overwrite a sender or hook that differs
#   sudo sh telegram.sh install NAME --check     only say whether something differs
#   sudo ram-only-secrets-telegram chat-id    show the chat IDs that wrote to your bot
#                                             (asks for the token, hidden, if not installed yet)
#   sudo ram-only-secrets-telegram test       send one test message through the real path
#   sudo ram-only-secrets-telegram test --dry-run      print it, send nothing
#   sudo ram-only-secrets-telegram remove     remove the hook and the sender
#
# The bot token and the chat ID are secrets like any other: they live in their own
# instance of this pipeline in RAM, readable only by the user of the same name.
# The name is always "guardian". They never appear in an argument, a unit file, the journal or on
# disk in clear text. A message carries names only, never a value.
set -eu

# 'install NAME' writes the chosen name into the installed copy.
APP=guardian
ENV_FILE=/run/$APP-secrets/.env
BIN=/usr/local/sbin/ram-only-secrets-telegram
HOOK_DIR=/etc/ram-only-secrets/drift.d
HOOK=/etc/ram-only-secrets/drift.d/50-telegram
HOOK_OWNER=0
UNIT_DIR=/etc/systemd/system
CRED_DIR=/etc/credstore.encrypted
RUN_DIR=/run
# what marks an account this sender (or the installer) made
MARK='ram-only-secrets notifier'
API=https://api.telegram.org

say() { printf '%s\n' "telegram: $*"; }
die() { die_rc=$1; shift; say "$*" >&2; exit "$die_rc"; }
need_root() { [ "$(id -u)" -eq 0 ] || die 3 "run this as root (sudo)"; }

usage() {
  sed -n 's/^#   //p' "$0"
  exit 64
}

# The server's name, for the message. Anything unexpected in it is not passed on.
server() {
  srv=$(hostname 2> /dev/null || true)
  case $srv in '' | *[!A-Za-z0-9.-]*) srv="(unnamed server)" ;; esac
  printf '%s' "$srv"
}

# Only names may get into a message: anything else is refused, not escaped.
check_app() {
  case $1 in '' | *[!A-Za-z0-9._-]*) die 2 "refused: an app name has letters, digits, . _ - only" ;; esac
}
check_names() {
  case $1 in *[!A-Za-z0-9_\ ]*) die 2 "refused: a name list has letters, digits, _ and spaces only" ;; esac
}
list() {
  if [ -z "$1" ]; then printf '%s' -; return; fi
  sep=
  out=
  for n in $1; do
    # Telegram takes 4096 characters; a long list is cut, the steps below it are not.
    if [ "${#out}" -gt 900 ]; then out="$out, ... (all names: see the journal)"; break; fi
    out="$out$sep$n"
    sep=', '
  done
  printf '%s' "$out"
}

# message EVENT APP ADDED CHANGED MISSING -- line breaks are written as \n,
# which is what curl's config file and printf %b understand.
message() {
  srv=$(server)
  case $1 in
    drift) printf '%s' "Your secrets changed on server $srv, app $2\nThe running .env no longer matches your saved secrets.\nNew: $(list "$3")\nOther value: $(list "$4")\nMissing: $(list "$5")\nNames only, no values.\nWhat to do on $srv:\nsudo $2-secrets-open" ;;
    resolved) printf '%s' "Secrets back to normal on server $srv, app $2\nThe running .env matches your saved secrets again. Nothing to do." ;;
    error) printf '%s' "Watcher FAILED on server $srv, app $2\nThe running .env could not be compared with your saved secrets.\nWhat to do on $srv:\nsudo journalctl -u $2-secrets-drift.service" ;;
    test) printf '%s' "TEST from server $srv\nReports about changed secrets on this server reach you on Telegram. Nothing is wrong." ;;
    *) die 2 "refused: unknown event '$1'" ;;
  esac
}

# val NAME: the value of NAME in the RAM .env, one pair of quotes removed.
val() {
  sed -n "s/^$1=//p" "$ENV_FILE" | head -n 1 | sed -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'\$/\1/"
}

# valn NEW OLD: the value of NEW, else that of OLD. A blob saved before the
# reports were called guardian holds WAECHTER_BOT_TOKEN and WAECHTER_CHAT_ID; it
# keeps working, and when both are there the new name wins.
valn() {
  vn=$(val "$1")
  [ -n "$vn" ] || vn=$(val "$2")
  printf '%s' "$vn"
}

# No token in a core dump of this shell or of curl (COMPONENTS.md Section 4.4).
no_dump() {
  if [ -e /proc/$$/coredump_filter ]; then echo 0 > /proc/$$/coredump_filter; fi
}

# check_token WHERE: tok looks like a bot token; WHERE names its source.
check_token() {
  case $tok in
    [0-9]*:?*) ;;
    *) die 3 "GUARDIAN_BOT_TOKEN $1 is missing or is not a bot token (digits, a colon, letters)" ;;
  esac
  case $tok in *[!A-Za-z0-9:_-]*) die 3 "GUARDIAN_BOT_TOKEN $1 has characters a bot token cannot have" ;; esac
}

read_token() {
  no_dump
  [ -r "$ENV_FILE" ] || die 3 "cannot read $ENV_FILE: is the instance $APP installed and $APP-secrets.service active?"
  tok=$(valn GUARDIAN_BOT_TOKEN WAECHTER_BOT_TOKEN)
  check_token "in $ENV_FILE"
}

# Before the instance exists: ask for the token, without showing it. It stays in
# this process's memory only, never in a file, an argument or the shell history.
ask_token() {
  no_dump
  printf 'Paste the bot token (it is not shown), then press Enter: ' >&2
  rh_tty=
  if [ -t 0 ] && rh_tty=$(stty -g 2>/dev/null); then
    trap 'stty "$rh_tty"' EXIT
    trap 'exit 130' INT TERM
    stty -echo
  fi
  read -r tok || tok=
  if [ -n "$rh_tty" ]; then
    stty "$rh_tty"
    trap - EXIT INT TERM
    printf '\n' >&2
  fi
  check_token "you pasted"
}

read_chat() {
  chat=$(valn GUARDIAN_CHAT_ID WAECHTER_CHAT_ID)
  case $chat in
    '' | *[!A-Za-z0-9_@-]*) die 3 "GUARDIAN_CHAT_ID in $ENV_FILE is missing or is not a chat ID (a number, or @channelname)" ;;
  esac
}

# call METHOD [CONFIG_LINE...]: one request to the Bot API. The token goes to
# curl in its config on standard input, never in an argument. Network errors and
# "too many requests" are tried three times in all, within the hook's 60 seconds.
call() {
  call_method=$1
  shift
  {
    printf 'url = "%s/bot%s/%s"\n' "$API" "$tok" "$call_method"
    for line in "$@"; do printf '%s\n' "$line"; done
  } | curl -q -sS --connect-timeout 10 --max-time 10 --retry 2 --retry-delay 5 --retry-max-time 40 --retry-all-errors -K - 2> /dev/null
}

# why CURL_STATUS REPLY: what went wrong, in words.
why() {
  case $1 in
    0) ;;
    6) printf '%s' "no network: api.telegram.org cannot be resolved (DNS)"; return ;;
    7) printf '%s' "no network: api.telegram.org cannot be reached"; return ;;
    28) printf '%s' "no network: Telegram did not answer in time"; return ;;
    35 | 51 | 60) printf '%s' "the secure connection to api.telegram.org failed (check the clock and the CA certificates)"; return ;;
    *) printf '%s' "curl failed with exit status $1"; return ;;
  esac
  code=$(printf '%s' "$2" | sed -n 's/.*"error_code":\([0-9]*\).*/\1/p')
  # Telegram's own words, without anything but plain characters.
  desc=$(printf '%s' "$2" | sed -n 's/.*"description":"\([^"]*\)".*/\1/p' | tr -cd 'A-Za-z0-9 .,:;()_-' | cut -c1-120)
  case $code:$desc in
    401:*) printf '%s' "the bot token is wrong or was revoked (HTTP 401)" ;;
    404:*) printf '%s' "the bot token is wrong (HTTP 404)" ;;
    400:*"chat not found"*) printf '%s' "the chat ID is wrong, or you never pressed Start in your bot's chat" ;;
    403:*"initiate"*) printf '%s' "open your bot in Telegram and press Start: a bot cannot write first" ;;
    403:*"blocked"*) printf '%s' "you blocked the bot in Telegram: unblock it" ;;
    403:*"not a member"* | 403:*"kicked"*) printf '%s' "the bot is not in that group or channel" ;;
    409:*) printf '%s' "this bot has a webhook set, so chat IDs cannot be read with it (a new bot has none)" ;;
    429:*) printf '%s' "too many messages: Telegram asks to wait" ;;
    :*) printf '%s' "Telegram's answer could not be read" ;;
    *) printf '%s' "Telegram refused (HTTP $code): $desc" ;;
  esac
}

# send [--dry-run] EVENT APP ADDED CHANGED MISSING -- runs as the notifier's user.
send() {
  dry=0
  if [ "${1:-}" = --dry-run ]; then dry=1; shift; fi
  event=${1:-} app=${2:-} added=${3:-} changed=${4:-} missing=${5:-}
  check_app "$app"
  check_names "$added"
  check_names "$changed"
  check_names "$missing"
  case $event in drift | resolved | error | test) ;; *) die 2 "refused: unknown event '$event'" ;; esac
  text=$(message "$event" "$app" "$added" "$changed" "$missing")
  if [ "$dry" = 1 ]; then
    printf '%b\n' "$text"
    say "dry run: nothing was sent"
    return 0
  fi
  read_token
  read_chat
  if reply=$(call sendMessage "data = \"chat_id=$chat\"" "data-urlencode = \"text=$text\""); then status=0; else status=$?; fi
  case $status:$reply in
    0:*'"ok":true'*) say "Telegram accepted the message ($event, $app)"; return 0 ;;
  esac
  say "Telegram NOT sent: $(why "$status" "$reply"). The report is in the journal only." >&2
  return 1
}

# One line per chat: its ID, then what it is called, as far as Telegram says.
chat_ids() {
  printf '%s' "$1" | grep -o '"chat":{[^}]*}' | while IFS= read -r c; do
    id=$(printf '%s' "$c" | sed -n 's/.*"id":\(-\{0,1\}[0-9]*\).*/\1/p')
    [ -n "$id" ] || continue
    who=
    for k in type title first_name last_name username; do
      v=$(printf '%s' "$c" | sed -n "s/.*\"$k\":\"\([^\"]*\)\".*/\1/p" | tr -d '\\[:cntrl:]')
      [ -n "$v" ] || continue
      if [ "$k" = username ]; then v=@$v; fi
      who="$who${who:+, }$v"
    done
    printf '%s\n' "$id${who:+ ($who)}"
  done | LC_ALL=C sort -u
}

# chat-id, run as the notifier's user
read_chats() {
  if [ -e "$ENV_FILE" ]; then read_token; else ask_token; fi
  if reply=$(call getUpdates); then status=0; else status=$?; fi
  case $status:$reply in
    0:*'"ok":true'*) ;;
    *) die 1 "could not ask Telegram: $(why "$status" "$reply")" ;;
  esac
  chats=$(chat_ids "$reply")
  if [ -z "$chats" ]; then
    say "no messages yet. Open your bot in Telegram, send it any message, and run this again (Telegram keeps them 24 hours)."
    return 1
  fi
  say "chat IDs that wrote to your bot (put yours in as GUARDIAN_CHAT_ID):"
  printf '%s\n' "$chats"
}

as_user() { setpriv --reuid="$APP" --regid="$APP" --init-groups --no-new-privs -- "$BIN" "$@"; }

# find-chat, run as the user $APP by the installer's guide: the token on standard
# input, the chat IDs alone on standard output. 0 found, 1 no message yet,
# 2 network or other trouble, 3 not a token, 4 Telegram refuses the token.
find_chat() {
  no_dump
  read -r tok || tok=
  check_token "you pasted"
  if reply=$(call getUpdates); then status=0; else status=$?; fi
  case $status:$reply in
    0:*'"ok":true'*) ;;
    0:*'"error_code":401'* | 0:*'"error_code":404'*) die 4 "$(why "$status" "$reply")" ;;
    *) die 2 "$(why "$status" "$reply")" ;;
  esac
  chats=$(chat_ids "$reply")
  [ -n "$chats" ] || return 1
  printf '%s\n' "$chats"
}

# The drift check runs a hook only if it and its directory belong to root and nobody
# else can write to them; say so before a test claims that all is well.
check_hook() {
  [ -f "$HOOK" ] || die 3 "no hook at $HOOK: run 'sudo sh telegram.sh install' first"
  for f in "$HOOK_DIR" "$HOOK"; do
    if [ "$(stat -c %u "$f")" != "$HOOK_OWNER" ] || [ -n "$(find "$f" -maxdepth 0 -perm /022)" ]; then
      die 3 "$f is not owned by root, or others can write to it: the watcher would skip the hook"
    fi
  done
  [ -x "$HOOK" ] || die 3 "$HOOK is not executable: the watcher would skip it"
  [ -x "$BIN" ] || die 3 "no sender at $BIN: run 'sudo sh telegram.sh install' again"
}

cmd_test() {
  need_root
  if [ "${1:-}" = --dry-run ]; then
    send --dry-run test "$APP" "" "" ""
    return
  fi
  check_hook
  id "$APP" > /dev/null 2>&1 || die 3 "no user $APP: run 'sudo sh telegram.sh install' first"
  # the token's own instance has a drift check too: it does not count
  others=0
  for u in "$UNIT_DIR"/*-secrets-drift.path; do
    if [ -e "$u" ] && [ "$u" != "$UNIT_DIR/$APP-secrets-drift.path" ]; then others=1; fi
  done
  [ "$others" = 1 ] ||
    say "note: no app on this server has a watcher yet, so there will be nothing to report (Section 4.6)"
  # the real path: the hook, the user, the token
  "$HOOK" test "$APP" "" "" ""
}

# 0: NAME is free, or is an account made for this: a system account of its own
# without login, which this sender made, or which has an instance of this
# pipeline, or is "guardian". 1: any other account. 2: a group only. The bot
# token is readable by this account, and the sender runs as it, so the accounts
# of the distribution (www-data, lp, messagebus) are not taken, though they look
# alike.
account() {
  if ! pw=$(getent passwd "$1" 2> /dev/null); then
    if getent group "$1" > /dev/null 2>&1; then return 2; fi
    return 0
  fi
  uid=$(printf '%s' "$pw" | cut -d: -f3)
  home=$(printf '%s' "$pw" | cut -d: -f6)
  shell=$(printf '%s' "$pw" | cut -d: -f7)
  [ "${uid:-0}" -gt 0 ] && [ "$uid" -lt 1000 ] || return 1
  case $shell in */nologin | */false) ;; *) return 1 ;; esac
  [ "$(id -gn "$1" 2> /dev/null)" = "$1" ] || return 1
  if [ -e "$CRED_DIR/$1-env" ] || [ -d "$RUN_DIR/$1-secrets" ]; then return 0; fi
  [ "$(printf '%s' "$pw" | cut -d: -f5)" = "$MARK" ] && return 0
  [ "$1" = guardian ] && [ "$home" = /nonexistent ]
}

hook_text() {
  cat <<HOOK_EOF
#!/bin/sh
# Written by ram-only-secrets-telegram install: hand a drift report (names only) to the
# sender, as the user $APP, the only one who can read the bot token.
exec setpriv --reuid=$APP --regid=$APP --init-groups --no-new-privs -- $BIN send "\$@"
HOOK_EOF
}

cmd_install() {
  # The script copies itself: from a pipe, "$0" would be the shell.
  if [ ! -f "$0" ] || ! grep -q '^cmd_install() {' "$0" 2> /dev/null; then
    die 3 "Could not read this script from '$0'. Save it to a file and run it from there, not from a pipe."
  fi
  need_root
  name=${1:-$APP}
  case $name in
    -* | *[!abcdefghijklmnopqrstuvwxyz0123456789_-]*)
      die 2 "refused: an instance name has lowercase letters, digits, - and _ only, not starting with -" ;;
  esac
  [ "${#name}" -le 32 ] || die 2 "refused: an instance name has at most 32 characters"
  APP=$name
  ENV_FILE_OF_NAME=/run/$APP-secrets/.env
  account "$APP" || die 3 "$APP cannot be the notifier: it needs an account of its own (a system account without login), or a free name"
  # Nothing that differs from what this run would write is overwritten unasked.
  if [ "${2:-}" != --replace ]; then
    other=
    if [ -e "$BIN" ] && [ "$(cd "$(dirname "$0")" && pwd)/$(basename "$0")" != "$BIN" ] &&
       ! sed "s/^APP=.*/APP=$APP/" "$0" | cmp -s - "$BIN"; then other=$BIN; fi
    if [ -e "$HOOK" ] && ! hook_text | cmp -s - "$HOOK"; then other="$other${other:+ and }$HOOK"; fi
    if [ -n "$other" ]; then
      now=
      [ ! -r "$HOOK" ] || now=$(sed -n 's/.*--reuid=\([^ ]*\) .*/\1/p' "$HOOK" | head -n 1)
      reason='changed by hand, or from another version'
      if [ -n "$now" ] && [ "$now" != "$APP" ]; then
        say "reports go to the notifier \"$now\" at the moment, not to \"$APP\"."
        reason="set up for the notifier \"$now\""
      fi
      say "not changed: $other ($reason). '--replace' overwrites, any change made by hand too."
      exit 5
    fi
  fi
  [ "${2:-}" != --check ] || return 0
  for t in curl setpriv useradd install; do
    command -v "$t" > /dev/null 2>&1 || die 3 "$t is missing (on Debian and Ubuntu: apt install curl util-linux passwd)"
  done
  getent passwd "$APP" > /dev/null 2>&1 ||
    useradd --system --user-group --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin --comment "$MARK" "$APP"
  if [ "$(cd "$(dirname "$0")" && pwd)/$(basename "$0")" != "$BIN" ]; then
    install -m 0755 -o root -g root "$0" "$BIN"
  fi
  # A new file in place of the old one: a shell that runs the old file (this one,
  # or the drift hook) keeps reading what it started with.
  if ! { sed "s/^APP=.*/APP=$APP/" "$BIN" > "$BIN.new" && chmod 0755 "$BIN.new" &&
         chown root:root "$BIN.new" && mv -f "$BIN.new" "$BIN"; }; then
    rm -f "$BIN.new"
    die 3 "could not write $BIN"
  fi
  install -d -m 0755 "$HOOK_DIR"
  hook_text > "$HOOK"
  chown root:root "$HOOK"
  chmod 0750 "$HOOK"
  say "installed $BIN and the hook $HOOK, user $APP"
  for h in "$HOOK_DIR"/*; do
    [ "$h" = "$HOOK" ] || [ ! -x "$h" ] || say "note: $h gets the reports too; two senders mean two messages"
  done
  if [ -r "$ENV_FILE" ] || [ -r "$ENV_FILE_OF_NAME" ]; then
    say "the token instance is there. Next: sudo $BIN test"
  else
    say "next: press Start in your bot's chat, then find your chat ID (Section 10.3):"
    printf '%s\n' "  sudo $BIN chat-id"
    say "then put token and chat ID into their own instance of this pipeline:"
    printf '%s\n' "  sudo ./ram-only-secrets-install.sh $APP $APP"
  fi
}

cmd_remove() {
  need_root
  rm -f "$HOOK" "$BIN"
  say "removed the hook and the sender. Reports go to the journal only."
  say "the instance $APP (with the token) is still there: Section 10.7 removes it."
}

case ${1:-} in
  install) shift; cmd_install "$@" ;;
  test) shift; cmd_test "$@" ;;
  send) shift; send "$@" ;;
  chat-id) need_root; check_hook; as_user chat-id-read ;;
  chat-id-read) read_chats ;;
  find-chat) find_chat ;;
  account) account "${2:-}" ;;
  remove) cmd_remove ;;
  *) usage ;;
esac
SENDER_EOF
}

# ---------------------------------------------------------------------------
# The guide: what runs when the installer is started without arguments.
# ---------------------------------------------------------------------------
SENDER_BIN=/usr/local/sbin/ram-only-secrets-telegram
SENDER_HOOK=/etc/ram-only-secrets/drift.d/50-telegram
TG_STATE=/run/ros-guide-notifier
SENDER_TMP=/run/ros-guide-sender
REC_DIR=/run/ros-recover
TTY_SAVED=$(stty -g)
ANSWER='' PASTE=''

ask() { # PROMPT -- the answer is in ANSWER
  printf '%s' "$1"
  if ! read -r ANSWER; then
    echo
    echo "No input. Stopped." >&2
    exit 1
  fi
}
said_yes() { case $ANSWER in y | Y | yes) return 0 ;; esac; return 1; }

step() { echo; echo "Step $1: $2"; }

installed() { [ -e "/etc/credstore.encrypted/$1-env" ] || [ -e "/usr/local/sbin/$1-secrets-open" ]; }

# Checks APP and APP_USER and sets APP_UID and APP_HOME. 1 if not usable, with
# the reason printed. The checks exit on a problem, hence the subshells.
check_account() {
  (name_check "$APP" "$APP_USER" "") || return 1
  if ! APP_UID=$(id -u "$APP_USER" 2>/dev/null); then
    echo "Could not determine a UID for '$APP_USER' -- does that user exist yet?" >&2
    return 1
  fi
  if ! (app_account) >/dev/null 2>&1; then
    (app_account) || return 1
  fi
  app_account
}

# whoever can administer the server should not be what an app runs as
admin_ok() { # PREFIX
  ao_admin=0
  [ "$(id -u "$APP_USER")" -ne 0 ] || ao_admin=1
  for g in $(id -nG "$APP_USER"); do
    case $g in root | sudo | admin | wheel | docker | lxd | incus-admin | disk) ao_admin=1 ;; esac
  done
  [ "$ao_admin" -eq 1 ] || return 0
  echo "${1}Warning: $APP_USER can administer this server, so whatever runs as it can read these"
  echo "${1}secrets and much more."
  ask "${1}Use it anyway? [y/N] "
  said_yes
}

# A system account for the app: its own group, no password, no login, no sudo.
# With a home folder, which programs often expect.
create_user() { # PREFIX
  echo "${1}There is no user $APP_USER. If the app is not installed yet, install it first: it"
  echo "${1}usually creates its own user."
  ask "${1}Create the user $APP_USER now? [y/N] "
  said_yes || return 1
  cu_home=/var/lib/$APP_USER cu_new=1
  [ ! -e "$cu_home" ] || cu_new=0
  useradd --system --user-group --create-home --home-dir "$cu_home" --shell /usr/sbin/nologin "$APP_USER" || return 1
  if [ "$cu_new" -eq 1 ]; then
    chmod 750 "$cu_home"
  else
    echo "${1}The folder $cu_home was there already and is left as it is."
  fi
  echo "${1}Created $APP_USER: no password, no login, no sudo. It reads only this app's secrets."
  echo "${1}Your app must run as this user (in a systemd service: User=$APP_USER)."
}

ask_account() { # PREFIX [new] -- sets APP, APP_USER, APP_UID, APP_HOME
  while :; do
    ask "${1}App name (small letters, digits, - and _): "
    APP=$ANSWER
    if [ "$APP" = guardian ]; then
      echo "${1}guardian is the name of the Telegram reports. Choose another name for your app."
      continue
    fi
    # before a user is asked for or made
    if [ "${2:-}" = new ] && installed "$APP"; then
      echo "$APP is already installed here. Change its values with sudo $APP-secrets-open. Nothing has been changed."
      exit 1
    fi
    ask "${1}Which user does your app run as? (for example caddy): "
    APP_USER=$ANSWER
    (name_check "$APP" "$APP_USER" "") || continue
    if id -u "$APP_USER" >/dev/null 2>&1; then
      echo "${1}Found: $APP_USER."
      admin_ok "$1" || continue
    else
      create_user "$1" || continue
    fi
    check_account && return 0
  done
}

add_to_screen() { FINAL="$FINAL /etc/credstore.encrypted/$APP-env $APP $APP_USER"; }

final_screen() {
  [ -n "$FINAL" ] || return 0
  # the names are checked: no blanks, no wildcard characters
  # shellcheck disable=SC2086
  save_block $FINAL
}

# --- Telegram ---------------------------------------------------------------

telegram_tools() {
  for t in curl setpriv useradd userdel; do
    if ! command -v "$t" >/dev/null 2>&1; then
      echo "$t is missing, so Telegram is left out. Install it (Debian and Ubuntu:"
      echo "apt install curl util-linux passwd) and run the installer again, choice 2."
      return 1
    fi
  done
}

# find_chat_call: token on standard input, never in an argument.
find_chat() {
  printf '%s\n' "$TOKEN" | setpriv --reuid="$NOTIFY_NAME" --regid="$NOTIFY_NAME" --init-groups --no-new-privs -- sh "$SENDER_TMP" find-chat
}

# The bot token and the chat ID. 0: TOKEN and CHAT are set; 1: skipped.
ask_bot() { # STEP TOTAL
  echo "Make a bot in Telegram: write /newbot to @BotFather and copy the token."
  while :; do
    paste_line "Paste the bot token (it is not shown), then press Enter (s skips Telegram): "
    TOKEN=$PASTE
    PASTE=
    [ "$TOKEN" != s ] || return 1
    step "$1 of $2" "your chat"
    ask "Open your bot in Telegram and press Start. Then press Enter here. "
    while :; do
      if chats=$(find_chat); then rc=0; else rc=$?; fi
      case $rc in
        3 | 4) echo "Paste the token again."; break ;;
        1) ask "No message yet. Open your bot in Telegram, send it any message, then press Enter
(or type s and Enter to skip Telegram). " ;;
        0)
          # one line per chat: the ID, then what it is called. Anyone can write to
          # a bot, so no chat is taken without a clear yes.
          if [ "$(printf '%s\n' "$chats" | wc -l)" -eq 1 ]; then
            echo "A chat wrote to your bot: $chats"
            ask "Is it yours? The messages go there. [y/N] "
            if said_yes; then CHAT=${chats%% *}; return 0; fi
            ask "Write to your bot from your own chat, then press Enter (s skips). "
          else
            echo "Several chats wrote to your bot:"
            printf '%s\n' "$chats" | sed 's/^/  /'
            ask "Type the ID of yours: "
            for c in $(printf '%s\n' "$chats" | sed 's/ .*//'); do
              if [ "$c" = "$ANSWER" ]; then CHAT=$c; return 0; fi
            done
            echo "That is not one of them."
          fi ;;
        *) ask "Press Enter to try again (s skips Telegram). " ;;
      esac
      [ "$ANSWER" != s ] || return 1
    done
  done
}

# An instance of that name is already here. Nothing of it is changed.
# 0: use it for the reports.
use_existing() {
  echo "An instance \"$NOTIFY_NAME\" is already installed here. Its secrets are not changed."
  echo "Nothing of yours is overwritten without asking."
  ue_env=/run/$NOTIFY_NAME-secrets/.env
  if [ ! -r "$ue_env" ]; then
    echo "$ue_env is not there: check $NOTIFY_NAME-secrets.service, then run choice 2 again."
    return 1
  fi
  ue_names=$(sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)=..*/\1/p' "$ue_env" | tr '\n' ' ')
  echo "It has these names: ${ue_names% }"
  if ! installed "$NOTIFY_NAME"; then
    echo "This pipeline did not write it: after a reboot it is empty until it is filled again."
  fi
  for n in BOT_TOKEN CHAT_ID; do
    case " $ue_names" in
      *" GUARDIAN_$n "* | *" WAECHTER_$n "*) ;;
      *)
        if [ -e "/usr/local/sbin/$NOTIFY_NAME-secrets-open" ]; then
          echo "It lacks GUARDIAN_$n. Add it with $NOTIFY_NAME-secrets-open, then run choice 2 again."
        else
          echo "It lacks GUARDIAN_$n. Add it to $ue_env, then run choice 2 again."
        fi
        return 1 ;;
    esac
  done
  if ! id "$NOTIFY_NAME" >/dev/null 2>&1; then
    echo "There is no user $NOTIFY_NAME, which would have to read it."
    return 1
  fi
  ask "Use it for these messages? [y/N] "
  said_yes
}

# Asked before anything is made: may a sender and hook that differ be
# overwritten? Sets ts_replace. 1: no.
may_install() {
  ts_replace=''
  write_sender "$SENDER_TMP"
  if is_out=$(sh "$SENDER_TMP" install "$NOTIFY_NAME" --check 2>&1); then is_rc=0; else is_rc=$?; fi
  rm -f "$SENDER_TMP"
  case $is_rc in
    0) ;;
    5)
      printf '%s\n' "$is_out"
      ask "Replace them? [y/N] "
      said_yes || { echo "Telegram left as it is."; return 1; }
      ts_replace=--replace ;;
    *)
      printf '%s\n' "$is_out" >&2
      exit 1 ;;
  esac
}

install_sender() {
  write_sender "$SENDER_TMP"
  if ! is_out=$(sh "$SENDER_TMP" install "$NOTIFY_NAME" ${ts_replace:+"$ts_replace"} 2>&1); then
    rm -f "$SENDER_TMP"
    printf '%s\n' "$is_out" >&2
    exit 1
  fi
  rm -f "$SENDER_TMP"
}

notify_test() {
  echo "Sending a test message ..."
  if "$SENDER_BIN" test; then
    ask "Did it arrive on your phone? [y/N] "
    if said_yes; then
      echo "Good."
      return 0
    fi
    echo "Telegram accepted it, so token and server are right. The chat ID is the likely"
    echo "cause: another chat wrote to this bot, or notifications are muted."
  else
    echo "The test did not go through (see above)."
  fi
  echo "Your app's secrets are installed and safe. To change the chat ID:"
  if [ -e "/usr/local/sbin/$NOTIFY_NAME-secrets-open" ]; then
    echo "  sudo $NOTIFY_NAME-secrets-open   choose a, name GUARDIAN_CHAT_ID"
    echo "  (for the token: name GUARDIAN_BOT_TOKEN)"
  else
    echo "  change GUARDIAN_CHAT_ID in /run/$NOTIFY_NAME-secrets/.env"
  fi
  echo "then test again: sudo $SENDER_BIN test"
}

# Ctrl-C during the Telegram steps: give the terminal back, leave nothing half
# made. A plaintext file in RAM is shredded by seal_values' own EXIT trap.
tg_stopped() {
  exec >&3 2>&3
  stty "$TTY_SAVED" 2>/dev/null || true
  rm -f "$SENDER_TMP"
  TOKEN=''
  if [ "$ts_made" -eq 1 ] && ! installed "$NOTIFY_NAME"; then userdel "$NOTIFY_NAME" 2>/dev/null || true; fi
  echo
  echo "Stopped. What was installed before stays. Add Telegram later: run the installer"
  echo "again, choice 2."
  exit 130
}

# May the notifier's account be used? 0 yes (it is there, made by this pipeline, or
# not there at all). Else it says why.
notifier_account_ok() {
  write_sender "$SENDER_TMP"
  if sh "$SENDER_TMP" account "$NOTIFY_NAME" >/dev/null 2>&1; then na_rc=0; else na_rc=$?; fi
  rm -f "$SENDER_TMP"
  if [ "$na_rc" -eq 2 ]; then
    echo "A group called $NOTIFY_NAME exists already, so Telegram is left out. Remove or rename that group."
    return 1
  fi
  if [ "$na_rc" -ne 0 ]; then
    echo "\"$NOTIFY_NAME\" is an account that is in use here: the Telegram reports need an account of"
    echo "that name, a system account without login, because it can read the bot token. Telegram is left"
    echo "out. Rename that account, then run the installer again, choice 2."
    return 1
  fi
}

# telegram_setup FIRST_STEP TOTAL. The app's own secrets are installed already;
# whatever happens here, they stay.
telegram_setup() {
  step "$1 of $2" "your Telegram bot"
  echo "The reports are sent by a small separate app of this pipeline, called guardian. Its"
  echo "name is also its user, and the bot token is kept in RAM like any secret."
  # one fixed name, also the name of its user
  ts_app=$APP ts_user=$APP_USER ts_made=0 NOTIFY_NAME=guardian
  trap tg_stopped INT TERM HUP
  if [ "$NOTIFY_NAME" = "$ts_app" ]; then
    echo "Your app is called $NOTIFY_NAME, the name of the Telegram reports. Telegram is left out."
    return 0
  fi
  notifier_account_ok || return 0
  if [ "$NOTIFY_NAME" = "$ts_user" ]; then
    echo "Your app runs as $NOTIFY_NAME, the account of the Telegram reports. Telegram is left out."
    return 0
  fi
  ts_now=''
  if [ -r "$SENDER_HOOK" ]; then ts_now=$(sed -n 's/.*--reuid=\([^ ]*\) .*/\1/p' "$SENDER_HOOK" | head -n 1); fi
  if [ -n "$ts_now" ] && [ "$ts_now" != "$NOTIFY_NAME" ]; then
    echo "Reports go to the notifier \"$ts_now\" at the moment."
    ask "Point them to \"$NOTIFY_NAME\" instead? [y/N] "
    said_yes || { echo "Telegram left as it is."; return 0; }
  fi
  for h in /etc/ram-only-secrets/drift.d/*; do
    if [ -x "$h" ] && [ "$h" != /etc/ram-only-secrets/drift.d/50-telegram ]; then
      ask "$h already gets the reports. A second sender means two messages. Continue? [y/N] "
      said_yes || { echo "Telegram left as it is."; return 0; }
    fi
  done

  if installed "$NOTIFY_NAME" || [ -e "/run/$NOTIFY_NAME-secrets" ]; then
    if use_existing && may_install; then
      install_sender
      step "$(($1 + 1)) of $2" "your chat"
      echo "Nothing to do: the instance has its chat already."
      step "$(($1 + 2)) of $2" "test"
      notify_test
    fi
    return 0
  fi

  may_install || return 0
  if ! getent passwd "$NOTIFY_NAME" >/dev/null 2>&1; then
    useradd --system --user-group --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin --comment 'ram-only-secrets notifier' "$NOTIFY_NAME"
    ts_made=1
  fi
  write_sender "$SENDER_TMP"
  chmod 755 "$SENDER_TMP"
  if ! ask_bot "$(($1 + 1))" "$2"; then
    rm -f "$SENDER_TMP"
    TOKEN=
    [ "$ts_made" -eq 0 ] || userdel "$NOTIFY_NAME"
    echo "Telegram left out. Add it later: run the installer again, choice 2."
    return 0
  fi
  rm -f "$SENDER_TMP"

  APP=$NOTIFY_NAME APP_USER=$NOTIFY_NAME
  if ! check_account; then
    echo "Telegram left out. Your app's secrets are installed."
    APP=$ts_app APP_USER=$ts_user
    return 0
  fi
  echo
  install_files
  seal_values "GUARDIAN_BOT_TOKEN=$TOKEN" "GUARDIAN_CHAT_ID=$CHAT"
  TOKEN=
  # from here on there is a bundle to save: the caller reads its name
  printf '%s' "$NOTIFY_NAME" > "$TG_STATE"
  start_app
  install_sender
  step "$(($1 + 2)) of $2" "test"
  notify_test
}

# 2: a failure in the Telegram steps must not end the script before the screen
# that shows what to save, so they run in a subshell.
run_telegram() { # FIRST_STEP TOTAL
  rm -f "$TG_STATE"
  # the subshell takes Ctrl-C itself; this shell stays, to show what was installed
  trap ':' INT TERM HUP
  set +e
  (set -e; telegram_setup "$1" "$2")
  rt_rc=$?
  set -e
  trap - INT TERM HUP
  if [ -s "$TG_STATE" ]; then
    NOTIFY_NAME=$(cat "$TG_STATE")
    FINAL="$FINAL /etc/credstore.encrypted/$NOTIFY_NAME-env $NOTIFY_NAME $NOTIFY_NAME"
  fi
  rm -f "$TG_STATE"
  if [ "$rt_rc" -eq 130 ]; then
    RT_STOPPED=1
  elif [ "$rt_rc" -ne 0 ]; then
    echo
    echo "The Telegram step failed (see above). What was installed before stays. Try again"
    echo "later: run the installer again, choice 2."
  fi
}

# --- New installation -------------------------------------------------------

guide_new() {
  # asked first, so that the steps can be numbered with their real total
  echo
  echo "If something changes your secrets unnoticed, where should I tell you?"
  echo "  1) only in this server's log"
  echo "  2) also on Telegram"
  gn_telegram=0
  while :; do
    ask "Choice [1]: "
    case $ANSWER in
      '' | 1) break ;;
      2) gn_telegram=1; break ;;
      *) echo "Please type 1 or 2." ;;
    esac
  done
  gn_total=3
  if [ "$gn_telegram" -eq 1 ]; then
    if telegram_tools; then gn_total=5; else gn_telegram=0; fi
  fi
  step "1 of $gn_total" "the app"
  ask_account "" new
  step "2 of $gn_total" "your secrets"
  install_files
  first_encrypt
  [ "$gn_telegram" -eq 1 ] || step "3 of 3" "start and check"
  try_start
  gn_app=$APP
  add_to_screen
  if [ "$SA_RC" -ne 0 ]; then
    final_screen
    not_finished
    exit 1
  fi
  if [ "$gn_telegram" -eq 1 ]; then run_telegram 3 5; fi
  final_screen
  remaining_steps "$gn_app"
  if [ "$RT_STOPPED" -eq 1 ]; then not_finished; exit 130; fi
}

# --- Telegram, added later --------------------------------------------------

guide_telegram() {
  gt_any=0
  for f in /usr/local/sbin/*-secrets-open; do
    [ ! -e "$f" ] || gt_any=1
  done
  if [ "$gt_any" -eq 0 ]; then
    echo "No app of this pipeline is installed here. Choose 1."
    exit 1
  fi
  telegram_tools || exit 1
  APP='' APP_USER=''
  run_telegram 1 3
  final_screen
  if [ "$RT_STOPPED" -eq 1 ]; then not_finished; exit 130; fi
}

# --- Recovery from saved values ---------------------------------------------

rec_cleanup() {
  trap '' INT TERM HUP
  stty "$TTY_SAVED" 2>/dev/null || true
  PASTE=
  for f in "$REC_DIR"/*; do
    [ ! -f "$f" ] || shred -u "$f" 2>/dev/null || true
  done
  umount "$REC_DIR" 2>/dev/null || true
  rmdir "$REC_DIR" 2>/dev/null || true
  for f in $rec_staged; do rm -f "$f"; done
}

rec_stopped() {
  trap '' INT TERM HUP
  exec >&3 2>&3
  echo
  echo "Stopped. The key and the plain values are removed from RAM."
  [ -z "$rec_written" ] || echo "Already written and installed:$rec_written"
  if [ -n "$ri_current" ]; then
    echo "Stopped while installing $ri_current."
    APP=$ri_current
    undo_install
  elif [ -z "$rec_written" ]; then
    echo "Nothing was written."
  fi
  exit 130
}

ask_key_and_mid() {
  while :; do
    paste_line "Step 1: paste the Secret Encrypting Key (not shown), then Enter: "
    rm -f "$REC_DIR/key.saved"
    key_decode "$PASTE" "$REC_DIR/key.saved" && break
  done
  PASTE=
  while :; do
    ask "Step 2: the old machine ID (32 letters and digits): "
    if mid_ok "$ANSWER"; then break; fi
    echo "A machine ID has 32 characters, 0-9 and a-f."
  done
  rm -f "$REC_DIR/mid"
  printf '%s\n' "$ANSWER" > "$REC_DIR/mid"
  chmod 444 "$REC_DIR/mid"
}

# The old server's key and machine ID, for this one command only: the machine ID
# is laid over /etc/machine-id in a private mount namespace, and systemd is told
# where the key is. This server's own two files stay as they are.
old_decrypt() { # APP
  rm -f "$REC_DIR/key" "$REC_DIR/plain"
  cp "$REC_DIR/key.saved" "$REC_DIR/key"
  chmod 400 "$REC_DIR/key"
  # shellcheck disable=SC2016 # the inner shell expands these
  unshare -m sh -c 'mount --bind "$1" /etc/machine-id && SYSTEMD_CREDENTIAL_SECRET="$2" exec systemd-creds decrypt --name="$3" "$4" "$5"' \
    recover "$REC_DIR/mid" "$REC_DIR/key" "$1-env" "$REC_DIR/blob" "$REC_DIR/plain" 2> "$REC_DIR/err"
}

# One app: 0 its new bundle is staged; 1 skipped; 2 ask for the name again.
recover_blob() {
  while :; do
    paste_line "  Paste the Credstore blob of $APP (not shown), then Enter (s skips this app): "
    [ "$PASTE" != s ] || return 1
    rm -f "$REC_DIR/blob"
    blob_decode "$PASTE" "$REC_DIR/blob" || continue
    PASTE=
    case $(blob_kind "$REC_DIR/blob") in
      tpm2 | host+tpm2)
        echo "This blob is locked to the old server's TPM2 chip. It cannot be recovered on"
        echo "another server. Make a new installation and type your values in."
        return 1 ;;
      null)
        echo "This blob was encrypted with an empty key: anyone who has it can read it."
        echo "Change these secrets at their source." ;;
    esac
    # a notifier saved before it was called guardian was made for the name waechter
    if old_decrypt "$APP" || { [ "$APP" = guardian ] && old_decrypt waechter; }; then
      if [ ! -s "$REC_DIR/plain" ]; then
        echo "Nothing came out of this blob. Nothing was written."
        return 1
      fi
      rb_new=/etc/credstore.encrypted/.$APP-env.new
      rm -f "$rb_new"
      rec_staged="$rec_staged $rb_new"
      (umask 077; creds_encrypt "$APP-env" "$REC_DIR/plain" "$rb_new")
      if ! systemd-creds decrypt --name="$APP-env" "$rb_new" - | cmp -s - "$REC_DIR/plain"; then
        echo "The new bundle does not give back the same values. Nothing was written." >&2
        return 1
      fi
      shred -u "$REC_DIR/plain"
      echo "  OK: $APP's blob opens with this key and machine ID."
      return 0
    fi
    if explain_decrypt "$APP" "$REC_DIR/err" "$REC_DIR/key"; then rc=0; else rc=$?; fi
    case $rc in
      10) ask_key_and_mid ;;
      12) return 2 ;;
      14) return 1 ;;
    esac
  done
}

# What an install writes besides the bundle, so that a failed one can put an
# app's own files back.
app_files() {
  for f in "/usr/local/sbin/${APP}-secrets-guard" "/usr/local/sbin/${APP}-secrets-open" \
    "/usr/local/sbin/${APP}-secrets-commit" "/usr/local/sbin/${APP}-secrets-drift" "/usr/local/sbin/${APP}-secrets-menu" \
    "/etc/systemd/system/${APP}-secrets.service" "/etc/systemd/system/${APP}-secrets-drift.service" \
    "/etc/systemd/system/${APP}-secrets-drift.path" "/etc/systemd/system/${APP}-secrets-drift.timer"; do
    "$1" "$f"
  done
}
keep_file() { [ ! -e "$1" ] || cp -p "$1" "$ri_files/${1##*/}"; }
put_back() { [ ! -e "$ri_files/${1##*/}" ] || cp -p "$ri_files/${1##*/}" "$1" || ri_bad="$ri_bad $1"; }

# After a failed or stopped install: an app that was here before gets its bundle,
# unit and helpers back; a new one loses the bundle that was never proven.
undo_install() {
  set +e # one file that cannot be written back must not stop the others
  if [ -n "$ri_old" ] && [ -e "$ri_old" ]; then mv -f "$ri_old" "$ri_bundle"; fi
  if [ -n "$ri_files" ]; then
    ri_bad=''
    app_files put_back
    systemctl daemon-reload
    systemctl restart "${APP}-secrets.service"
    if [ -z "$ri_bad" ]; then
      rm -rf "$ri_files"
      echo "$APP has its former bundle, unit and helper scripts again."
    else
      echo "$APP has its former bundle again, but these could not be put back:$ri_bad"
      echo "Their former copies are in $ri_files."
    fi
  elif [ -n "$ri_new" ]; then
    rm -f "$ri_bundle"
    systemctl disable --now "${APP}-secrets.service" "${APP}-secrets-drift.path" "${APP}-secrets-drift.timer" 2>/dev/null || true
    echo "No bundle is left for $APP; its unit and helper scripts are written but switched off."
  fi
}

# install one recovered app and prove it; runs in a subshell of guide_recover
recover_install() { # APP APP_USER
  APP=$1 APP_USER=$2
  ri_old='' ri_files='' ri_new=''
  ri_current=$APP
  trap rec_stopped INT TERM HUP
  # any failure from here on, also one that set -e ends the subshell for
  trap 'ri_rc=$?; if [ "$ri_rc" -ne 0 ] && [ "$ri_rc" -ne 130 ]; then undo_install; fi' EXIT
  check_account || return 1
  echo
  echo "Installing $APP ..."
  ri_bundle=/etc/credstore.encrypted/$APP-env
  if [ -e "$ri_bundle" ]; then
    ri_files=$(mktemp -d /run/ros-rec-files.XXXXXX)
    app_files keep_file
  fi
  install_files
  if [ -e "$ri_bundle" ]; then
    ri_old=$ri_bundle.old
    mv -f "$ri_bundle" "$ri_old"
  fi
  mv "/etc/credstore.encrypted/.$APP-env.new" "$ri_bundle"
  ri_new=1
  if (start_app) && systemctl restart "${APP}-secrets.service" &&
     systemd-creds decrypt --name="${APP}-env" "$ri_bundle" - | cmp -s - "/run/${APP}-secrets/.env"; then
    if [ -n "$ri_old" ]; then
      rm -f "$ri_old"
      echo "The new bundle works, so the old one is removed."
    fi
    [ -z "$ri_files" ] || rm -rf "$ri_files"
    return 0
  fi
  echo "$APP did not start with the recovered bundle." >&2
  return 1
}

# One app of the list (APP and APP_USER are set). 1: ask for the app again.
rec_one() {
  case " $rec_list " in
    *" $APP:"*) echo "  $APP is in the list already."; return 1 ;;
  esac
  if installed "$APP"; then
    ask "  This server already has secrets for $APP. Replace them? [y/N] "
  else
    ANSWER=y
  fi
  if said_yes; then
    if recover_blob; then ro_rc=0; else ro_rc=$?; fi
    case $ro_rc in
      0) rec_list="$rec_list $APP:$APP_USER" ;;
      1) rec_skipped="$rec_skipped $APP" ;;
      2) return 1 ;;
    esac
  else
    rec_skipped="$rec_skipped $APP"
  fi
}

# The new server cannot know whether the old one sent Telegram reports, so it asks.
# The reports are an app of their own: its blob comes first. 0: asked (and maybe
# listed); the installs and the sender come later.
rec_telegram() {
  echo
  ask "Did your old server send Telegram reports? [y/N] "
  said_yes || return 0
  telegram_tools || return 0
  NOTIFY_NAME=guardian
  notifier_account_ok || return 0
  APP=$NOTIFY_NAME APP_USER=$NOTIFY_NAME
  echo "The reports are an app of their own, called $NOTIFY_NAME. Its secrets are the bot token"
  echo "and the chat ID."
  if ! rec_one; then
    echo "That blob is not the one of $NOTIFY_NAME. Telegram is left out; add it later with choice 2."
  fi
}

# After the notifier's secrets are back: its sender and hook, then a test message.
rec_notifier_on() {
  rn_env=/run/$NOTIFY_NAME-secrets/.env
  # the names of this version, or those of a blob saved before the rename
  if ! grep -q -e '^GUARDIAN_BOT_TOKEN=.' -e '^WAECHTER_BOT_TOKEN=.' "$rn_env" 2>/dev/null ||
     ! grep -q -e '^GUARDIAN_CHAT_ID=.' -e '^WAECHTER_CHAT_ID=.' "$rn_env" 2>/dev/null; then
    echo
    echo "The secrets of $NOTIFY_NAME have no bot token or no chat ID, so the reports stay off."
    echo "Change them with sudo $NOTIFY_NAME-secrets-open, then run the installer again, choice 2."
    return 0
  fi
  echo
  echo "Turning on the Telegram reports ..."
  trap ':' INT TERM HUP
  set +e
  (set -e; ts_replace=''; if may_install; then install_sender; notify_test; fi)
  rn_rc=$?
  set -e
  trap rec_stopped INT TERM HUP
  if [ "$rn_rc" -eq 130 ]; then
    echo
    echo "Stopped. The reports are not on. Turn them on with the installer, choice 2."
  elif [ "$rn_rc" -ne 0 ]; then
    echo "The Telegram reports could not be turned on (see above). Run the installer again, choice 2."
  fi
}

guide_recover() {
  for t in unshare mount stty cmp; do
    command -v "$t" >/dev/null 2>&1 || { echo "MISSING: $t. Nothing has been changed yet." >&2; exit 1; }
  done
  echo
  echo "Recovery writes your secrets for THIS server. This server keeps its own machine ID"
  echo "and its own key. Nothing on the old server is needed. Hooks and other settings of"
  echo "the old server do not come back."
  echo "It uses a systemd setting that is not documented (SYSTEMD_CREDENTIAL_SECRET). If it"
  echo "ever stops working, there is the manual way, in DISASTER-RECOVERY.md."
  echo
  ask "Do you have the Secret Encrypting Key and the machine ID? [y/N] "
  if ! said_yes; then
    echo "Then recovery cannot work. If you have your plain KEY=value lines, make a new"
    echo "installation (choice 1) and type them in."
    exit 1
  fi
  rec_staged='' rec_written='' rec_list='' rec_skipped='' ri_current='' ri_old='' ri_bundle=''
  if [ -e "/proc/$$/coredump_filter" ]; then echo 0 > "/proc/$$/coredump_filter"; fi
  trap rec_cleanup EXIT
  trap rec_stopped INT TERM HUP
  if ! ros_mount_secrets_dir "$REC_DIR"; then
    echo "Could not prepare $REC_DIR in RAM. Nothing was written." >&2
    exit 1
  fi
  install -d -m 0700 "$REC_DIR"
  install -d -m 0755 /etc/credstore.encrypted
  umask_was=$(umask)
  umask 077
  ask_key_and_mid
  rec_telegram
  n=1
  while :; do
    echo
    echo "App $n"
    ask_account "  "
    rec_one || continue
    ask "Another app? [y/N] "
    said_yes || break
    n=$((n + 1))
  done
  for f in key key.saved mid blob err; do
    [ ! -f "$REC_DIR/$f" ] || shred -u "$REC_DIR/$f"
  done
  umask "$umask_was"
  [ -z "$rec_skipped" ] || echo "Skipped, nothing written for:$rec_skipped"
  if [ -z "$rec_list" ]; then
    echo "Nothing to recover. Nothing was written."
    return 0
  fi
  rec_failed='' rec_apps=''
  for e in $rec_list; do
    rec_made_user=0
    if [ "${e%:*}" = guardian ] && ! getent passwd guardian >/dev/null 2>&1; then
      useradd --system --user-group --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin --comment 'ram-only-secrets notifier' guardian
      rec_made_user=1
    fi
    trap 'exit 130' INT TERM HUP
    set +e
    (set -e; recover_install "${e%:*}" "${e#*:}")
    ri_rc=$?
    set -e
    trap rec_stopped INT TERM HUP
    [ "$ri_rc" -ne 130 ] || exit 130
    if [ "$ri_rc" -eq 0 ]; then
      APP=${e%:*} APP_USER=${e#*:}
      rec_written="$rec_written $APP"
      add_to_screen
      # the notifier is labelled as one and needs no symlink
      [ "$APP" = guardian ] || rec_apps="$rec_apps $APP"
    else
      rec_failed="$rec_failed ${e%:*}"
      if [ "${e%:*}" = guardian ] && [ "$rec_made_user" -eq 1 ] && [ ! -e /etc/credstore.encrypted/guardian-env ]; then
        userdel guardian 2>/dev/null || true
      fi
    fi
  done
  if [ -n "$rec_failed" ]; then
    echo
    echo "Not installed:$rec_failed (see above). Run the recovery again for these."
  fi
  case " $rec_written " in
    *" guardian "*) NOTIFY_NAME=guardian; rec_notifier_on ;;
    *)
      if [ -n "$rec_written" ] && [ ! -e "$SENDER_BIN" ]; then
        NOTIFY_NAME=''
        echo
        echo "The Telegram reports are off here. To turn them on: run the installer again, choice 2."
      fi ;;
  esac
  SB_RECOVERED=1
  final_screen
  # shellcheck disable=SC2086
  remaining_steps $rec_apps
  if [ -n "$rec_failed" ]; then not_finished; exit 1; fi
}

guide() {
  # the stop handlers print here: Ctrl-C can arrive while output goes to a file
  exec 3>&1
  # no "Created symlink" and other notices from systemd between the steps; its
  # warnings and errors still show
  export SYSTEMD_LOG_LEVEL=warning
  echo
  echo "What do you want to do?"
  echo "  1) Install secrets for an app on this server (new installation)"
  echo "  2) Add Telegram reports to an installation that already exists"
  echo "  3) Recover from saved values (this is a new server)"
  while :; do
    ask "Choice [1]: "
    case $ANSWER in
      '' | 1) guide_new; return ;;
      2) guide_telegram; return ;;
      3) guide_recover; return ;;
      *) echo "Please type 1, 2 or 3." ;;
    esac
  done
}
if [ "$GUIDE" -eq 1 ]; then
  guide
else
  echo
  echo "== One-time setup =="
  install_files
  first_encrypt
  try_start
  save_block "/etc/credstore.encrypted/${APP}-env" "$APP" "$APP_USER"
  [ "$SA_RC" -ne 0 ] || remaining_steps "$APP"
  if [ "$SA_RC" -ne 0 ]; then
    not_finished
    exit 1
  fi
fi

# --- Self-delete, unless this is a kept git checkout (Section 7.4) ---
if git -C "$(dirname "$SELF")" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  echo
  echo "This script is inside a git work tree -- leaving it in place (keep it in your"
  echo "config repo, to set up another server the same way)."
else
  echo
  rm -f -- "$SELF"
  echo "This installer has removed itself."
fi
not_finished
