## 6. Verifying a saved backup is actually correct

### Check any saved value with one line

Run this on the server, paste **one** saved value and press Enter. It says
whether it is the Secret Encrypting Key, the Credstore blob of which app, or
neither:

```bash
sudo bash -c 'read -ers -p "Paste ONE saved value, then Enter: " V; echo; S=$(printf %s "$V" | base64 -d 2>/dev/null | sha256sum); unset V; for f in /var/lib/systemd/credential.secret /etc/credstore.encrypted/*-env; do [ -r "$f" ] && [ "$(sha256sum < "$f")" = "$S" ] || continue; case $f in *.secret) echo "MATCH: your Secret Encrypting Key";; *) a=${f##*/}; echo "MATCH: the Credstore blob of ${a%-env}";; esac; exit; done; echo "NO MATCH: save it again"'
```

The value is read by `read`: it is in no shell history, in no argument list and
in no file. Use exactly this line for long values: a normal prompt
(`read -rs`, `cat`) cuts a pasted line at 4095 characters, and the key is 5484,
so it would report a mismatch for a good copy. Compare the machine ID by eye
with `cat /etc/machine-id`.

A **checksum** is not a saved value. The screen shows one for the key and one
for the blob; each belongs to its own line. Comparing the blob's checksum with
your stored key proves nothing about the key.

### The blob, by hand

Whenever you save a base64 blob to your password manager — right after the
one-time setup (Section 5.2) or right after any `YOUR_APP-secrets-commit`
(Section 5.3) — verify it's a byte-for-byte match to what's actually live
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
everywhere else a real secret has touched a terminal (Sections 5.2 step 10,
5.3, and 8.2):

```bash
# bash: history -c && history -w
# zsh:  history -c && fc -W
# best-effort terminal scrollback: printf '\033[3J'
```
