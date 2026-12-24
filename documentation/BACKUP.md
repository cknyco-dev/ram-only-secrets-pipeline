## 7. Backup strategy — of this solution, not of the secret values

Two completely different things need backing up, and conflating them is a
mistake. This pipeline automates neither — both are a manual discipline the
operator has to actually keep up, which is exactly why this section spells
out not just *what* goes in a password manager, but *which* tool, and the
precise moment each thing needs to be saved.

### 7.1 Choosing a password manager

Any of these work for this pipeline's purposes — the only real requirements
are: it encrypts what you store, it's reachable independently of the server
this pipeline protects (so losing that server doesn't also lose the backup),
and it supports both short individual entries (for secret values) and a
longer free-text note (for the base64 blob). Four reasonable, well-known
options, deliberately spanning the cloud-synced/fully-local tradeoff rather
than picking one:

| Tool | Model | Cost | Notes |
|---|---|---|---|
| [**Bitwarden**](https://bitwarden.com) | Cloud-synced (or self-hosted server) | Free tier: unlimited entries and devices | Open-source clients; the easiest default for most people |
| [**1Password**](https://1password.com) | Cloud-synced | Paid | Polished UI, strong family/team sharing if more than one person needs access |
| [**KeePassXC**](https://keepassxc.org) | Fully local — one encrypted file you control | Free | No cloud account, no third-party trust relationship at all — the closest match to this document's own "no new third-party trust" reasoning in [ABOUT.md, why this shape](ABOUT.md#2-why-this-shape); you're responsible for syncing/backing up the file yourself |
| [**`pass`**](https://www.passwordstore.org) | Local, GPG-encrypted, one file per entry | Free | Plain-text-friendly and git-friendly by design (encrypted per-entry, not one big blob), a natural fit if you're already comfortable with the command-line tooling this whole pipeline uses |

Cloud-synced tools (Bitwarden, 1Password) trade the "no third-party
dependency" ideal for convenience and multi-device access, with backup/sync
handled by the vendor. Fully local tools (KeePassXC, `pass`) keep that
dependency at zero, at the cost of you being responsible for getting a copy
of the vault itself off this host — store it somewhere that isn't this same
server, or the point of a backup is defeated. Pick based on that tradeoff,
not on any technical requirement of this pipeline — it doesn't care which
one you use.

### 7.2 What goes in it, and when

This table is the actual operational discipline — the pipeline can't enforce
any of it, so treat it as a checklist to follow by hand every time:

| What | When | Where |
|---|---|---|
| Each individual secret value | The moment it's first generated or obtained — **before** you type it into the installer or into `YOUR_APP-secrets-open` | One password-manager entry per secret |
| A secret value, after it changes | Immediately after you save the change | Update that same entry, don't leave the old value sitting there |
| Credstore blob (base64) of your app | Right after setup, and after **every** saved change | One entry of its own, dated, replacing the previous one — see [the encrypted blob backup](#73-the-encrypted-blob-backup) |
| Secret Encrypting Key and machine ID | Once, right after setup (the installer's last screen) | One entry of its own, never replaced. Use a secure note: the key is 5,484 characters long, and a password field may cut it — see [the Secret Encrypting Key](#75-the-secret-encrypting-key-saving-it-or-not) |
| Credstore blob (base64) of the Telegram reports, called `guardian` (only if you set up Telegram) | Right after setup, and after every change of the bot token or the chat | One entry of its own, like the blob of your app |
| The command to change values: `sudo YOUR_APP-secrets-open` (it saves at the end) | Once | A line in that entry, so you have them when you need them |
| Confirming a blob save is correct | Immediately after every blob save, using the check in [VERIFYING-SAVED-BACKUP.md](VERIFYING-SAVED-BACKUP.md) | Not stored — this is a check you run, not an entry you keep |

Two failure modes this table exists to prevent: forgetting to save a secret
value at all (so a lost host means a lost credential, not just a lost
server), and saving the blob once and never again (so it silently goes
stale the moment you next rotate anything, and you don't find out until you
actually need it).

### 7.3 The encrypted blob backup

`YOUR_APP-secrets-commit` prints exactly the text to paste, every time it
runs ([INSTALLATION-AND-OPERATION.md, day-to-day operation](INSTALLATION-AND-OPERATION.md#53-day-to-day-operation)) — copy it immediately, verify it per [VERIFYING-SAVED-BACKUP.md](VERIFYING-SAVED-BACKUP.md), and
overwrite the old dated note (e.g. "Credstore blob (base64) — Latest Blob
(2026-09-19)"). Be precise about what this backup actually protects
against: it is ciphertext, and **on its own it opens only on the host that
created it** (`systemd-creds`'s key is host-bound). With the Secret
Encrypting Key and the machine ID (see [the Secret Encrypting Key](#75-the-secret-encrypting-key-saving-it-or-not)) it also opens on a new
server. On its own, its value is recovering *this* host after e.g.
accidental deletion of `/etc/credstore.encrypted/` with the OS otherwise
intact.

### 7.4 What's safe to version-control instead

For experts. You can skip this section.

Also worth version-controlling, since none of it is sensitive even if the
repo is public — plain text, no secret content:

1. The unit file ([COMPONENTS.md, the decrypt-at-boot unit](COMPONENTS.md#42-the-decrypt-at-boot-unit))
2. Both helper scripts ([COMPONENTS.md, the helper scripts](COMPONENTS.md#44-the-helper-scripts--the-actual-files-not-just-a-description))
3. `ram-only-secrets-install.sh` ([INSTALLATION-AND-OPERATION.md, the installer](INSTALLATION-AND-OPERATION.md#50-fast-path-ram-only-secrets-installsh))
4. This document

Put items 1–4 in a repository, public if you like, and anyone can reproduce
this on their own server: the installer that does it in one command, the
unit file and scripts it generates (kept there too, so nobody has to trust
the installer blindly), and the manual steps in [INSTALLATION-AND-OPERATION.md](INSTALLATION-AND-OPERATION.md#51-prerequisites).

**Never put any of these into a repository:** the secret values, the Credstore
blob, the Secret Encrypting Key. Key and blob together decrypt every secret
([the Secret Encrypting Key](#75-the-secret-encrypting-key-saving-it-or-not)), and a repository keeps every version it ever had. They belong in
your password manager ([choosing a password manager](#71-choosing-a-password-manager)).

### 7.5 The Secret Encrypting Key: saving it, or not

The **Secret Encrypting Key** is `/var/lib/systemd/credential.secret`, the
host's own key that `systemd-creds` encrypts with. There is one per server,
the same for every app on it, and it does not change on its own. The
installer's last screen shows it and asks you to paste it back, and step 7b of
[INSTALLATION-AND-OPERATION.md, one-time setup](INSTALLATION-AND-OPERATION.md#52-one-time-setup) prints it by hand. Without it no recovery on another server is
possible, so save it. The installer does not let you skip it.

**What it is good for.** With the key, the Credstore blob and the server's
machine ID you open every secret on a new server, without typing the values in
again ([DISASTER-RECOVERY.md, recovery by hand](DISASTER-RECOVERY.md#82-with-the-key--by-hand)). Without them, a lost server means typing every value from
your password manager again ([DISASTER-RECOVERY.md, recovery without the key](DISASTER-RECOVERY.md#81-without-the-key--type-the-values-in-again)).

**What it costs.** Key and blob together decrypt every secret, so your
password manager now holds something as sensitive as all the values. Keep them
there, never in a repository.

**The machine ID belongs to it.** `systemd` ties the key to the machine. On a
server with another `/etc/machine-id` it refuses the restored key and deletes it.
So the restore needs the old machine ID as well. The key file must also have
mode `0400`, or `systemd-creds` refuses it. This was tested on Ubuntu 24.04,
Debian 13 and Ubuntu 26.04. The restore steps are in
[DISASTER-RECOVERY.md, recovery by hand](DISASTER-RECOVERY.md#82-with-the-key--by-hand).

**A server with a TPM2 chip is different.** `systemd-creds` then locks the blob
to the chip as well (`--with-key=auto`, its default, see
[`systemd-creds(1)`](https://www.freedesktop.org/software/systemd/man/latest/systemd-creds.html)),
and nothing you save opens it on another server. The installer reads the key
type from the blob, says so, and shows no key. There, keep your plain values:
that is your only way back after losing the server. You can check for a TPM2 chip
yourself: `systemd-creds has-tpm2`.
