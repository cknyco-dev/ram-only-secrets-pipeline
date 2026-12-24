## 8. Disaster recovery — rebuilding on a different server

Which way depends on what you saved ([BACKUP.md, the Secret Encrypting Key](BACKUP.md#75-the-secret-encrypting-key-saving-it-or-not)). Don't mix them.

- You saved the Secret Encrypting Key, the machine ID and the Credstore blobs:
  use **With the key** below (installer choice **3**).
- You saved only the plain `KEY=value` lines: use **Without the key** below
  (installer choice **1**).

If the old server had a TPM2 chip, only **Without the key** works. The last
screen of the installer told you whether it had one.

On the new server, switch swap off first if it is on (commands in the
[README](../README.md#what-you-need)). The installer deletes itself when it is
done, so download it again for each recovery.

### 8.0 With the key — let the installer do it (start here)

You need the three saved values: the Secret Encrypting Key, the machine ID, and
one Credstore blob (base64) for each app. The new server keeps its **own**
machine ID and its own key, needs no reboot, and secrets it already holds stay
readable.

1. If your app is installed on the new server already, its user exists. If
   not, the installer offers to create it when it asks for the user.
2. Download the installer and run it without arguments:
   ```bash
   curl -O https://raw.githubusercontent.com/cknyco-dev/ram-only-secrets-pipeline/main/ram-only-secrets-install.sh
   ```
   ```bash
   chmod +x ram-only-secrets-install.sh && sudo ./ram-only-secrets-install.sh
   ```
3. Choose **3**. Paste the key (it is not shown) and type the old machine ID. It
   then asks **"Did your old server send Telegram reports?"** Say yes only if you
   set up Telegram there. Then paste the Credstore blob of the reports: it is
   called `guardian`, and it was on the last screen of that installation. Then,
   for each app, its name, its user and its Credstore blob. Each value is checked as you go, and it says which one is
   wrong.
4. Save what the last screen shows: the key, the machine ID and every blob are
   **new** for this server. Keep the old entries until the old server is gone.

**Telegram reports** ([NOTIFICATIONS.md](NOTIFICATIONS.md)): the new server cannot
know whether the old one sent them, so it asks. With a yes and the blob of
`guardian`, it makes the account, brings back the bot token and the chat ID,
installs the sender and the drift hook, and sends a test message. Without it,
reports go to the journal only; turn them on later with choice **2**. A blob
saved before the reports were called `guardian` is accepted too.

If the server already has secrets for an app, it asks first, and it removes the
old Credstore blob only after the new one has started. If an app does not start,
it gets its former Credstore blob, unit and helper scripts back, and the other apps go on. Hooks and other settings of the
old server do not come back. A blob from a server with a TPM2 chip cannot be
recovered anywhere else: use **Without the key**.

**What this relies on.** The installer uses a systemd setting that systemd does
not document, so a later systemd could drop it. Then recovery fails and changes
nothing. Use **Without the key**; experts can use **By hand**, which uses only
documented commands.

### 8.1 Without the key — type the values in again

1. Provision the new server. Switch swap off if it is on (commands in the [README](../README.md#what-you-need)).
2. Download the installer and run it without arguments:
   ```bash
   curl -O https://raw.githubusercontent.com/cknyco-dev/ram-only-secrets-pipeline/main/ram-only-secrets-install.sh
   ```
   ```bash
   chmod +x ram-only-secrets-install.sh && sudo ./ram-only-secrets-install.sh
   ```
3. Choose **1** (a new installation). Take the plain `KEY=value` lines from your
   password manager and type them in, one at a time. A saved blob is no use
   here: it does not open on a new server without the key.
4. Save what the last screen shows ([INSTALLATION-AND-OPERATION.md, one-time setup](INSTALLATION-AND-OPERATION.md#52-one-time-setup)): the key, the machine ID and the
   blob are new for this server.
5. Point the application at the new host as normal for its own deployment
   process — outside the scope of this document.

### 8.2 With the key — by hand

**For experts.** Use this only if the installer's recovery (choice 3) does not
work on your systemd. If you are not sure, use **Without the key**. In `nano`,
save with Ctrl+O and Enter, and exit with Ctrl+X.

For a blob from a server without a TPM2 chip ([BACKUP.md, the Secret Encrypting Key](BACKUP.md#75-the-secret-encrypting-key-saving-it-or-not)). You need the three
saved values: the Secret Encrypting Key, the Credstore blob (base64) and the
machine ID. Same rule as everywhere else in this document: never paste a saved
value into a typed command — it lands in shell history. Paste into `nano`,
decode from that file, then shred it.

1. Take a **freshly installed** host that nothing else uses yet, with console
   access from your provider. The old server must be gone for good: two
   running machines with one machine ID clash. Create `YOUR_APP_USER` (the
   installer does this in **With the key**). Do **not** run `systemd-creds` for anything yet.
2. No swap may reach disk ([INSTALLATION-AND-OPERATION.md, prerequisites](INSTALLATION-AND-OPERATION.md#51-prerequisites)), because the key passes through RAM:
   ```bash
   cat /proc/swaps
   # expect only the header line, or only /dev/zramN lines
   ```
3. The next steps replace this host's own key. Anything it has already
   encrypted would be lost, so check that there is nothing:
   ```bash
   sudo sh -c 'ls -A /etc/credstore.encrypted/* /usr/lib/credstore.encrypted/* 2>/dev/null; grep -rl "CredentialEncrypted=" /etc/systemd/system 2>/dev/null'
   # expect: nothing. If anything is listed, STOP and use another fresh host.
   ```
4. Give the host the old server's **machine ID** (`systemd` refuses, and
   deletes, a key that belongs to another machine). This changes what is
   derived from the ID: the DHCP client ID of `systemd-networkd` (the address
   may change), the journal's folder, boot loader entries. Keep the console at
   hand.
   ```bash
   sudo nano /etc/machine-id
   # replace the line with the saved 32 characters, save, exit
   sudo reboot
   ```
   Do not skip the reboot: services already running keep the old ID. After it:
   ```bash
   cat /etc/machine-id
   # expect the saved 32 characters
   ```
5. Restore the key, **mode 0400**. The host's own key is kept beside it, not
   deleted:
   ```bash
   sudo sh -c '[ ! -e /var/lib/systemd/credential.secret ] || mv /var/lib/systemd/credential.secret /var/lib/systemd/credential.secret.bak'
   : > /dev/shm/credential.secret.b64
   chmod 600 /dev/shm/credential.secret.b64
   nano /dev/shm/credential.secret.b64
   # paste the base64 of the Secret Encrypting Key, save, exit
   sudo sh -c 'umask 0277 && base64 -d /dev/shm/credential.secret.b64 > /var/lib/systemd/credential.secret'
   shred -u /dev/shm/credential.secret.b64
   sudo sha256sum /var/lib/systemd/credential.secret
   # compare with the key's checksum, not the blob's
   ```
6. Restore the blob, mode 0600:
   ```bash
   sudo install -d -m 0755 /etc/credstore.encrypted
   : > /dev/shm/blob.b64
   chmod 600 /dev/shm/blob.b64
   nano /dev/shm/blob.b64
   # paste the Credstore blob (base64), save, exit
   sudo sh -c 'umask 077 && base64 -d /dev/shm/blob.b64 > /etc/credstore.encrypted/YOUR_APP-env'
   shred -u /dev/shm/blob.b64
   sudo sha256sum /etc/credstore.encrypted/YOUR_APP-env
   # compare with the blob's checksum
   ```
7. Check that the two fit before building anything on them:
   ```bash
   sudo systemd-creds decrypt --name=YOUR_APP-env /etc/credstore.encrypted/YOUR_APP-env - > /dev/null && echo OK
   # expect: OK. Anything else: stop, and check the machine ID and the key's mode.
   ```
8. Install what **steps 1 and 2 of [INSTALLATION-AND-OPERATION.md, one-time setup](INSTALLATION-AND-OPERATION.md#52-one-time-setup)** install: the swap guard
   ([COMPONENTS.md, the swap guard](COMPONENTS.md#45-the-swap-guard-one-check-used-everywhere)), the helper scripts ([COMPONENTS.md, the helper scripts](COMPONENTS.md#44-the-helper-scripts--the-actual-files-not-just-a-description)), the drift check ([COMPONENTS.md, the drift check](COMPONENTS.md#46-the-drift-check-noticing-what-changed-the-running-env)) and the units ([COMPONENTS.md, the decrypt-at-boot unit](COMPONENTS.md#42-the-decrypt-at-boot-unit)). Not step 4: the blob is already there.
   Then:
   ```bash
   sudo systemctl daemon-reload
   sudo systemctl enable --now YOUR_APP-secrets.service
   sudo systemctl enable --now YOUR_APP-secrets-drift.path YOUR_APP-secrets-drift.timer
   ```
9. Run the verification checklist at the end of [INSTALLATION-AND-OPERATION.md, one-time setup](INSTALLATION-AND-OPERATION.md#52-one-time-setup), then continue from step 8 of [INSTALLATION-AND-OPERATION.md, one-time setup](INSTALLATION-AND-OPERATION.md#52-one-time-setup) (the app symlink) onward — no secret values need to be retyped.
10. Point the application at the new host as normal for its own deployment
    process — outside the scope of this document.
11. Clear this session's shell history, same as [INSTALLATION-AND-OPERATION.md, one-time setup](INSTALLATION-AND-OPERATION.md#52-one-time-setup) step 10:
    ```bash
    # bash: history -c && history -w
    # zsh:  history -c && fc -W
    # best-effort terminal scrollback: printf '\033[3J'
    ```
