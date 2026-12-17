#!/bin/sh
# tests/run.sh -- tests for the shared swap guard (the ros-lib block inside
# ram-only-secrets-install.sh), run against fixture /proc and /sys trees.
#
# Runs unprivileged, on Linux or macOS, under any POSIX shell:
#   sh tests/run.sh        (also: dash, bash or ksh tests/run.sh)
# Exit status is 0 only if every test passed.
#
# How it fakes a host without root: it cuts the ros-lib block out of the
# installer with the same sed expression the installer uses to generate
# /usr/local/sbin/YOUR_APP-secrets-guard, loads it, points the seven ROS_*
# path variables at a fixture tree, and replaces the seven root-only
# wrappers (ros_is_blockdev, ros_stat_devnum, ros_mount_noswap,
# ros_mount_ramfs, ros_umount, ros_same_mount_ns, ros_lock_dir) plus
# ros_pause. Everything else runs exactly as shipped. A fake device node is a regular file with a
# NODE.devnum sidecar holding "MAJOR MINOR" in hex, the way stat -c
# '%t %T' prints it.
#
# It also renders the installer's generated files (guard, both helper
# scripts, the unit) with sample values and checks them, checks that
# documentation/COMPONENTS.md Section 4.5 prints the guard unchanged, and
# runs shellcheck when it is installed.
# Many patterns below match shell source, "$" included, on purpose.
# shellcheck disable=SC2016
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(dirname "$HERE")
INSTALLER=$REPO/ram-only-secrets-install.sh
COMPONENTS=$REPO/documentation/COMPONENTS.md

T=$(mktemp -d "${TMPDIR:-/tmp}/ros-tests.XXXXXX") || exit 1
trap 'rm -rf "$T"' EXIT
trap 'exit 1' INT TERM

pass=0 fail=0 skip=0
ok()     { pass=$((pass + 1)); echo "ok   $1"; }
not_ok() { fail=$((fail + 1)); echo "FAIL $1"; printf '     %s\n' "$2"; }
skipped() { skip=$((skip + 1)); echo "skip $1 ($2)"; }

# t NAME RC PATTERN CMD...
# Runs CMD in a subshell. Passes if it exits with RC and its combined
# stdout+stderr matches the case pattern PATTERN ('*' = anything). A
# PATTERN starting with '!' must NOT match.
t() {
  tn=$1 trc=$2 tpat=$3
  shift 3
  ( "$@" ) > "$T/out" 2>&1
  trun=$?
  tout=$(cat "$T/out")
  if [ "$trun" -ne "$trc" ]; then
    not_ok "$tn" "exit $trun, want $trc. Output: $tout"
    return
  fi
  tneg=0
  case "$tpat" in '!'*) tneg=1; tpat=${tpat#!} ;; esac
  # shellcheck disable=SC2254 # $tpat is a pattern on purpose
  case "$tout" in
    $tpat) tm=1 ;;
    *) tm=0 ;;
  esac
  if [ "$tm" -ne "$tneg" ]; then
    ok "$tn"
  else
    not_ok "$tn" "output $( [ "$tneg" = 1 ] && echo 'must not match' || echo 'does not match') '$tpat': $tout"
  fi
}

# expect NAME CONDITION...: plain assertion, CONDITION is a command.
expect() {
  en=$1
  shift
  if "$@"; then ok "$en"; else not_ok "$en" "condition failed: $*"; fi
}

is_root() { [ "$(id -u)" -eq 0 ]; }
not_grep() { ! grep -q "$@"; }
# line_before FILE ERE1 ERE2: the first line matching ERE1 comes before the
# first line matching ERE2, and both exist.
line_before() {
  lb1=$(grep -nE "$2" "$1" | head -n 1 | cut -d: -f1)
  lb2=$(grep -nE "$3" "$1" | head -n 1 | cut -d: -f1)
  [ -n "$lb1" ] && [ -n "$lb2" ] && [ "$lb1" -lt "$lb2" ]
}

# --- Load the ros-lib block, exactly as the installer copies it out ---------

LIB_SED='/^# --- ros-lib begin ---$/,/^# --- ros-lib end ---$/p'
sed -n "$LIB_SED" "$INSTALLER" > "$T/lib.sh"
if ! grep -q '^ros_main()' "$T/lib.sh"; then
  echo "FAIL cannot find the ros-lib block in $INSTALLER" >&2
  exit 1
fi
# shellcheck disable=SC1091
. "$T/lib.sh"

F=$T/fx
ROS_SWAPS=$F/proc/swaps
ROS_DEVICES=$F/proc/devices
ROS_MOUNTINFO=$F/proc/self/mountinfo
ROS_OSRELEASE=$F/proc/sys/kernel/osrelease
ROS_SYS_BLOCK=$F/sys/dev/block
ROS_SYS_KERNEL=$F/sys/kernel
ROS_SYS_POWER=$F/sys/power

ros_is_blockdev() { [ -f "$1" ] && [ -f "$1.devnum" ]; }
ros_stat_devnum() { cat "$1.devnum" 2>/dev/null; }
FAKE_MOUNT=ok
ros_mount_noswap() {
  case $FAKE_MOUNT in
    ok)
      echo "99 25 0:77 / $1 rw,nosuid,nodev,noexec,relatime shared:9 - tmpfs tmpfs rw,size=4096k,nr_inodes=16,mode=700,inode64,noswap" >> "$ROS_MOUNTINFO" ;;
    nonoswap)
      echo "99 25 0:77 / $1 rw,nosuid,nodev,noexec,relatime shared:9 - tmpfs tmpfs rw,size=4096k,nr_inodes=16,mode=700,inode64" >> "$ROS_MOUNTINFO" ;;
    fail)
      echo "mount: $1: permission denied." >&2
      return 32 ;;
  esac
}
FAKE_RAMFS=ok
ros_mount_ramfs() {
  case $FAKE_RAMFS in
    ok)
      echo "98 25 0:76 / $1 rw,nosuid,nodev,noexec,relatime shared:8 - ramfs ramfs rw,mode=700" >> "$ROS_MOUNTINFO" ;;
    wrongfs)
      echo "98 25 0:76 / $1 rw,nosuid,nodev,noexec,relatime shared:8 - tmpfs tmpfs rw,mode=700" >> "$ROS_MOUNTINFO" ;;
    fail)
      echo "mount: $1: permission denied." >&2
      return 32 ;;
  esac
}
ros_umount() {
  grep -F -v " $1 " "$ROS_MOUNTINFO" > "$ROS_MOUNTINFO.new"
  mv "$ROS_MOUNTINFO.new" "$ROS_MOUNTINFO"
}
FAKE_NS=same
ros_same_mount_ns() { [ "$FAKE_NS" = same ]; }
# ros_lock_dir would chown to root. OPS_LOG records it and the shred below
# in the order they happen.
FAKE_LOCK=ok
# shellcheck disable=SC2329 # called by ros_mount_secrets_dir
ros_lock_dir() {
  echo "lock $1" >> "$T/ops.log"
  [ "$FAKE_LOCK" = ok ]
}
# shred is not on every test host; this one logs its arguments, so a test
# can see that a plaintext file was shredded and not just removed. Like the
# real one it writes through a symlink, refuses what is not a file ("invalid
# file type", a FIFO for one) and removes the name.
# shellcheck disable=SC2329 # called by ros_mount_secrets_dir
shred() {
  echo "shred $*" >> "$T/shred.log"
  echo "shred $*" >> "$T/ops.log"
  shift
  [ "$1" = -- ] && shift
  [ -f "$1" ] || return 1
  : > "$1"
  rm -f -- "$1"
}
# ros_pause runs PAUSE_HOOK instead of sleeping, so a test can change the
# fixture between the first read and the retry.
PAUSE_HOOK=:
ros_pause() { eval "$PAUSE_HOOK"; }

# --- Fixture builders --------------------------------------------------------

reset() {
  chmod -R u+rwx "$F" 2>/dev/null
  rm -rf "$F"
  mkdir -p "$F/proc/self" "$F/proc/sys/kernel" "$F/sys/dev/block" \
           "$F/sys/kernel" "$F/sys/power" "$F/dev" "$F/run"
  printf 'Character devices:\n  1 mem\n  4 tty\n\nBlock devices:\n  7 loop\n  8 sd\n  9 md\n252 zram\n253 device-mapper\n259 blkext\n' > "$ROS_DEVICES"
  printf 'Filename\t\t\t\tType\t\tSize\t\tUsed\t\tPriority\n' > "$ROS_SWAPS"
  printf '25 30 0:23 / /run rw,nosuid,nodev,noexec,relatime shared:5 - tmpfs tmpfs rw,size=816856k,mode=755,inode64\n' > "$ROS_MOUNTINFO"
  echo 7.0.0-34-generic > "$ROS_OSRELEASE"
  echo 'freeze mem' > "$ROS_SYS_POWER/state"
  echo 0:0 > "$ROS_SYS_POWER/resume"
}

# node NAME MAJOR_HEX MINOR_HEX: fake block device node $F/dev/NAME.
node() { : > "$F/dev/$1"; echo "$2 $3" > "$F/dev/$1.devnum"; }

