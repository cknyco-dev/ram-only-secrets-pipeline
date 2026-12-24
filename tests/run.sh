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
# shellcheck disable=SC2317,SC2329 # called by ros_mount_secrets_dir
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
    # the scripts carry the plain-copy function, as the installer puts it in
    echo "PLAIN_LIB=\$(sed -n '/^# --- plain lib begin ---\$/,/^# --- plain lib end ---\$/p' '$INSTALLER')"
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
    grep -qE '^ *[/]usr/local/sbin/myapp-secrets-guard check( >/dev/null)? [|][|] exit 1$' "$T/$h"
  expect "rendered -secrets-$h clears coredump_filter before the guard runs" \
    line_before "$T/$h" '^if \[ -e /proc/[$][$]/coredump_filter \]; then echo 0 > /proc/[$][$]/coredump_filter; fi$' \
                        '^ *[/]usr/local/sbin/myapp-secrets-guard check'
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
  grep -qF 'grep -Fxv -f "$EDIT_FILE" "$RUN_SNAP"' "$T/open"

# The comparison block of -secrets-open, run against fixture files: names
# only on screen, the running .env's extra lines below the marker.
awk '/^RUN_SNAP=/ {f=1} f {print} f && /^if \[ -e "[$]RUN_SNAP" \]/ {exit}' "$T/open" > "$T/cmp.sh"
sed -n '/^# --- plain lib begin ---$/,/^# --- plain lib end ---$/p' "$INSTALLER" > "$T/plain.sh"
mkdir -p "$T/ed"
printf 'A_KEY=val-aaaa\nB_KEY=val-bbbb\nC_KEY=val-cccc\n' > "$T/ed/env.edit"
printf 'A_KEY=val-aaaa\nB_KEY=val-CHANGED\n# a comment\n\nNEW_KEY=val-nnnn\n' > "$T/running.env"
# The variables and the shred stand-in are for the sourced fixture script.
# shellcheck disable=SC2034,SC2317,SC2329,SC1091
cmp_run() {
  EDIT_DIR=$T/ed EDIT_FILE=$T/ed/env.edit RUNNING_ENV=$T/running.env
  MARK=$(sed -n "s/^MARK='\(.*\)'$/\1/p" "$T/open")
  shred() { shift; rm -f "$@"; }  # shred is not on every test host
  . "$T/plain.sh"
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
# shellcheck disable=SC2034,SC2317,SC2329,SC1091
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
  grep -qF 'blob | grep -Fxv -f - "$RUN_SNAP"' "$T/drift"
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
  # the app's user can replace the running .env with a link to any other file
  chmod 755 "$D/hooks"; : > "$D/calls"
  printf 'OTHER_SECRET=made-up-other-value\nA_KEY=val-aaaa\n' > "$D/other.env"
  rm -f "$D/running.env"; ln -s "$D/other.env" "$D/running.env"
  t "drift: a link as the running .env is refused, and nothing of it is read" 1 "*error: The running .env is not a plain file. Nothing was read.*" drift_run
  expect "drift: no name of the other file is reported" not_grep -F OTHER_SECRET "$T/out"
  expect "drift: no copy of it is left" [ ! -e "$D/state/myapp.running" ]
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
  line_before "$T/commit" '^trap .*shred -u' '^ *[/]usr/local/sbin/myapp-secrets-guard check'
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
expect "installer clears its own coredump_filter before the first secret is read" \
  line_before "$INSTALLER" '^if \[ -e "/proc/[$][$]/coredump_filter" \]' '^  if add_secret "Name of your first secret'
expect "installer mounts the edit tmpfs before the plaintext is written" \
  line_before "$INSTALLER" '^if ! ros_mount_secrets_dir "[$]EDIT_DIR"; then$' '^[(]umask 077; : > "[$]EDIT_FILE"[)]$'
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
  [ "$(grep '"[$]h" "[$]@"' "$T/commit")" = '    if timeout -k 10 60 "$h" "$@" </dev/null; then' ]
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
for tool in od tr cut cat sha256sum install; do
  printf '#!/bin/sh\necho "%s $*" >> "%s/args"\nexec "%s" "$@"\n' "$tool" "$SB" "$(command -v "$tool")" > "$SB/bin/$tool"
done
# /bin/rm itself: a wrapper that finds "rm" on the PATH would find this one again
printf '#!/bin/sh\necho "rm $*" >> "%s/args"\nexec /bin/rm "$@"\n' "$SB" > "$SB/bin/rm"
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
sed -e "s|^KEY_FILE=.*|KEY_FILE=$SB/credential.secret|" -e "s|^MID_FILE=.*|MID_FILE=$SB/mid|" -e "s|^CRED_DIR=.*|CRED_DIR=$SB/etc|" -e "s|^UNSAVED_DIR=.*|UNSAVED_DIR=$SB/unsaved|" \
    -e '/^save_block "/d' "$T/save.sh" > "$T/save.pipe"
# The same, told that it has a terminal.
{ cat "$T/save.pipe"; echo 'on_terminal() { true; }'; } > "$T/save.tty"
SB_SH=$(command -v sh)
# sb FIXTURE BLOB ANSWERS
sb() {
  rm -rf "$SB/work" "$SB/args"
  mkdir -p "$SB/work"
  printf '%b' "$3" | (cd "$SB/work" && env PATH="$SB/bin" HOME="$SB/work" TMPDIR="$SB/work" \
    "$SB_SH" -c ". '$T/$1'; save_block '$2' myapp myuser; not_finished")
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
MIDV=0123456789abcdef0123456789abcdef
# answers on a first app: show the key? then paste back key, blob, machine ID
ALL="$KEY_B64\n$BLOB_B64\n$MIDV\n\n"
last_lines() { tail -n 2 "$T/out"; }

t "save block (host key): every part, the labels, the commands, the restore pointer" 0 \
  "*Save these in your password manager*together*plain KEY=value lines always work*1) Secret Encrypting Key*type every*value in again*visible on this screen*SAVE THIS LINE, the Secret Encrypting Key:*paste it here*Correct.*2) Credstore blob (base64)*SAVE THIS LINE, the Credstore blob of myapp:*paste it here*Correct.*3) Machine ID -- SAVE THIS LINE*$MIDV*paste it here*Correct.*4) To change a value later*sudo myapp-secrets-open*To restore myapp (user myuser) on a new server*DISASTER-RECOVERY.md*Your values are still visible above.*Save all three now, if you haven't yet.*Then press Enter. This window will be cleared, so nobody can read them.*" \
  sb save.tty "$BLOB" "$ALL"
expect "save block: the key is shown" shows_key
expect "save block: after Enter the screen and its scroll-back are cleared" grep -qF "$(printf '\033[3J\033[H\033[2J')" "$T/out"
expect "save block: all confirmed, so no lasting mark of the key is left" [ ! -e "$SB/unsaved/secret-key.unsaved" ]
expect "save block: the blob is shown as the backup line of Section 8.2" grep -qxF "$BLOB_B64" "$T/out"
expect "save block: all confirmed, so no NOT FINISHED" not_grep -F 'NOT FINISHED' "$T/out"
expect "save block: no program got the key or the blob, and no file holds them" no_leak
expect "save block: every program it needs has a stand-in" not_grep -F 'not found' "$T/out"
expect "save block: no scrollback, checksum or long check line on the screen" not_grep -E 'scrollback|checksum, only|sudo bash -c|Section [0-9]|already saved' "$T/out"
# there is no "later": whatever is answered, the key is shown, and it is asked for back
for ans in '\n\n\n\n' 'n\n\n\n\n' 's\n\n\n\n' ' \n\n\n\n'; do
  sb save.tty "$BLOB" "$ans" > "$T/out" 2>&1
  expect "save block: '$ans' does not hide the key" shows_key
  expect "save block: and does not ask whether to show it" not_grep -F 'Show it now' "$T/out"
done
sb save.tty "$BLOB" '' > "$T/out" 2>&1
expect "save block: end of input shows the key and says it is not confirmed" shows_key
sb save.tty "$BLOB" '\n\n\n\n' > "$T/out" 2>&1
expect "save block: nothing confirmed ends with NOT FINISHED and the one command" \
  [ "$(last_lines | tr '\n' ' ')" = 'NOT FINISHED: not confirmed as saved: the Secret Encrypting Key, the blob of myapp, the machine ID. When your password manager is open, run:  sudo myapp-secrets-open  and choose d. ' ]
CSUM=$(sha256sum < "$SB/credential.secret" | cut -d' ' -f1)
# the key was not pasted back: a lasting mark, a checksum only, never the key
expect "save block: an unconfirmed key leaves a lasting mark" [ -s "$SB/unsaved/secret-key.unsaved" ]
expect "save block: the mark is the key's checksum" [ "$(cat "$SB/unsaved/secret-key.unsaved")" = "$(sha256sum < "$SB/credential.secret")" ]
expect "save block: the key is nowhere in the mark" not_grep -F "$KEY_B64" "$SB/unsaved/secret-key.unsaved"
t "save block: a checksum pasted for the key is named as one" 0 "*Not correct: that is a checksum, not the value.*Correct.*" \
  sb save.tty "$BLOB" "$CSUM\n$KEY_B64\n$BLOB_B64\n$MIDV\n\n"
t "save block: another value pasted is named" 0 "*Not correct: that is the Credstore blob of myapp.*Not checked.*NOT FINISHED: not confirmed as saved: the Secret Encrypting Key*" \
  sb save.tty "$BLOB" "$BLOB_B64\n"
# the key and the machine ID cannot be skipped with Enter; the blob can
KMSG='Without it no recovery is possible. Paste it to go on, or close the window to stop.'
t "save block: an empty line does not skip the key or the machine ID" 0 "*$KMSG*Correct.*Correct.*$KMSG*Correct.*" \
  sb save.tty "$BLOB" "\n\n$KEY_B64\n$BLOB_B64\n\n$MIDV\n\n"
expect "save block: only the blob prompt says that Enter skips" [ "$(grep -c 'paste it here (Enter skips)' "$T/out")" = 1 ]
expect "save block: and the prompts of key and machine ID do not (3 asks for the key, 2 for the ID)" [ "$(grep -c 'paste it here: ' "$T/out")" = 5 ]
expect "save block: nothing is left unconfirmed then" not_grep -F 'NOT FINISHED' "$T/out"
t "save block: Enter still skips the blob" 0 "*Correct.*Not checked.*Correct.*NOT FINISHED: not confirmed as saved: the blob of myapp.*" \
  sb save.tty "$BLOB" "$KEY_B64\n\n$MIDV\n\n"
expect "save block: the skipped blob leaves its mark, the confirmed key does not" [ -s "$SB/unsaved/myapp.unsaved-blob" ] && [ ! -e "$SB/unsaved/secret-key.unsaved" ]
t "save block: the input ending stops the question for the key" 0 "*Not checked.*NOT FINISHED: not confirmed as saved: the Secret Encrypting Key*" \
  sb save.tty "$BLOB" "\n"
expect "save block: it did not ask in a loop" [ "$(grep -c "$KMSG" "$T/out")" -le 1 ]
expect "save block: the unconfirmed key keeps its mark" [ -s "$SB/unsaved/secret-key.unsaved" ]
t "save block: a cut value is not correct" 0 "*Not correct. Save the whole line under SAVE THIS LINE*" sb save.tty "$BLOB" "${KEY_B64%????}\n\n\n\n\n"
expect "save block: pasted values are in no program's arguments" no_leak
t "save block: output into a pipe or a file never shows the key or asks for one" 0 "*does not go to a terminal*NOT FINISHED*the Secret Encrypting Key*" sb save.pipe "$BLOB" "$ALL"
expect "save block: nothing of the key in a piped run" no_key
expect "save block: a piped run asks for no paste" not_grep -F 'paste it here' "$T/out"
# another app's bundle is there already: the key may have been saved before
: > "$SB/etc/older-env"
t "save block: a second app asks for the saved key and does not show it" 0 "*Another app*Paste your saved key*Correct: your saved key is this server's key. It is not shown.*" \
  sb save.tty "$BLOB" "$KEY_B64\n$BLOB_B64\n$MIDV\n\n"
expect "save block: the accepted key is not on the screen" no_key
expect "save block: a key pasted back correctly takes the mark away" [ ! -e "$SB/unsaved/secret-key.unsaved" ]
t "save block: a wrong key is answered and then shown" 0 "*Paste your saved key*Not correct: that is a checksum*SAVE THIS LINE, the Secret Encrypting Key:*" \
  sb save.tty "$BLOB" "$CSUM\n$KEY_B64\n$BLOB_B64\n$MIDV\n\n"
t "save block: Enter instead of the key shows it" 0 "*SAVE THIS LINE, the Secret Encrypting Key:*" sb save.tty "$BLOB" "\n$KEY_B64\n$BLOB_B64\n$MIDV\n\n"
rm -f "$SB/etc/older-env"
t "save block: the scoped host key counts as the host key" 0 "*together*3) Machine ID -- SAVE THIS LINE*" sb save.tty "$SB/host-scoped.blob" '\n\n\n\n\n\n'
for k in hosttpm hosttpmpk tpm tpmpk; do
  t "save block ($k): says nothing restores elsewhere and saves no key or machine ID" 0 \
    "*TPM2 chip*does NOT*open on another server*plain KEY=value*nothing to save*Machine ID -- not needed*" sb save.tty "$SB/$k.blob" '\n\n'
  expect "save block ($k): the key is not shown" no_key
done
t "save block: an empty key is named as readable by anyone" 0 "*WARNING*EMPTY key*nothing to save*" sb save.tty "$SB/null.blob" '\n\n'
expect "save block (empty key): the host key is not shown" no_key
t "save block: an unknown key type is called unknown" 0 "*Could not tell which key*nothing to save*" sb save.tty "$SB/other.blob" '\n\n'
# the lasting mark of the key: a checksum, found again only for the same key
kmk() { env PATH="$SB/bin" HOME="$SB/work" TMPDIR="$SB/work" "$SB_SH" -c ". '$T/save.tty'; $1"; }
rm -rf "$SB/unsaved"
t "key mark: none, so no reminder" 1 "" kmk 'key_unsaved_now'
t "key mark: noted, so the reminder comes" 0 "" kmk 'mark_key; key_unsaved_now'
expect "key mark: the file holds the checksum and not the key" \
  [ "$(cat "$SB/unsaved/secret-key.unsaved")" = "$(sha256sum < "$SB/credential.secret")" ]
expect "key mark: and only the checksum" not_grep -F "MADE-UP-KEY" "$SB/unsaved/secret-key.unsaved"
kmode() { [ -n "$(find "$1" -maxdepth 0 -perm 600)" ]; }
expect "key mark: readable by its owner only" kmode "$SB/unsaved/secret-key.unsaved"
cp "$SB/credential.secret" "$SB/key.keep"; printf 'another' >> "$SB/credential.secret"
t "key mark: another key on this server, no reminder" 1 "" kmk 'key_unsaved_now'
mv "$SB/key.keep" "$SB/credential.secret"
t "key mark: the same key again, the reminder is back" 0 "" kmk 'key_unsaved_now'
t "key mark: pasted back, it is gone" 1 "" kmk 'rm -f "$KEY_MARK"; key_unsaved_now'
mv "$SB/credential.secret" "$SB/key.gone"
t "save block: a missing key file is one clear line, the install goes on" 0 "*$SB/credential.secret is not there or cannot be read: nothing to save*2) Credstore blob*sudo myapp-secrets-open*" sb save.tty "$BLOB" '\n\n'
mv "$SB/key.gone" "$SB/credential.secret"
expect "save block: redirects only to /dev/null or the error stream" \
  [ "$(sed -e 's/2> *\/dev\/null//g' -e 's/>&2//g' "$T/save.sh" | grep -v '^[[:space:]]*#' | grep -v 'sha256sum < "[$]1" > "[$]UNSAVED_MARK"' | grep -v 'sha256sum < "[$]KEY_FILE" > "[$]KEY_MARK"' | grep -v 'cat <&8 > "[$]1"' | grep -c '>')" = 0 ]
expect "save block is the last thing before the installer removes itself" \
  line_before "$INSTALLER" '^ *save_block "/etc/credstore[.]encrypted/[$][{]APP[}]-env" "[$]APP" "[$]APP_USER"$' '^# --- Self-delete'
expect "installer: NOT FINISHED is the very last thing it prints" [ "$(tail -n 1 "$INSTALLER")" = not_finished ]
expect "installer checks for the tools the block needs" grep -qE '^for tool in .* od cut tr cat .*; do$' "$INSTALLER"
expect "rendered -secrets-commit names the blob the same way" \
  grep -qF 'Credstore blob (base64) -- it replaces the one in your password manager.' "$T/commit"
expect "rendered -secrets-commit never prints the key" not_grep -F 'credential.secret' "$T/commit"
expect "rendered -secrets-commit makes no claim about the key or the machine ID" not_grep -F 'machine ID' "$T/commit"

expect "the installer writes the dialog from the values and menu blocks" \
  sh -c "grep -qF \"sed -n '/^# --- values lib begin ---\\\$/,/^# --- values lib end ---\\\$/p' \\\"\\\$ros_src\\\"\" '$INSTALLER' && grep -qF \"sed -n '/^# --- menu lib begin ---\\\$/,/^# --- menu lib end ---\\\$/p' \\\"\\\$ros_src\\\"\" '$INSTALLER'"
expect "rendered -secrets-open hands a terminal to the dialog, after the swap check" \
  line_before "$T/open" '^ *[/]usr/local/sbin/myapp-secrets-guard check' '^  exec /usr/local/sbin/myapp-secrets-menu$'
expect "rendered -secrets-commit is silent when the dialog calls it" \
  grep -qx 'if \[ -n "${ROS_FROM_OPEN:-}" \]; then exit 0; fi' "$T/commit"

# The dialog's functions, cut out as the installer does, on a made-up file.
{ echo 'APP=myapp'
  sed -n '/^# --- values lib begin ---$/,/^# --- values lib end ---$/p' "$INSTALLER"
  sed -n '/^# --- menu lib begin ---$/,/^# --- menu lib end ---$/p' "$INSTALLER"; } > "$T/menu.sh"
MD=$T/menu; mkdir -p "$MD"
# md INPUT CODE: run CODE with EDIT_FILE and ORIG in place, INPUT on stdin
# shellcheck disable=SC2034,SC1091 # the variables the dialog's functions read
md() { printf '%b' "$1" | ( LC_ALL=C; export LC_ALL; EDIT_FILE=$MD/env; ORIG=$MD/orig; RUNNING_ENV=$MD/run.env; . "$T/menu.sh"; eval "$2" ); }
reset_env() { printf '# my comment\nA_KEY=one\nexport B_KEY="two words"\n\nC_KEY=three\n' > "$MD/env"; cp "$MD/env" "$MD/orig"; rm -f "$MD/running" "$MD/run.env"; }
reset_env
# shellcheck disable=SC2016 # the values are meant literally
ODD=' sp ace "quote" '"'"'single'"'"' #hash $HOME `id` a=b back\\slash \\n end '
printf '%s\n' "$ODD" > "$MD/odd"
t "dialog: a new secret is added with its length" 0 "*Added: NEW_KEY (7 characters)*" md 'NEW_KEY\nabc def\n' 'add_secret "Name: "'
expect "dialog: and stands at the end, the rest untouched" \
  [ "$(cat "$MD/env")" = "$(printf '# my comment\nA_KEY=one\nexport B_KEY="two words"\n\nC_KEY=three\nNEW_KEY=abc def')" ]
expect "dialog: the value is not on the screen" not_grep -F 'abc def' "$T/out"
reset_env
IFS= read -r odd < "$MD/odd"
# shellcheck disable=SC2034,SC1091
printf 'ODD\n%s\n' "$odd" | ( LC_ALL=C; export LC_ALL; EDIT_FILE=$MD/env; . "$T/menu.sh"; add_secret 'Name: ' ) > "$T/out" 2>&1
expect "dialog: spaces, quotes, #, \$, = and backslashes arrive exactly as typed" \
  [ "$(sed -n 's/^ODD=//p' "$MD/env")" = "$odd" ]
reset_env
t "dialog: an existing name asks, default no" 0 "*B_KEY exists already. Replace it?*" md 'B_KEY\n\n' 'add_secret "Name: " || true'
expect "dialog: and nothing changed" cmp -s "$MD/env" "$MD/orig"
t "dialog: replaced on y, in place, export kept" 0 "*Changed: B_KEY (3 characters)*" md 'B_KEY\ny\nnew\n' 'add_secret "Name: "'
expect "dialog: order and comments survive" \
  [ "$(cat "$MD/env")" = "$(printf '# my comment\nA_KEY=one\nexport B_KEY=new\n\nC_KEY=three')" ]
for bad in '1KEY' 'A-B' 'A B' 'A;B' 'Ä'; do
  reset_env
  t "dialog: '$bad' is no variable name" 0 "*A name has letters, digits and _ only*" md "$bad\nx\n" 'add_secret "Name: " || true'
done
reset_env
t "dialog: an empty value is not saved" 0 "*An empty value is not saved.*" md 'NEW\n\n' 'add_secret "Name: " || true'
expect "dialog: and the file is as before" cmp -s "$MD/env" "$MD/orig"
printf 'PEM="line one\nline two"\n' > "$MD/env"
t "dialog: a value of several lines is left to the editor" 0 "*PEM has several lines*" md 'PEM\ny\n' 'add_secret "Name: " || true'
reset_env
long=$(awk 'BEGIN { for (i = 0; i < 5484; i++) printf "%c", 65 + i % 26 }')
t "dialog: a value of 5484 characters stays whole" 0 "*Added: LONG (5484 characters)*" md "LONG\n$long\n" 'add_secret "Name: "'
expect "dialog: and is in the file as typed" [ "$(sed -n 's/^LONG=//p' "$MD/env")" = "$long" ]
reset_env
md '' 'rewrite A_KEY' > /dev/null
expect "dialog: removing a secret keeps the other lines" \
  [ "$(cat "$MD/env")" = "$(printf '# my comment\nexport B_KEY="two words"\n\nC_KEY=three')" ]
printf '# my comment\nA_KEY=changed\nexport B_KEY="two words"\n\nD=4\n' > "$MD/env"
t "dialog: changes are counted by name" 0 "3 *D* *A_KEY* *C_KEY*" md '' 'changes; printf "%s %s %s %s" "$COUNT" "$ADDED" "$CHANGED" "$REMOVED"'
reset_env; echo '# more' >> "$MD/env"
t "dialog: a changed comment counts as a change" 0 "1 1" md '' 'changes; printf "%s %s" "$COUNT" "$OTHER"'
reset_env; printf 'x\n#### myapp-secrets-open: everything from this line down is NOT committed ####\nZ=below\n' >> "$MD/env"
t "dialog: lines below the marker are not listed" 0 "A_KEY B_KEY C_KEY " md '' 'names_of "$EDIT_FILE" | tr "\n" " "'
t "dialog: and stay where they are when a secret is added" 0 "*Added*" md 'Y\n1\n' 'add_secret "Name: "'
expect "dialog: the new secret is above the marker" line_before "$MD/env" '^Y=1$' '^#### '
reset_env; printf 'A_KEY=one\nexport B_KEY="two words"\nC_KEY=x\nE=5\n' > "$MD/run.env"
t "dialog: drift is found by name: new, other value, missing" 0 "new= E;other= C_KEY;missing=;" md '' 'drift_names; printf "new=%s;other=%s;missing=%s;" "$D_NEW" "$D_OTHER" "$D_MISSING"'
# the running .env can be replaced by the app's user: never read through a link
OTHER=$MD/other.env; printf 'OTHER_SECRET=made-up-other-value\nA_KEY=one\n' > "$OTHER"
printf 'A_KEY=one\n' > "$MD/plain.env"
t "plain copy: a plain file is copied" 0 "" md '' 'RUNNING_ENV=$MD/plain.env; ros_copy_running "$MD/snap"'
expect "plain copy: with all its lines" [ "$(cat "$MD/snap")" = 'A_KEY=one' ]
rm -f "$MD/snap"
t "plain copy: a file that is not there is 2" 2 "" md '' 'RUNNING_ENV=$MD/none.env; ros_copy_running "$MD/snap"'
mkdir -p "$MD/dir.env"
t "plain copy: a directory is refused" 1 "" md '' 'RUNNING_ENV=$MD/dir.env; ros_copy_running "$MD/snap"'
ln -sf "$OTHER" "$MD/link.env"
t "plain copy: a link is refused" 1 "" md '' 'RUNNING_ENV=$MD/link.env; ros_copy_running "$MD/snap"'
ln -sf "$MD/nowhere" "$MD/dangling.env"
t "plain copy: a link to nothing is refused too" 1 "" md '' 'RUNNING_ENV=$MD/dangling.env; ros_copy_running "$MD/snap"'
expect "plain copy: and nothing was written for them" [ ! -e "$MD/snap" ]
reset_env; ln -s "$OTHER" "$MD/run.env"
t "dialog: a link as the running .env: said in plain words, no drift" 0 "*The running .env is not a plain file. Nothing was read.*new=;other=;missing=;" md '' 'drift_names; printf "new=%s;other=%s;missing=%s;" "$D_NEW" "$D_OTHER" "$D_MISSING"'
t "dialog: and Keep has nothing to copy" 0 "*done*" md 'k\n' 'handle_drift; echo done'
expect "dialog: nothing of the other file reached the saved secrets" not_grep -F made-up-other-value "$MD/env"
expect "dialog: and the saved secrets are as they were" cmp -s "$MD/env" "$MD/orig"
# running_is_saved: a link to a file that equals the saved secrets is no proof
RS=$T/rs-bin; mkdir -p "$RS"
printf '#!/bin/sh\nexit 0\n' > "$RS/systemctl"; printf '#!/bin/sh\ncat "${3%%.enc}.plain"\n' > "$RS/systemd-creds"; chmod 755 "$RS/systemctl" "$RS/systemd-creds"
printf 'A_KEY=one\n' > "$MD/blob.plain"; : > "$MD/blob.enc"
rm -f "$MD/run.env"; cp "$MD/blob.plain" "$MD/run.env"
t "running_is_saved: a plain file with the saved lines is saved" 0 "" md '' 'PATH=$RS:$PATH; BLOB=$MD/blob.enc; running_is_saved'
rm -f "$MD/run.env"; ln -s "$MD/blob.plain" "$MD/run.env"
t "running_is_saved: a link to a file with the saved lines is no proof" 1 "" md '' 'PATH=$RS:$PATH; BLOB=$MD/blob.enc; running_is_saved'
t "running_is_saved: also when the edit folder is gone, as after a commit" 0 "" md '' 'rm -f "$MD/run.env"; cp "$MD/blob.plain" "$MD/run.env"; EDIT_FILE=$MD/gone/env; PATH=$RS:$PATH; BLOB=$MD/blob.enc; running_is_saved'
t "running_is_saved: a changed running file is not saved" 1 "" md '' 'printf "A_KEY=other\n" > "$MD/run.env"; PATH=$RS:$PATH; BLOB=$MD/blob.enc; running_is_saved'
# Keep: a quoted value over several lines is not joined from the new first line and the old rest
reset_env; rm -f "$MD/run.env"
printf 'A_KEY=one\nCERT="new1\nnew2"\nSIMPLE=changed\n' > "$MD/run.env"
printf 'A_KEY=one\nCERT="old1\nold2"\nSIMPLE=first\n' > "$MD/env"; cp "$MD/env" "$MD/orig"
t "dialog: Keep: a value over two lines is sent to the editor, not joined" 0 "*These have several lines, so they are not copied here: CERT*" md 'k\n' 'open_editor() { :; }; handle_drift'
expect "dialog: and a one-line change is kept all the same" grep -qx 'SIMPLE=changed' "$MD/env"
expect "dialog: and the saved two lines stay as they were" [ "$(sed '/^#### /,$d' "$MD/env" | sed -n '/^CERT=/,/^old2/p')" = "$(printf 'CERT="old1\nold2"')" ]
expect "dialog: no line above the marker holds the new start" [ "$(sed '/^#### /,$d' "$MD/env" | grep -c 'new1')" = 0 ]
expect "dialog: and the running lines are below the marker, for the editor" [ "$(sed -n '/^#### /,$p' "$MD/env" | grep -c 'new1')" = 1 ]
# a plain running value against saved lines that go on over two lines
reset_env; rm -f "$MD/run.env"; printf 'A_KEY=one\nCERT=plain\n' > "$MD/run.env"
printf 'A_KEY=one\nCERT="old1\nold2"\n' > "$MD/env"; cp "$MD/env" "$MD/orig"
t "dialog: Keep: saved lines over two lines are not cut by a one-line value" 0 "*These have several lines*CERT*" md 'k\n' 'open_editor() { :; }; handle_drift'
expect "dialog: and they are still two lines" grep -qx 'old2"' "$MD/env"
reset_env; rm -f "$MD/run.env"
t "dialog: one character is singular" 0 "*Added: ONE (1 character)*" md 'ONE\nx\n' 'add_secret "Name: "'
for v in sk_live_4eC39HqLjWZzp9aBcDeF AbCd1234 ABCDEFGHIJKLMNOPQRSTUVWXYZABCDEFGHIJKLMNO; do
  t "dialog: '$v' looks like a value: not taken without a y, not repeated" 1 "*looks like a value*" md "$v\n\n" 'add_secret "Name: "'
  expect "dialog: and it is not on the screen" not_grep -F "$v" "$T/out"
done
t "dialog: a y takes such a name after all" 0 "*Added: AbCd1234*" md 'AbCd1234\ny\nv1\n' 'add_secret "Name: "'
for v in API_KEY OPENAI_API_KEY_2 db_password S3_BUCKET myKey; do
  t "dialog: '$v' is a name, no question" 0 "*Added: $v*" md "$v\nv1\n" 'add_secret "Name: "'
  expect "dialog: $v was not asked about" not_grep -F 'looks like a value' "$T/out"
done
# a one-line value that starts with a quote, with a lone quote further down
for later in "OTHER=it's" 'say "hi' "# don't"; do
  printf '%s\n' "SQ='abc" 'DQ="abc' "$later" > "$MD/env"
  t "dialog: not several lines because of a later: $later" 0 "one one" md '' 'for n in SQ DQ; do value_in "$EDIT_FILE" $n; several_lines $n && printf "many " || printf "one "; done | sed "s/ $//"'
done
printf '%s\n' 'PEM="line one' 'MIIB==' 'last line" # end' > "$MD/env"
t "dialog: a value closed on a later line is several lines, a comment after it too" 0 "many" md '' 'value_in "$EDIT_FILE" PEM; several_lines PEM && printf many || printf one'
t "dialog: backspaces are applied" 0 "abd" md '' 'no_backspaces "abc$(printf "\177")d"'
VDOC=$REPO/documentation/VERIFYING-SAVED-BACKUP.md
expect "the chapter on checking names the command, not a long line" \
  sh -c "grep -qF 'sudo YOUR_APP-secrets-open' '$VDOC' && ! grep -q '^sudo bash -c' '$VDOC' && ! grep -rq 'secrets-check' '$REPO/README.md' '$REPO/documentation' '$REPO/ram-only-secrets-install.sh'"
grep "^sudo sh -c '.*-secrets-menu" "$REPO/documentation/COMPONENTS.md" | sed "s/^sudo sh -c '//; s/'\$//" |
  sed "s|/usr/local/sbin/YOUR_APP-secrets-menu|$T/menu.byhand|g" > "$T/byhand.sh"
( cd "$REPO" && sh "$T/byhand.sh" )
{ printf '#!/bin/sh\nset -eu\nAPP=YOUR_APP\n'
  sed -n '/^# --- values lib begin ---$/,/^# --- values lib end ---$/p' "$REPO/ram-only-secrets-install.sh"
  sed -n '/^# --- menu lib begin ---$/,/^# --- menu lib end ---$/p' "$REPO/ram-only-secrets-install.sh"
  printf 'menu_main\n'; } > "$T/menu.want"
expect "the documented by-hand command makes the installer's dialog" cmp "$T/menu.want" "$T/menu.byhand"
expect "and that file parses" sh -n "$T/menu.byhand"
rm -f "$SB/bin/id"

# one command for every change: no screen of the installer sends anyone to -commit
expect "no screen of the installer names -secrets-commit as a step of the user" \
  sh -c "! sed -n '/^# --- save block begin ---$/,/^# --- save block end ---$/p' '$REPO/ram-only-secrets-install.sh' | grep -qE 'secrets-commit|editor command'"

# INSTALLATION-AND-OPERATION.md Section 5.0 shows the final screen as printed.
awk '$0 == "<!-- final-screen: begin -->" {f=1; next} $0 == "<!-- final-screen: end -->" {f=0} f' \
  "$REPO/documentation/INSTALLATION-AND-OPERATION.md" | sed '1{/^```/d;}' | sed '${/^```/d;}' > "$T/screen.doc"
sb save.tty "$BLOB" "$ALL" > "$T/screen" 2>&1
sed -e "s|$SB/mid|/etc/machine-id|g" -e "s|$SB/credential.secret|/var/lib/systemd/credential.secret|g" "$T/screen" |
  # the clearing at the end is the terminal's business, not text
  sed "s/$(printf '\033')\\[[0-9;]*[A-Za-z]//g" |
  awk 'NR == 1 && $0 == "" { next } { print }' | sed 's/ *$//' > "$T/screen.norm"
expect "Section 5.0 shows the final screen as the installer prints it" cmp -s "$T/screen.norm" "$T/screen.doc"

echo "# Telegram notifications (notify/telegram.sh)"

NT=$REPO/notify/telegram.sh
NDOC=$REPO/documentation/NOTIFICATIONS.md
expect "notify/telegram.sh exists" [ -f "$NT" ]
expect "the installer points to the Telegram chapter" \
  grep -qF 'documentation/NOTIFICATIONS.md, Section 10' "$INSTALLER"
# A copy with its paths pointing into the fixture, and stand-ins for the tools
# that need root or the network. The curl stand-in records what it is given and
# answers from files; nothing is ever sent anywhere.
N=$T/tg
mkdir -p "$N/bin" "$N/drift.d" "$N/units"
sed -e "s|^ENV_FILE=.*|ENV_FILE=$N/env|" -e "s|^BIN=.*|BIN=$N/sender|" \
    -e "s|^HOOK_DIR=.*|HOOK_DIR=$N/drift.d|" -e "s|^HOOK=.*|HOOK=$N/drift.d/50-telegram|" \
    -e "s|^HOOK_OWNER=.*|HOOK_OWNER=$(id -u)|" -e "s|^UNIT_DIR=.*|UNIT_DIR=$N/units|" \
    -e "s|^CRED_DIR=.*|CRED_DIR=$N/cred|" -e "s|^RUN_DIR=.*|RUN_DIR=$N/run|" "$NT" > "$N/tg.sh"
cat > "$N/bin/curl" <<CURL_EOF
#!/bin/sh
for a in "\$@"; do printf '%s\n' "\$a"; done >> "$N/argv"
cat >> "$N/stdin"
cat "$N/reply" 2> /dev/null
exit \$(cat "$N/status" 2> /dev/null || echo 0)
CURL_EOF
printf '#!/bin/sh\n[ "$1" = -u ] && [ -z "${2:-}" ] && { echo 0; exit; }\n[ "$1" = -gn ] && echo "$2"\nexit 0\n' > "$N/bin/id"
printf '#!/bin/sh\necho myserver\n' > "$N/bin/hostname"
printf '#!/bin/sh\nwhile [ "$1" != -- ]; do shift; done\nshift\nexec "$@"\n' > "$N/bin/setpriv"
# getent: the account install makes once useradd ran; "account-line" overrides it.
printf '#!/bin/sh\n[ "$1" = passwd ] || { [ -e "%s/group-only" ]; exit; }\nif [ -e "%s/account-line" ]; then cat "%s/account-line"; elif grep -qx "$2" "%s/user-exists" 2> /dev/null; then echo "$2:x:999:999::/nonexistent:/usr/sbin/nologin"; else exit 2; fi\n' "$N" "$N" "$N" "$N" > "$N/bin/getent"
# useradd: remembers the name, its last argument, as an existing user
printf '#!/bin/sh\necho "$*" >> "%s/useradd"\nfor a in "$@"; do :; done\necho "$a" >> "%s/user-exists"\n' "$N" "$N" > "$N/bin/useradd"
cat > "$N/bin/install" <<'INSTALL_EOF'
#!/bin/sh
dir=0 from= to=
while [ $# -gt 0 ]; do
  case $1 in -d) dir=1; shift ;; -m | -o | -g) shift 2 ;; *) from=$to to=$1; shift ;; esac
