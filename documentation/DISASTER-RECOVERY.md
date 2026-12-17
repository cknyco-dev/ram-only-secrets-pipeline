## 8. Disaster recovery — rebuilding on a different server

Two paths, depending on whether you saved the Secret Encrypting Key and the
machine ID (Section 7.5). Don't mix them. If the old server had a TPM2 chip,
only 8.1 works.

### 8.1 Without the key — type the values in again

1. Provision the new host, create `YOUR_APP_USER` as before.
2. Clone the public config repo containing the unit file, both helper
   scripts, and this document (Section 7).
3. Retrieve real secret values from the password manager (Section 7.1) —
   not from any copy of the old host's encrypted blob, which is unusable
   on a new host without the key; a fresh host then needs a fresh
   `systemd-creds encrypt`.
4. Run Section 5.1 to confirm the new host actually has what's needed, then
   Section 5.2 fresh, using the retrieved real values in step 4 of that
   section.
5. Point the application at the new host as normal for its own deployment
   process — outside the scope of this document.

### 8.2 With the key — the saved blob, key and machine ID

For a blob from a server without a TPM2 chip (Section 7.5). You need the three
saved values: the Secret Encrypting Key, the Credstore blob (base64) and the
machine ID. Same rule as everywhere else in this document: never paste a saved
value into a typed command — it lands in shell history. Paste into `nano`,
decode from that file, then shred it.

1. Take a **freshly installed** host that nothing else uses yet, with console
   access from your provider. The old server must be gone for good: two
   running machines with one machine ID clash. Create `YOUR_APP_USER` as
   before. Do **not** run `systemd-creds` for anything yet.
2. No swap may reach disk (Section 5.1), because the key passes through RAM:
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
8. Install what **steps 1 and 2 of Section 5.2** install: the swap guard
   (Section 4.5), the helper scripts (Section 4.4), the drift check (Section
   4.6) and the units (Section 4.2). Not step 4: the blob is already there.
   Then:
   ```bash
   sudo systemctl daemon-reload
   sudo systemctl enable --now YOUR_APP-secrets.service
   sudo systemctl enable --now YOUR_APP-secrets-drift.path YOUR_APP-secrets-drift.timer
   ```
9. Verify per Section 5.2's checklist, then continue from step 8 of Section
   5.2 (the app symlink) onward — no secret values need to be retyped.
10. Point the application at the new host as normal for its own deployment
    process — outside the scope of this document.
11. Clear this session's shell history, same as Section 5.2 step 10:
    ```bash
    # bash: history -c && history -w
    # zsh:  history -c && fc -W
    # best-effort terminal scrollback: printf '\033[3J'
    ```