# swapline PATH TYPE: one /proc/swaps entry, laid out like the kernel's
# (name padded to 40 columns, at least one space; mm/swapfile.c:2999-3006).
swapline() {
  sp=$1
  while [ ${#sp} -lt 40 ]; do sp="$sp "; done
  [ ${#1} -ge 40 ] && sp="$sp "
  if [ "$2" = file ]; then
    printf '%sfile\t\t8388604\t\t0\t\t-2\n' "$sp" >> "$ROS_SWAPS"
  else
    printf '%s%s\t8388604\t\t0\t\t100\n' "$sp" "$2" >> "$ROS_SWAPS"
  fi
}

# zram N BACKING: zram device N (major 252 = 0xfc) with its sysfs
# attributes, swapped on. BACKING is backing_dev's content, or "-" for a
# kernel built with CONFIG_ZRAM_WRITEBACK=n (no attribute at all).
zram() {
  node "zram$1" fc "$(printf %x "$1")"
  zd=$ROS_SYS_BLOCK/252:$1
  mkdir -p "$zd"
  echo 4294967296 > "$zd/disksize"
  [ "$2" = - ] || echo "$2" > "$zd/backing_dev"
  swapline "$F/dev/zram$1" partition
}

# disk NAME MAJOR_HEX MINOR_HEX: a non-zram block device, swapped on.
disk() {
  node "$1" "$2" "$3"
  mkdir -p "$ROS_SYS_BLOCK/$((0x$2)):$((0x$3))"
  swapline "$F/dev/$1" partition
}

kdump_old() { echo "$1" > "$ROS_SYS_KERNEL/kexec_crash_loaded"; echo "$2" > "$ROS_SYS_KERNEL/kexec_crash_size"; }
kdump_new() {
  mkdir -p "$ROS_SYS_KERNEL/kexec"
  echo "$1" > "$ROS_SYS_KERNEL/kexec/crash_loaded"
  echo "$2" > "$ROS_SYS_KERNEL/kexec/crash_size"
}
hibernation() { echo 'freeze mem disk' > "$ROS_SYS_POWER/state"; echo "$1" > "$ROS_SYS_POWER/resume"; }

echo "# swap rules"

reset
t "no swap: header line only" 0 "*swap check passed: no active swap*" ros_guard

reset; rm "$ROS_SWAPS"
t "no /proc/swaps while /proc is there (CONFIG_SWAP=n)" 0 "*without swap support*" ros_guard

reset; rm "$ROS_SWAPS" "$ROS_DEVICES"
t "no /proc at all fails closed" 1 "*is /proc mounted*" ros_guard

if is_root; then
  skipped "unreadable /proc/swaps fails closed" "root can read mode 000"
else
  reset; chmod 000 "$ROS_SWAPS"
  t "unreadable /proc/swaps fails closed" 1 "*cannot read*swaps*" ros_guard
fi

reset; printf 'Name Kind\n' > "$ROS_SWAPS"
t "unexpected header line" 1 "*unexpected first line*" ros_guard

reset; : > "$ROS_SWAPS"
t "empty /proc/swaps" 1 "*unexpected first line*" ros_guard

reset; zram 0 none
t "zram only, backing_dev none" 0 "*zram only, without a writeback device:*zram0*" ros_guard

reset; zram 0 /dev/sda5
t "zram with writeback backing device" 1 "*writeback backing device '/dev/sda5'*" ros_guard

reset; zram 0 -
t "zram, writeback compiled out (no backing_dev attr)" 0 "*zram only*" ros_guard

if is_root; then
  skipped "unreadable backing_dev fails closed" "root can read mode 000"
else
  reset; zram 0 none; chmod 000 "$ROS_SYS_BLOCK/252:0/backing_dev"
  t "unreadable backing_dev fails closed" 1 "*cannot read*backing_dev*" ros_guard
fi

reset; zram 0 none; rm -r "$ROS_SYS_BLOCK/252:0"
t "zram major but no zram sysfs attributes" 1 "*no zram attributes*" ros_guard

reset; zram 0 none; zram 1 none
t "two zram devices, both without backing" 0 "*zram0*zram1*" ros_guard

reset; zram 0 none; zram 1 /dev/nvme0n1p3
t "second zram has a backing device" 1 "*zram1*writeback backing device*" ros_guard

reset; swapline /swap.img file
t "swap file" 1 "*swap file '/swap.img'*on disk*" ros_guard

reset; disk sda2 8 2
t "disk partition" 1 "*sda2' [(]8:2[)] is not a zram device*" ros_guard

reset; disk dm-1 fd 1
t "dm-crypt / LVM swap (major 253)" 1 "*[(]253:1[)] is not a zram device*" ros_guard

reset; zram 0 none; disk sda2 8 2
t "mixed: zram, then disk partition" 1 "*sda2*not a zram device*" ros_guard

reset; disk sda2 8 2; zram 0 none
t "mixed: disk partition, then zram" 1 "*sda2*not a zram device*" ros_guard

reset; zram 0 none; swapline /swap.img file
t "mixed: zram and swap file" 1 "*swap file*" ros_guard

reset; node zram9 8 3; mkdir -p "$ROS_SYS_BLOCK/8:3"; echo 1 > "$ROS_SYS_BLOCK/8:3/disksize"
swapline "$F/dev/zram9" partition
t "odd name: node called zram9 but major 8" 1 "*zram9' [(]8:3[)] is not a zram device*" ros_guard

reset; node myswap fc 0; mkdir -p "$ROS_SYS_BLOCK/252:0"; echo none > "$ROS_SYS_BLOCK/252:0/backing_dev"
swapline "$F/dev/myswap" partition
t "odd name: zram node under another name is identified by major" 0 "*zram only*myswap*" ros_guard

reset; zram 0 none; mkdir -p "$F/dev/a-rather-long-directory-name-for-this-test"
node a-rather-long-directory-name-for-this-test/zram1 fc 1
mkdir -p "$ROS_SYS_BLOCK/252:1"; echo none > "$ROS_SYS_BLOCK/252:1/backing_dev"
swapline "$F/dev/a-rather-long-directory-name-for-this-test/zram1" partition
t "odd name: path longer than 40 columns" 0 "*zram only*" ros_guard

reset; swapline '/dev/my\040swap' partition
t "odd name: escaped space in path" 1 "*escaped characters*" ros_guard

reset; zram 0 none
printf '%s\\040(deleted)                  partition\t8388604\t\t0\t\t100\n' "$F/dev/zram1" >> "$ROS_SWAPS"
t "odd name: deleted node" 1 "*escaped characters*" ros_guard

reset; swapline "$F/dev/zram3" partition
t "odd name: node not visible here (private /dev)" 1 "*not a block device visible*" ros_guard

reset; : > "$F/dev/imposter"; swapline "$F/dev/imposter" partition
t "odd name: regular file listed as partition" 1 "*not a block device visible*" ros_guard

reset; swapline none virtual
t "unknown type (lxcfs 'virtual')" 1 "*type 'virtual'*" ros_guard

reset; zram 0 none; printf 'Block devices:\n  8 sd\n' > "$ROS_DEVICES"
t "zram module not in /proc/devices" 1 "*not a zram device*" ros_guard

reset; zram 0 none; printf 'Block devices:\nfc zram\n' > "$ROS_DEVICES"
t "garbled zram line in /proc/devices" 1 "*not a zram device*" ros_guard

reset; zram 0 none; echo "zz 0" > "$F/dev/zram0.devnum"
t "device number not hex" 1 "*device number*" ros_guard
reset; zram 0 none; : > "$F/dev/zram0.devnum"
t "no device number at all (stat missing?) names stat" 1 "*device number*is stat*installed*" ros_guard

reset; zram 0 none; echo "fc" > "$F/dev/zram0.devnum"
t "device number with one word" 1 "*device number*" ros_guard

reset; zram 0 none; echo "fc 0:1" > "$F/dev/zram0.devnum"
t "device number with extra colon" 1 "*device number*" ros_guard

reset; node sda2 8 2; mkdir -p "$ROS_SYS_BLOCK/8:2"
printf '%s    partition\t8388604\t0\t-2' "$F/dev/sda2" >> "$ROS_SWAPS"
t "last line without trailing newline is still checked" 1 "*not a zram device*" ros_guard

reset; zram 0 none; zram 1 none; zram 2 none; disk sda2 8 2
t "fourth of four entries is still checked" 1 "*sda2*not a zram device*" ros_guard
# A seq_file restarts its listing on every read(2) that finds its buffer
# empty; parsing the file line by line with the shell's read would give a
# concurrent swapoff room to hide an entry (see the comment in the lib).
expect "/proc/swaps is read once into a variable, not line by line" \
  grep -qF 'ros_swaps=$(cat "$ROS_SWAPS"' "$T/lib.sh"
expect "no loop reads /proc/swaps directly" not_grep -F '} < "$ROS_SWAPS"' "$T/lib.sh"
# A here-document the shell cannot set up runs nothing and would pass.
expect "a failed here-document refuses instead of passing" \
  grep -qF '} <<ROS_SWAPS_EOF || { ros_say "could not parse the copy of $ROS_SWAPS. Refusing."; return 1; }' "$T/lib.sh"

echo "# kdump"

reset
t "kdump attributes absent (CONFIG_CRASH_DUMP=n)" 1 "*" ros_kdump_armed
reset; kdump_old 0 0
t "kdump not armed (6.x layout)" 1 "*" ros_kdump_armed
reset; kdump_old 0 536870912
t "crashkernel= memory reserved" 0 "*" ros_kdump_armed
reset; kdump_old 1 536870912
t "crash kernel loaded" 0 "*" ros_kdump_armed
reset; kdump_new 0 0; echo 1 > "$ROS_SYS_KERNEL/kexec_crash_loaded"
t "7.0 layout wins over compat links" 1 "*" ros_kdump_armed
reset; kdump_new 1 0
t "7.0 layout, loaded" 0 "*" ros_kdump_armed
reset; kdump_new 0 268435456
t "7.0 layout, reserved only" 0 "*" ros_kdump_armed
reset; kdump_new 0 0; rm "$ROS_SYS_KERNEL/kexec/crash_size"
t "7.0 layout, size missing counts as armed" 0 "*" ros_kdump_armed
reset; kdump_new garbage 0
t "garbled crash_loaded counts as armed" 0 "*" ros_kdump_armed
reset; kdump_old 0 12x
t "garbled crash_size counts as armed" 0 "*" ros_kdump_armed
if is_root; then
  skipped "crash_size busy once, then readable" "root can read mode 000"
  skipped "crash_size busy twice counts as armed" "root can read mode 000"
else
  # crash_size returns EBUSY while the kexec lock is taken; one retry.
  reset; kdump_new 0 0; chmod 000 "$ROS_SYS_KERNEL/kexec/crash_size"
  PAUSE_HOOK='chmod 644 "$ROS_SYS_KERNEL/kexec/crash_size"'
  t "crash_size busy once, then readable: not armed" 1 "*" ros_kdump_armed
  reset; kdump_new 0 0; chmod 000 "$ROS_SYS_KERNEL/kexec/crash_size"
  PAUSE_HOOK=:
  t "crash_size busy twice counts as armed, and says so" 0 "*cannot read*crash_size*EBUSY*" ros_kdump_armed
fi
PAUSE_HOOK=:

reset; kdump_old 1 536870912
t "guard: no swap + kdump armed (unchanged: allowed)" 0 "*no active swap*" ros_guard
reset; zram 0 none; kdump_old 1 536870912
t "guard: zram + crash kernel loaded" 1 "*kdump is armed*crashkernel=*" ros_guard
reset; zram 0 none; kdump_new 0 536870912
t "guard: zram + crashkernel= reserved" 1 "*kdump is armed*" ros_guard
reset; zram 0 none; kdump_new 0 0
t "guard: zram + kdump off" 0 "*zram only*" ros_guard

echo "# hibernation (information only)"

reset; zram 0 none; hibernation 0:0
t "zram + hibernation, no resume device" 0 "!*hibernat*" ros_guard
reset; zram 0 none; hibernation 252:0
t "zram + resume configured on the zram device" 0 "!*hibernat*" ros_guard
reset; zram 0 none; hibernation 8:3
t "zram + resume configured on an inactive disk" 0 "*note: hibernation*8:3*zram only*" ros_guard
reset; hibernation 8:3
t "no swap + resume configured on a disk" 0 "*note: hibernation*8:3*" ros_guard
reset; zram 0 none; echo 8:3 > "$ROS_SYS_POWER/resume"
t "resume configured but hibernation unavailable" 0 "!*hibernat*" ros_guard
reset; zram 0 none; hibernation 8:3; disk sda3 8 3
t "zram + resume on a disk that is active swap" 1 "*sda3*not a zram device*" ros_guard

echo "# kernel version (tmpfs noswap needs >= 6.4)"

for kv in 7.0.0-34-generic:0 6.8.0-146-generic:0 6.12.107+deb13-amd64:0 6.4.0:0 \
          6.10.3-arch1-1:0 6.3.13:1 6.1.0-40-amd64:1 5.15.0-100-generic:1 garbage:1 :1; do
  reset; echo "${kv%:*}" > "$ROS_OSRELEASE"
  t "noswap support for kernel '${kv%:*}'" "${kv##*:}" "*" ros_kernel_has_tmpfs_noswap
done
reset; rm "$ROS_OSRELEASE"
t "noswap support when osrelease is unreadable" 1 "*" ros_kernel_has_tmpfs_noswap

echo "# noswap mount of the secrets directory"

D=$F/run/myapp-secrets
lines_at() { grep -c " $1 " "$ROS_MOUNTINFO"; }

reset; FAKE_MOUNT=ok; rm -f "$T/ops.log"
t "fresh mount on 7.0" 0 "*mounted a noswap tmpfs on*" ros_mount_secrets_dir "$D"
expect "fresh mount: exactly one mount at the directory" [ "$(lines_at "$D")" = 1 ]
t "restart reuses the existing noswap tmpfs" 0 "*already a noswap tmpfs; reusing it*" ros_mount_secrets_dir "$D"
expect "restart: still exactly one mount, nothing stacked" [ "$(lines_at "$D")" = 1 ]
expect "a directory that does not exist yet, or is a mount already, is not locked" [ ! -e "$T/ops.log" ]

reset; FAKE_MOUNT=ok; mkdir -p "$D"; echo 'OLD=plaintext' > "$D/.env"
rm -f "$T/shred.log" "$T/ops.log"
t "migration from the plain-directory layout" 0 "*mounted a noswap tmpfs*" ros_mount_secrets_dir "$D"
expect "migration: old .env on /run's shared tmpfs is deleted first" [ ! -e "$D/.env" ]
expect "migration: old .env is shredded, not just removed" grep -qxF "shred -u -- $D/.env" "$T/shred.log"
# The real ros_lock_dir needs root; here only that it takes ownership
# before it changes the mode (the owner can write whatever the mode says).
expect "ros_lock_dir takes ownership before it changes the mode" \
  grep -qxF 'ros_lock_dir() { chown root:root -- "$1" && chmod 0700 -- "$1"; }' "$T/lib.sh"
expect "migration: the directory goes to root before the .env is looked at" \
  [ "$(cat "$T/ops.log")" = "$(printf 'lock %s\nshred -u -- %s/.env' "$D" "$D")" ]
expect "installer shreds the old .env only if it is a regular file, not a symlink" \
  grep -qxF '  if [ -f "$ros_dir/.env" ] && [ ! -L "$ros_dir/.env" ]; then' "$INSTALLER"

# The application user owns the plain directory and can put a symlink at
# .env; the guard runs as root. The link goes, its target stays untouched.
reset; FAKE_MOUNT=ok; mkdir -p "$D"; echo 'victim-content' > "$T/victim"; ln -s "$T/victim" "$D/.env"
rm -f "$T/shred.log" "$T/ops.log"
t "migration: a symlink at .env is unlinked" 0 "*mounted a noswap tmpfs*" ros_mount_secrets_dir "$D"
expect "migration: the symlink at .env is gone" [ ! -e "$D/.env" ]
expect "migration: the symlink's target is not shredded" [ "$(cat "$T/victim")" = victim-content ]
expect "migration: shred was not called for a symlink" [ ! -e "$T/shred.log" ]
expect "migration: the directory was locked before the symlink was touched" \
  [ "$(cat "$T/ops.log")" = "lock $D" ]
# If the directory cannot be handed to root, the application user could
# still swap .env: refuse, leave everything as it was.
reset; FAKE_MOUNT=ok; FAKE_LOCK=fail; mkdir -p "$D"; echo 'OLD=plaintext' > "$D/.env"
rm -f "$T/shred.log" "$T/ops.log"
t "migration: refuses when the directory cannot be made root-only" 1 "*cannot make * root-only*Refusing; nothing was written*" ros_mount_secrets_dir "$D"
FAKE_LOCK=ok
expect "migration: after that refusal the .env is untouched" [ "$(cat "$D/.env")" = OLD=plaintext ]
expect "migration: after that refusal nothing was shredded" [ ! -e "$T/shred.log" ]
expect "migration: after that refusal nothing was mounted" [ "$(lines_at "$D")" = 0 ]
reset; FAKE_MOUNT=ok; mkdir -p "$D"; mkfifo "$D/.env"
rm -f "$T/shred.log"
t "migration: a FIFO at .env is unlinked, not opened" 0 "*mounted a noswap tmpfs*" ros_mount_secrets_dir "$D"
expect "migration: the FIFO at .env is gone" [ ! -e "$D/.env" ]
expect "migration: shred was not called for a FIFO" [ ! -e "$T/shred.log" ]

reset; echo "90 25 0:50 / $D rw,relatime shared:44 - tmpfs tmpfs rw,size=1024k,inode64" >> "$ROS_MOUNTINFO"
t "existing tmpfs without noswap is refused" 1 "*neither a noswap tmpfs nor a ramfs*nothing was written*" ros_mount_secrets_dir "$D"

reset; echo "90 25 8:1 / $D rw,relatime shared:44 - ext4 /dev/sda1 rw" >> "$ROS_MOUNTINFO"
t "existing ext4 mount is refused" 1 "*[(]ext4: rw[)] but neither a noswap tmpfs nor a ramfs*" ros_mount_secrets_dir "$D"

reset; echo "90 25 0:50 / $D rw,relatime shared:44 - ramfs ramfs rw,mode=700" >> "$ROS_MOUNTINFO"
t "existing ramfs is reused on 7.0 too" 0 "*already a ramfs; reusing it*" ros_mount_secrets_dir "$D"
expect "existing ramfs: nothing stacked" [ "$(lines_at "$D")" = 1 ]

reset
echo "90 25 0:50 / $D rw,relatime shared:44 - tmpfs tmpfs rw,size=4096k,inode64,noswap" >> "$ROS_MOUNTINFO"
echo "91 90 0:51 / $D rw,relatime shared:45 - tmpfs tmpfs rw,size=4096k,inode64,noswap" >> "$ROS_MOUNTINFO"
t "stacked mounts are refused" 1 "*2 mounts stacked*" ros_mount_secrets_dir "$D"

reset; echo "90 25 0:50 / $D-old rw,relatime shared:44 - tmpfs tmpfs rw,inode64,noswap" >> "$ROS_MOUNTINFO"
FAKE_MOUNT=ok
t "a noswap tmpfs at a similar path does not count" 0 "*mounted a noswap tmpfs*" ros_mount_secrets_dir "$D"

reset; echo 6.1.0-40-amd64 > "$ROS_OSRELEASE"; mkdir -p "$D"; echo 'OLD=x' > "$D/.env"
t "kernel 6.1: mounts a ramfs instead" 0 "*predates tmpfs noswap*using ramfs*mounted a ramfs on*" ros_mount_secrets_dir "$D"
expect "kernel 6.1: exactly one mount at the directory" [ "$(lines_at "$D")" = 1 ]
expect "kernel 6.1: the mount is a ramfs" grep -qF " $D rw,nosuid,nodev,noexec,relatime shared:8 - ramfs " "$ROS_MOUNTINFO"
expect "kernel 6.1: old .env on /run's shared tmpfs is deleted first" [ ! -e "$D/.env" ]
t "kernel 6.1: restart reuses the ramfs" 0 "*already a ramfs; reusing it*" ros_mount_secrets_dir "$D"
expect "kernel 6.1 restart: still exactly one mount" [ "$(lines_at "$D")" = 1 ]

reset; zram 0 none; echo 6.1.0-40-amd64 > "$ROS_OSRELEASE"
t "kernel 6.1 with zram swap: ramfs (R9)" 0 "*mounted a ramfs on*" ros_mount_secrets_dir "$D"

reset; echo 6.1.0-40-amd64 > "$ROS_OSRELEASE"; FAKE_RAMFS=fail
t "kernel 6.1, ramfs refused: warn, plain directory" 0 "*permission denied*could not mount a ramfs*either*plain directory*" ros_mount_secrets_dir "$D"
expect "kernel 6.1, ramfs refused: nothing mounted" [ "$(lines_at "$D")" = 0 ]
FAKE_RAMFS=ok

reset; FAKE_MOUNT=fail
t "noswap mount refused: falls back to ramfs" 0 "*permission denied*could not mount a noswap tmpfs*Trying ramfs*mounted a ramfs on*" ros_mount_secrets_dir "$D"
expect "noswap mount refused: exactly one mount (the ramfs)" [ "$(lines_at "$D")" = 1 ]

reset; FAKE_MOUNT=fail; FAKE_RAMFS=fail
t "both mounts refused (e.g. unprivileged container): warn, plain directory" 0 "*could not mount a noswap tmpfs*could not mount a ramfs*either*plain directory*" ros_mount_secrets_dir "$D"
expect "both mounts refused: nothing mounted" [ "$(lines_at "$D")" = 0 ]

reset; echo 6.1.0-40-amd64 > "$ROS_OSRELEASE"; FAKE_RAMFS=wrongfs
t "ramfs mount that shows up as something else is refused" 1 "*does not show up as ramfs*Unmounted*" ros_mount_secrets_dir "$D"
expect "wrong filesystem: it was unmounted again" [ "$(lines_at "$D")" = 0 ]
FAKE_MOUNT=ok; FAKE_RAMFS=ok

reset; FAKE_MOUNT=nonoswap
t "mount without noswap in mountinfo is refused" 1 "*does not report noswap*Unmounted*" ros_mount_secrets_dir "$D"
expect "mount without noswap: it was unmounted again" [ "$(lines_at "$D")" = 0 ]

reset
t "relative directory is rejected" 2 "*absolute directory*" ros_mount_secrets_dir run/myapp-secrets

reset; FAKE_NS=other; mkdir -p "$D"; echo 'OLD=plaintext' > "$D/.env"
t "private mount namespace is refused" 1 "*not run in PID 1's mount namespace*nothing was written*" ros_mount_secrets_dir "$D"
expect "private mount namespace: the host's .env is left alone" [ -e "$D/.env" ]
expect "private mount namespace: nothing mounted" [ "$(lines_at "$D")" = 0 ]
FAKE_NS=same

echo "# status (warns, never refuses)"

reset; FAKE_MOUNT=ok; ros_mount_secrets_dir "$D" > /dev/null 2>&1
t "status: noswap tmpfs" 0 "*is a noswap tmpfs.*" ros_noswap_status "$D"
reset; mkdir -p "$D"
t "status: plain directory on 7.0 warns" 0 "*warning:*plain directory*neither a noswap tmpfs nor a ramfs*" ros_noswap_status "$D"
reset; echo "90 25 0:50 / $D rw,relatime shared:44 - tmpfs tmpfs rw,size=1024k,inode64" >> "$ROS_MOUNTINFO"
t "status: tmpfs without noswap warns" 0 "*warning:*not a single noswap tmpfs or ramfs*" ros_noswap_status "$D"
reset; echo "90 25 0:50 / $D rw,relatime shared:44 - ramfs ramfs rw,mode=700" >> "$ROS_MOUNTINFO"
t "status: ramfs on 7.0" 0 "*is a ramfs.*" ros_noswap_status "$D"
t "status: ramfs does not warn" 0 "!*warning*" ros_noswap_status "$D"
reset; echo 6.1.0-40-amd64 > "$ROS_OSRELEASE"; mkdir -p "$D"
t "status: plain directory on 6.1 warns (a ramfs was expected)" 0 "*warning:*plain directory*" ros_noswap_status "$D"
reset; echo 6.1.0-40-amd64 > "$ROS_OSRELEASE"; ros_mount_secrets_dir "$D" > /dev/null 2>&1
t "status: ramfs on 6.1" 0 "*is a ramfs.*" ros_noswap_status "$D"
reset; echo 6.1.0-40-amd64 > "$ROS_OSRELEASE"
echo "90 25 0:50 / $D rw,relatime shared:44 - tmpfs tmpfs rw,size=1024k,inode64" >> "$ROS_MOUNTINFO"
t "status: foreign mount on 6.1 warns" 0 "*warning:*not a single noswap tmpfs or ramfs*" ros_noswap_status "$D"
if is_root; then
  skipped "status: unreadable mountinfo warns" "root can read mode 000"
else
  reset; chmod 000 "$ROS_MOUNTINFO"
  t "status: unreadable mountinfo warns" 0 "*warning: cannot read*" ros_noswap_status "$D"
fi

if is_root; then
  skipped "unreadable mountinfo fails closed" "root can read mode 000"
else
  reset; chmod 000 "$ROS_MOUNTINFO"
  t "unreadable mountinfo fails closed" 1 "*cannot read*mountinfo*" ros_mount_secrets_dir "$D"
fi
FAKE_MOUNT=ok

echo "# entry point (no override flags)"

reset
t "no argument means check" 0 "*swap check passed*" ros_main
reset; disk sda2 8 2
t "check refuses and says nothing changed" 1 "*not a zram device*No override exists. Nothing was changed.*" ros_main check
reset
t "check takes no extra arguments" 2 "*usage*" ros_main check --force
t "unknown subcommand (no --force or similar)" 2 "*usage*" ros_main --force
t "mount without a directory" 2 "*usage*" ros_main mount
t "status without a directory" 2 "*usage*" ros_main status
reset
t "mount subcommand" 0 "*mounted a noswap tmpfs*" ros_main mount "$D"
t "status subcommand" 0 "*is a noswap tmpfs*" ros_main status "$D"

echo "# generated files"

# The installer and this file must cut the block out the same way.
expect "installer generates the guard with the same sed expression" \
  grep -qF "  sed -n '$LIB_SED' \"\$2\"" "$INSTALLER"
expect "lib assigns exactly the seven ROS_* paths replaced above" \
  [ "$(grep -c '^ROS_[A-Z_]*=/' "$T/lib.sh")" = 7 ]
# Any ${ROS_...} expansion (e.g. ${ROS_SWAPS:-/proc/swaps}) would let the
# environment redirect a real run: an override flag by another name.
expect "lib reads no ROS_* path from the environment" \
  not_grep '[$]{ROS_' "$T/lib.sh"
# The mount wrapper is replaced above, so check its option string here.
expect "the real mount asks for noswap" grep -q 'mount -t tmpfs -o noswap,' "$T/lib.sh"
expect "the real fallback mounts a root-only ramfs" grep -qF 'mount -t ramfs -o mode=0700,nosuid,nodev,noexec ramfs' "$T/lib.sh"
expect "the real namespace check compares with PID 1" grep -qF 'readlink /proc/1/ns/mnt' "$T/lib.sh"
expect "the real namespace check compares both links" \
  grep -qF '[ -n "$ros_ns_self" ] && [ "$ros_ns_self" = "$ros_ns_init" ]' "$T/lib.sh"

ros_render_guard YOUR_APP-secrets-guard "$INSTALLER" > "$T/guard"
expect "rendered guard passes sh -n" sh -n "$T/guard"
expect "noswap tmpfs holds three copies of a 1 MiB bundle (size=4m)" \
  grep -qF 'mount -t tmpfs -o noswap,size=4m,' "$T/guard"
expect "rendered guard ends by calling ros_main" [ "$(tail -n 1 "$T/guard")" = 'ros_main "$@"' ]
t "rendered guard runs standalone: bad subcommand" 2 "*usage*" sh "$T/guard" --force
# On a real host this checks the real /proc; only the exit status is fixed.
sh "$T/guard" check > "$T/out" 2>&1
grc=$?
expect "rendered guard runs standalone against this host (exit $grc)" [ "$grc" -le 1 ]

awk '/^<!-- ros-guard: begin -->$/ {f=1; next} /^<!-- ros-guard: end -->$/ {f=0} f' "$COMPONENTS" |
  sed '1{/^```/d;}' | sed '${/^```/d;}' > "$T/guard.doc"
expect "COMPONENTS.md Section 4.5 prints the guard unchanged" cmp -s "$T/guard" "$T/guard.doc"

# The manual copy command in INSTALLATION-AND-OPERATION.md Section 5.4,
# run as printed (target path swapped for a scratch file), must produce the
# same block.
awk '/^\{ echo .#!\/bin\/sh.$/ {f=1} f {print} f && /> \/usr\/local\/sbin\/YOUR_APP-secrets-guard$/ {exit}' \
  "$REPO/documentation/INSTALLATION-AND-OPERATION.md" |
  sed "s#> /usr/local/sbin/YOUR_APP-secrets-guard\$#> \"$T/guard.manual\"#" > "$T/manual.sh"
( cd "$REPO" && sh "$T/manual.sh" )
expect "manual copy command from Section 5.4 yields a valid guard" sh -n "$T/guard.manual"
sed '1d;$d' "$T/guard.manual" > "$T/guard.manual.body"
expect "manual copy command from Section 5.4 copies the block unchanged" \
  cmp -s "$T/lib.sh" "$T/guard.manual.body"

# INSTALLATION-AND-OPERATION.md Section 5.2, the manual one-time setup,
# installs every file the installer writes, the hook directory included,
# and enables every unit the installer enables.
awk '/^### 5[.]2 / {f=1} /^### 5[.]3 / {f=0} f' "$REPO/documentation/INSTALLATION-AND-OPERATION.md" > "$T/setup52"
for p in /usr/local/sbin/YOUR_APP-secrets-guard $(sed -n 's#^cat > "\(/[^"]*\)" <<.*#\1#p' "$INSTALLER" | sed 's/[$]{APP}/YOUR_APP/'); do
  expect "Section 5.2 installs $p" grep -qxF "nano $p" "$T/setup52"
done
expect "Section 5.2 creates the drift hook directory" \
  grep -qxF 'install -d -m 0755 /etc/ram-only-secrets/drift.d' "$T/setup52"
expect "Section 5.2 creates the commit hook directory" \
  grep -qxF 'install -d -m 0755 /etc/ram-only-secrets/commit.d' "$T/setup52"
grep '^systemctl enable --now ' "$INSTALLER" | sed -e 's/"//g' -e 's/[$]{APP}/YOUR_APP/g' > "$T/enables"
while IFS= read -r l; do
  expect "Section 5.2 runs: $l" grep -qxF "$l" "$T/setup52"
done < "$T/enables"

# Section 5.5, the upgrade of an existing host, regenerates the swap guard
# (an old one still mounts the edit tmpfs with size=2m), checks it, and
# drops a leftover edit tmpfs only when no edit is in progress.
awk '/^### 5[.]5 / {f=1} /^## / {f=0} f' "$REPO/documentation/INSTALLATION-AND-OPERATION.md" > "$T/setup55"
expect "Section 5.5 regenerates the guard from the ros-lib block" \
  line_before "$T/setup55" "^  sed -n '/\\^# --- ros-lib begin" '> \"/usr/local/sbin/[$]APP-secrets-guard\"'
expect "Section 5.5 makes the regenerated guard executable" \
  grep -qF 'chmod 750 "/usr/local/sbin/$APP-secrets-guard" ' "$T/setup55"
expect "Section 5.5 runs the guard check after regenerating it" \
  line_before "$T/setup55" '^chmod 750 .*-secrets-guard' '^"/usr/local/sbin/[$]APP-secrets-guard" check$'
expect "Section 5.5 creates both hook directories" \
  sh -c "grep -qxF 'install -d -m 0755 /etc/ram-only-secrets/drift.d' '$T/setup55' && grep -qxF 'install -d -m 0755 /etc/ram-only-secrets/commit.d' '$T/setup55'"
expect "Section 5.5 drops a leftover edit tmpfs only when no edit is in progress" \
  grep -qF '[ -e "/run/$APP-secrets-edit/env.edit" ] || { umount ' "$T/setup55"

# render START END OUT [APP]: expand one of the installer's heredocs with
# sample values, the same way the installer does at install time. APP is a
# 4th argument, not a variable set before the call: sh (bash in POSIX
# mode) and ksh keep such a variable after a function returns.
render() {
  {
    echo "APP=${4:-myapp} APP_USER=myuser APP_UID=1001 APP_HOME=/home/myuser"
    echo "cat <<$2"
    awk -v s="$1" -v e="$2" 'f && $0 == e {exit} f {print} $0 == s {f=1}' "$INSTALLER"
    echo "$2"
  } > "$T/render.sh"
  sh "$T/render.sh" > "$3"
}
# shellcheck disable=SC2016 # the installer's own heredoc lines, verbatim
render 'cat > "/usr/local/sbin/${APP}-secrets-open" <<SCRIPT_EOF' SCRIPT_EOF "$T/open"
# shellcheck disable=SC2016
render 'cat > "/usr/local/sbin/${APP}-secrets-commit" <<SCRIPT_EOF' SCRIPT_EOF "$T/commit"
# shellcheck disable=SC2016
render 'cat > "/etc/systemd/system/${APP}-secrets.service" <<UNIT_EOF' UNIT_EOF "$T/unit"

# COMPONENTS.md Section 4.4 prints both helper scripts as generated for
# APP=YOUR_APP; keep the two from drifting apart.
# shellcheck disable=SC2016
render 'cat > "/usr/local/sbin/${APP}-secrets-open" <<SCRIPT_EOF' SCRIPT_EOF "$T/open.yours" YOUR_APP
# shellcheck disable=SC2016
render 'cat > "/usr/local/sbin/${APP}-secrets-commit" <<SCRIPT_EOF' SCRIPT_EOF "$T/commit.yours" YOUR_APP
for h in open commit; do
  awk -v b="<!-- helper-$h: begin -->" -v e="<!-- helper-$h: end -->" \
    '$0 == b {f=1; next} $0 == e {f=0} f' "$COMPONENTS" |
    sed '1{/^```/d;}' | sed '${/^```/d;}' > "$T/$h.doc"
  expect "COMPONENTS.md Section 4.4 prints -secrets-$h as generated" cmp -s "$T/$h.yours" "$T/$h.doc"
done

for h in open commit; do
  expect "rendered -secrets-$h passes sh -n" sh -n "$T/$h"
  expect "rendered -secrets-$h calls the guard and stops on refusal" \
    grep -qxF '/usr/local/sbin/myapp-secrets-guard check || exit 1' "$T/$h"
  expect "rendered -secrets-$h clears coredump_filter before the guard runs" \
    line_before "$T/$h" '^if \[ -e /proc/[$][$]/coredump_filter \]; then echo 0 > /proc/[$][$]/coredump_filter; fi$' \
                        '^/usr/local/sbin/myapp-secrets-guard check'
  expect "rendered -secrets-$h keeps the edit copy on the edit tmpfs" \
    grep -qx 'EDIT_FILE=/run/myapp-secrets-edit/env.edit' "$T/$h"
  expect "rendered -secrets-$h reports the .env's noswap status" \
    grep -qxF '"$GUARD" status "/run/myapp-secrets" || true' "$T/$h"
done
expect "rendered -secrets-open mounts the edit tmpfs before decrypting" \
  line_before "$T/open" '^"[$]GUARD" mount "[$]EDIT_DIR" [|][|] exit 1$' '^  systemd-creds decrypt '
expect "rendered -secrets-open starts from the blob, not the running .env" \
  grep -qxF '  systemd-creds decrypt --name=myapp-env "$BLOB" "$EDIT_FILE"' "$T/open"
expect "rendered -secrets-open no longer copies the running .env" \
  not_grep -F 'cp "$RUNNING_ENV"' "$T/open"
expect "rendered -secrets-open and -commit use the same marker line" \
  [ "$(grep '^MARK=' "$T/open")" = "$(grep '^MARK=' "$T/commit")" ]
expect "rendered -secrets-open never puts a blob value on a command line" \
  grep -qF 'grep -Fxv -f "$EDIT_FILE" "$RUNNING_ENV"' "$T/open"

# The comparison block of -secrets-open, run against fixture files: names
# only on screen, the running .env's extra lines below the marker.
awk '/^if \[ -f "[$]RUNNING_ENV" \]; then$/ {f=1} f {print} f && /^fi$/ {exit}' "$T/open" > "$T/cmp.sh"
mkdir -p "$T/ed"
printf 'A_KEY=val-aaaa\nB_KEY=val-bbbb\nC_KEY=val-cccc\n' > "$T/ed/env.edit"
printf 'A_KEY=val-aaaa\nB_KEY=val-CHANGED\n# a comment\n\nNEW_KEY=val-nnnn\n' > "$T/running.env"
# The variables and the shred stand-in are for the sourced fixture script.
# shellcheck disable=SC2034,SC2329,SC1091
cmp_run() {
  EDIT_DIR=$T/ed EDIT_FILE=$T/ed/env.edit RUNNING_ENV=$T/running.env
  MARK=$(sed -n "s/^MARK='\(.*\)'$/\1/p" "$T/open")
  shred() { shift; rm -f "$@"; }  # shred is not on every test host
  . "$T/cmp.sh"
}
t "-secrets-open lists differing names, never values" 0 "*only in the running .env:*NEW_KEY*different value in the running:*B_KEY*not in the running .env (kept):*C_KEY*" cmp_run
expect "-secrets-open printed no value" not_grep -E 'val-' "$T/out"
expect "-secrets-open appends the running lines below the marker" \
  [ "$(sed -n '/^#### myapp-secrets-open: /,$p' "$T/ed/env.edit" | grep -v '^#')" = "$(printf 'B_KEY=val-CHANGED\nNEW_KEY=val-nnnn')" ]
expect "-secrets-open keeps the blob's lines above the marker" \
  [ "$(sed '/^#### myapp-secrets-open: /,$d' "$T/ed/env.edit")" = "$(printf 'A_KEY=val-aaaa\nB_KEY=val-bbbb\nC_KEY=val-cccc')" ]
expect "-secrets-open leaves no helper file behind" [ ! -e "$T/ed/ram-only" ]
# A blob whose last line has no newline: the marker still gets a line of
# its own, and the last value stays as it was.
printf 'A_KEY=val-aaaa\nB_KEY=val-bbbb\nC_KEY=val-cccc' > "$T/ed/env.edit"
t "-secrets-open with a blob lacking the final newline" 0 '*' cmp_run
expect "-secrets-open puts the marker on a line of its own" \
  grep -qx "$(sed -n "s/^MARK='\(.*\)'$/\1/p" "$T/open")" "$T/ed/env.edit"
expect "-secrets-open keeps the blob's last line intact" \
  [ "$(sed '/^#### myapp-secrets-open: /,$d' "$T/ed/env.edit")" = "$(printf 'A_KEY=val-aaaa\nB_KEY=val-bbbb\nC_KEY=val-cccc')" ]
printf 'A_KEY=val-aaaa\nB_KEY=val-bbbb\nC_KEY=val-cccc\n' > "$T/ed/env.edit"
cmp_run > /dev/null 2>&1

# -secrets-commit from the marker cut up to the encryption, run against
# fixture files.
awk '/^systemd-creds encrypt / {exit} /^MARK_LINE=/ {f=1} f {print}' "$T/commit" > "$T/cut.sh"
# shellcheck disable=SC2034,SC2329,SC1091
cut_run() {
  EDIT_DIR=$T/ed EDIT_FILE=$T/ed/env.edit
  MARK=$(sed -n "s/^MARK='\(.*\)'$/\1/p" "$T/commit")
  shred() { shift; rm -f "$@"; }
  . "$T/cut.sh"
}
sed '/^NEW_KEY=/d' "$T/ed/env.edit" | sed '/^#### myapp-secrets-open: /i\
NEW_KEY=val-nnnn' > "$T/ed/env.new" && mv "$T/ed/env.new" "$T/ed/env.edit"
t "-secrets-commit drops the marker and everything below it" 0 '*' cut_run
expect "-secrets-commit keeps what was moved above the marker" \
  [ "$(cat "$T/ed/env.edit")" = "$(printf 'A_KEY=val-aaaa\nB_KEY=val-bbbb\nC_KEY=val-cccc\nNEW_KEY=val-nnnn')" ]
expect "-secrets-commit leaves no cut file behind" [ ! -e "$T/ed/env.cut" ]
printf '%s\nA_KEY=val-aaaa\n' "$(sed -n "s/^MARK='\(.*\)'$/\1/p" "$T/commit")" > "$T/ed/env.edit"
t "-secrets-commit refuses when nothing is above the marker" 1 "*refusing to commit an empty bundle*" cut_run
expect "-secrets-commit cuts at the marker without head -n arithmetic" \
  grep -qxF '  sed "${MARK_LINE},\$d" "$EDIT_FILE" > "$EDIT_DIR/env.cut"' "$T/commit"
printf 'A_KEY=val-aaaa\nB_KEY=val-bbbb%s\nNEW_KEY=val-nnnn\n' "$(sed -n "s/^MARK='\(.*\)'$/\1/p" "$T/commit")" > "$T/ed/env.edit"
cp "$T/ed/env.edit" "$T/ed/env.before"
t "-secrets-commit refuses a marker that shares a line" 1 "*marker line*other text on the same line*refusing to commit*" cut_run
expect "-secrets-commit leaves the edit copy as it was after that refusal" cmp -s "$T/ed/env.edit" "$T/ed/env.before"
printf 'A_KEY=val-aaaa\nB_KEY=val-old\nexport B_KEY=val-new\n' > "$T/ed/env.edit"
t "-secrets-commit refuses a name set twice, by name only" 1 "*More than one line*sets: B_KEY -- refusing to commit*" cut_run
expect "-secrets-commit printed no value for the name set twice" not_grep -E 'val-' "$T/out"
printf 'A_KEY=val-aaaa\nB_KEY=val-bbbb\n%s\nB_KEY=val-CHANGED\n' "$(sed -n "s/^MARK='\(.*\)'$/\1/p" "$T/commit")" > "$T/ed/env.edit"
t "-secrets-commit lets a name repeat below the marker" 0 '*' cut_run

echo "# drift check (Section 4.6)"

# shellcheck disable=SC2016
render 'cat > "/usr/local/sbin/${APP}-secrets-drift" <<SCRIPT_EOF' SCRIPT_EOF "$T/drift"
# shellcheck disable=SC2016
render 'cat > "/etc/systemd/system/${APP}-secrets-drift.service" <<UNIT_EOF' UNIT_EOF "$T/drift.service"
# shellcheck disable=SC2016
render 'cat > "/etc/systemd/system/${APP}-secrets-drift.path" <<UNIT_EOF' UNIT_EOF "$T/drift.path"
# shellcheck disable=SC2016
render 'cat > "/etc/systemd/system/${APP}-secrets-drift.timer" <<UNIT_EOF' UNIT_EOF "$T/drift.timer"
expect "rendered -secrets-drift passes sh -n" sh -n "$T/drift"
expect "rendered -secrets-drift clears coredump_filter before it decrypts" \
  line_before "$T/drift" '^if \[ -e /proc/[$][$]/coredump_filter \]' '^blob\(\) \{ systemd-creds decrypt'
expect "rendered -secrets-drift runs the swap guard before it decrypts" \
  line_before "$T/drift" '^"[$]GUARD" check ' '^blob > /dev/null'
expect "rendered -secrets-drift reads the blob's lines as patterns from a pipe" \
  grep -qF 'blob | grep -Fxv -f - "$RUNNING_ENV"' "$T/drift"
expect "drift .path watches the running .env" grep -qx 'PathChanged=/run/myapp-secrets/.env' "$T/drift.path"
expect "drift .path is set up after the noswap tmpfs is mounted" grep -qx 'After=myapp-secrets.service' "$T/drift.path"
expect "drift .path starts the drift service" grep -qx 'Unit=myapp-secrets-drift.service' "$T/drift.path"
expect "drift .timer runs hourly" grep -qx 'OnUnitActiveSec=1h' "$T/drift.timer"
expect "drift .service waits for a burst of writes to settle" \
  grep -qx 'ExecStart=/usr/local/sbin/myapp-secrets-drift --wait 15' "$T/drift.service"
expect "drift .service clears coredump_filter" grep -qx 'CoredumpFilter=0' "$T/drift.service"
expect "drift .service keeps its RAM state between runs" grep -qx 'RuntimeDirectoryPreserve=yes' "$T/drift.service"
expect "installer checks for timeout, which the drift hooks run under" \
  grep -qE '^for tool in .* timeout .*; do$' "$INSTALLER"
expect "rendered -secrets-drift runs hooks only with a time limit" \
  [ "$(grep '"[$]h" "[$]@"' "$T/drift")" = '    timeout -k 10 60 "$h" "$@" || say "hook $h failed (exit $?)"' ]
expect "installer enables the drift .path and .timer" \
  grep -qxF 'systemctl enable --now "${APP}-secrets-drift.path" "${APP}-secrets-drift.timer"' "$INSTALLER"

# COMPONENTS.md Section 4.6 prints the drift script and its units as
# generated for APP=YOUR_APP; keep them from drifting apart.
# shellcheck disable=SC2016
render 'cat > "/usr/local/sbin/${APP}-secrets-drift" <<SCRIPT_EOF' SCRIPT_EOF "$T/drift-script.yours" YOUR_APP
for u in service path timer; do
  render "cat > \"/etc/systemd/system/\${APP}-secrets-drift.$u\" <<UNIT_EOF" UNIT_EOF "$T/drift-$u.yours" YOUR_APP
done
for k in script service path timer; do
  awk -v b="<!-- drift-$k: begin -->" -v e="<!-- drift-$k: end -->" \
    '$0 == b {f=1; next} $0 == e {f=0} f' "$COMPONENTS" |
    sed '1{/^```/d;}' | sed '${/^```/d;}' > "$T/drift-$k.doc"
  expect "COMPONENTS.md Section 4.6 prints the drift $k as generated" cmp -s "$T/drift-$k.yours" "$T/drift-$k.doc"
done

# The rendered script, run against fixture files with fake root tools:
# systemd-creds prints the fixture "blob", the guard passes, id says root.
if [ "$(uname -s)" = Linux ]; then
  D=$T/drift-fx
  mkdir -p "$D/bin" "$D/hooks" "$D/state"
  printf '#!/bin/sh\n[ -e "%s/decrypt-fails" ] && exit 1\ncat "%s/blob.plain"\n' "$D" "$D" > "$D/bin/systemd-creds"
  printf '#!/bin/sh\necho 0\n' > "$D/bin/id"
  printf '#!/bin/sh\nexit 0\n' > "$D/bin/logger"
  printf '#!/bin/sh\nexit 0\n' > "$D/guard"
  printf '#!/bin/sh\necho "$*" >> "%s/calls"\n' "$D" > "$D/hooks/50-record"
  chmod 755 "$D/bin/systemd-creds" "$D/bin/id" "$D/bin/logger" "$D/guard" "$D/hooks/50-record"
  chmod 755 "$D/hooks"
  sed -e "s|^BLOB=.*|BLOB=$D/blob.enc|" -e "s|^RUNNING_ENV=.*|RUNNING_ENV=$D/running.env|" \
      -e "s|^GUARD=.*|GUARD=$D/guard|" -e "s|^HOOK_DIR=.*|HOOK_DIR=$D/hooks|" \
      -e "s|^HOOK_OWNER=.*|HOOK_OWNER=$(id -u)|" -e "s|^STATE=.*|STATE=$D/state/myapp|" "$T/drift" > "$D/drift"
  : > "$D/blob.enc"
  printf 'A_KEY=val-aaaa\nB_KEY=val-bbbb\nC_KEY=val-cccc\n' > "$D/blob.plain"
  drift_run() { PATH=$D/bin:$PATH sh "$D/drift"; }
  # The hook gets empty name lists as empty arguments; "$*" pads them.
  calls() { sed 's/ *$//' "$D/calls" 2>/dev/null; }

  cp "$D/blob.plain" "$D/running.env"
  t "drift: in sync, silent" 0 '' drift_run
  expect "drift: in sync, no hook" [ -z "$(calls)" ]

  printf 'A_KEY=val-aaaa\nB_KEY=val-CHANGED\n# comment\nNEW_KEY=val-nnnn\n' > "$D/running.env"
  t "drift: new drift is reported by name" 0 \
    "*only in the running .env: NEW_KEY; different value there: B_KEY; missing there: C_KEY*" drift_run
  expect "drift: no value in the output" not_grep -E 'val-' "$T/out"
  expect "drift: hook gets event, app and names only" [ "$(calls)" = "drift myapp NEW_KEY B_KEY C_KEY" ]
  expect "drift: no value reaches a hook" not_grep -E 'val-' "$D/calls"

  : > "$D/calls"
  t "drift: the same drift again is not reported again" 0 '' drift_run
  expect "drift: no hook for drift already reported" [ -z "$(calls)" ]

  printf 'A_KEY=val-aaaa\nB_KEY=val-CHANGED-AGAIN\n# comment\nNEW_KEY=val-nnnn\n' > "$D/running.env"
  t "drift: a second change to the same name is reported" 0 "*different value there: B_KEY*" drift_run
  expect "drift: hook called for the second change" [ "$(calls)" = "drift myapp NEW_KEY B_KEY C_KEY" ]

  : > "$D/calls"
  cp "$D/blob.plain" "$D/running.env"
  t "drift: back in sync is reported once" 0 "*in sync again*" drift_run
  expect "drift: hook gets the resolved event" [ "$(calls)" = "resolved myapp" ]
  : > "$D/calls"
  t "drift: in sync after resolved, silent" 0 '' drift_run
  expect "drift: no second resolved" [ -z "$(calls)" ]

  : > "$D/decrypt-fails"
  t "drift: a failed decrypt is an error, not drift" 1 "*error: cannot decrypt*" drift_run
  expect "drift: hook gets the error event" [ "$(calls)" = "error myapp" ]
  rm -f "$D/decrypt-fails"

  # A name set twice in the blob, one of its lines gone from the running
  # .env: the effective value changed although every running line is in
  # the blob.
  : > "$D/calls"
  printf 'A_KEY=val-aaaa\nB_KEY=val-old\nB_KEY=val-new\n' > "$D/blob.plain"
  printf 'A_KEY=val-aaaa\nB_KEY=val-old\n' > "$D/running.env"
  t "drift: a blob line missing from the running .env is reported" 0 \
    "*only in the running .env: -; different value there: B_KEY; missing there: -*" drift_run
  expect "drift: hook gets the name whose blob line is gone" [ "$(calls)" = "drift myapp  B_KEY" ]
  : > "$D/calls"
  cp "$D/blob.plain" "$D/running.env"
  t "drift: in sync once the running .env has both lines again" 0 "*in sync again*" drift_run
  printf 'A_KEY=val-aaaa\nB_KEY=val-bbbb\nC_KEY=val-cccc\n' > "$D/blob.plain"
  cp "$D/blob.plain" "$D/running.env"

  # A hook that ignores SIGTERM is killed after the grace period and does
  # not hold up the next hook (timeout cut down from 60+10 to 1+1 seconds).
  sed 's/timeout -k 10 60 /timeout -k 1 1 /' "$D/drift" > "$D/drift.fast"
  printf '#!/bin/sh\ntrap "" TERM\nsleep 600\n' > "$D/hooks/10-stuck"
  chmod 755 "$D/hooks/10-stuck"
  : > "$D/calls"
  printf 'NEW_KEY=val-nnnn\n' >> "$D/running.env"
  t "drift: a hook that ignores SIGTERM is killed, the failure is logged" 0 "*hook *10-stuck failed*" \
    env PATH="$D/bin:$PATH" sh "$D/drift.fast"
  expect "drift: the hook after the stuck one still ran" [ "$(calls)" = "drift myapp NEW_KEY" ]
  rm -f "$D/hooks/10-stuck" "$D/drift.fast"
  cp "$D/blob.plain" "$D/running.env"
  drift_run > /dev/null 2>&1

  : > "$D/calls"
  printf 'NEW_KEY=val-nnnn\n' >> "$D/running.env"
  chmod 777 "$D/hooks/50-record"
  t "drift: a hook others can write to is skipped" 0 "*skipping hook*" drift_run
  expect "drift: the skipped hook did not run" [ -z "$(calls)" ]
  chmod 755 "$D/hooks/50-record"
else
  skipped "drift check against fixtures" "needs Linux stat, find -perm and coreutils"
fi
expect "rendered -secrets-open refuses a leftover /dev/shm edit" \
  line_before "$T/open" '^if \[ -e "[$]OLD_EDIT_FILE" \]' '^"[$]GUARD" mount'
sh -c "$(grep -E '^EDIT_FILE=|sudo sh -c' "$T/open")" > "$T/out" 2>&1
expect "rendered -secrets-open prints a single-quoted editor command" \
  grep -qxF "  sudo sh -c 'echo 0 > /proc/\$\$/coredump_filter && exec nano /run/myapp-secrets-edit/env.edit'" "$T/out"
expect "rendered -secrets-commit names leftover plaintext on any early exit" \
  line_before "$T/commit" '^trap .*shred -u' '^/usr/local/sbin/myapp-secrets-guard check'
expect "rendered -secrets-commit unmounts the edit tmpfs after shred" \
  line_before "$T/commit" '^shred -u "[$]EDIT_FILE"$' '^umount "[$]EDIT_DIR" 2>/dev/null [|][|] true$'
expect "rendered -secrets-commit survives the plain-directory fallback" \
  grep -qxF 'umount "$EDIT_DIR" 2>/dev/null || true' "$T/commit"
expect "rendered -secrets-commit unmounts before restarting the unit" \
  line_before "$T/commit" '^umount ' '^systemctl restart '
expect "no generated file edits in /dev/shm any more" \
  not_grep -E '^EDIT_FILE=/dev/shm|nano "?/dev/shm' "$T/open" "$T/commit" "$INSTALLER"
expect "unit orders itself after swap.target and the swapon services" \
  grep -qx 'After=swap.target zramswap.service zram-config.service dphys-swapfile.service' "$T/unit"
expect "unit waits for the guard's mount" \
  grep -qx 'RequiresMountsFor=/usr/local/sbin/myapp-secrets-guard' "$T/unit"
expect "unit clears coredump_filter" grep -qx 'CoredumpFilter=0' "$T/unit"
expect "unit runs the guard as ExecStartPre" \
  grep -qx 'ExecStartPre=/usr/local/sbin/myapp-secrets-guard check' "$T/unit"
expect "unit mounts the noswap tmpfs before writing .env" \
  line_before "$T/unit" '^ExecStart=/usr/local/sbin/myapp-secrets-guard mount /run/myapp-secrets$' \
                        '^ExecStart=/bin/sh -c .o='
# Settings that give a unit its own mount namespace (systemd v259
# src/core/execute.c:259-346, exec_needs_mount_namespace()).
# The unit's ownership step, run against fixture mountinfo lines with
# install replaced by echo: app user 0600 on a noswap tmpfs, root with
# group read (0440) on a ramfs.
sed -n "s|^ExecStart=/bin/sh -c '\(o=.*\)'\$|\1|p" "$T/unit" |
  sed -e "s|/proc/self/mountinfo|$T/own.mountinfo|" -e 's/install /echo install /g' -e 's/[$][$]/$/g' > "$T/own.sh"
expect "unit has exactly one ownership step" [ "$(grep -c . "$T/own.sh")" = 1 ]
# systemd.service(5): "$$" is a literal "$"; a single "$" before a name is
# left to systemd's own rules. Every shell variable in the unit uses "$$".
expect "unit writes every shell \$ in its sh -c lines as \$\$" \
  not_grep -E "^Exec[A-Za-z]*=/bin/sh -c .*([^$]|^)[$][A-Za-z_(]" "$T/unit"
echo "99 25 0:77 / /run/myapp-secrets rw,nosuid,nodev,noexec,relatime shared:9 - tmpfs tmpfs rw,size=4096k,nr_inodes=16,mode=700,inode64,noswap" > "$T/own.mountinfo"
t "unit on a noswap tmpfs: .env owned by the app user, 0600" 0 \
  "*install -d -m 0750 -o myuser -g myuser /run/myapp-secrets*install -m 0600 -o myuser -g myuser *" sh "$T/own.sh"
echo "98 25 0:76 / /run/myapp-secrets rw,nosuid,nodev,noexec,relatime shared:8 - ramfs ramfs rw,mode=700" > "$T/own.mountinfo"
t "unit on a ramfs: root owns .env, group may read, 0440" 0 \
  "*install -d -m 0750 -o root -g myuser /run/myapp-secrets*install -m 0440 -o root -g myuser *" sh "$T/own.sh"
echo "98 25 0:76 / /run/myapp-secrets-edit rw,relatime shared:8 - ramfs ramfs rw,mode=700" > "$T/own.mountinfo"
t "unit: a ramfs at another path does not count" 0 "*install -m 0600 -o myuser *" sh "$T/own.sh"
: > "$T/own.mountinfo"
t "unit on a plain directory: app user, 0600" 0 "*install -m 0600 -o myuser *" sh "$T/own.sh"
expect "unit has no private mount namespace (the mount must reach the host)" \
  not_grep -E '^(PrivateMounts|ProtectSystem|ProtectHome|PrivateTmp|PrivateDevices|PrivateIPC|PrivateNetwork|PrivatePIDs|NetworkNamespacePath|IPCNamespacePath|TemporaryFileSystem|RuntimeDirectory|StateDirectory|CacheDirectory|LogsDirectory|ConfigurationDirectory|ReadOnlyPaths|ReadWritePaths|InaccessiblePaths|ExecPaths|NoExecPaths|BindPaths|BindReadOnlyPaths|MountImages|ExtensionImages|ExtensionDirectories|RootDirectory|RootImage|ProtectKernelTunables|ProtectKernelModules|ProtectKernelLogs|ProtectControlGroups|ProtectClock|ProtectHostname|ProtectProc|ProcSubset|MountFlags|MountAPIVFS|BPFFilesystem|PrivateUsers)=' "$T/unit"
expect "no copy of the old 'wc -l < /proc/swaps' test is left" \
  not_grep -F 'wc -l < /proc/swaps' "$INSTALLER"
expect "installer checks swap before it writes any file" \
  line_before "$INSTALLER" '^if ! ros_guard; then$' '> "(/usr/local/sbin|/etc/systemd|[$]GUARD|[$]EDIT_FILE|/run/)'
expect "installer clears its own coredump_filter before nano" \
  line_before "$INSTALLER" '^if \[ -e "/proc/[$][$]/coredump_filter" \]' '^nano "[$]EDIT_FILE"$'
expect "installer mounts the edit tmpfs before the plaintext is written" \
  line_before "$INSTALLER" '^if ! ros_mount_secrets_dir "[$]EDIT_DIR"; then$' '^: > "[$]EDIT_FILE"$'
expect "installer unmounts the edit tmpfs without dying on the fallback" \
  grep -qxF 'umount "$EDIT_DIR" 2>/dev/null || true' "$INSTALLER"
expect "rendered guard documents all three subcommands" \
  grep -qF '# Usage: YOUR_APP-secrets-guard check | YOUR_APP-secrets-guard mount DIRECTORY | YOUR_APP-secrets-guard status DIRECTORY' "$T/guard"

echo "# installer: systemd without systemd-creds"

# The installer's systemd-creds check, run with a fake systemctl and a PATH
# that has no systemd-creds, prints the right advice for the version.
awk '/^if ! command -v systemd-creds / {f=1} f {print} f && /^fi$/ {exit}' "$INSTALLER" > "$T/sdcreds.sh"
mkdir -p "$T/sd249" "$T/sd255"
SH=$(command -v sh)
for v in 249 255; do
  printf '#!/bin/sh\necho "systemd %s (%s.1-1)"\n' "$v" "$v" > "$T/sd$v/systemctl"
  chmod 755 "$T/sd$v/systemctl"
  ln -s "$(command -v sed)" "$T/sd$v/sed"
done
t "systemd 249: names the release upgrade, not a package upgrade" 0 \
  "*systemd 249 found, 250 or newer required*do-release-upgrade*FAIL=1" \
  env PATH="$T/sd249" "$SH" -c ". '$T/sdcreds.sh'; echo FAIL=\$FAIL"
t "systemd 249: no --only-upgrade advice" 0 "!*only-upgrade*" \
  env PATH="$T/sd249" "$SH" -c ". '$T/sdcreds.sh'; echo FAIL=\$FAIL"
t "systemd 255 without systemd-creds: package advice" 0 "*MISSING: systemd-creds [(]part of the systemd package[)]*only-upgrade systemd*FAIL=1" \
  env PATH="$T/sd255" "$SH" -c ". '$T/sdcreds.sh'; echo FAIL=\$FAIL"
# The installer's group check, run with fake getent and id.
awk '/^# --- group check begin ---$/ {f=1} f {print} /^# --- group check end ---$/ {exit}' "$INSTALLER" > "$T/group.sh"
expect "installer has a group check block" grep -q 'id -Gn "[$]APP_USER"' "$T/group.sh"
G=$T/gbin; mkdir -p "$G"
for tool in tr grep cut sort awk; do ln -s "$(command -v "$tool")" "$G/$tool"; done
cat > "$G/getent" <<'EOF'
#!/bin/sh
case "$1" in
  group) [ -n "$FAKE_GROUP" ] || exit 2; echo "$FAKE_GROUP" ;;
  passwd) echo "getent passwd must not enumerate" >&2; exit 3 ;;
esac
EOF
cat > "$G/id" <<'EOF'
#!/bin/sh
[ "$FAKE_USER_EXISTS" = 1 ] || exit 1
if [ "$1" = -Gn ]; then echo "$FAKE_GROUPS"; fi
EOF
chmod 755 "$G/getent" "$G/id"
# gcheck NOSWAP(0|1) GROUPLINE USER_EXISTS GROUPS PASSWD
gcheck() {
  printf '%s\n' "$5" > "$T/passwd"
  env PATH="$G" FAKE_GROUP="$2" FAKE_USER_EXISTS="$3" FAKE_GROUPS="$4" "$SH" -c \
    "set -eu; APP=myapp APP_USER=myuser APP_UID=1001 ROS_PASSWD_FILE='$T/passwd'; ros_kernel_has_tmpfs_noswap() { [ $1 = 1 ]; }; . '$T/group.sh'; echo GROUP-CHECK-PASSED"
}
t "group check: member of its own group, no warning" 0 "GROUP-CHECK-PASSED" \
  gcheck 1 "myuser:x:1001:" 1 "myuser" "myuser:x:1001:1001::/home/myuser:/bin/sh"
t "group check: no such group refuses, even with noswap (install -g needs it)" 1 "*MISSING: a group named 'myuser'*on every kernel*Nothing has been changed yet.*" \
  gcheck 1 "" 1 "users" ""
t "group check: no such group on an old kernel refuses" 1 "*MISSING: a group named 'myuser'*Nothing has been changed yet.*" \
  gcheck 0 "" 1 "users" ""
t "group check: not a member on a noswap kernel warns, goes on" 0 "*Warning: 'myuser' is not a member*GROUP-CHECK-PASSED" \
  gcheck 1 "myuser:x:1001:" 1 "users docker" ""
t "group check: not a member on an old kernel refuses, says to re-login" 1 "*not a member of that group*user@1001.service*" \
  gcheck 0 "myuser:x:1001:" 1 "users docker" ""
t "group check: user not created yet warns, goes on" 0 "*does not exist yet*GROUP-CHECK-PASSED" \
  gcheck 0 "myuser:x:1001:" 0 "" ""
t "group check: other members are named" 0 "*also contains: nginx www-data*GROUP-CHECK-PASSED" \
  gcheck 1 "myuser:x:1001:www-data,myuser" 1 "myuser" "myuser:x:1001:1001::/home/myuser:/bin/sh
nginx:x:990:1001::/var/lib/nginx:/usr/sbin/nologin"

echo "# installer: accepted names"

# The installer's name check, run on its own with sample arguments.
awk '/^# --- name check begin ---$/ {f=1} f {print} /^# --- name check end ---$/ {exit}' "$INSTALLER" > "$T/names.sh"
expect "installer has a name check block" grep -q 'APP_NAME .* is not accepted' "$T/names.sh"
ncheck() { "$SH" -c "set -eu; APP=\$1 APP_USER=\$2; . '$T/names.sh'; echo NAMES-OK" ncheck "$@"; }
t "names: myapp / myuser" 0 "NAMES-OK" ncheck myapp myuser
t "names: paperclip / pcsbx with UID" 0 "NAMES-OK" ncheck paperclip pcsbx 1000
t "names: dashes, dots, underscores" 0 "NAMES-OK" ncheck my-app_2 first.last_user-1
t "names: app name with a space" 1 "*APP_NAME 'my app' is not accepted*" ncheck "my app" myuser
t "names: app name with uppercase" 1 "*APP_NAME 'MyApp' is not accepted*" ncheck MyApp myuser
t "names: app name with a percent sign (systemd specifier)" 1 "*APP_NAME 'a%nb' is not accepted*" ncheck 'a%nb' myuser
t "names: app name starting with a dash" 1 "*not accepted*" ncheck -x myuser
t "names: user with a dollar sign" 1 "*APP_USER 'u[$][(]id[)]' is not accepted*" ncheck myapp 'u$(id)'
t "names: user with a quote" 1 "*APP_USER * is not accepted*" ncheck myapp "u'x"
t "names: user with a semicolon" 1 "*not accepted*" ncheck myapp 'u;x'
t "names: empty user" 1 "*not accepted*" ncheck myapp ''
t "names: user longer than 32 characters" 1 "*at most 32*" ncheck myapp abcdefghijklmnopqrstuvwxyz0123456
t "names: non-numeric UID" 1 "*UID '10a0' is not a number*" ncheck myapp myuser 10a0
t "names: accented letter" 1 "*not accepted*" ncheck "caf$(printf '\303\251')" myuser

echo "# commit hooks (-secrets-commit)"

expect "rendered -secrets-commit has its own hook directory" \
  grep -qx 'HOOK_DIR=/etc/ram-only-secrets/commit.d' "$T/commit"
expect "rendered -secrets-commit runs hooks only with a time limit" \
  [ "$(grep '"[$]h" "[$]@"' "$T/commit")" = '    timeout -k 10 60 "$h" "$@" </dev/null || { say "hook $h failed (exit $?)"; HOOKS_FAILED=$((HOOKS_FAILED + 1)); }' ]
expect "rendered -secrets-commit runs the hooks after the unit restart" \
  line_before "$T/commit" '^systemctl restart ' '^run_hooks committed "myapp"$'
expect "rendered -secrets-commit runs the hooks after the plaintext is gone" \
  line_before "$T/commit" '^shred -u "[$]EDIT_FILE"$' '^run_hooks committed "myapp"$'
expect "rendered -secrets-commit hands a hook the event and the app name, nothing else" \
  [ "$(grep -c '^run_hooks ' "$T/commit")" = 1 ]
expect "installer creates the commit hook directory" \
  grep -qxF 'install -d -m 0755 /etc/ram-only-secrets/drift.d /etc/ram-only-secrets/commit.d' "$INSTALLER"
expect "installer checks for timeout, which the commit hooks run under" \
  grep -qE '^for tool in .* timeout .*; do$' "$INSTALLER"

# The hook runner of the rendered script, run against fixture files. It
# needs GNU stat, find -perm and timeout, like the drift check above.
if [ "$(uname -s)" = Linux ]; then
  D=$T/commit-fx
  mkdir -p "$D/bin" "$D/hooks"
  printf '#!/bin/sh\nexit 0\n' > "$D/bin/logger"
  chmod 755 "$D/bin/logger" "$D/hooks"
  # say() and run_hooks(), cut out of the rendered script, with the
  # time limit cut down from 60+10 to 1+1 seconds.
  awk '/^say\(\) / {f=1} f {print} f && /^run_hooks\(\) \{$/ {r=1} r && /^}$/ {exit}' "$T/commit" |
    sed 's/timeout -k 10 60/timeout -k 1 1/' > "$D/runner.sh"
  hook_run() {
    : > "$D/calls"
    PATH=$D/bin:$PATH HOOK_DIR=$D/hooks HOOK_OWNER=$(id -u) sh -c \
      ". '$D/runner.sh'; run_hooks committed myapp; echo ran=\$HOOKS_RAN failed=\$HOOKS_FAILED"
  }
  hook_calls() { sed 's/ *$//' "$D/calls" 2>/dev/null; }
  printf '#!/bin/sh\necho "$*" >> "%s/calls"\n[ -t 0 ] && echo STDIN-IS-A-TERMINAL >> "%s/calls"\ncat >> "%s/calls"\nexit 0\n' "$D" "$D" "$D" > "$D/hooks/50-record"
  chmod 755 "$D/hooks/50-record"
  t "commit hooks: one hook runs" 0 "*ran=1 failed=0*" hook_run
  expect "commit hooks: the hook gets the event and the app name only" [ "$(hook_calls)" = "committed myapp" ]
  printf '#!/bin/sh\nexit 3\n' > "$D/hooks/10-fails"
  chmod 755 "$D/hooks/10-fails"
  t "commit hooks: a failing hook is logged and counted, the next one still runs" 0 "*hook *10-fails failed (exit 3)*ran=2 failed=1*" hook_run
  expect "commit hooks: the hook after the failing one ran" [ "$(hook_calls)" = "committed myapp" ]
  rm -f "$D/hooks/10-fails"
  printf '#!/bin/sh\ntrap "" TERM\nsleep 600\n' > "$D/hooks/10-stuck"
  chmod 755 "$D/hooks/10-stuck"
  t "commit hooks: a hook that ignores SIGTERM is killed and logged" 0 "*hook *10-stuck failed*ran=2 failed=1*" hook_run
  expect "commit hooks: the hook after the stuck one still ran" [ "$(hook_calls)" = "committed myapp" ]
  rm -f "$D/hooks/10-stuck"
  chmod 777 "$D/hooks/50-record"
  t "commit hooks: a hook others can write to is skipped and counted" 0 "*skipping hook*ran=0 failed=1*" hook_run
  expect "commit hooks: the skipped hook did not run" [ -z "$(hook_calls)" ]
  chmod 755 "$D/hooks/50-record"
  printf '#!/bin/sh\nexit 0\n' > "$D/hooks/60-notexec"
  chmod 644 "$D/hooks/60-notexec"
  t "commit hooks: a file that is not executable is ignored" 0 "*ran=1 failed=0*" hook_run
  rm -f "$D/hooks/60-notexec"
  chmod 777 "$D/hooks"
  t "commit hooks: a directory others can write to runs nothing" 0 "*not running hooks*ran=0 failed=1*" hook_run
  expect "commit hooks: nothing ran in that directory" [ -z "$(hook_calls)" ]
  chmod 755 "$D/hooks"
  t "commit hooks: a directory owned by someone else runs nothing" 0 "*not running hooks*ran=0 failed=1*" \
    sh -c "PATH=$D/bin:\$PATH HOOK_DIR=$D/hooks HOOK_OWNER=99999 sh -c \". '$D/runner.sh'; run_hooks committed myapp; echo ran=\\\$HOOKS_RAN failed=\\\$HOOKS_FAILED\""
  rm -rf "$D/hooks"
  t "commit hooks: no hook directory, nothing happens" 0 "ran=0 failed=0" hook_run
else
  skipped "commit hooks against fixtures" "needs Linux stat, find -perm and timeout"
fi

echo "# container start script (docker/with-secrets.sh)"

WS=$REPO/docker/with-secrets.sh
expect "docker/with-secrets.sh exists" [ -f "$WS" ]
expect "start script has no eval, no sourcing and no command substitution but one printf" \
  [ "$(grep -v '^[[:space:]]*#' "$WS" | grep -cE '(^|[^[:alnum:]_])(eval|source)[[:space:]]|^[[:space:]]*\.[[:space:]]|`|[$][(][^(]')" = 1 ]
expect "the one command substitution is the CR character" \
  grep -qxF "ros_cr=\$(printf '\\r')" "$WS"
# CONTAINERS.md Section 9.5 prints the script unchanged.
CONTAINERS=$REPO/documentation/CONTAINERS.md
awk '$0 == "<!-- with-secrets: begin -->" {f=1; next} $0 == "<!-- with-secrets: end -->" {f=0} f' "$CONTAINERS" |
  sed '1{/^```/d;}' | sed '${/^```/d;}' > "$T/ws.doc"
expect "CONTAINERS.md Section 9.5 prints docker/with-secrets.sh unchanged" cmp -s "$WS" "$T/ws.doc"
expect "start script never prints the value variable" \
  not_grep -E 'echo[^#]*ros_value|printf[^#]*ros_value[^>]*$' "$WS"
sw_list="sh"
for sw in dash bash ksh; do command -v "$sw" > /dev/null 2>&1 && sw_list="$sw_list $sw"; done
command -v busybox > /dev/null 2>&1 && sw_list="$sw_list busybox"
# swrun SHELL FILE CMD...: the shell "busybox" runs the script as "busybox sh".
# shellcheck disable=SC2086
swrun() {
  sw_s=$1 sw_f=$2
  shift 2
  if [ "$sw_s" = busybox ]; then sw_s="busybox sh"; fi
  SECRETS_ENV_FILE=$sw_f $sw_s "$WS" "$@"
}
SF=$T/secrets.env
printf 'PLAIN=abc\nexport EXPORTED=ex\n   INDENTED=in\nSPACES=two words here\nHASH=a#b # c\nEQ=a=b==c\nEMPTY=\nDQ="in double"\nSQ='"'"'in single'"'"'\nQEMPTY=""\nHALF="oops\nMIXED="a'"'"'\nTRAIL=x  \nDOLLAR=$HOME and `id` and $(id)\nBACKSLASH=a\\nb\\\\c\n# a comment\n\nCRLF=windows\r\nLAST=nonewline' > "$SF"
for sw in $sw_list; do
  g() { swrun "$sw" "$SF" printenv "$1"; }
  expect "start script ($sw): plain value" [ "$(g PLAIN)" = abc ]
  expect "start script ($sw): export prefix and leading spaces are dropped" [ "$(g EXPORTED)-$(g INDENTED)" = ex-in ]
  expect "start script ($sw): spaces stay in the value" [ "$(g SPACES)" = 'two words here' ]
  expect "start script ($sw): # and a later comment stay in an unquoted value" [ "$(g HASH)" = 'a#b # c' ]
  expect "start script ($sw): only the first = splits" [ "$(g EQ)" = 'a=b==c' ]
  expect "start script ($sw): empty value is set and empty" [ "$(swrun "$sw" "$SF" sh -c 'echo "${EMPTY-unset}|"')" = '|' ]
  expect "start script ($sw): double quotes around the value are removed" [ "$(g DQ)" = 'in double' ]
  expect "start script ($sw): single quotes around the value are removed" [ "$(g SQ)" = 'in single' ]
  expect "start script ($sw): an empty quoted value is empty" [ "$(swrun "$sw" "$SF" sh -c 'echo "${QEMPTY-unset}|"')" = '|' ]
  expect "start script ($sw): a lone opening quote stays" [ "$(g HALF)" = '"oops' ]
  expect "start script ($sw): mixed quotes stay" [ "$(g MIXED)" = "\"a'" ]
  expect "start script ($sw): trailing spaces stay" [ "$(g TRAIL)" = 'x  ' ]
  expect "start script ($sw): \$, backticks and \$( ) are not expanded" [ "$(g DOLLAR)" = '$HOME and `id` and $(id)' ]
  expect "start script ($sw): backslashes stay as written" [ "$(g BACKSLASH)" = 'a\nb\\c' ]
  expect "start script ($sw): a CR at the end of a line is dropped" [ "$(g CRLF)" = windows ]
  expect "start script ($sw): the last line needs no newline" [ "$(g LAST)" = nonewline ]
  expect "start script ($sw): comment lines set nothing" [ "$(swrun "$sw" "$SF" env | grep -c '^#')" = 0 ]
done
t "start script: the file wins over an inherited variable" 0 "file" env PLAIN=inherited SECRETS_ENV_FILE="$T/one.env" sh -c "printf 'PLAIN=file\n' > '$T/one.env'; sh '$WS' printenv PLAIN"
t "start script: arguments with spaces reach the command unchanged" 0 "a b|c" \
  swrun sh "$SF" sh -c 'echo "$1|$2"' x 'a b' c
t "start script: the command's exit status is the script's" 7 '' swrun sh "$SF" sh -c 'exit 7'
t "start script: no value reaches the output of a normal start" 0 "!*two words*" swrun sh "$SF" true
printf 'GOOD=1\nthis is not an assignment secret-value-xyz\nOTHER=2\n' > "$T/bad1.env"
t "start script: a line without = stops the start and names the number" 65 "*line 2 of $T/bad1.env*" swrun sh "$T/bad1.env" true
t "start script: a refused line is not shown" 65 "!*secret-value-xyz*" swrun sh "$T/bad1.env" true
printf 'OK=1\n1BAD=secret-value-xyz\n' > "$T/bad2.env"
t "start script: a name that starts with a digit is refused" 65 "*line 2*name is not valid*" swrun sh "$T/bad2.env" true
printf 'A-B=secret-value-xyz\n' > "$T/bad3.env"
t "start script: a name with a dash is refused" 65 "*name is not valid*" swrun sh "$T/bad3.env" true
t "start script: the value of a refused line is not shown" 65 "!*secret-value-xyz*" swrun sh "$T/bad3.env" true
printf 'ros_file=secret-value-xyz\n' > "$T/bad4.env"
t "start script: a name that starts with ros_ is refused" 65 "*reserved*" swrun sh "$T/bad4.env" true
printf 'KEY =secret-value-xyz\n' > "$T/bad5.env"
t "start script: a space before the = is refused" 65 "*name is not valid*" swrun sh "$T/bad5.env" true
printf 'OK=1\n$(touch %s/pwned)=1\n`touch %s/pwned`=1\nX=$(touch %s/pwned)\n' "$T" "$T" "$T" > "$T/inj.env"
swrun sh "$T/inj.env" true > /dev/null 2>&1
expect "start script: command substitution in a name or value runs nothing" [ ! -e "$T/pwned" ]
t "start script: a missing file stops the start" 66 "*cannot read $T/missing.env*" swrun sh "$T/missing.env" true
t "start script: no SECRETS_ENV_FILE stops the start" 64 "*SECRETS_ENV_FILE is not set*" env -u SECRETS_ENV_FILE sh "$WS" true
t "start script: no command stops the start" 64 "*no command to start*" swrun sh "$SF"
t "start script: --files without a directory" 64 "*--files needs a directory*" env SECRETS_ENV_FILE="$SF" sh "$WS" --files
t "start script: --files with an empty directory name does not fall back to exporting" 64 "*--files needs a directory*" env SECRETS_ENV_FILE="$SF" sh "$WS" --files "" true
mkdir -p "$T/notmpfs"
t "start script: --files refuses a directory that is not a tmpfs" 73 "*not a tmpfs or ramfs*" env SECRETS_ENV_FILE="$SF" sh "$WS" --files "$T/notmpfs" true
expect "start script: --files wrote nothing into that directory" [ -z "$(ls -A "$T/notmpfs")" ]
if [ "$(uname -s)" = Linux ] && awk '$5 == "/dev/shm" && / - tmpfs /' /proc/self/mountinfo | grep -q .; then
  FD=/dev/shm/ros-test-files.$$
  mkdir -p "$FD"
  # --files needs the directory to be a mount point of its own, so test the
  # refusal for a sub-directory, then the write on the mount point itself.
  t "start script: --files refuses a sub-directory that is no mount point" 73 "*not a tmpfs or ramfs*" env SECRETS_ENV_FILE="$SF" sh "$WS" --files "$FD" true
  rmdir "$FD"
  printf 'PW=pw-value\nTOK=tok value\n' > "$T/f.env"
  t "start script: --files writes one file per name" 0 "*" env SECRETS_ENV_FILE="$T/f.env" sh "$WS" --files /dev/shm true
  expect "start script: --files content is the bare value, no newline" [ "$(od -An -c /dev/shm/PW | tr -d ' ')" = 'pw-value' ]
  expect "start script: --files mode is 0400" [ "$(stat -c %a /dev/shm/PW)" = 400 ]
  # The files of one start are read-only (0400), so each start below begins with none.
  rm -f /dev/shm/PW /dev/shm/TOK
  t "start script: --files takes a directory with a slash at the end" 0 "*" env SECRETS_ENV_FILE="$T/f.env" sh "$WS" --files /dev/shm/ true
  expect "start script: --files with a slash at the end writes the file" [ -f /dev/shm/PW ]
  rm -f /dev/shm/PW /dev/shm/TOK
  expect "start script: --files exports nothing" \
    [ "$(env SECRETS_ENV_FILE="$T/f.env" sh "$WS" --files /dev/shm sh -c 'printenv PW TOK; echo rc=$?' | tr '\n' ' ')" = 'rc=1 ' ]
  rm -f /dev/shm/PW /dev/shm/TOK
  env SECRETS_ENV_FILE="$T/f.env" sh "$WS" --files /dev/shm true
  if is_root; then
    skipped "start script: --files stops on a file left by an earlier start" "root can write a 0400 file"
  else
    t "start script: --files stops on a file left by an earlier start (read-only), exit 73" 73 "*cannot write /dev/shm/PW*" \
      env SECRETS_ENV_FILE="$T/f.env" sh "$WS" --files /dev/shm true
  fi
  rm -f /dev/shm/PW /dev/shm/TOK
  expect "start script: --files leaves the umask of the started program alone" \
    [ "$(umask)" = "$(env SECRETS_ENV_FILE="$T/f.env" sh "$WS" --files /dev/shm sh -c umask)" ]
  rm -f /dev/shm/PW /dev/shm/TOK
else
  skipped "start script --files on a tmpfs" "needs Linux with a tmpfs at /dev/shm"
fi

echo "# installer: the save-these-values block"

# The block is cut out of the installer and run on its own with made-up files: a
# made-up key, a made-up machine ID and blobs that carry only a key-type ID. It
# runs with a PATH that holds nothing but stand-ins which write down their
# arguments, in an empty folder, so that a value passed to a program, or written
# to a file, is found.
awk '/^# --- save block begin ---$/ {f=1} f {print} /^# --- save block end ---$/ {exit}' "$INSTALLER" > "$T/save.sh"
expect "installer has a save block" grep -q '^save_block() {$' "$T/save.sh"
SB=$T/sb
mkdir -p "$SB/bin" "$SB/work" "$SB/etc"
# bytes HEX: the bytes written in hex.
bytes() {
  bh=$1
  while [ -n "$bh" ]; do
    b=${bh%"${bh#??}"}
    bh=${bh#??}
    # shellcheck disable=SC2059
    printf "\\$(printf '%03o' "0x$b")"
  done
}
mkblob() { { bytes "$1"; printf 'made-up ciphertext'; } | base64 | tr -d '\n' > "$2"; }
mkblob 5a1c6a86df9d4096b1d5a65e0862f19a "$SB/etc/myapp-env"
mkblob 55b9ed1d38594d43a8319d2ebb332ac6 "$SB/host-scoped.blob"
mkblob 93a894094874449090caf2fc93cab553 "$SB/hosttpm.blob"
mkblob af4950a849134eb1a73846304ff30c05 "$SB/hosttpmpk.blob"
mkblob 0c7cc07b117645919c4b0bea08bc20fe "$SB/tpm.blob"
mkblob faf7eb9341e3412ca1a436f95a29362f "$SB/tpmpk.blob"
mkblob 058469daf6f54324800549da0f8ea2fb "$SB/null.blob"
mkblob 00000000000000000000000000000000 "$SB/other.blob"
printf 'MADE-UP-KEY-not-a-real-host-secret' > "$SB/credential.secret"
printf '0123456789abcdef0123456789abcdef\n' > "$SB/mid"
KEY_B64=$(base64 < "$SB/credential.secret" | tr -d '\n')
BLOB_B64=$(base64 < "$SB/etc/myapp-env" | tr -d '\n')
# Each stand-in writes down its arguments, then runs the real program.
# base64 takes -d, -w0 and a FILE as GNU does, also where the real one is BSD's.
for tool in od tr cut cat sha256sum; do
  printf '#!/bin/sh\necho "%s $*" >> "%s/args"\nexec "%s" "$@"\n' "$tool" "$SB" "$(command -v "$tool")" > "$SB/bin/$tool"
done
cat > "$SB/bin/base64" <<B64_EOF
#!/bin/sh
echo "base64 \$*" >> "$SB/args"
dec= file=-
for a in "\$@"; do case \$a in -d) dec=-d ;; -w0) ;; *) file=\$a ;; esac; done
[ "\$file" = - ] || exec < "\$file"
# Decoded bytes are not text: BSD's tr refuses them in a UTF-8 locale.
if [ -n "\$dec" ]; then exec $(command -v base64) -d; fi
$(command -v base64) | $(command -v tr) -d '\\n'
B64_EOF
chmod 755 "$SB/bin/"*
sed -e "s|^KEY_FILE=.*|KEY_FILE=$SB/credential.secret|" -e "s|^MID_FILE=.*|MID_FILE=$SB/mid|" \
    -e '/^save_block "/d' "$T/save.sh" > "$T/save.pipe"
