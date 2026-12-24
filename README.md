# RAM-Only Secrets Pipeline

[![License: MIT](https://img.shields.io/badge/license-MIT-green)](LICENSE)
[![systemd](https://img.shields.io/badge/requires-systemd%20%E2%89%A5%20250-blue)](https://systemd.io/CREDENTIALS/)
[![Platform](https://img.shields.io/badge/platform-Linux-lightgrey)](#what-you-need)
[![Issues Welcome](https://img.shields.io/badge/issues-welcome-brightgreen)](#contributing)
[![Maintenance](https://img.shields.io/badge/maintained-yes-brightgreen)](#contributing)
[![Last commit](https://img.shields.io/github/last-commit/cknyco-dev/ram-only-secrets-pipeline)](https://github.com/cknyco-dev/ram-only-secrets-pipeline/commits)
[![Open issues](https://img.shields.io/github/issues/cknyco-dev/ram-only-secrets-pipeline)](https://github.com/cknyco-dev/ram-only-secrets-pipeline/issues)
[![Stars](https://img.shields.io/github/stars/cknyco-dev/ram-only-secrets-pipeline?style=social)](https://github.com/cknyco-dev/ram-only-secrets-pipeline)

Keep your app's secrets (API keys, tokens, passwords) off the server's disk.

## What it does

Your app reads its secrets from a `.env` file. With this pipeline that file
exists only in memory (RAM). It is gone when the server is switched off or
restarted. On the disk there is only the Credstore blob (see
[What to save](#what-to-save)). After every restart the server builds the file
again from it, by itself.

You get one command to change a secret later. You can also get a Telegram
message when something changes your secrets behind your back.

It uses `systemd-creds`, which comes with systemd. There is no extra program
and no outside service.

## Table of contents

- [What you need](#what-you-need)
- [Install](#install)
- [What to save](#what-to-save)
- [Change a secret later](#change-a-secret-later)
- [If you lose the server](#if-you-lose-the-server)
- [Documentation](#documentation)
- [For experts](#for-experts): [Features](#features), [How it works](#how-it-works),
  [Technical requirements](#technical-requirements), [Containers](#containers-docker-podman),
  [Repository layout](#repository-layout), [Security notes](#security-notes)
- [Contributing](#contributing)
- [License](#license)

## What you need

- A Linux server with **Debian 12 or 13, or Ubuntu 24.04 or 26.04**. These are
  tested. Fedora and RHEL: not tested yet.
- Root access (`sudo`).
- A password manager, for example Bitwarden, 1Password, KeePassXC or pass. The
  installer stops if you have none yet. During the install you save things in
  it. Nothing else backs up your secrets: if the server is lost and you saved
  nothing, the secrets are gone for good
  ([`BACKUP.md`](documentation/BACKUP.md#71-choosing-a-password-manager)).
- The user your app runs as. If it does not exist yet, the installer offers to
  create it.
- If your app runs in Docker or Podman, read
  [`CONTAINERS.md`](documentation/CONTAINERS.md) as well. The `.env` file must
  not reach the container the usual way.
- **No swap on the server.** Swap is disk space that the server uses as extra
  memory. It could write your secrets to the disk, so the installer stops while
  swap is on. Check:

  ```bash
  cat /proc/swaps
  ```

  Only the header line should show (`Filename Type Size Used Priority`). If it
  lists more, switch swap off and keep it off after a restart.

  Ubuntu 24.04 and 26.04 (a swap file, `/swap.img`):

  ```bash
  sudo swapoff -a && sudo sed -i '/^\/swap.img/s/^/#/' /etc/fstab
  ```

  Debian 12 and 13 (often a swap partition):

  ```bash
  sudo swapoff -a && sudo sed -i '/[[:space:]]swap[[:space:]]/s/^/#/' /etc/fstab
  ```

  Run `cat /proc/swaps` again. Swap that lives in RAM (zram) is allowed; see
  [Technical requirements](#technical-requirements).

## Install

**First save every secret value in your password manager** (one entry for each).
The installer does not show them again, and it asks afterwards whether you did.

Then run this on the server, in a terminal. Do not pipe it through `curl | sh`.

```bash
curl -O https://raw.githubusercontent.com/cknyco-dev/ram-only-secrets-pipeline/main/ram-only-secrets-install.sh
chmod +x ram-only-secrets-install.sh
sudo ./ram-only-secrets-install.sh
```

The installer is a guide. It asks first whether you have a password manager, and
it checks the server. Then you choose:

1. **Install secrets for an app on this server** (a new installation). It asks
   where changes to your secrets should be reported (the server's log, or also
   Telegram), then the app's name and its user, and then your secrets, one at a
   time.
   - The **app name** is a short label you choose: small letters, digits, `-`
     and `_`, for example `myapp`.
   - The **user** is the account your app runs as.
   - For each secret it asks for a **name** (letters, digits and `_`, not
     starting with a digit, for example `API_KEY`) and then its **value**. A
     value is not shown while you type or paste it. It must be one line.
2. **Add Telegram reports** to an installation that already exists.
3. **Recover from saved values**, on a new server. See
   [If you lose the server](#if-you-lose-the-server).

The installer deletes itself when it is done. To use choice 2 or 3 later,
download it again with the `curl` command above.

At the end it shows what to save. Its last lines also print two things you must
do yourself, with your app's real name in them: the command that links your
app's `.env` file to the secrets
(`ln -s /run/YOUR_APP-secrets/.env /path/to/your/app/.env`; the installer does
not run it), and the command that clears your shell history. After you link the
file, restart your app.

Every step by hand, for experts, without the installer:
[`INSTALLATION-AND-OPERATION.md`](documentation/INSTALLATION-AND-OPERATION.md#52-one-time-setup).
It points to `COMPONENTS.md` for the files it makes.

## What to save

The installer's last screen shows the key, the machine ID and the blob. Save them
in your password manager. The plain values you save yourself, before you type
them into the installer.

- **Your plain `KEY=value` lines** (the secrets you typed). They work on any new
  server. Never skip these.
- **The Secret Encrypting Key** and the server's **machine ID**. Save both once.
  The installer asks you to paste each one back, and it does not let you skip
  them. With the key, the machine ID and the blob you open every secret on a new
  server without typing the values again. Key and blob together decrypt
  everything: keep them in the password manager, never in a repository. The key
  is 5,484 characters long, so use a secure note, not a password field. Put the
  key and the machine ID in one entry that you never replace.
  Some servers have a TPM2 chip. The last screen says so, and then it shows no
  key: nothing you save opens your secrets on another server, so keep your plain
  values ([`BACKUP.md`](documentation/BACKUP.md#75-the-secret-encrypting-key-saving-it-or-not)).
  You can also check yourself: `systemd-creds has-tpm2`.
- **The Credstore blob (base64)**: the encrypted copy of your secrets ("blob" for
  short). It changes every time you save a change, so replace it every time, in
  an entry of its own. On its own it opens only on the server that made it. If
  you set up Telegram, there is a second blob, `guardian`, for the bot token and
  the chat ID: save it too.

To see these again, or to check what you saved: `sudo YOUR_APP-secrets-open`,
then choice **d** (show) or **c** (check). `YOUR_APP` is your app's name. The
installer's last screen prints the command with your name in it: copy that one.

## Change a secret later

This is the only command you need to change a secret. Do not call
`systemd-creds encrypt` by hand: there must be exactly one way that writes the
Credstore blob. `YOUR_APP` is your app's name; the installer's last screen printed
the command with your name in it.

```bash
sudo YOUR_APP-secrets-open
```

It asks what you want:

```text
  a) Add or change a secret
  b) Remove a secret
  c) Check a saved value
  d) Show what to save (key, blob, machine ID)
  e) Open everything in the editor
  f) Exit
```

Values are not shown while you type them. When you exit with **f**, it lists
what changed and asks whether to save. Then **restart your app**, the way you
normally do it, so it reads the new values.

From a script, without a terminal, `YOUR_APP-secrets-open` prints the editor
command for the edit copy and `YOUR_APP-secrets-commit` saves it.

If something wrote into the running `.env` since the last save, the names are
listed first and you choose: keep it (**k**), undo it (**u**), or look (**l**).
If you did not expect the change, choose **u**.

Saving shows the new Credstore blob (base64). Copy it into your password manager
at once, and update the entry of a secret that you changed. More:
[`INSTALLATION-AND-OPERATION.md`](documentation/INSTALLATION-AND-OPERATION.md#53-day-to-day-operation).

## If you lose the server

On a new server, download the installer again (the `curl` command under
[Install](#install)), run it and choose **3**. It needs the Secret
Encrypting Key, the machine ID and the blob of each app. If you saved only the
plain `KEY=value` lines, choose **1** and type them in again. Both ways, step by
step: [`DISASTER-RECOVERY.md`](documentation/DISASTER-RECOVERY.md).

This pipeline gets secrets off the disk. Backing them up is your job; nothing
here does it for you.

- [`BACKUP.md`](documentation/BACKUP.md): choosing a password manager, what to
  store and when, and the key.
- [`VERIFYING-SAVED-BACKUP.md`](documentation/VERIFYING-SAVED-BACKUP.md): prove
  that a saved backup decrypts, before you need it.
- [`DISASTER-RECOVERY.md`](documentation/DISASTER-RECOVERY.md): rebuild on
  another server.

## Documentation

Read these in this order: this README, then install and operation, backup,
verifying a backup, recovery. The rest is for later.

| File | Covers |
| --- | --- |
| [`documentation/INSTALLATION-AND-OPERATION.md`](documentation/INSTALLATION-AND-OPERATION.md) | The install, step by step, and changing secrets day to day |
| [`documentation/BACKUP.md`](documentation/BACKUP.md) | Password manager choice, what to store and when, the Secret Encrypting Key |
| [`documentation/VERIFYING-SAVED-BACKUP.md`](documentation/VERIFYING-SAVED-BACKUP.md) | Proving a saved backup is correct |
| [`documentation/DISASTER-RECOVERY.md`](documentation/DISASTER-RECOVERY.md) | Rebuilding on a different server |
| [`documentation/NOTIFICATIONS.md`](documentation/NOTIFICATIONS.md) | Telegram messages: setup, test, change, remove, troubleshooting |
| [`documentation/CONTAINERS.md`](documentation/CONTAINERS.md) | Docker and Podman: how to hand secrets to a container |
| [`documentation/ABOUT.md`](documentation/ABOUT.md) | What this is, why it is shaped this way (expert reference) |
| [`documentation/COMPONENTS.md`](documentation/COMPONENTS.md) | Every file and unit the installer makes (expert reference) |

## For experts

The sections below explain how it works and what it assumes.

### Features

- **No plaintext secrets on persistent disk** — not in the `.env` file
  your app reads, not in a backup snapshot, not in an editor swap file
  left behind by accident. The limits of that promise (your
  application's own memory, core dumps, the hypervisor) are listed in
  [`documentation/COMPONENTS.md` §4.5](documentation/COMPONENTS.md#45-the-swap-guard-one-check-used-everywhere).
- **Fresh by construction on every boot** — no stale plaintext copy to
  forget about; a reboot re-decrypts from the Credstore blob, nothing
  more.
- **One code path for changes** — helper scripts (`*-secrets-open` /
  `*-secrets-commit`) so there is exactly one way to edit secrets, ever,
  and it always ends by printing a fresh backup blob so that step is
  impossible to skip.
- **Drift alerts** — if anything writes into the running `.env`, a
  watcher reports which names now differ from the Credstore blob, by
  name only, never a value, in the journal and through your own hooks
  ([`documentation/COMPONENTS.md` §4.6](documentation/COMPONENTS.md#46-the-drift-check-noticing-what-changed-the-running-env)).
  By default the reports go to the server's log; Telegram messages are
  optional ([`documentation/NOTIFICATIONS.md`](documentation/NOTIFICATIONS.md)).
- **Shell-history and scrollback leak protection built in** — every step
  that touches real secret values is designed so nothing lands in
  `.bash_history`/`.zsh_history`, with explicit history-clear prompts
  where it can't be avoided. The secrets unit also clears both history
  files as a boot-time backstop (`documentation/COMPONENTS.md` §4.2) —
  deliberately **boot-time only**: nothing from *before* a reboot
  survives *past* it, but history that builds up during one uptime is
  what the manual clear-history steps above are for.
- **Containers need extra care, and this says so** — Docker stores a value
  you hand it with `env_file:`, `environment:` or `-e` in clear text on
  its own disk, and reads `env_file:` only when it creates the container.
  [`CONTAINERS.md`](documentation/CONTAINERS.md) measures each way of handing a
  value to a container, and ships a small start script that keeps the
  values in RAM and makes a plain restart enough.
- **One-command install**, or do every step by hand. Both are documented.
- **Backup is load-bearing, not optional, and this says so plainly** — a
  real comparison of password-manager options, exactly what to store and
  when, and an honest disaster-recovery procedure. Skip the backup step
  and losing the host means losing the secrets, permanently — see
  [If you lose the server](#if-you-lose-the-server).
### How it works

```text
plaintext secrets (root, one-time)
    |  systemd-creds encrypt  (or: YOUR_APP-secrets-commit, day to day)
    v
/etc/credstore.encrypted/YOUR_APP-env      -- ciphertext, persistent disk, safe to leave here
    |  read at boot by YOUR_APP-secrets.service, via LoadCredentialEncrypted=
    v
/run/YOUR_APP-secrets/.env                 -- plaintext, own noswap tmpfs (0600, YOUR_APP_USER) or ramfs (0440, root:YOUR_APP_USER)
    |  symlinked from the app's own working directory
    v
YOUR_APP_DIR/.env  ->  /run/YOUR_APP-secrets/.env
    |
    v
application reads .env normally (dotenv, or a program that reads the file itself;
containers need the extra care of CONTAINERS.md, not docker compose --env-file)
```

> **Placeholder convention**: `YOUR_APP`, `YOUR_APP_USER`, etc. are
> stand-ins for your actual application name and the system user it runs
> as — swap in your own values everywhere you see them. Single
> underscores only, deliberately: this form renders correctly in
> Markdown, shell, and `.ini`-style config alike, unlike `<APP>` (collides
> with shell redirection) or `__APP__` (collides with Markdown bold
> syntax).

Full breakdown of each piece — the Credstore blob, the decrypt-at-boot
unit, the env-file symlink, and the two helper scripts in full — in
[`documentation/COMPONENTS.md`](documentation/COMPONENTS.md).
### Technical requirements

- **No swap that can reach disk.** `tmpfs` (where the decrypted `.env`
  file lives) is swappable like any other memory, so a swap partition or
  swap file defeats the RAM-only guarantee this pipeline exists to
  provide. Swap on zram is the one exception, because zram keeps swapped
  pages compressed in RAM: it is accepted when the zram device has no
  writeback backing device and kdump is off. See
  [`documentation/ABOUT.md`](documentation/ABOUT.md#2-why-this-shape) for
  the reasoning and
  [`documentation/COMPONENTS.md` §4.5](documentation/COMPONENTS.md#45-the-swap-guard-one-check-used-everywhere)
  for each rule. Checked automatically, with no override, everywhere this
  pipeline touches the system: the installer, the boot service, and both
  helper scripts.
- **Linux 6.4 or later recommended**, so the decrypted file and the
  edit copy each get a tmpfs of their own mounted with `noswap` (Ubuntu
  24.04, Debian 13 and Ubuntu 26.04 all qualify). Older kernels (Debian
  12's 6.1, for example) get a ramfs instead, which is never swapped
  either; only if that mount is refused too, a plain directory on `/run`,
  with a warning.
- Linux with **systemd ≥ 250** (`systemd-creds` availability; ≥ 259
  recommended for the full feature set this pipeline uses). Ubuntu 22.04
  ships 249 and Debian 11 ships 247; the installer refuses both, and a
  package upgrade within those releases does not help. Upgrade the release
  instead: `do-release-upgrade` to Ubuntu 24.04, or Debian 12 or 13.
- On kernels older than 6.4, the application user must be a member of a
  group with the same name (the default for users made by
  `adduser`/`useradd`): on a ramfs, `.env` belongs to root and is readable
  by that group (`documentation/COMPONENTS.md` §4.2).
- Standard coreutils: `shred`, `base64`, `sha256sum`, `install`, `stat`,
  `readlink`, `timeout` (the drift check's hooks run under it), plus `getent` (from glibc; package `libc-bin` on Debian and
  Ubuntu) and `nano`. GNU coreutils and the Rust uutils that Ubuntu 26.04
  installs by default both work.
- The unprivileged user your app runs as, and root/sudo access for the one-time
  setup. If the user does not exist, the installer offers to create it.

Check directly rather than assuming:

```bash
cat /proc/swaps
# expect only the header line, or only /dev/zramN lines -- see Technical requirements above
cat /sys/block/zram*/backing_dev 2>/dev/null
# for each zram device, expect: none
grep . /sys/kernel/kexec/crash_loaded /sys/kernel/kexec/crash_size \
       /sys/kernel/kexec_crash_loaded /sys/kernel/kexec_crash_size 2>/dev/null
# with zram swap on, expect every value to be 0 (kdump off); no output at
# all means a kernel without kdump. After installing, the authority is
# sudo /usr/local/sbin/YOUR_APP-secrets-guard check
uname -r
systemctl --version | head -1
which systemd-creds && systemd-creds --version
which shred base64 sha256sum install stat readlink timeout getent nano
```

Missing something? See
[`documentation/INSTALLATION-AND-OPERATION.md`](documentation/INSTALLATION-AND-OPERATION.md#51-prerequisites)
for the exact install commands per distro.
### Containers (Docker, Podman)

**Do not hand the values to a container with `env_file:`, `environment:`,
`-e` or `--env-file`.** Docker keeps those values in clear text in the
container's configuration on its own disk (`config.v2.json`), and it reads
an `env_file:` only when it creates the container, so a restart keeps the
old values. Either one breaks what this pipeline promises, and
`docker inspect` shows it. What to do instead, a check you can run in a
minute, and the exact limits:
[`documentation/CONTAINERS.md`](documentation/CONTAINERS.md).

In short: mount the RAM folder `/run/YOUR_APP-secrets` into the container
read-only, and start the program through
[`docker/with-secrets.sh`](docker/with-secrets.sh), which reads the file
at every start. After a commit, a small hook in
`/etc/ram-only-secrets/commit.d/` can restart the container for you
([`CONTAINERS.md`](documentation/CONTAINERS.md#99-after-a-commit-restart-the-container-with-a-hook)).
### Repository layout

```
.
├── README.md
├── LICENSE
├── SECURITY.md
├── CODEOWNERS
├── .gitignore
├── .gitattributes
├── ram-only-secrets-install.sh
├── docker/
│   ├── with-secrets.sh
│   ├── compose.example.yml
│   └── restart-container.hook
├── notify/
│   └── telegram.sh
├── tests/
│   ├── run.sh
│   └── docker.sh
├── .github/
│   └── ISSUE_TEMPLATE/
│       ├── bug_report.yml
│       ├── question.yml
│       └── config.yml
└── documentation/
    ├── ABOUT.md
    ├── COMPONENTS.md
    ├── INSTALLATION-AND-OPERATION.md
    ├── CONTAINERS.md
    ├── NOTIFICATIONS.md
    ├── VERIFYING-SAVED-BACKUP.md
    ├── BACKUP.md
    └── DISASTER-RECOVERY.md
```
### Security notes

- **The RAM-only guarantee assumes no swap can reach disk, full stop.**
  `tmpfs` is swappable like any other memory. With a swap partition or
  swap file enabled, decrypted secrets can be paged out to it under memory
  pressure, which is exactly the disk exposure this pipeline exists to
  prevent, just relocated. zram swap passes only without a writeback
  device and only while kdump is off. There is no override flag for this
  anywhere in the pipeline; see [Technical requirements](#technical-requirements) and
  [`documentation/ABOUT.md`](documentation/ABOUT.md#2-why-this-shape).
- **The swap check is a point-in-time check.** It runs at install, at
  every boot and before every edit and commit, not continuously. The
  `.env` and the edit copy sit on `noswap` tmpfs mounts, so a swap
  switched on in between can't take them; your application's memory is
  another matter, and `MemorySwapMax=0` on its unit closes that. What
  the check cannot cover (swap switched on in between, zram writeback
  from before, core dumps, hibernation, the hypervisor) is listed in
  [`documentation/COMPONENTS.md` §4.5](documentation/COMPONENTS.md#45-the-swap-guard-one-check-used-everywhere).
- The swap rules have tests: `sh tests/run.sh` runs them against fixture
  `/proc` and `/sys` trees, unprivileged, on any POSIX shell. They don't
  exercise a real mount or a real boot; check those on the host.
  `sh tests/docker.sh` runs the container checks of `CONTAINERS.md` against a
  real Docker engine, with made-up values only; it skips itself when no
  engine is reachable.
- Review the installer and every generated unit/script before running
  them as root, the same as you would with any script you didn't write
  yourself.
- The Credstore blob (`/etc/credstore.encrypted/YOUR_APP-env`) is safe to
  leave on this server's disk: it is ciphertext bound to the host's own key.
  Do not commit it to a repository: with the Secret Encrypting Key it opens,
  and a repository never forgets
  ([`documentation/BACKUP.md` §7.5](documentation/BACKUP.md#75-the-secret-encrypting-key-saving-it-or-not)).
- **Found a real security gap in this pattern?** Don't post exploit
  details in a public issue — see [`SECURITY.md`](SECURITY.md) for how to
  report it privately instead.

## Contributing

This repository doesn't merge external pull requests — every change ships
from a single, known source, a deliberate choice for a security-sensitive
pattern like this. (Forking itself can't be disabled on a public GitHub
repo — that toggle only exists for private repos — so a PR can still be
opened; it just won't be merged without review, and unsolicited ones may
be closed without engagement.)

**Issues are open and welcome** for bug reports, questions, corrections,
or "this doesn't work on distro X" reports — that feedback is genuinely
useful even without a PR attached; describe the problem and it'll get
picked up from there. Use the [bug report](.github/ISSUE_TEMPLATE/bug_report.yml)
or [question](.github/ISSUE_TEMPLATE/question.yml) template as a starting
point. The one exception is security vulnerabilities in the pattern
itself — see [Security notes](#security-notes) for why those go through
private reporting instead of a public issue.

Repository ownership is recorded in [`CODEOWNERS`](CODEOWNERS) — mostly
symbolic today since there's no PR flow for it to gate, but it states
plainly who's accountable for what ships here.

## License

[MIT](LICENSE) © 2026 [@cknyco](https://github.com/cknyco)