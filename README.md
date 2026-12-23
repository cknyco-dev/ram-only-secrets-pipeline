# RAM-Only Secrets Pipeline

[![License: MIT](https://img.shields.io/badge/license-MIT-green)](LICENSE)
[![systemd](https://img.shields.io/badge/requires-systemd%20%E2%89%A5%20250-blue)](https://systemd.io/CREDENTIALS/)
[![Platform](https://img.shields.io/badge/platform-Linux-lightgrey)](#requirements)
[![Issues Welcome](https://img.shields.io/badge/issues-welcome-brightgreen)](#contributing)
[![Maintenance](https://img.shields.io/badge/maintained-yes-brightgreen)](#contributing)
[![Last commit](https://img.shields.io/github/last-commit/cknyco-dev/ram-only-secrets-pipeline)](https://github.com/cknyco-dev/ram-only-secrets-pipeline/commits)
[![Open issues](https://img.shields.io/github/issues/cknyco-dev/ram-only-secrets-pipeline)](https://github.com/cknyco-dev/ram-only-secrets-pipeline/issues)
[![Stars](https://img.shields.io/github/stars/cknyco-dev/ram-only-secrets-pipeline?style=social)](https://github.com/cknyco-dev/ram-only-secrets-pipeline)

Keep application secrets (API keys, tokens, passwords) off persistent disk
entirely, using `systemd-creds` — no extra daemon, no external
secrets-manager service, no network dependency at boot. Ciphertext lives on
disk; the only plaintext copy exists in a `tmpfs` (RAM-backed) directory,
created fresh at every boot and gone the moment the machine powers off or
reboots.

This is a **pattern**, not a hosted product: a systemd unit, two small
shell helper scripts, one shared swap guard, one optional installer, and
`systemd-creds` itself (bundled with systemd — nothing else to trust).
Generic and app-agnostic — drop it in front of any app that reads a
`.env` file.

## Table of contents

- [Features](#features)
- [How it works](#how-it-works)
- [Requirements](#requirements)
- [Installation](#installation)
- [Usage](#usage)
- [Containers (Docker, Podman)](#containers-docker-podman)
- [Backup & disaster recovery](#backup--disaster-recovery)
- [Documentation](#documentation)
- [Repository layout](#repository-layout)
- [Security notes](#security-notes)
- [Contributing](#contributing)
- [License](#license)

## Features

- **No plaintext secrets on persistent disk** — not in the `.env` file
  your app reads, not in a backup snapshot, not in an editor swap file
  left behind by accident. The limits of that promise (your
  application's own memory, core dumps, the hypervisor) are listed in
  [`documentation/COMPONENTS.md` §4.5](documentation/COMPONENTS.md#45-the-swap-guard-one-check-used-everywhere).
- **Fresh by construction on every boot** — no stale plaintext copy to
  forget about; a reboot re-decrypts from the encrypted bundle, nothing
  more.
- **One code path for changes** — helper scripts (`*-secrets-open` /
  `*-secrets-commit`) so there is exactly one way to edit secrets, ever,
  and it always ends by printing a fresh backup blob so that step is
  impossible to skip.
- **Drift alerts** — if anything writes into the running `.env`, a
  watcher reports which names now differ from the encrypted bundle, by
  name only, never a value, in the journal and through your own hooks
  ([`documentation/COMPONENTS.md` §4.6](documentation/COMPONENTS.md#46-the-drift-check-noticing-what-changed-the-running-env)).
  By default the reports go to the server's log; Telegram messages are
  optional ([`documentation/NOTIFICATIONS.md`](documentation/NOTIFICATIONS.md), Section 10).
- **Shell-history and scrollback leak protection built in** — every step
  that touches real secret values is designed so nothing lands in
  `.bash_history`/`.zsh_history`, with explicit history-clear prompts
  where it can't be avoided. The secrets unit also clears both history
  files as a boot-time backstop (`documentation/COMPONENTS.md` §4.2) —
  deliberately **boot-time only**, not continuous: it guarantees nothing
  from *before* a reboot survives *past* it, for a system where an agent
  with shell access might start a fresh session right after one, but it
  does nothing about history accumulating during a single uptime — that
  gap is what the manual clear-history steps above are still for. Don't
  "fix" this into a cron job or a continuous watcher without re-reading
  why it's boot-scoped.
- **Containers need extra care, and this says so** — Docker stores a value
  you hand it with `env_file:`, `environment:` or `-e` in clear text on
  its own disk, and reads `env_file:` only when it creates the container.
  [Section 9](documentation/CONTAINERS.md) measures each way of handing a
  value to a container, and ships a small start script that keeps the
  values in RAM and makes a plain restart enough.
- **One-command install**, or do every step by hand — both are documented.
- **Backup is load-bearing, not optional, and this says so plainly** — a
  real comparison of password-manager options, exactly what to store and
  when, and an honest disaster-recovery procedure. Skip the backup step
  and losing the host means losing the secrets, permanently — see
  [Backup & disaster recovery](#backup--disaster-recovery).

## How it works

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
containers need the extra care of Section 9, not docker compose --env-file)
```

> **Placeholder convention**: `YOUR_APP`, `YOUR_APP_USER`, etc. are
> stand-ins for your actual application name and the system user it runs
> as — swap in your own values everywhere you see them. Single
> underscores only, deliberately: this form renders correctly in
> Markdown, shell, and `.ini`-style config alike, unlike `<APP>` (collides
> with shell redirection) or `__APP__` (collides with Markdown bold
> syntax).

Full breakdown of each piece — the encrypted bundle, the decrypt-at-boot
unit, the env-file symlink, and the two helper scripts in full — in
[`documentation/COMPONENTS.md`](documentation/COMPONENTS.md).

## Requirements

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
  by that group (`documentation/COMPONENTS.md` Section 4.2).
- Standard coreutils: `shred`, `base64`, `sha256sum`, `install`, `stat`,
  `readlink`, `timeout` (the drift check's hooks run under it), plus `getent` (from glibc; package `libc-bin` on Debian and
  Ubuntu) and `nano`. GNU coreutils and the Rust uutils that Ubuntu 26.04
  installs by default both work.
- An unprivileged application user already created, and root/sudo access
  for the one-time setup.

Check directly rather than assuming:

```bash
cat /proc/swaps
# expect only the header line, or only /dev/zramN lines -- see Requirements above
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

## Installation

**Fast path** — the installer walks you through choosing a password
manager, entering your real secret values in `nano` (never on the command
line, never in shell history), and confirming each backup step before
continuing. Run it interactively, not piped through `curl | sh`:

```bash
curl -O https://raw.githubusercontent.com/cknyco-dev/ram-only-secrets-pipeline/main/ram-only-secrets-install.sh
chmod +x ram-only-secrets-install.sh
sudo ./ram-only-secrets-install.sh
```

Without arguments it is a guide with three choices: a **new installation** (it
also asks whether drift reports should reach you on Telegram), **Telegram for a
host that is already set up**, or **recovery** on a new server from the values
you saved. With `YOUR_APP YOUR_APP_USER` as arguments it installs that one app
without the questions.

**Manual path** — every step the installer automates, explained and
runnable by hand, in
[`documentation/INSTALLATION-AND-OPERATION.md`](documentation/INSTALLATION-AND-OPERATION.md#52-one-time-setup).
Use this if you want to understand or adapt each step before trusting a
script to run it for you.

## Usage

Once set up, this is the only workflow you should ever use to change a
secret — never call `systemd-creds encrypt` by hand again, so there is
exactly one code path that produces the blob:

```bash
sudo YOUR_APP-secrets-open
```

It asks what you want: add or change a secret, remove one, check a saved
value, show what to save, or open everything in the editor. Values are not
shown while you type them. When you exit, it lists what changed and asks
whether to save.

From a script, without a terminal, `YOUR_APP-secrets-open` prints the editor
command for the edit copy and `YOUR_APP-secrets-commit` saves it.

If something wrote into the running `.env` since the last save, the names are
listed first and you choose: keep it, undo it, or look. While you change
something, the plaintext is on its own `noswap` tmpfs and in no core dump
([`documentation/COMPONENTS.md` §4.4](documentation/COMPONENTS.md#44-the-helper-scripts--the-actual-files-not-just-a-description)).

Saving shows the new Credstore blob (base64) — copy that into your password
manager immediately. See
[`documentation/INSTALLATION-AND-OPERATION.md`](documentation/INSTALLATION-AND-OPERATION.md#53-day-to-day-operation)
for the full explanation of why it's structured this way.

## Containers (Docker, Podman)

**Do not hand the values to a container with `env_file:`, `environment:`,
`-e` or `--env-file`.** Docker keeps those values in clear text in the
container's configuration on its own disk (`config.v2.json`), and it reads
an `env_file:` only when it creates the container, so a restart keeps the
old values. Either one breaks what this pipeline promises, and
`docker inspect` shows it. What to do instead, a check you can run in a
minute, and the exact limits:
[`documentation/CONTAINERS.md`](documentation/CONTAINERS.md) (Section 9).

In short: mount the RAM folder `/run/YOUR_APP-secrets` into the container
read-only, and start the program through
[`docker/with-secrets.sh`](docker/with-secrets.sh), which reads the file
at every start. After a commit, a small hook in
`/etc/ram-only-secrets/commit.d/` can restart the container for you
(Section 9.9).

## Backup & disaster recovery

> **Save these in your password manager — the installer's last screen shows
> them.**
>
> - **The plain `KEY=value` lines** (typed during setup, and again on every
>   edit). They work on any new server. **Never skip these.**
> - **The Credstore blob (base64)**, printed after every commit. On its own it
>   opens only on the server that made it.
> - **The Secret Encrypting Key** and the server's **machine ID**, once. With
>   them and the blob you open every secret on a new server without typing the
>   values again (the installer's choice 3). Key and blob together decrypt
>   everything, so keep them in the password manager, never in a repository. You may skip the key. On a server
>   with a TPM2 chip this path does not exist
>   ([`BACKUP.md` §7.5](documentation/BACKUP.md#75-the-secret-encrypting-key-saving-it-or-not)).
> - **The one command** to change values later, and to check or see what you
>   saved: `sudo YOUR_APP-secrets-open`.

This pipeline gets secrets off disk; backing them up is a separate,
explicit responsibility — nothing here does it for you automatically.

- [`documentation/BACKUP.md`](documentation/BACKUP.md) — choosing a
  password manager, what to store there and when, and the tradeoffs of
  also backing up the host's own encryption key.
- [`documentation/VERIFYING-SAVED-BACKUP.md`](documentation/VERIFYING-SAVED-BACKUP.md)
  — proving a saved backup actually decrypts correctly, before you need it
  for real.
- [`documentation/DISASTER-RECOVERY.md`](documentation/DISASTER-RECOVERY.md)
  — rebuilding on a different server, both with and without the Secret
  Encrypting Key.

## Documentation

| File | Covers |
| --- | --- |
| [`documentation/ABOUT.md`](documentation/ABOUT.md) | What this is, why it's shaped this way, and the full architecture |
| [`documentation/COMPONENTS.md`](documentation/COMPONENTS.md) | The encrypted bundle, the decrypt-at-boot unit, the env-file symlink, the two helper scripts, and the swap guard (full source) |
| [`documentation/INSTALLATION-AND-OPERATION.md`](documentation/INSTALLATION-AND-OPERATION.md) | Prerequisites, one-time setup (manual and via the installer), and day-to-day secret rotation |
| [`documentation/CONTAINERS.md`](documentation/CONTAINERS.md) | Docker and Podman: where each way of handing over a value ends up, a check to run yourself, the start script, the commit hook, limits, migration |
| [`documentation/NOTIFICATIONS.md`](documentation/NOTIFICATIONS.md) | Drift reports: the server's log (default) or Telegram, setup, test, change, remove, troubleshooting |
| [`documentation/VERIFYING-SAVED-BACKUP.md`](documentation/VERIFYING-SAVED-BACKUP.md) | Proving a saved backup is actually correct |
| [`documentation/BACKUP.md`](documentation/BACKUP.md) | Password manager choice, what to store and when, saving the Secret Encrypting Key |
| [`documentation/DISASTER-RECOVERY.md`](documentation/DISASTER-RECOVERY.md) | Rebuilding on a different server |

Read them in the order listed on a first pass — each assumes the last.

## Repository layout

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

## Security notes

- **The RAM-only guarantee assumes no swap can reach disk, full stop.**
  `tmpfs` is swappable like any other memory. With a swap partition or
  swap file enabled, decrypted secrets can be paged out to it under memory
  pressure, which is exactly the disk exposure this pipeline exists to
  prevent, just relocated. zram swap passes only without a writeback
  device and only while kdump is off. There is no override flag for this
  anywhere in the pipeline; see [Requirements](#requirements) and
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
  `sh tests/docker.sh` runs the container checks of Section 9 against a
  real Docker engine, with made-up values only; it skips itself when no
  engine is reachable.
- Review the installer and every generated unit/script before running
  them as root, the same as you would with any script you didn't write
  yourself.
- The encrypted bundle (`/etc/credstore.encrypted/YOUR_APP-env`) is safe to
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