# The same, told that it has a terminal.
{ cat "$T/save.pipe"; echo 'on_terminal() { true; }'; } > "$T/save.tty"
SB_SH=$(command -v sh)
# sb FIXTURE BLOB ANSWERS
sb() {
  rm -rf "$SB/work" "$SB/args"
  mkdir -p "$SB/work"
  printf '%b' "$3" | (cd "$SB/work" && env PATH="$SB/bin" HOME="$SB/work" TMPDIR="$SB/work" \
    "$SB_SH" -c ". '$T/$1'; save_block '$2' myapp myuser")
}
shows_key() { grep -qF "$KEY_B64" "$T/out"; }
no_key() { ! shows_key; }
# nothing the block ran was given the key or the blob, and no file holds them
no_leak() {
  not_grep -F -e "$KEY_B64" -e "$BLOB_B64" -e 'MADE-UP-KEY' "$SB/args" &&
    ! grep -rqF -e "$KEY_B64" -e "$BLOB_B64" "$SB" 2> /dev/null &&
    [ -z "$(ls -A "$SB/work")" ]
}
BLOB=$SB/etc/myapp-env

t "save block (host key): every part, the labels, the commands, the restore pointer" 0 \
  "*Save these in your password manager*together*plain KEY=value lines always work*1) Secret Encrypting Key*Type y and Enter*checksum, only for checking*SAVE THIS LINE, the Secret Encrypting Key:*2) Credstore blob (base64)*checksum, only for checking*SAVE THIS LINE, the Credstore blob of myapp:*3) Machine ID -- SAVE THIS LINE*0123456789abcdef0123456789abcdef*sudo myapp-secrets-open*sudo myapp-secrets-commit*5) Check what you saved*To restore on a new server (app myapp, user myuser)*DISASTER-RECOVERY.md*Have you saved them*" \
  sb save.tty "$BLOB" 'y\ny\n'
