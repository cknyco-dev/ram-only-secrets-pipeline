## 6. Verifying a saved backup is actually correct

### The installer asks you at once

Right after it shows a value, the installer asks you to paste it back from your
password manager, and says whether it is correct.

### Later: one command

```bash
sudo YOUR_APP-secrets-open
```

Choose **c** to check a value you paste (a saved secret, the Secret Encrypting
Key, a Credstore blob or the machine ID), or **d** to show key, blob and
machine ID again. A pasted value is not shown and is in no shell history or
argument list, and it may be as long as the key (5484 characters; a normal
prompt cuts at 4095). A checksum is not a saved value: the command says so if
you paste one.

### The blob, by hand

This is optional: the installer and choice **c** above already check the blob. It is
for experts who want a second check. In `nano`, save with Ctrl+O and Enter, and
exit with Ctrl+X.

Whenever you save a base64 blob to your password manager — right after the
one-time setup ([INSTALLATION-AND-OPERATION.md, one-time setup](INSTALLATION-AND-OPERATION.md#52-one-time-setup)) or right after any `YOUR_APP-secrets-commit`
([INSTALLATION-AND-OPERATION.md, day-to-day operation](INSTALLATION-AND-OPERATION.md#53-day-to-day-operation)) — verify it's a byte-for-byte match to what's actually live
on disk, not a copy-paste mistake:

```bash
sudo sha256sum /etc/credstore.encrypted/YOUR_APP-env
```

Then, separately, decode the copy you just saved and hash that. Same rule
as everywhere else in this document: never paste a real secret value
directly into a typed command — it lands in shell history verbatim. Paste
into `nano` instead, decode from the resulting file, then shred it:

```bash
: > /dev/shm/verify.b64
chmod 600 /dev/shm/verify.b64
nano /dev/shm/verify.b64
# paste the base64 you just saved, save, exit
base64 -d /dev/shm/verify.b64 | sha256sum
shred -u /dev/shm/verify.b64
```

**If the two `sha256sum` outputs match, the backup is correct.** Do this
once right after saving any new backup — it costs a few seconds and it's
the only way to know for certain the text that ended up in your password
manager is really what's on disk, not a truncated paste or a stray newline.

This is also the right check to run periodically as an audit, independent
of any change: confirm the backup you're relying on is still the one
actually protecting the currently-live blob, not an older one from before a
rotation you forgot to re-save.

Once you're done verifying, clear this session's shell history, same as
everywhere else a real secret has touched a terminal (step 10 of
[INSTALLATION-AND-OPERATION.md, one-time setup](INSTALLATION-AND-OPERATION.md#52-one-time-setup),
[day-to-day operation](INSTALLATION-AND-OPERATION.md#53-day-to-day-operation) and
[DISASTER-RECOVERY.md, recovery by hand](DISASTER-RECOVERY.md#82-with-the-key--by-hand)):

```bash
# bash: history -c && history -w
# zsh:  history -c && fc -W
# best-effort terminal scrollback: printf '\033[3J'
```