done
if [ "$dir" = 1 ]; then mkdir -p "$to"; else cp "$from" "$to" && chmod 755 "$to"; fi
INSTALL_EOF
printf '#!/bin/sh\nexit 0\n' > "$N/bin/chown"
chmod 755 "$N/bin/"*
TOK=123456789:TEST-token_not-real
tg_env() { printf 'GUARDIAN_BOT_TOKEN=%s\nGUARDIAN_CHAT_ID=4242\n' "$TOK" > "$N/env"; }
tg_reset() { rm -f "$N/argv" "$N/stdin" "$N/reply" "$N/status"; tg_env; printf '{"ok":true,"result":{}}' > "$N/reply"; }
tg() { PATH=$N/bin:$PATH sh "$N/tg.sh" "$@"; }
tg_calls() { grep -c '^-K$' "$N/argv" 2> /dev/null || true; }

# install
rm -f "$N/useradd" "$N/user-exists"
t "telegram install: succeeds and names both next steps" 0 "*installed $N/sender and the hook*chat-id*ram-only-secrets-install.sh guardian guardian*" tg install
expect "telegram install: makes the user without a login" \
  [ "$(cat "$N/useradd")" = '--system --user-group --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin --comment ram-only-secrets notifier guardian' ]
expect "telegram install: the hook hands its arguments to the sender as the unprivileged user" \
  grep -qxF "exec setpriv --reuid=guardian --regid=guardian --init-groups --no-new-privs -- $N/sender send \"\$@\"" "$N/drift.d/50-telegram"