expect "save block: a clear yes shows the key" shows_key
expect "save block: the blob is shown as the backup line of Section 8.2" grep -qxF "$BLOB_B64" "$T/out"
expect "save block: no program got the key or the blob, and no file holds them" no_leak
expect "save block: every program it needs has a stand-in" not_grep -F 'not found' "$T/out"
for yes in 'Y' 'yes'; do
  sb save.tty "$BLOB" "$yes\ny\n" > "$T/out" 2>&1
  expect "save block: '$yes' shows the key" shows_key
done
for no in 'n' 'no' 's' '' 'yess' 'show' ' '; do
  sb save.tty "$BLOB" "$no\ny\n" > "$T/out" 2>&1
  expect "save block: '$no' does not show the key" no_key
done
sb save.tty "$BLOB" '' > "$T/out" 2>&1
expect "save block: end of input does not show the key" no_key
t "save block: a skipped key says how to show it later" 0 "*Skipped*sudo base64 -w0 $SB/credential.secret*" sb save.tty "$BLOB" 'n\ny\n'
t "save block: output into a pipe or a file never shows the key" 0 "*does not go to a terminal*" sb save.pipe "$BLOB" 'y\ny\n'
expect "save block: nothing of the key in a piped run" no_key
t "save block: answering no to 'saved?' says to save first" 0 "*Save them now*" sb save.tty "$BLOB" 'n\nn\n'
t "save block: the scoped host key counts as the host key" 0 "*together*3) Machine ID -- SAVE THIS LINE*" sb save.tty "$SB/host-scoped.blob" 'n\ny\n'
for k in hosttpm hosttpmpk tpm tpmpk; do
  t "save block ($k): says nothing restores elsewhere and saves no key or machine ID" 0 \
    "*TPM2 chip*does NOT*open on another server*plain KEY=value*nothing to save*Machine ID -- not needed*" sb save.tty "$SB/$k.blob" 'y\ny\n'
  expect "save block ($k): the key is not shown, even on 'y'" no_key
