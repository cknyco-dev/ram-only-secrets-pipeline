## 5. Installation and operation

### 5.0 Fast path: `ram-only-secrets-install.sh`

The prerequisites and the one-time setup below are automated end to end by
`ram-only-secrets-install.sh`, shipped alongside this document. It performs
every check and every step described there — including generating
the swap guard ([COMPONENTS.md, the swap guard](COMPONENTS.md#45-the-swap-guard-one-check-used-everywhere)), both helper scripts ([COMPONENTS.md, the helper scripts](COMPONENTS.md#44-the-helper-scripts--the-actual-files-not-just-a-description)), the
drift check ([COMPONENTS.md, the drift check](COMPONENTS.md#46-the-drift-check-noticing-what-changed-the-running-env)) and the systemd unit ([COMPONENTS.md, the decrypt-at-boot unit](COMPONENTS.md#42-the-decrypt-at-boot-unit)) itself, with
your app name/user/UID substituted in automatically. It stops only to ask
you: your choices, and your secret values, one at a time. A value is not shown
while you type it.

**Without arguments it is a guide** (`sudo ./ram-only-secrets-install.sh`). It
asks what to do: a new installation (app, user, and whether drift reports go to
Telegram as well, [NOTIFICATIONS.md](NOTIFICATIONS.md)), Telegram reports for a host
that is already set up, or recovery from saved values on a new server
([DISASTER-RECOVERY.md](DISASTER-RECOVERY.md#80-with-the-key--let-the-installer-do-it-start-here)). With the app and its user as arguments it
installs that one app without the questions:

```bash
chmod +x ram-only-secrets-install.sh
sudo ./ram-only-secrets-install.sh YOUR_APP YOUR_APP_USER
# UID is auto-detected from YOUR_APP_USER; pass it as a 3rd argument only
# if that lookup fails for some reason.
# YOUR_APP: lowercase letters, digits, '-' and '_' (at most 64 characters).
# YOUR_APP_USER: letters, digits, '.', '-' and '_' (at most 32). Both end up
# verbatim in generated scripts and the systemd unit, so the installer
# refuses anything else.
```

**What the questions look like.** For each secret it asks for a name (letters,
digits and `_`, not starting with a digit) and then the value, which is not
shown while you type or paste it. A value must be one line; for several lines use
choice **e** of `YOUR_APP-secrets-open` later.

```text
Type your secrets one by one. A value is not shown while you type or paste it.
Name of your first secret (for example API_KEY): API_KEY
Value (not shown):
Added: API_KEY (32 characters)
Another one? [y/N]
```

**Read the script before you run it as root** — it's a genuinely small,
plain shell file, not a black box, and "trust a script you haven't read"
isn't a habit worth starting for anything that touches secrets. The
prerequisites and the one-time setup below are that same script's logic, spelled out step by step,
for exactly that reason: so you can verify what it does before running it,
or do it by hand yourself if you'd rather not run a script at all.

**What to save at the end.** The installer's last screen looks like this (made-up
values; the lines of base64 are yours to copy, and `myapp` is your app's name):

<!-- final-screen: begin -->
```text
================== Save these in your password manager ==================
With these you can open this app's secrets again, on this server or on
another one. The Secret Encrypting Key and the Credstore blob together
decrypt every secret: keep them in your password manager, never in a
repository.
Your plain KEY=value lines always work, on any server: keep them too.

1) Secret Encrypting Key -- one per server, the same for every app on it,
   never changes by itself
   Without it, no saved blob opens on a new server: you would have to type every
   value in again.
   It will be visible on this screen.
   SAVE THIS LINE, the Secret Encrypting Key:
TUFERS1VUC1LRVktbm90LWEtcmVhbC1ob3N0LXNlY3JldA==
   Copy it from your password manager and paste it here:
   Correct.

2) Credstore blob (base64) -- changes every time you save a change

   SAVE THIS LINE, the Credstore blob of myapp:
V2h4cWh0K2RRSmF4MWFaZUNHTHhtbTFoWkdVdGRYQWdZMmx3YUdWeWRHVjRkQT09
   Copy it from your password manager and paste it here (Enter skips):
   Correct.

3) Machine ID -- SAVE THIS LINE, a restored key is accepted only with it:
0123456789abcdef0123456789abcdef
   Copy it from your password manager and paste it here:
   Correct.

4) To change a value later, or to check or see these again:
   sudo myapp-secrets-open

To restore myapp (user myuser) on a new server, read:
   https://github.com/cknyco-dev/ram-only-secrets-pipeline/blob/main/documentation/DISASTER-RECOVERY.md
==========================================================================
Your values are still visible above.
Save all three now, if you haven't yet.

Then press Enter. This window will be cleared, so nobody can read them.
```
<!-- final-screen: end -->

The installer asks you to paste each value back from your password manager, so
a missing or wrong copy shows at once. For the key and the machine ID an empty
line does not skip: without them no recovery is possible. For the blob, Enter skips.
On the first app of a server it shows the Secret Encrypting Key: there is no "later", because without
it no recovery on another server is possible. When another app has secrets
already, it asks for your saved key first and shows it only if you have none.
The key is never shown when the output goes into a pipe or a file. A key that
was not pasted back stays marked (a checksum, never the key) and every
`sudo YOUR_APP-secrets-open` reminds you, until you paste it back once.
At the end it asks you to save everything, then clears the screen and its
scroll-back. If something was not confirmed, the last line says **NOT FINISHED**. To check or
see the values again: `sudo YOUR_APP-secrets-open`, choice c or d ([VERIFYING-SAVED-BACKUP.md](VERIFYING-SAVED-BACKUP.md)).

After that screen the installer prints what it does **not** do for you, with your
app's real name in it: the command that links your app's `.env` file to
`/run/YOUR_APP-secrets/.env` (`ln -s /run/YOUR_APP-secrets/.env /path/to/your/app/.env`), and
the commands that clear your shell history. Run the link command, then restart
your app. The command to change a secret later is on the last screen too, with
your name in it.

**It also won't let you get ahead of yourself, and it cleans up after
itself.** Three things this fast path adds beyond the bare mechanics of
5.1/5.2:

- **A hard gate before anything else runs**: it asks whether you've already
  chosen a password manager ([BACKUP.md, choosing a password manager](BACKUP.md#71-choosing-a-password-manager)) and refuses to touch the system
  at all until you answer yes — generating real secret material with
  nowhere safe to back it up is the one ordering mistake worth actually
  preventing, not just warning about afterward.
- **Confirmation prompts, not just printed reminders**, right after the
  values you typed and after the last screen, which shows what to
  save — matching the same confirmation already built into
  `YOUR_APP-secrets-commit` ([COMPONENTS.md, the helper scripts](COMPONENTS.md#44-the-helper-scripts--the-actual-files-not-just-a-description)). These warn rather than block,
  since the setup is already working either way by that point; they exist
  so the reminder can't be scrolled past unread.
- **Deletes itself when it's done**, unless it's running from inside a git
  work tree — in which case it's a kept config-repo checkout ([BACKUP.md, what is safe to version-control](BACKUP.md#74-whats-safe-to-version-control-instead))
  and is left alone. It always knows its own path (`$0`), which is exactly
  the thing the boot service and helper scripts *can't* know about an
  arbitrary copy elsewhere — see the note on the backstop cleanup in
  [COMPONENTS.md, the decrypt-at-boot unit](COMPONENTS.md#42-the-decrypt-at-boot-unit) and [the helper scripts](COMPONENTS.md#44-the-helper-scripts--the-actual-files-not-just-a-description) for why those two also independently check the one
  standard location (`/root/ram-only-secrets-install.sh`) for a copy that
  didn't get cleaned up, e.g. because the process was killed before
  reaching that last line.

### 5.1 Prerequisites

Tested systems: Debian 12 and 13, Ubuntu 24.04 and 26.04. Fedora and RHEL: not
tested yet. Don't take these on faith — check them directly.

**Hard requirement, checked first: no swap that can reach disk.** `tmpfs`
(where the decrypted `.env` file will live) is swappable by
default like any other memory. With a swap partition or swap file active,
the kernel can page plaintext secrets out to it under memory pressure,
defeating the entire RAM-only guarantee this pipeline exists to provide
([ABOUT.md, why this shape](ABOUT.md#2-why-this-shape)). Swap on zram passes, because zram
keeps swapped pages compressed in RAM, but only without a writeback
backing device and only while kdump is off; `documentation/COMPONENTS.md`
[COMPONENTS.md, the swap guard](COMPONENTS.md#45-the-swap-guard-one-check-used-everywhere) has every rule. This is not a soft recommendation: the
installer, the boot unit, and both helper scripts all run the same check
and refuse to go on when it fails, with no override flag anywhere.

To switch swap off for good on the tested systems, then run `cat /proc/swaps`
again (the second command stops it coming back after a restart):

```bash
# Ubuntu 24.04 and 26.04: the swap file /swap.img
sudo swapoff -a && sudo sed -i '/^\/swap.img/s/^/#/' /etc/fstab
# Debian 12 and 13: often a swap partition
sudo swapoff -a && sudo sed -i '/[[:space:]]swap[[:space:]]/s/^/#/' /etc/fstab
```

```bash
cat /proc/swaps
# expect: only the header line ("Filename Type Size Used Priority"), or
# only /dev/zramN lines below it. Anything else is swap that can reach
# disk -- disable and remove it before going any further:
sudo swapoff /dev/sdXN     # that device or swap file; swapoff -a for all
# then remove/comment its entries so it doesn't return on reboot:
grep -n swap /etc/fstab
systemctl list-units --type=swap --all

# zram swap only: no zram device may have a writeback backing device
cat /sys/block/zram*/backing_dev
# expect: none, once per device (zram-generator: drop writeback-device=
# from zram-generator.conf)

# zram swap only: kdump must be off -- expect every value to be 0. Linux
# 7.0 has /sys/kernel/kexec/crash_*, older kernels only the
# /sys/kernel/kexec_crash_* names. No output at all means a kernel without
# kdump support, which passes too.
grep . /sys/kernel/kexec/crash_loaded /sys/kernel/kexec/crash_size \
       /sys/kernel/kexec_crash_loaded /sys/kernel/kexec_crash_size 2>/dev/null
# anything else: see "Ubuntu turns kdump on by default" in COMPONENTS.md 4.5.
# Once the guard is installed (one-time setup step 1), it is the authority:
# /usr/local/sbin/YOUR_APP-secrets-guard check

# 6.4 or later gives the .env and the edit copy their own noswap tmpfs
# (older: plain /run directories)
uname -r
```

```bash
# systemd-creds has shipped as part of systemd since v250. Confirm both
# the binary and systemctl agree on a recent-enough version:
systemctl --version | head -1
which systemd-creds && systemd-creds --version

# Worth knowing: is there a TPM2 chip? This pipeline lets systemd-creds choose
# the key ("auto"): with a TPM2 chip the blob is locked to the chip as well and
# opens on no other server (BACKUP.md, the Secret Encrypting Key). Without one, the host key is used.
systemd-creds has-tpm2 || echo "no TPM2 -- the host key will be used"

# The plain coreutils this pipeline relies on (GNU or Ubuntu 26.04's
# uutils), plus getent (from glibc, package libc-bin) and nano -- present
# on virtually every Linux install already, confirm rather than assume:
which shred base64 sha256sum install stat readlink timeout getent nano
```

`systemd-creds` needs systemd 250 or newer. Ubuntu 22.04 (systemd 249)
and Debian 11 (247) are older, and no package update within those
releases changes that: upgrade the release itself (`sudo
do-release-upgrade` to Ubuntu 24.04, or to Debian 12 or 13). The
installer says the same when it finds such a version. On a supported
release where `systemd-creds` is missing anyway, update the `systemd`
package itself (it's not a separate install — `systemd-creds` comes
bundled with it):

```bash
sudo apt update && sudo apt install --only-upgrade systemd
```

If any of the coreutils tools are genuinely missing (rare — they ship by
default on nearly every distribution):

```bash
sudo apt install coreutils nano
```

Also needed, not a package to install: the unprivileged user your app runs as
(`YOUR_APP_USER`) and root/sudo access for the one-time setup below. The
installer offers to create the user if it does not exist. By hand, create it
first:

```bash
sudo useradd --system --user-group --create-home --home-dir /var/lib/YOUR_APP_USER --shell /usr/sbin/nologin YOUR_APP_USER
```

### 5.2 One-time setup

For experts: this is what the installer does, step by step, so that you can do it
by hand. The files it makes are described in
[COMPONENTS.md](COMPONENTS.md). In `nano`, save with Ctrl+O and Enter, and exit
with Ctrl+X.

```bash
# --- as root ---

# 1. Install the swap guard, the two helper scripts and the drift check (all in
#    COMPONENTS.md), and make them
#    executable. Rather than pasting the
#    guard's few hundred lines, you can copy it out of the installer:
#      { echo '#!/bin/sh'
#        sed -n '/^# --- ros-lib begin ---$/,/^# --- ros-lib end ---$/p' ram-only-secrets-install.sh
#        echo 'ros_main "$@"'; } > /usr/local/sbin/YOUR_APP-secrets-guard
nano /usr/local/sbin/YOUR_APP-secrets-guard
nano /usr/local/sbin/YOUR_APP-secrets-open
nano /usr/local/sbin/YOUR_APP-secrets-commit
nano /usr/local/sbin/YOUR_APP-secrets-drift
chmod 750 /usr/local/sbin/YOUR_APP-secrets-guard /usr/local/sbin/YOUR_APP-secrets-open /usr/local/sbin/YOUR_APP-secrets-commit /usr/local/sbin/YOUR_APP-secrets-drift
# Then run the same check the installer runs first:
/usr/local/sbin/YOUR_APP-secrets-guard check
# expect: "... swap check passed: ...". A refusal names what to fix.

# The dialog of YOUR_APP-secrets-open (COMPONENTS.md, helper scripts): two blocks of the
# installer plus one call.
{ printf '#!/bin/sh\nset -eu\nAPP=YOUR_APP\n'
  sed -n '/^# --- values lib begin ---$/,/^# --- values lib end ---$/p' ram-only-secrets-install.sh
  sed -n '/^# --- menu lib begin ---$/,/^# --- menu lib end ---$/p' ram-only-secrets-install.sh
  printf 'menu_main\n'; } > /usr/local/sbin/YOUR_APP-secrets-menu
chmod 750 /usr/local/sbin/YOUR_APP-secrets-menu

# 2. Install the systemd unit, the drift check's three units, and the (empty)
#    directories for the hooks of the drift check and of the commit (all in
#    COMPONENTS.md).
nano /etc/systemd/system/YOUR_APP-secrets.service
nano /etc/systemd/system/YOUR_APP-secrets-drift.service
nano /etc/systemd/system/YOUR_APP-secrets-drift.path
nano /etc/systemd/system/YOUR_APP-secrets-drift.timer
install -d -m 0755 /etc/ram-only-secrets/drift.d
install -d -m 0755 /etc/ram-only-secrets/commit.d

# 3. Create the encrypted-credentials directory if it doesn't exist yet.
install -d -m 0755 /etc/credstore.encrypted

# 4. First-ever encrypt: prepare the first Credstore blob directly, since no
#    blob exists yet for YOUR_APP-secrets-open to start from.
#    IMPORTANT: this heredoc is shown with placeholder values for
#    illustration only. Do NOT type your real secret values into a heredoc
#    or an echo/printf command at an interactive prompt -- an interactive
#    shell's history file records the exact command you typed, values and
#    all, in plaintext, forever, which is precisely what this whole
#    document exists to avoid. Create the empty file, then edit it with
#    nano instead -- nano's own buffer is never written to shell history,
#    only the command that starts nano is.
#    The file goes on its own noswap tmpfs (COMPONENTS.md, helper scripts), and this shell
#    first sets its core dump filter to 0, which nano and systemd-creds
#    inherit (COMPONENTS.md, helper scripts, explains why ulimit -c 0 is not enough).
echo 0 > /proc/$$/coredump_filter
/usr/local/sbin/YOUR_APP-secrets-guard mount /run/YOUR_APP-secrets-edit
install -d -m 0700 /run/YOUR_APP-secrets-edit
: > /run/YOUR_APP-secrets-edit/env.edit
chmod 600 /run/YOUR_APP-secrets-edit/env.edit
nano /run/YOUR_APP-secrets-edit/env.edit
# type your real KEY=value lines inside the editor now, save, exit
(umask 077; systemd-creds encrypt --name=YOUR_APP-env /run/YOUR_APP-secrets-edit/env.edit /etc/credstore.encrypted/YOUR_APP-env)
shred -u /run/YOUR_APP-secrets-edit/env.edit
umount /run/YOUR_APP-secrets-edit; rmdir /run/YOUR_APP-secrets-edit
# (umount fails harmlessly where both mounts were refused and it stayed a plain directory)

# 5. Enable and start the unit -- this performs the first decrypt into RAM.
#    Then switch on the drift check: its .path unit watches the running
#    .env, its timer repeats the check hourly (COMPONENTS.md, drift check).
systemctl daemon-reload
systemctl enable --now YOUR_APP-secrets.service
systemctl enable --now YOUR_APP-secrets-drift.path YOUR_APP-secrets-drift.timer

# 6. Verify.
systemctl status YOUR_APP-secrets.service
ls -l /run/YOUR_APP-secrets/.env
# expect: -rw------- YOUR_APP_USER YOUR_APP_USER   (noswap tmpfs)
#     or: -r--r----- root YOUR_APP_USER            (ramfs, kernel older than 6.4)
grep -c '=' /run/YOUR_APP-secrets/.env
# sanity-check the line count only -- do not print values
/usr/local/sbin/YOUR_APP-secrets-guard status /run/YOUR_APP-secrets
# expect on Linux 6.4+: "... is a noswap tmpfs.", on older kernels
# "... is a ramfs." A warning means it stayed a plain directory;
# journalctl -u YOUR_APP-secrets.service says why.

# 7. Save what you need to get at these secrets again (BACKUP.md, the Secret Encrypting Key explains
#    each one and what it is good for). Take the first backup now, the same
#    way every later commit prints the blob. First the blob:
sha256sum /etc/credstore.encrypted/YOUR_APP-env
base64 -w0 /etc/credstore.encrypted/YOUR_APP-env; echo
# Copy that base64 line into your password manager now, dated today.
# Then verify it per VERIFYING-SAVED-BACKUP.md, verifying a saved backup before moving on.

# 7b. The Secret Encrypting Key and this server's machine ID. Together with
#     the blob they open every secret on another server (on a server with a
#     TPM2 chip they do not: BACKUP.md, the Secret Encrypting Key). Saved once; they do not change.
#     Keep them in the password manager, never in a repository. Do not skip
#     them: without them a lost server means typing the values in again
#     (DISASTER-RECOVERY.md, recovery without the key).
sha256sum /var/lib/systemd/credential.secret
sudo base64 -w0 /var/lib/systemd/credential.secret; echo
cat /etc/machine-id

# --- as YOUR_APP_USER, or via the app's own deploy step ---

# 8. Symlink the app's env file to the RAM copy, once.
ln -s /run/YOUR_APP-secrets/.env YOUR_APP_DIR/.env

# 9. Start/restart the application normally -- it now reads secrets that
#    exist only in RAM. Any future change goes through day-to-day operation, never
#    through step 4 above again.

# 10. Clear this session's shell history now. Steps 7/7b printed real
#     secret material to this terminal -- that's scrollback, not history,
#     but if you copy-pasted any value into another command anywhere in
#     this session, THAT command is sitting in your history file in
#     plaintext right now. Run the line for your shell, in this same
#     shell (a script cannot do this step for you -- see the note on
#     YOUR_APP-secrets-commit in COMPONENTS.md, helper scripts, for why):
#       bash: history -c && history -w
#       zsh:  history -c && fc -W
#     Then, best-effort (not every terminal honors this):
#       printf '\033[3J'
```

**Verification checklist**

- [ ] `systemctl is-enabled YOUR_APP-secrets.service` reports `enabled`
- [ ] Reboot the host once, deliberately, and confirm `/run/YOUR_APP-secrets/.env`
      exists with correct content *without* any manual step.
- [ ] Confirm no plaintext copy exists anywhere on persistent disk (check
      shell history, `/tmp`, any editor swap/backup files).
- [ ] `sudo /usr/local/sbin/YOUR_APP-secrets-guard check` still passes --
      no OS-level swap that can reach disk (distinct from the editor swap
      files in the bullet above) has been enabled since [prerequisites](#51-prerequisites), and
      kdump is still off if zram swap is on. Required, not optional -- see
      [ABOUT.md, why this shape](ABOUT.md#2-why-this-shape).
- [ ] On Linux 6.4 or later, `findmnt /run/YOUR_APP-secrets` shows a
      `tmpfs` with `noswap` among its options; on older kernels, a
      `ramfs`.
- [ ] Confirm `/etc/credstore.encrypted/YOUR_APP-env` is unreadable as
      plaintext (`file /etc/credstore.encrypted/YOUR_APP-env` should report
      binary/opaque data, not text).
- [ ] The base64 blob backup is saved in the password manager and verified
      per [VERIFYING-SAVED-BACKUP.md](VERIFYING-SAVED-BACKUP.md).
- [ ] Real secret values are also recorded in the password manager,
      separately from the blob backup.

### 5.3 Day-to-day operation

This is the only workflow you should use after the one-time setup above —
never call `systemd-creds encrypt` by hand again once these scripts exist,
so there is exactly one code path that produces the blob.

```bash
sudo YOUR_APP-secrets-open
```

It asks what you want: add or change a secret, remove one, check a saved
value, show what to save, or open everything in the editor. Values are not
shown while you type them. When you exit, it lists what changed and asks
whether to save.

**Save** commits all changes at once, restarts the secrets unit, shows the new
Credstore blob and asks you to paste it back from your password manager.
Restart your app afterwards, unless a commit hook does it for you.

If the running `.env` changed since your last save (for example, your app wrote
its own settings into it), the menu lists the names that differ first. It never
shows the values. If you did not expect the change, choose **u**. Then you choose:

- **k) Keep** saves the change with your secrets.
- **u) Undo** goes back to your saved secrets.
- **l) Look** opens the editor with the running lines below a marker line. Move a
  line above the marker to keep it.

Keep does not copy a value that goes over several lines (a quoted value with line
breaks). It says which names these are and opens the editor. Their lines are
below the marker: move them above it to keep them.

The menu reads the running `.env` only if it is a plain file. Your app's user
owns its folder and could swap the file for a link to a file that only root can
read. If the file is a link, the menu and the drift check stop and say: "The
running .env is not a plain file. Nothing was read."

You don't have to wait for your next change to learn about such a difference:
the drift check ([COMPONENTS.md, the drift check](COMPONENTS.md#46-the-drift-check-noticing-what-changed-the-running-env)) reports it by name within seconds, in the
journal (`journalctl -u YOUR_APP-secrets-drift`) and through any hook in
`/etc/ram-only-secrets/drift.d/`. To deal with a report, run
`sudo YOUR_APP-secrets-open`.

From a script, without a terminal, `YOUR_APP-secrets-open` prints the command
that starts `nano` on the edit copy, and `YOUR_APP-secrets-commit` saves it.
The edit copy starts from the blob, not from the running `.env`, and
everything from the marker line down is left out. If
`YOUR_APP-secrets-commit` refuses, the edit copy stays where it is, on its
`noswap` tmpfs, and the script says so; fix what it names and run it again, or
delete the edit with `shred -u`.

`YOUR_APP-secrets-commit`'s own output ends with the fresh checksum and the
fresh Credstore blob (base64) — that output *is* the next step: copy it into your
password manager immediately ([BACKUP.md](BACKUP.md)). The blob changes on every commit,
since it's a brand-new ciphertext of whatever the edit file contained — the
old backed-up blob is now stale the moment you commit, which is why the
script prints a new one every single time rather than leaving that as a
separate step you have to remember. The commit does not print the Secret
Encrypting Key again: it does not change, and the less often it stands in a
terminal, the better.

After the commit, the script runs the hooks in
`/etc/ram-only-secrets/commit.d/` ([COMPONENTS.md, the helper scripts](COMPONENTS.md#44-the-helper-scripts--the-actual-files-not-just-a-description)): your own steps, such as
restarting a service that reads its values only when it starts. With no
hook there, it only prints a reminder to restart whatever needs the new
value. For containers, read [CONTAINERS.md](CONTAINERS.md) first: Docker stores some of the
values you give it on the disk.

### 5.4 Updating a host set up before the swap guard

A host installed before the swap guard existed keeps working unchanged,
under the older and stricter rule of no swap at all. Moving it to the
current version doesn't touch the Credstore blob, so no secret needs
re-entering. Don't re-run the installer for this: it would ask for your secrets
from scratch and replace the Credstore blob with whatever you type.

Finish or discard any edit in progress first (`/dev/shm/YOUR_APP-env.edit`
must not exist; the new `YOUR_APP-secrets-open` refuses to start while it
does). Then:

```bash
# --- as root, from a checkout of this repository ---
{ echo '#!/bin/sh'
  sed -n '/^# --- ros-lib begin ---$/,/^# --- ros-lib end ---$/p' ram-only-secrets-install.sh
  echo 'ros_main "$@"'; } > /usr/local/sbin/YOUR_APP-secrets-guard
chmod 750 /usr/local/sbin/YOUR_APP-secrets-guard
/usr/local/sbin/YOUR_APP-secrets-guard check

# Replace both helper scripts completely with the versions in COMPONENTS.md
# (the edit copy moved, so patching the old swap test is not enough), and
# the [Unit] block plus the CoredumpFilter=/ExecStartPre=/ExecStart= lines
# of the unit with those from COMPONENTS.md (the decrypt-at-boot unit):
nano /usr/local/sbin/YOUR_APP-secrets-open
nano /usr/local/sbin/YOUR_APP-secrets-commit
nano /etc/systemd/system/YOUR_APP-secrets.service
systemctl daemon-reload
systemctl restart YOUR_APP-secrets.service
/usr/local/sbin/YOUR_APP-secrets-guard status /run/YOUR_APP-secrets
```

On Linux 6.4 and later, where the mount is allowed, the restart deletes
the old `.env` from `/run`'s shared tmpfs, mounts the new `noswap` tmpfs
in its place and writes the file again inside it; on older kernels it
mounts a ramfs instead. Only if both are refused it warns and keeps the
plain directory, and `status` says so. On a ramfs, `.env` belongs to
root and is readable by the group `YOUR_APP_USER` (`-r--r----- root
YOUR_APP_USER`), so there the application user must be a member of that
group and the reading process must carry it (`documentation/COMPONENTS.md`
[COMPONENTS.md, the decrypt-at-boot unit](COMPONENTS.md#42-the-decrypt-at-boot-unit)). Switch zram swap on only
after this, and only without a writeback device.

### 5.5 Adding the drift check, the current helper scripts and the current guard to an existing host

A host installed before the drift check ([COMPONENTS.md, the drift check](COMPONENTS.md#46-the-drift-check-noticing-what-changed-the-running-env)), or before
`YOUR_APP-secrets-open` started from the blob ([COMPONENTS.md, the helper scripts](COMPONENTS.md#44-the-helper-scripts--the-actual-files-not-just-a-description)), keeps working
unchanged. Moving it to the current version doesn't touch the encrypted
Credstore blob either. Don't re-run the installer for this: it would ask for your secrets
from scratch and replace the Credstore blob with whatever you type ([updating a host set up before the swap guard](#54-updating-a-host-set-up-before-the-swap-guard)).
Instead, expand the installer's own templates for the existing app.

Finish or discard any edit in progress first
(`/run/YOUR_APP-secrets-edit/env.edit` must not exist). The swap guard is
regenerated too: the helper scripts mount the edit copy through it, and an
older guard still caps that tmpfs at 2 MiB, too small for the three copies
of a large set of secrets that `YOUR_APP-secrets-open` holds while it compares.
Then, for each app on the host:

```bash
# --- as root, from a checkout of this repository ---
APP=YOUR_APP APP_USER=YOUR_APP_USER
APP_UID=$(id -u "$APP_USER") APP_HOME=$(getent passwd "$APP_USER" | cut -d: -f6)
# render START END: one of the installer's heredocs, expanded for this app,
# the same way the installer expands it at install time.
render() {
  { echo "APP=$APP APP_USER=$APP_USER APP_UID=$APP_UID APP_HOME=$APP_HOME"
    echo "cat <<$2"
    awk -v s="$1" -v e="$2" 'f && $0 == e {exit} f {print} $0 == s {f=1}' ram-only-secrets-install.sh
    echo "$2"; } | sh
}
{ echo '#!/bin/sh'
  sed -n '/^# --- ros-lib begin ---$/,/^# --- ros-lib end ---$/p' ram-only-secrets-install.sh
  echo 'ros_main "$@"'; } > "/usr/local/sbin/$APP-secrets-guard"
render 'cat > "/usr/local/sbin/${APP}-secrets-open" <<SCRIPT_EOF' SCRIPT_EOF > "/usr/local/sbin/$APP-secrets-open"
render 'cat > "/usr/local/sbin/${APP}-secrets-commit" <<SCRIPT_EOF' SCRIPT_EOF > "/usr/local/sbin/$APP-secrets-commit"
render 'cat > "/usr/local/sbin/${APP}-secrets-drift" <<SCRIPT_EOF' SCRIPT_EOF > "/usr/local/sbin/$APP-secrets-drift"
for u in service path timer; do
  render "cat > \"/etc/systemd/system/\${APP}-secrets-drift.$u\" <<UNIT_EOF" UNIT_EOF > "/etc/systemd/system/$APP-secrets-drift.$u"
done
chmod 750 "/usr/local/sbin/$APP-secrets-guard" "/usr/local/sbin/$APP-secrets-open" "/usr/local/sbin/$APP-secrets-commit" "/usr/local/sbin/$APP-secrets-drift"
"/usr/local/sbin/$APP-secrets-guard" check
# A leftover, empty edit tmpfs from an earlier commit (its umount can fail
# on a busy mount) would be reused as it is, still at the old size. With
# no edit in progress, drop it; -secrets-open mounts a new one.
[ -e "/run/$APP-secrets-edit/env.edit" ] || { umount "/run/$APP-secrets-edit" 2>/dev/null; rmdir "/run/$APP-secrets-edit" 2>/dev/null; }
install -d -m 0755 /etc/ram-only-secrets/drift.d
install -d -m 0755 /etc/ram-only-secrets/commit.d
systemctl daemon-reload
systemctl enable --now "$APP-secrets-drift.path" "$APP-secrets-drift.timer"
journalctl -u "$APP-secrets-drift" -n 5 --no-pager
```

The commit script written here also has the hook step of [COMPONENTS.md, the helper scripts](COMPONENTS.md#44-the-helper-scripts--the-actual-files-not-just-a-description). The
directory `/etc/ram-only-secrets/commit.d` made above can stay empty: with
no hook there, the commit behaves as before and prints its reminder. This
retrofit restarts nothing, not `YOUR_APP-secrets.service` and not your
application.

The `.env` tmpfs keeps its old 2 MiB cap until the next reboot (the unit
reuses a mount that is already there). It holds one copy of your secrets,
at most 1 MiB, so that is enough.

Enabling the timer runs the check once right away, since its 10 minutes
after boot are long past. If the running `.env` already differs from the
blob, that first run reports it; otherwise it stays quiet.