tg install > /dev/null 2>&1
expect "telegram install: a second run makes no second user" [ "$(grep -c . "$N/useradd")" = 1 ]
: > "$N/drift.d/60-other"; chmod 755 "$N/drift.d/60-other"
t "telegram install: says when another hook would send too" 0 "*60-other gets the reports too*" tg install
rm -f "$N/drift.d/60-other"

# dry run and message texts
tg_reset
t "telegram test --dry-run: prints a clearly marked test message, sends nothing" 0 "TEST from server myserver*nothing was sent*" tg test --dry-run
expect "telegram test --dry-run: curl was not called" [ ! -e "$N/argv" ]
tg send --dry-run drift myapp NEW_KEY "B_KEY C_KEY" "" > "$T/msg-drift"
tg send --dry-run resolved myapp "" "" "" > "$T/msg-resolved"
tg send --dry-run error myapp "" "" "" > "$T/msg-error"
tg send --dry-run test guardian "" "" "" > "$T/msg-test"
printf '%s\n' 'Your secrets changed on server myserver, app myapp' 'The running .env no longer matches your saved secrets.' \
  'New: NEW_KEY' 'Other value: B_KEY, C_KEY' 'Missing: -' 'Names only, no values.' 'What to do on myserver:' \
  'sudo myapp-secrets-open' 'telegram: dry run: nothing was sent' > "$T/msg-drift.want"