done
t "save block: an empty key is named as readable by anyone" 0 "*WARNING*EMPTY key*nothing to save*" sb save.tty "$SB/null.blob" 'y\ny\n'
expect "save block (empty key): the host key is not shown" no_key
t "save block: an unknown key type is called unknown" 0 "*Could not tell which key*nothing to save*" sb save.tty "$SB/other.blob" 'y\ny\n'
mv "$SB/credential.secret" "$SB/key.gone"
t "save block: a missing key file is one clear line, the install goes on" 0 "*$SB/credential.secret is not there or cannot be read: nothing to save*2) Credstore blob*sudo myapp-secrets-commit*" sb save.tty "$BLOB" 'y\ny\n'
mv "$SB/key.gone" "$SB/credential.secret"
expect "save block: redirects only to /dev/null or the error stream" \
  [ "$(sed -e 's/2> *\/dev\/null//g' -e 's/>&2//g' "$T/save.sh" | grep -v '^[[:space:]]*#' | grep -c '>')" = 0 ]
expect "save block is the last thing before the installer removes itself" \
  line_before "$INSTALLER" '^save_block "/etc/credstore[.]encrypted/[$][{]APP[}]-env" "[$]APP" "[$]APP_USER"$' '^# --- Self-delete'
expect "installer checks for the tools the block needs" grep -qE '^for tool in .* od cut tr cat .*; do$' "$INSTALLER"
expect "rendered -secrets-commit names the blob the same way" \
  grep -qF 'Credstore blob (base64) -- it replaces the one in your password manager.' "$T/commit"
