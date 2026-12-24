# Notifications

This page assumes the drift check of
[COMPONENTS.md, the drift check](COMPONENTS.md#46-the-drift-check-noticing-what-changed-the-running-env)
is installed for your app (the installer does that). The placeholder
convention is the same as everywhere else: `YOUR_APP` and the like are
stand-ins for your own names.

**In short.** By default the drift check writes its reports to the server's
log (the journal), and nothing else happens. If you want them on your
phone, you can switch on Telegram messages. That takes one bot, one small
script and one more instance of this pipeline that holds the bot token in
RAM. You can do it at any time, also on a host that has been running for
months, without touching your app's Credstore blob.

A **drift** is a difference between the running `.env` and your saved secrets, for
example when your app wrote into the file. The **journal** is the server's log;
you read it with `journalctl`.

## 10.1 What is reported, and what is not

Reported, by **name only, never a value**:

- **drift**: the running `.env` differs from your saved secrets (the Credstore blob): names that
  are new, have another value, or are missing;
- **resolved**: they match again;
- **check failed**: the check could not compare them (for example the swap
  guard refuses, or the encrypted file cannot be read).

Not reported:

- any value, at any time;
- a change that is undone within the 15 seconds the check waits;
- a change to the Credstore blob itself (only `YOUR_APP-secrets-commit`
  writes it);
- anything about an app that has no drift check;
- that the server is off, or that the check is not running at all. A
  message never arriving is not proof that all is well.

## 10.2 The server's log only, or Telegram

| | The server's log (default) | Telegram |
| --- | --- | --- |
| What you do | nothing | the installer, [set up Telegram](#103-set-up-telegram) |
| How you read a report | `journalctl -u YOUR_APP-secrets-drift` | a message on your phone, and the same journal |
| What leaves your server | nothing | the server's name, the app's name, the **names** of the secrets that differ, and the time |
| What can go wrong | you do not look | the token, the network, Telegram itself |

**Be clear about what Telegram sees.** The messages pass through Telegram's
servers, which can read them: your server's name, your app's name and the
names of secrets such as `STRIPE_SECRET_KEY`. Never a value. If the names
alone would tell too much, stay with the log.

**You choose in the installer, or later.** A new installation asks where drift
reports go. On a host that is already set up, run the installer again and
choose **2**: it adds Telegram beside your apps and does not open or write any
of their Credstore blobs.

## 10.3 Set up Telegram

You need root on the server, `curl`, and the Telegram app.

**First make a bot.** In Telegram, open
[@BotFather](https://core.telegram.org/bots/features#botfather), send
`/newbot`, and choose a name and a username. BotFather answers with the bot's
**token**. Anyone who has this token can control the bot, so it is treated as a
secret here ([Telegram](https://core.telegram.org/bots/tutorial): "it can be
used by anyone to control your bot").

**Then run the installer** (it removes itself after use, so download it again):

```bash
curl -O https://raw.githubusercontent.com/cknyco-dev/ram-only-secrets-pipeline/main/ram-only-secrets-install.sh
```

```bash
chmod +x ram-only-secrets-install.sh && sudo ./ram-only-secrets-install.sh
```

Choose **2**, or choose **1** for a new app and answer **2** when it asks where
it should tell you about a change to your secrets. It then

1. uses the one name of the notifier, `guardian`, which is also the name of its
   user;
2. asks for the token, which it does not show, so the token is in no command,
   no history and no browser;
3. asks you to open your bot's chat and press **Start** (a bot cannot write to
   you first: [Telegram](https://core.telegram.org/bots/tutorial), "The user
   must have contacted your bot first"), and reads your chat ID from the bot's
   messages
   ([`getUpdates`](https://core.telegram.org/bots/api#getupdates); Telegram keeps
   them for at most 24 hours). For a **group**, add the bot to the group and send
   `/start` there;
4. puts token and chat ID into their own instance of this pipeline, under the
   names `GUARDIAN_BOT_TOKEN` and `GUARDIAN_CHAT_ID`, and adds the sender and
   the drift hook `/etc/ram-only-secrets/drift.d/50-telegram`;
5. sends a test message and asks whether it arrived.

Whatever goes wrong on the way, your app's own secrets stay installed. The last
screen shows what to save for the notifier too: its **Credstore blob (base64)**
and the command to change the token or the chat later,
`sudo guardian-secrets-open`.

A Credstore blob saved before the reports were called `guardian` still works.

**If an instance called `guardian` is there already** (one of your own, with
its own sender), the installer does not change its secrets. It says which names
it holds and asks whether to use it for these messages. A sender or drift
hook of this chapter that you changed, or that points to another notifier, is
overwritten only after a `y`. If another hook already sends reports, it says so
first: two senders mean two messages.

The notifier is always called `guardian`, and so is its user. That user can read
the bot token, so it must be a system account without login. If an account called
`guardian` exists that is not one, the installer leaves Telegram out and asks you
to rename it.

**Which chat.** Anyone can write to a bot, so the installer shows the chat's name
and takes it only after a `y`.

**By hand,** without the installer's guide:
[`notify/telegram.sh`](../notify/telegram.sh) does the same in steps:
`sudo sh telegram.sh install`, then `sudo ram-only-secrets-telegram
chat-id`, then the installer as `sudo ./ram-only-secrets-install.sh guardian guardian`
with the two lines in the editor.

## 10.4 Test it

```bash
sudo ram-only-secrets-telegram test
```

This runs the real path: the drift hook, the user `guardian`, your token.
Your phone shows a message that begins with `TEST`, and the command says
`Telegram accepted the message`. If something is wrong, it says what ([troubleshooting](#1010-troubleshooting)) and ends with a status other than 0. To see the text without sending:

```bash
sudo ram-only-secrets-telegram test --dry-run
```

## 10.5 What the messages look like

A report about changed secrets, for an app `myapp` on a server `myserver`:

<!-- message-drift: begin -->
```text
Your secrets changed on server myserver, app myapp
The running .env no longer matches your saved secrets.
New: NEW_KEY
Other value: B_KEY, C_KEY
Missing: -
Names only, no values.
What to do on myserver:
sudo myapp-secrets-open
```
<!-- message-drift: end -->

`sudo myapp-secrets-open` shows the names again and asks what you expected:
**k) Keep** saves the change with your secrets, **u) Undo** goes back to your
saved secrets, **l) Look** opens the editor first
([INSTALLATION-AND-OPERATION.md, day-to-day operation](INSTALLATION-AND-OPERATION.md#53-day-to-day-operation)).

When the running `.env` matches again:

<!-- message-resolved: begin -->
```text
Secrets back to normal on server myserver, app myapp
The running .env matches your saved secrets again. Nothing to do.
```
<!-- message-resolved: end -->

When the check itself fails:

<!-- message-error: begin -->
```text
Watcher FAILED on server myserver, app myapp
The running .env could not be compared with your saved secrets.
What to do on myserver:
sudo journalctl -u myapp-secrets-drift.service
```
<!-- message-error: end -->

The test message:

<!-- message-test: begin -->
```text
TEST from server myserver
Reports about changed secrets on this server reach you on Telegram. Nothing is wrong.
```
<!-- message-test: end -->

Each list of names is cut after about 900 characters, because Telegram takes
at most 4096 characters per message
([`sendMessage`](https://core.telegram.org/bots/api#sendmessage)). The journal
has the full lists, and the command at the end always arrives.

## 10.6 Change or revoke the token or the chat

- **Another chat:** `sudo guardian-secrets-open`, change
  `GUARDIAN_CHAT_ID`, save, then test.
- Saving shows a new **Credstore blob (base64)**: replace the old one in your
  password manager.
- **A new token** (the old one may be known to someone): ask @BotFather for a
  new one (`/token`, see [BotFather](https://core.telegram.org/bots/features#botfather)),
  put it in with `sudo guardian-secrets-open`, save, then test. Make sure in BotFather that
  the old token no longer works.
- **Stop for good:** [remove Telegram again](#107-remove-telegram-again), and delete the bot in BotFather.

## 10.7 Remove Telegram again

```bash
sudo ram-only-secrets-telegram remove
```

removes the hook and the sender. Reports go to the journal only again. The
instance that holds the token stays until you remove it:

```bash
sudo systemctl disable --now guardian-secrets-drift.path guardian-secrets-drift.timer guardian-secrets.service
```

```bash
sudo rm -f /usr/local/sbin/guardian-secrets-{guard,open,commit,drift,check} /etc/systemd/system/guardian-secrets.service /etc/systemd/system/guardian-secrets-drift.{service,path,timer}
```

The unit has no stop step, so the token is still in RAM until you remove it
(or reboot). Remove it before the user goes, so that a later account with the
same number cannot read it:

```bash
sudo shred -u /run/guardian-secrets/.env && sudo umount /run/guardian-secrets; sudo rmdir /run/guardian-secrets
```

```bash
sudo shred -u /etc/credstore.encrypted/guardian-env
```

```bash
sudo systemctl daemon-reload && sudo userdel guardian
```

(The second command uses `{…}` of `bash`; type it in `bash`.) Ciphertext on
disk is bound to this host's key, but overwriting it costs nothing.

## 10.8 Several apps or servers, one bot

- **Several apps on one server** need nothing more: every drift check on the
  server calls the same hook, and each message names its app.
- **Several servers** can use the same bot and chat. Do the steps of [set up Telegram](#103-set-up-telegram)
  on each server; each message names its server. Each server holds a copy of
  the token, so a taken-over server can send messages as your bot and read
  what people write to it. Revoke the token ([change or revoke the token or the chat](#106-change-or-revoke-the-token-or-the-chat)) then, and set it
  again on the other servers.
- Telegram limits how fast a bot may write (about one message per second to
  one chat, [FAQ](https://core.telegram.org/bots/faq)). Drift reports are
  far below that.

## 10.9 If a message cannot be sent

The report is **always in the journal** (`journalctl -u
YOUR_APP-secrets-drift`), written before any hook runs.

Network errors and "too many requests" are tried three times within a few
seconds (so, rarely, one report can arrive twice). If that fails, the journal gets one line `telegram: Telegram NOT
sent: …` and **the message is not sent again later**: the drift check reports
each drift once. A new change to the same secrets, or their return to
matching, is a new report. This keeps the sender simple and keeps it from
storing anything.

A hook that fails does not stop other hooks, and the drift check still ends
normally.

## 10.10 Troubleshooting

| What `test` or the journal says | Meaning and fix |
| --- | --- |
| `the bot token is wrong or was revoked` | Put the current token in (10.6). |
| `the chat ID is wrong, or you never pressed Start` | Press **Start** in your bot's chat, then `sudo ram-only-secrets-telegram chat-id` shows the ID. |
| `open your bot in Telegram and press Start` | A bot cannot write first (10.3). |
| `you blocked the bot` | Unblock it in Telegram. |
| `the bot is not in that group or channel` | Add it again. |
| `this bot has a webhook set` | Only with `chat-id` on a bot you use for something else: make a new bot for this. |
| `no network …` | The server cannot reach `api.telegram.org` over HTTPS: check DNS and the firewall. A proxy is not supported. |
| `the secure connection … failed` | Check the server's clock and the `ca-certificates` package. |
| `cannot read /run/guardian-secrets/.env` | `systemctl status guardian-secrets.service`; was the instance installed (10.3)? |
| `… is not owned by root, or others can write to it` | The drift check skips such a hook. `sudo chown root:root` it and `chmod go-w`. |
| `GUARDIAN_BOT_TOKEN … is missing or is not a bot token` | One line `GUARDIAN_BOT_TOKEN=…`, no quotes inside, no spaces. |
| nothing at all after a change | Is the drift check running? `systemctl status YOUR_APP-secrets-drift.path YOUR_APP-secrets-drift.timer`. A change undone within 15 seconds is not reported. |

## 10.11 The script

[`notify/telegram.sh`](../notify/telegram.sh) is a POSIX `sh` script, and the
installer carries the same file. It needs `curl` and `setpriv`. `install` makes
the user, the sender and the drift hook, and the hook directory if it is missing.
Read it there before you run it as root.