expect "telegram: the drift message names server, app, names and both commands" cmp -s "$T/msg-drift.want" "$T/msg-drift"
for ev in drift resolved error test; do
  awk -v b="<!-- message-$ev: begin -->" -v e="<!-- message-$ev: end -->" \
    '$0 == b {f=1; next} $0 == e {f=0} f' "$NDOC" | sed '1{/^```/d;}' | sed '${/^```/d;}' > "$T/msg-$ev.doc"
  sed '$d' "$T/msg-$ev" > "$T/msg-$ev.body"
  expect "NOTIFICATIONS.md shows the $ev message as sent" cmp -s "$T/msg-$ev.body" "$T/msg-$ev.doc"
done

# sending
tg_reset
t "telegram send: accepted" 0 "*Telegram accepted the message (drift, myapp)*" tg send drift myapp NEW_KEY "" ""
expect "telegram send: the token is in no argument of curl" not_grep -F "$TOK" "$N/argv"
expect "telegram send: the token goes to curl on standard input" grep -qF "url = \"https://api.telegram.org/bot$TOK/sendMessage\"" "$N/stdin"
expect "telegram send: chat ID and text are sent" \
  [ "$(grep -c -e '^data = "chat_id=4242"$' -e '^data-urlencode = "text=Your secrets changed on server myserver, app myapp' "$N/stdin")" = 2 ]
expect "telegram send: the token is not printed" not_grep -F "$TOK" "$T/out"
expect "telegram: the script keeps the token out of core dumps before it reads it" \
  line_before "$NT" 'coredump_filter; fi$' '^  tok=[$][(]valn GUARDIAN_BOT_TOKEN WAECHTER_BOT_TOKEN[)]'
expect "telegram send: curl reads no .curlrc and retries within the hook's limit" \
  [ "$(grep -c -x -e '-q' -e '--retry-all-errors' -e '--retry-max-time' "$N/argv")" = 3 ]
tg_reset
PATH=$N/bin:$PATH sh "$N/drift.d/50-telegram" drift myapp NEW_KEY "" "" > "$T/out" 2>&1
expect "telegram hook: a drift report reaches curl once" [ "$(tg_calls)" = 1 ]

# refused input: nothing is escaped, nothing is sent
tg_reset
# shellcheck disable=SC2016
for bad in 'A;rm' 'A$(id)' 'A"B' 'A-B' 'A
B'; do
  t "telegram send: refuses a name list with unexpected characters ($(printf '%s' "$bad" | tr '\n' ' '))" 2 "*refused*" tg send drift myapp "$bad" "" ""
done
t "telegram send: refuses an app name with a space" 2 "*refused: an app name*" tg send drift 'my app' A "" ""
t "telegram send: refuses an unknown event" 2 "*refused: unknown event*" tg send boom myapp "" "" ""
expect "telegram send: none of the refused reports reached curl" [ ! -e "$N/argv" ]
printf 'GUARDIAN_BOT_TOKEN=1:a"url=evil\nGUARDIAN_CHAT_ID=4242\n' > "$N/env"
t "telegram send: refuses a token with other characters, without printing it" 3 "!*evil*" tg send drift myapp A "" ""
printf 'GUARDIAN_BOT_TOKEN=%s\nGUARDIAN_CHAT_ID=42" x\n' "$TOK" > "$N/env"
t "telegram send: refuses a chat ID with other characters" 3 "*GUARDIAN_CHAT_ID*not a chat ID*" tg send drift myapp A "" ""
printf 'GUARDIAN_CHAT_ID=4242\n' > "$N/env"
t "telegram send: says when the token is missing" 3 "*GUARDIAN_BOT_TOKEN*missing*" tg send drift myapp A "" ""
# the names inside the blob: new ones, old ones of an earlier version, both (the new win)
chat_used() { grep -c -F "chat_id=$1" "$N/stdin" 2> /dev/null || true; }
tg_reset
printf 'WAECHTER_BOT_TOKEN=%s\nWAECHTER_CHAT_ID=4242\n' "$TOK" > "$N/env"
t "telegram names: a blob with the old names only still sends" 0 "*accepted*" tg send test myapp "" "" ""
expect "telegram names: to the chat of the old name" [ "$(chat_used 4242)" -ge 1 ]
tg_reset
printf 'GUARDIAN_BOT_TOKEN=%s\nGUARDIAN_CHAT_ID=4242\n' "$TOK" > "$N/env"
t "telegram names: a blob with the new names only sends" 0 "*accepted*" tg send test myapp "" "" ""
expect "telegram names: to the chat of the new name" [ "$(chat_used 4242)" -ge 1 ]
tg_reset
printf 'WAECHTER_BOT_TOKEN=1:old-token_not-real\nWAECHTER_CHAT_ID=222\nGUARDIAN_BOT_TOKEN=%s\nGUARDIAN_CHAT_ID=111\n' "$TOK" > "$N/env"
t "telegram names: with both, the sender works" 0 "*accepted*" tg send test myapp "" "" ""
expect "telegram names: with both, the new chat ID wins" [ "$(chat_used 111)" -ge 1 ]
expect "telegram names: and the old chat ID is not used" [ "$(chat_used 222)" = 0 ]
expect "telegram names: the token of the old name is not used either" not_grep -F "old-token_not-real" "$N/stdin"
tg_reset
printf 'WAECHTER_BOT_TOKEN=%s\nGUARDIAN_CHAT_ID=111\n' "$TOK" > "$N/env"
t "telegram names: one new and one old name mix" 0 "*accepted*" tg send test myapp "" "" ""
rm -f "$N/argv" "$N/stdin"
rm -f "$N/env"
t "telegram send: says when the instance is not there" 3 "*cannot read*guardian-secrets.service*" tg send drift myapp A "" ""
expect "telegram send: nothing was sent without a usable token" [ ! -e "$N/argv" ]

tg_reset
long=$(awk 'BEGIN { for (i = 0; i < 700; i++) printf "NAME_%d ", i }')
t "telegram send: a very long list is cut to what Telegram takes" 0 "*accepted*" tg send drift myapp "$long" "" ""
expect "telegram send: the cut list says where the rest is" grep -q 'all names: see the journal' "$N/stdin"
expect "telegram send: the steps after a cut list still arrive" grep -q 'sudo myapp-secrets-open"$' "$N/stdin"
expect "telegram send: the cut message stays under 4096 characters" \
  [ "$(grep '^data-urlencode' "$N/stdin" | wc -c)" -lt 4096 ]

# each failure in words, and the report stays in the journal
tg_fail() { # STATUS REPLY PATTERN NAME
  tg_reset
  printf '%s' "$1" > "$N/status"
  printf '%s' "$2" > "$N/reply"
  t "telegram: $4" 1 "*Telegram NOT sent: $3*in the journal only*" tg send drift myapp NEW_KEY "" ""
  expect "telegram: $4 -- the token is not printed" not_grep -F "$TOK" "$T/out"
}
tg_fail 0 '{"ok":false,"error_code":401,"description":"Unauthorized"}' "the bot token is wrong or was revoked" "wrong token (401)"
tg_fail 0 '{"ok":false,"error_code":404,"description":"Not Found"}' "the bot token is wrong (HTTP 404)" "wrong token (404)"
tg_fail 0 '{"ok":false,"error_code":400,"description":"Bad Request: chat not found"}' "the chat ID is wrong" "wrong chat ID"
tg_fail 0 "{\"ok\":false,\"error_code\":403,\"description\":\"Forbidden: bot can't initiate conversation with a user\"}" "open your bot in Telegram and press Start" "bot never started"
tg_fail 0 '{"ok":false,"error_code":403,"description":"Forbidden: bot was blocked by the user"}' "you blocked the bot" "bot blocked"
tg_fail 0 '{"ok":false,"error_code":403,"description":"Forbidden: bot is not a member of the channel chat"}' "the bot is not in that group or channel" "not in the channel"
tg_fail 0 '{"ok":false,"error_code":429,"description":"Too Many Requests: retry after 5"}' "too many messages" "too many messages"
tg_fail 0 '{"ok":false,"error_code":500,"description":"Internal <b>\"error\""}' "Telegram refused (HTTP 500): Internal b" "another error, plain characters only"
tg_fail 0 'garbage' "Telegram's answer could not be read" "an unreadable answer"
tg_fail 6 '' "no network*(DNS)" "no DNS"
tg_fail 7 '' "no network*cannot be reached" "no connection"
tg_fail 28 '' "no network*did not answer" "time-out"
tg_fail 60 '' "the secure connection*failed" "certificate problem"
tg_fail 2 '' "curl failed with exit status 2" "another curl failure"

# chat IDs, read with the token on standard input
tg_reset
printf '{"ok":true,"result":[{"update_id":1,"message":{"chat":{"id":4242,"type":"private"},"text":"hi"}},{"update_id":2,"channel_post":{"chat":{"id":-100777,"type":"channel"}}},{"update_id":3,"message":{"chat":{"id":4242,"type":"private"}}}]}' > "$N/reply"
# before the instance exists, the token is typed at a prompt, never stored
rm -f "$N/env" "$N/argv" "$N/stdin"
tg_ask() { printf '%s\n' "$1" | tg chat-id-read; }
t "telegram chat-id without instance: asks for the token and lists the chats" 0 "*Paste the bot token*4242*" tg_ask "$TOK"
expect "telegram chat-id without instance: the pasted token is in no argument" not_grep -F "$TOK" "$N/argv"
expect "telegram chat-id without instance: the pasted token is not printed" not_grep -F "$TOK" "$T/out"
expect "telegram chat-id without instance: stores nothing" [ ! -e "$N/env" ]
t "telegram chat-id without instance: refuses what is no token" 3 "*you pasted*is not a bot token*" tg_ask 'x"y'
expect "telegram chat-id: hides the typing and restores the exact terminal state" \
  sh -c "grep -qF 'rh_tty=\$(stty -g' '$NT' && grep -qF 'stty -echo' '$NT' && grep -qF 'trap '\\''stty \"\$rh_tty\"'\\'' EXIT' '$NT'"
expect "telegram install: the sender is replaced by a new file, never written in place" \
  sh -c "grep -qF 'mv -f \"\$BIN.new\" \"\$BIN\"' '$NT' && ! grep -qF 'cat \"\$BIN.new\" > \"\$BIN\"' '$NT' && grep -qF 'rm -f \"\$BIN.new\"' '$NT'"
t "telegram install: from a pipe it refuses, with one plain sentence" 3 "*Could not read this script*not from a pipe*" sh -c 'sh -s install < "$1"' _ "$NT"
expect "telegram install: and the shell was not copied anywhere" [ ! -e /usr/local/sbin/ram-only-secrets-telegram.sh ]
expect "installer: the core-dump filter is set at the start, before any answer is read" \
  line_before "$INSTALLER" '^if \[ -e "/proc/[$][$]/coredump_filter" \]; then echo 0 > "/proc/[$][$]/coredump_filter"; fi$' '^read -r PM_CHOSEN$'
expect "telegram chat-id: and no stty at all where stty fails" \
  sh -c "grep -qF 'if [ -t 0 ] && rh_tty=' '$NT'"
tg_env
t "telegram chat-id: lists each chat ID once" 0 "*GUARDIAN_CHAT_ID*-100777 (channel)
4242 (private)" tg chat-id-read
expect "telegram chat-id: the token is in no argument" not_grep -F "$TOK" "$N/argv"
printf '{"ok":true,"result":[]}' > "$N/reply"
t "telegram chat-id: says to write to the bot first" 1 "*no messages yet*24 hours*" tg chat-id-read
printf '{"ok":false,"error_code":409,"description":"Conflict: webhook is active"}' > "$N/reply"
t "telegram chat-id: explains a webhook" 1 "*webhook*" tg chat-id-read

# The real path and the hook's ownership rules need GNU stat and find.
if [ "$(uname -s)" = Linux ]; then
  tg_reset
  t "telegram test: hook, user, token, accepted" 0 "*note: no app on this server has a watcher*Telegram accepted the message (test, guardian)*" tg test
  expect "telegram test: the message is marked as a test" grep -qF 'text=TEST from server myserver' "$N/stdin"
  : > "$N/units/guardian-secrets-drift.path"
  t "telegram test: the token instance's own drift check does not count" 0 "*note: no app on this server has a watcher*" tg test
  : > "$N/units/myapp-secrets-drift.path"
  t "telegram test: no note once an app has a drift check" 0 "!*note: no app*" tg test
  tg_reset
  printf '{"ok":false,"error_code":401,"description":"Unauthorized"}' > "$N/reply"
  t "telegram test: a failure ends with status 1 and says why" 1 "*NOT sent: the bot token is wrong*" tg test
  chmod 777 "$N/drift.d/50-telegram"
  t "telegram test: says when others can write the hook" 3 "*not owned by root, or others can write*" tg test
  chmod 750 "$N/drift.d/50-telegram"
  chmod 777 "$N/drift.d"
  t "telegram test: says when others can write the hook directory" 3 "*others can write*skip the hook*" tg test
  chmod 755 "$N/drift.d"
  chmod 640 "$N/drift.d/50-telegram"
  t "telegram test: says when the hook is not executable" 3 "*not executable*" tg test
  chmod 750 "$N/drift.d/50-telegram"
  # A failing send does not stop the other hooks of the drift check.
  DX=$T/drift-fx
  cp "$N/drift.d/50-telegram" "$DX/hooks/10-telegram"
  chmod 755 "$DX/hooks/10-telegram"
  tg_reset
  printf '6' > "$N/status"
  cp "$DX/blob.plain" "$DX/running.env"
  printf 'TG_NEW=1\n' >> "$DX/running.env"
  : > "$DX/calls"
  rm -f "$DX/state/myapp"
  tg_drift() { PATH=$DX/bin:$N/bin:$PATH sh "$DX/drift"; }
  t "telegram: a failed send is logged, the drift check goes on" 0 "*Telegram NOT sent*hook *10-telegram failed*" tg_drift
  expect "telegram: the hook after the failed one still ran" [ "$(sed 's/ *$//' "$DX/calls")" = "drift myapp TG_NEW" ]
  rm -f "$DX/hooks/10-telegram"
else
  skipped "telegram test command and drift fixture" "needs Linux stat, find -perm and coreutils"
fi

t "telegram remove: removes the hook and the sender" 0 "*journal only*Section 10.7*" tg remove
expect "telegram remove: hook and sender are gone" [ ! -e "$N/drift.d/50-telegram" ]

# NOTIFICATIONS.md links the script instead of printing a second copy of it.
expect "NOTIFICATIONS.md links notify/telegram.sh" grep -qF '(../notify/telegram.sh)' "$NDOC"
expect "NOTIFICATIONS.md holds no copy of the script" not_grep -x '#!/bin/sh' "$NDOC"

# the instance name is chosen at install time
rm -f "$N/useradd" "$N/user-exists"
t "telegram install NAME: succeeds with another instance name" 0 "*user mybot*" tg install mybot
expect "telegram install NAME: makes that user" grep -q -- ' mybot$' "$N/useradd"
expect "telegram install NAME: the installed sender reads that instance" grep -qx 'APP=mybot' "$N/sender"
expect "telegram install NAME: the hook runs as that user" grep -qF -- '--reuid=mybot --regid=mybot' "$N/drift.d/50-telegram"
for bad in 'My' 'a b' '-x' 'a;b' 'a.b'; do
  t "telegram install NAME: refuses '$bad'" 2 "*refused*" tg install "$bad"
done
expect "telegram: the default instance is guardian" grep -qx 'APP=guardian' "$NT"
rm -f "$N/drift.d/50-telegram" "$N/sender" "$N/useradd" "$N/user-exists"

# find-chat: what the installer's guide uses. Token on stdin, IDs alone on stdout.
tg_reset
rm -f "$N/env"
printf '{"ok":true,"result":[{"message":{"chat":{"id":4242,"type":"private"}}},{"channel_post":{"chat":{"id":-100777}}}]}' > "$N/reply"
tg_find() { printf '%s\n' "$1" | tg find-chat 2> "$N/err"; }
t "telegram find-chat: prints only the chats" 0 "-100777
4242 (private)" tg_find "$TOK"
expect "telegram find-chat: the token is in no argument" not_grep -F "$TOK" "$N/argv"
printf '{"ok":true,"result":[]}' > "$N/reply"
t "telegram find-chat: no message yet is status 1, nothing printed" 1 "" tg_find "$TOK"
printf '{"ok":false,"error_code":401,"description":"Unauthorized"}' > "$N/reply"
t "telegram find-chat: a wrong token is status 4" 4 "" tg_find "$TOK"
expect "telegram find-chat: and says so" grep -q 'the bot token is wrong' "$N/err"
printf 6 > "$N/status"
t "telegram find-chat: no network is status 2" 2 "" tg_find "$TOK"
rm -f "$N/status"
t "telegram find-chat: what is no token is status 3" 3 "" tg_find 'x"y'

printf '{"ok":true,"result":[{"message":{"chat":{"id":4242,"first_name":"Anna","username":"anna_x","type":"private"}}},{"message":{"chat":{"id":-9,"title":"Ops \\"team\\"","type":"group"}}}]}' > "$N/reply"
t "telegram find-chat: a chat is shown with its name" 0 "-9 (group, Ops )
4242 (private, Anna, @anna_x)" tg_find "$TOK"

# the account that may hold the bot token
rm -f "$N/account-line" "$N/user-exists" "$N/group-only"
t "telegram account: a free name is fine" 0 "" tg account newname
: > "$N/group-only"
t "telegram account: a group of that name is status 2" 2 "" tg account users
rm -f "$N/group-only"
for line in 'root:x:0:0:root:/root:/bin/bash' 'u:x:1001:1001::/home/u:/usr/sbin/nologin' \
            'u:x:998:998::/nonexistent:/bin/sh' 'u:x:33:33::/:/usr/sbin/nologin'; do
  printf '%s\n' "$line" > "$N/account-line"
  t "telegram account: refuses $line" 1 "" tg account u
  t "telegram install: refuses it too ($line)" 3 "*account of its own*" tg install u
done
# an account of the right shape is taken only if it was made for this
printf 'www-data:x:33:33:www-data:/nonexistent:/usr/sbin/nologin\n' > "$N/account-line"
t "telegram account: refuses a distribution's account of the same shape" 1 "" tg account www-data
printf 'guardian:x:998:998::/nonexistent:/usr/sbin/nologin\n' > "$N/account-line"
t "telegram account: takes guardian as other tools make it" 0 "" tg account guardian
printf 'mybot:x:998:998:ram-only-secrets notifier:/nonexistent:/usr/sbin/nologin\n' > "$N/account-line"
t "telegram account: takes an account this sender made" 0 "" tg account mybot
printf 'own:x:998:998::/home/own:/usr/sbin/nologin\n' > "$N/account-line"
t "telegram account: refuses another account without an instance" 1 "" tg account own
mkdir -p "$N/cred"; : > "$N/cred/own-env"
t "telegram account: takes one that has an instance of this pipeline" 0 "" tg account own
rm -rf "$N/cred" "$N/account-line"

# what was changed by hand, or points to another notifier, is not overwritten
rm -f "$N/useradd" "$N/user-exists" "$N/sender" "$N/drift.d/50-telegram"
tg install > /dev/null 2>&1
t "telegram install: a second run over its own files is fine" 0 "*installed*" tg install
echo '# mine' >> "$N/drift.d/50-telegram"; echo '# mine' >> "$N/sender"
t "telegram install: a changed sender and hook are left alone" 5 "*not changed: *sender and *50-telegram*--replace*" tg install
expect "telegram install: they are still the changed ones" [ "$(cat "$N/sender" "$N/drift.d/50-telegram" | grep -c '^# mine$')" = 2 ]
t "telegram install --check: says the same, changes nothing" 5 "*not changed*" tg install guardian --check
expect "telegram install --check: still the changed ones" [ "$(cat "$N/sender" "$N/drift.d/50-telegram" | grep -c '^# mine$')" = 2 ]
rm -f "$N/useradd" "$N/user-exists"
t "telegram install --check: a free name and no difference is fine" 0 "" sh -c "rm -f '$N/sender' '$N/drift.d/50-telegram'; PATH='$N/bin':\$PATH sh '$N/tg.sh' install other --check"
expect "telegram install --check: makes no user and no file" [ ! -e "$N/useradd" ] && [ ! -e "$N/sender" ]
tg install > /dev/null 2>&1; echo '# mine' >> "$N/drift.d/50-telegram"; echo '# mine' >> "$N/sender"
t "telegram install --replace: overwrites them" 0 "*installed*" tg install guardian --replace
t "telegram install: another name says where reports go now, and leaves it" 5 '*go to the notifier "guardian" at the moment, not to "other"*' tg install other
expect "telegram install: the hook still runs as guardian" grep -qF -- '--reuid=guardian ' "$N/drift.d/50-telegram"
rm -f "$N/drift.d/50-telegram" "$N/sender" "$N/useradd" "$N/user-exists"

# The installer is one file: it carries the sender, unchanged.
awk '/<<.SENDER_EOF.$/ {f=1; next} /^SENDER_EOF$/ {f=0} f' "$INSTALLER" > "$T/sender.embedded"
expect "the installer carries notify/telegram.sh unchanged" cmp -s "$NT" "$T/sender.embedded"

echo "# recovery: the checks on what is pasted"

awk '/^# --- recovery lib begin ---$/ {f=1} f {print} /^# --- recovery lib end ---$/ {exit}' "$INSTALLER" > "$T/rec.sh"
expect "installer has a recovery block" grep -q '^explain_decrypt() {$' "$T/rec.sh"
RC=$T/rec; mkdir -p "$RC"
# shellcheck disable=SC1091
rec() { ( . "$T/rec.sh"; "$@" ); }
head -c 4112 /dev/urandom > "$RC/key.bin"
KEYLINE=$(base64 < "$RC/key.bin" | tr -d '\n')
expect "a saved key line has 5484 characters" [ "${#KEYLINE}" = 5484 ]
t "recovery: a whole key is accepted" 0 "" rec key_decode "$KEYLINE" "$RC/out"
expect "recovery: and decoded byte for byte" cmp -s "$RC/key.bin" "$RC/out"
rm -f "$RC/out"
t "recovery: a cut key is named with both lengths" 1 "*not the whole key*4095 characters*5484*" rec key_decode "$(printf %s "$KEYLINE" | cut -c1-4095)" "$RC/out"
expect "recovery: nothing is left from a refused key" [ ! -e "$RC/out" ]
t "recovery: what is not base64 is refused" 1 "*not the saved key line*" rec key_decode "$(printf '%5484s' x | tr ' ' '!')" "$RC/out"
t "recovery: a blob decodes" 0 "" rec blob_decode "$(printf 'made-up' | base64)" "$RC/blob"
t "recovery: a damaged blob line is refused" 1 "*not the whole blob*" rec blob_decode 'abc!def' "$RC/blob"
t "recovery: a machine ID of 32 hex characters" 0 "" rec mid_ok 0123456789abcdef0123456789abcdef
for bad in 0123456789abcdef0123456789abcde 0123456789abcdef0123456789abcdef0 0123456789ABCDEF0123456789abcdef 0123456789abcdef0123456789abcdeg ''; do
  t "recovery: not a machine ID: '$bad'" 1 "" rec mid_ok "$bad"
done
# explain_decrypt APP ERRFILE KEYCOPY
: > "$RC/keycopy"
echo "Failed to determine local credential key: No such file or directory" > "$RC/err"
t "recovery: a deleted key copy means key and machine ID do not fit" 10 "*do not belong together*OLD server*" rec explain_decrypt myapp "$RC/err" "$RC/gone"
echo "Embedded credential name 'app1-env' does not match filename 'nope-env', refusing." > "$RC/err"
t "recovery: a wrong app name is answered with the right one" 12 '*for the app "app1", not "nope"*' rec explain_decrypt nope "$RC/err" "$RC/keycopy"
echo "Encrypted file too short." > "$RC/err"
t "recovery: a cut blob" 13 "*not the whole blob*" rec explain_decrypt myapp "$RC/err" "$RC/keycopy"
echo "Decryption failed (incorrect key?): error:00000000" > "$RC/err"
t "recovery: a wrong key, with the manual way" 11 "*does not open with this key*DISASTER-RECOVERY.md*" rec explain_decrypt myapp "$RC/err" "$RC/keycopy"

echo "Decryption failed: x" > "$RC/err"
t "recovery: an unknown answer of systemd is shown" 11 "*systemd says: Decryption failed: x*" rec explain_decrypt myapp "$RC/err" "$RC/keycopy"
for e in 'unshare: unshare failed: Operation not permitted' 'mount: /etc/machine-id: permission denied.'; do
  echo "$e" > "$RC/err"
  t "recovery: a failed mount is not blamed on the values ($e)" 14 "*Nothing is wrong with your values*DISASTER-RECOVERY.md*" rec explain_decrypt myapp "$RC/err" "$RC/keycopy"
done

# The one command that opens an old blob: the old machine ID laid over
# /etc/machine-id in a private mount namespace, the key named to systemd.
awk '/^old_decrypt[(][)] [{]/ {f=1} f {print} f && /^}$/ {exit}' "$INSTALLER" > "$RC/dec.sh"
mkdir -p "$RC/bin" "$RC/dir"; : > "$RC/dir/key.saved"
printf '#!/bin/sh\nprintf "%%s\\n" "$@" > "%s/args"\n' "$RC" > "$RC/bin/unshare"; chmod 755 "$RC/bin/unshare"
# shellcheck disable=SC1091,SC2034 # cut out of the installer above
( REC_DIR=$RC/dir; PATH=$RC/bin:$PATH; . "$RC/dec.sh"; old_decrypt myapp )
printf '%s\n' -m sh -c 'mount --bind "$1" /etc/machine-id && SYSTEMD_CREDENTIAL_SECRET="$2" exec systemd-creds decrypt --name="$3" "$4" "$5"' \
  recover "$RC/dir/mid" "$RC/dir/key" myapp-env "$RC/dir/blob" "$RC/dir/plain" > "$RC/args.want"
expect "recovery: old blobs are opened with the old machine ID and key, for one command only" cmp -s "$RC/args.want" "$RC/args"

echo "# final screen with several instances"

cp "$SB/etc/myapp-env" "$SB/etc/guardian-env"
sb2() {
  rm -rf "$SB/work" "$SB/args"; mkdir -p "$SB/work"
  printf '%b' "$1" | (cd "$SB/work" && env PATH="$SB/bin" HOME="$SB/work" TMPDIR="$SB/work" NOTIFY_NAME=guardian SB_RECOVERED="${2:-}" \
    "$SB_SH" -c ". '$T/save.tty'; save_block '$SB/etc/myapp-env' myapp myuser '$SB/etc/guardian-env' guardian guardian; not_finished")
}
t "final screen: key once, then one block per instance with its commands" 0 \
  "*1) Secret Encrypting Key*2) Credstore blob*myapp -- the app's secrets*SAVE THIS LINE, the Credstore blob of myapp:*guardian -- your Telegram bot token and chat ID*SAVE THIS LINE, the Credstore blob of guardian:*3) Machine ID*4) To change a value later*myapp -- the app's secrets:*sudo myapp-secrets-open*guardian -- your Telegram bot token and chat ID:*sudo guardian-secrets-open*To restore myapp (user myuser) and guardian (user guardian) on a new server*" \
  sb2 "y\n$KEY_B64\n$BLOB_B64\n$BLOB_B64\n$MIDV\n"
expect "final screen: the key is shown once" [ "$(grep -cF "$KEY_B64" "$T/out")" = 1 ]
expect "final screen: all confirmed, no NOT FINISHED" not_grep -F 'NOT FINISHED' "$T/out"
sb1n() { rm -rf "$SB/work"; mkdir -p "$SB/work"; printf '\n\n\n' | (cd "$SB/work" && env PATH="$SB/bin" HOME="$SB/work" TMPDIR="$SB/work" NOTIFY_NAME=guardian \
    "$SB_SH" -c ". '$T/save.tty'; save_block '$SB/etc/guardian-env' guardian guardian"); }
t "final screen: the notifier alone says what its commands are for" 0 "*4) To change a value later*guardian -- your Telegram bot token and chat ID:*sudo guardian-secrets-open*" sb1n
t "final screen: not after a recovery, no 'NEW' notice" 0 "!*These values are NEW*" sb2 '\n\n\n\n\n\n'
t "final screen: after a recovery it says the values are new" 0 "*These values are NEW*old server is gone*" sb2 '\n\n\n\n\n\n' 1

echo "# syntax and lint"

for s in sh dash bash ksh; do
  if command -v "$s" >/dev/null 2>&1; then
    for f in "$INSTALLER" "$HERE/run.sh" "$HERE/docker.sh" "$HERE/podman.sh" "$WS" "$NT" "$T/guard" "$T/open" "$T/commit"; do
      expect "$s -n ${f##*/}" "$s" -n "$f"
    done
  else
    skipped "$s -n" "$s not installed"
  fi
done
if command -v shellcheck >/dev/null 2>&1; then
  for f in "$INSTALLER" "$HERE/run.sh" "$HERE/docker.sh" "$HERE/podman.sh" "$WS" "$NT" "$T/guard" "$T/open" "$T/commit"; do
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