expect "rendered -secrets-commit never prints the key" not_grep -F 'credential.secret' "$T/commit"
expect "rendered -secrets-commit makes no claim about the key or the machine ID" not_grep -F 'machine ID' "$T/commit"

# The check the screen prints: one saved value in, the name of what it is out.
CHECK=$(sed -n '/^sudo bash -c /p' "$T/save.sh")
VDOC=$REPO/documentation/VERIFYING-SAVED-BACKUP.md
expect "the screen prints a one-line check" [ -n "$CHECK" ]
expect "Section 6 prints the same check line" grep -qxF "$CHECK" "$VDOC"
printf '%s\n' "$CHECK" | sed -e "s|/var/lib/systemd/credential.secret|$SB/credential.secret|" \
  -e "s|/etc/credstore.encrypted/|$SB/etc/|" > "$T/check.sh"
mkdir -p "$SB/sudo"
printf '#!/bin/sh\nexec "$@"\n' > "$SB/sudo/sudo"
chmod 755 "$SB/sudo/sudo"
chk() { printf '%s\n' "$1" | PATH=$SB/sudo:$PATH sh "$T/check.sh"; }
if command -v bash > /dev/null 2>&1; then
  t "check: the saved key is named" 0 "*MATCH: your Secret Encrypting Key*" chk "$KEY_B64"
  t "check: the saved blob is named with its app" 0 "*MATCH: the Credstore blob of myapp*" chk "$BLOB_B64"
  t "check: a checksum saved instead of a value does not match" 0 "*NO MATCH*" chk "$(sha256sum < "$SB/etc/myapp-env" | cut -d' ' -f1)"
  t "check: a cut value does not match" 0 "*NO MATCH*" chk "${KEY_B64%????}"
  t "check: nothing pasted does not match" 0 "*NO MATCH*" chk ""
  awk 'BEGIN { for (i = 0; i < 4112; i++) printf "%c", 33 + i % 90 }' > "$SB/credential.secret"
  t "check: a key of the real size (5484 characters) is named" 0 "*MATCH: your Secret Encrypting Key*" chk "$(base64 < "$SB/credential.secret" | tr -d '\n')"
  printf 'MADE-UP-KEY-not-a-real-host-secret' > "$SB/credential.secret"
else
  skipped "check line" "needs bash"
fi

# INSTALLATION-AND-OPERATION.md Section 5.0 shows the final screen as printed.
awk '$0 == "<!-- final-screen: begin -->" {f=1; next} $0 == "<!-- final-screen: end -->" {f=0} f' \
  "$REPO/documentation/INSTALLATION-AND-OPERATION.md" | sed '1{/^```/d;}' | sed '${/^```/d;}' > "$T/screen.doc"
sb save.tty "$BLOB" 'y\ny\n' > "$T/screen" 2>&1
sed -e "s|$SB/mid|/etc/machine-id|g" -e "s|$SB/credential.secret|/var/lib/systemd/credential.secret|g" "$T/screen" |
  # what the terminal adds: the "y" and Enter after each question
  awk 'NR == 1 && $0 == "" { next }
       { sub(/anything else skips[)]: /, "anything else skips): y\n"); sub(/\[y\/N\] /, "[y/N] y\n"); print }' > "$T/screen.norm"
expect "Section 5.0 shows the final screen as the installer prints it" cmp -s "$T/screen.norm" "$T/screen.doc"

echo "# syntax and lint"

for s in sh dash bash ksh; do
  if command -v "$s" >/dev/null 2>&1; then
    for f in "$INSTALLER" "$HERE/run.sh" "$HERE/docker.sh" "$HERE/podman.sh" "$WS" "$T/guard" "$T/open" "$T/commit"; do
      expect "$s -n ${f##*/}" "$s" -n "$f"
    done
  else
    skipped "$s -n" "$s not installed"
  fi
done
if command -v shellcheck >/dev/null 2>&1; then
  for f in "$INSTALLER" "$HERE/run.sh" "$HERE/docker.sh" "$HERE/podman.sh" "$WS" "$T/guard" "$T/open" "$T/commit"; do
    if shellcheck -s sh "$f" > "$T/sc" 2>&1; then
      ok "shellcheck ${f##*/}"
    else
      not_ok "shellcheck ${f##*/}" "$(cat "$T/sc")"
    fi
  done
else
  skipped "shellcheck" "not installed"
fi

echo "passed=$pass failed=$fail skipped=$skip"
[ "$fail" -eq 0 ]
