#!/bin/sh
# notify/telegram.sh -- send the drift check's reports to Telegram as well as the
# journal (documentation/NOTIFICATIONS.md, Section 10). Installed as
# /usr/local/sbin/ram-only-secrets-telegram. The installer
# (ram-only-secrets-install.sh) carries a copy of this file and does it for you.
#
#   sudo sh telegram.sh install [NAME]        user, sender and drift hook (safe to repeat);
#                                             NAME is the instance, "guardian" without it
#   sudo sh telegram.sh install NAME --replace   overwrite a sender or hook that differs
#   sudo sh telegram.sh install NAME --check     only say whether something differs
#   sudo ram-only-secrets-telegram chat-id    show the chat IDs that wrote to your bot
#                                             (asks for the token, hidden, if not installed yet)
#   sudo ram-only-secrets-telegram test       send one test message through the real path
#   sudo ram-only-secrets-telegram test --dry-run      print it, send nothing
#   sudo ram-only-secrets-telegram remove     remove the hook and the sender
#
# The bot token and the chat ID are secrets like any other: they live in their own
# instance of this pipeline in RAM, readable only by the user of the same name.
# The name is always "guardian". They never appear in an argument, a unit file, the journal or on
# disk in clear text. A message carries names only, never a value.
set -eu

# 'install NAME' writes the chosen name into the installed copy.
APP=guardian
ENV_FILE=/run/$APP-secrets/.env
BIN=/usr/local/sbin/ram-only-secrets-telegram
HOOK_DIR=/etc/ram-only-secrets/drift.d
HOOK=/etc/ram-only-secrets/drift.d/50-telegram
HOOK_OWNER=0
UNIT_DIR=/etc/systemd/system
CRED_DIR=/etc/credstore.encrypted
RUN_DIR=/run
# what marks an account this sender (or the installer) made
MARK='ram-only-secrets notifier'
API=https://api.telegram.org

say() { printf '%s\n' "telegram: $*"; }
die() { die_rc=$1; shift; say "$*" >&2; exit "$die_rc"; }
need_root() { [ "$(id -u)" -eq 0 ] || die 3 "run this as root (sudo)"; }

usage() {
  sed -n 's/^#   //p' "$0"
  exit 64
}

# The server's name, for the message. Anything unexpected in it is not passed on.
server() {
  srv=$(hostname 2> /dev/null || true)
  case $srv in '' | *[!A-Za-z0-9.-]*) srv="(unnamed server)" ;; esac
  printf '%s' "$srv"
}

# Only names may get into a message: anything else is refused, not escaped.
check_app() {
  case $1 in '' | *[!A-Za-z0-9._-]*) die 2 "refused: an app name has letters, digits, . _ - only" ;; esac
}
check_names() {
  case $1 in *[!A-Za-z0-9_\ ]*) die 2 "refused: a name list has letters, digits, _ and spaces only" ;; esac
}
list() {
  if [ -z "$1" ]; then printf '%s' -; return; fi
  sep=
  out=
  for n in $1; do
    # Telegram takes 4096 characters; a long list is cut, the steps below it are not.
    if [ "${#out}" -gt 900 ]; then out="$out, ... (all names: see the journal)"; break; fi
    out="$out$sep$n"
    sep=', '
  done
  printf '%s' "$out"
}

# message EVENT APP ADDED CHANGED MISSING -- line breaks are written as \n,
# which is what curl's config file and printf %b understand.
message() {
  srv=$(server)
  case $1 in
    drift) printf '%s' "Your secrets changed on server $srv, app $2\nThe running .env no longer matches your saved secrets.\nNew: $(list "$3")\nOther value: $(list "$4")\nMissing: $(list "$5")\nNames only, no values.\nWhat to do on $srv:\nsudo $2-secrets-open" ;;
    resolved) printf '%s' "Secrets back to normal on server $srv, app $2\nThe running .env matches your saved secrets again. Nothing to do." ;;
    error) printf '%s' "Watcher FAILED on server $srv, app $2\nThe running .env could not be compared with your saved secrets.\nWhat to do on $srv:\nsudo journalctl -u $2-secrets-drift.service" ;;
    test) printf '%s' "TEST from server $srv\nReports about changed secrets on this server reach you on Telegram. Nothing is wrong." ;;
    *) die 2 "refused: unknown event '$1'" ;;
  esac
}

# val NAME: the value of NAME in the RAM .env, one pair of quotes removed.
val() {
  sed -n "s/^$1=//p" "$ENV_FILE" | head -n 1 | sed -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'\$/\1/"
}

# valn NEW OLD: the value of NEW, else that of OLD. A blob saved before the
# reports were called guardian holds WAECHTER_BOT_TOKEN and WAECHTER_CHAT_ID; it
# keeps working, and when both are there the new name wins.
valn() {
  vn=$(val "$1")
  [ -n "$vn" ] || vn=$(val "$2")
  printf '%s' "$vn"
}

# No token in a core dump of this shell or of curl (COMPONENTS.md Section 4.4).
no_dump() {
  if [ -e /proc/$$/coredump_filter ]; then echo 0 > /proc/$$/coredump_filter; fi
}

# check_token WHERE: tok looks like a bot token; WHERE names its source.
check_token() {
  case $tok in
    [0-9]*:?*) ;;
    *) die 3 "GUARDIAN_BOT_TOKEN $1 is missing or is not a bot token (digits, a colon, letters)" ;;
  esac
  case $tok in *[!A-Za-z0-9:_-]*) die 3 "GUARDIAN_BOT_TOKEN $1 has characters a bot token cannot have" ;; esac
}

read_token() {
  no_dump
  [ -r "$ENV_FILE" ] || die 3 "cannot read $ENV_FILE: is the instance $APP installed and $APP-secrets.service active?"
  tok=$(valn GUARDIAN_BOT_TOKEN WAECHTER_BOT_TOKEN)
  check_token "in $ENV_FILE"
}

# Before the instance exists: ask for the token, without showing it. It stays in
# this process's memory only, never in a file, an argument or the shell history.
ask_token() {
  no_dump
  printf 'Paste the bot token (it is not shown), then press Enter: ' >&2
  rh_tty=
  if [ -t 0 ] && rh_tty=$(stty -g 2>/dev/null); then
    trap 'stty "$rh_tty"' EXIT
    trap 'exit 130' INT TERM
    stty -echo
  fi
  read -r tok || tok=
  if [ -n "$rh_tty" ]; then
    stty "$rh_tty"
    trap - EXIT INT TERM
    printf '\n' >&2
  fi
  check_token "you pasted"
}

read_chat() {
  chat=$(valn GUARDIAN_CHAT_ID WAECHTER_CHAT_ID)
  case $chat in
    '' | *[!A-Za-z0-9_@-]*) die 3 "GUARDIAN_CHAT_ID in $ENV_FILE is missing or is not a chat ID (a number, or @channelname)" ;;
  esac
}

# call METHOD [CONFIG_LINE...]: one request to the Bot API. The token goes to
# curl in its config on standard input, never in an argument. Network errors and
# "too many requests" are tried three times in all, within the hook's 60 seconds.
call() {
  call_method=$1
  shift
  {
    printf 'url = "%s/bot%s/%s"\n' "$API" "$tok" "$call_method"
    for line in "$@"; do printf '%s\n' "$line"; done
  } | curl -q -sS --connect-timeout 10 --max-time 10 --retry 2 --retry-delay 5 --retry-max-time 40 --retry-all-errors -K - 2> /dev/null
}

# why CURL_STATUS REPLY: what went wrong, in words.
why() {
  case $1 in
    0) ;;
    6) printf '%s' "no network: api.telegram.org cannot be resolved (DNS)"; return ;;
    7) printf '%s' "no network: api.telegram.org cannot be reached"; return ;;
    28) printf '%s' "no network: Telegram did not answer in time"; return ;;
    35 | 51 | 60) printf '%s' "the secure connection to api.telegram.org failed (check the clock and the CA certificates)"; return ;;
    *) printf '%s' "curl failed with exit status $1"; return ;;
  esac
  code=$(printf '%s' "$2" | sed -n 's/.*"error_code":\([0-9]*\).*/\1/p')
  # Telegram's own words, without anything but plain characters.
  desc=$(printf '%s' "$2" | sed -n 's/.*"description":"\([^"]*\)".*/\1/p' | tr -cd 'A-Za-z0-9 .,:;()_-' | cut -c1-120)
  case $code:$desc in
    401:*) printf '%s' "the bot token is wrong or was revoked (HTTP 401)" ;;
    404:*) printf '%s' "the bot token is wrong (HTTP 404)" ;;
    400:*"chat not found"*) printf '%s' "the chat ID is wrong, or you never pressed Start in your bot's chat" ;;
    403:*"initiate"*) printf '%s' "open your bot in Telegram and press Start: a bot cannot write first" ;;
    403:*"blocked"*) printf '%s' "you blocked the bot in Telegram: unblock it" ;;
    403:*"not a member"* | 403:*"kicked"*) printf '%s' "the bot is not in that group or channel" ;;
    409:*) printf '%s' "this bot has a webhook set, so chat IDs cannot be read with it (a new bot has none)" ;;
    429:*) printf '%s' "too many messages: Telegram asks to wait" ;;
    :*) printf '%s' "Telegram's answer could not be read" ;;
    *) printf '%s' "Telegram refused (HTTP $code): $desc" ;;
  esac
}

# send [--dry-run] EVENT APP ADDED CHANGED MISSING -- runs as the notifier's user.
send() {
  dry=0
  if [ "${1:-}" = --dry-run ]; then dry=1; shift; fi
  event=${1:-} app=${2:-} added=${3:-} changed=${4:-} missing=${5:-}
  check_app "$app"
  check_names "$added"
  check_names "$changed"
  check_names "$missing"
  case $event in drift | resolved | error | test) ;; *) die 2 "refused: unknown event '$event'" ;; esac
  text=$(message "$event" "$app" "$added" "$changed" "$missing")
  if [ "$dry" = 1 ]; then
    printf '%b\n' "$text"
    say "dry run: nothing was sent"
    return 0
  fi
  read_token
  read_chat
  if reply=$(call sendMessage "data = \"chat_id=$chat\"" "data-urlencode = \"text=$text\""); then status=0; else status=$?; fi
  case $status:$reply in
    0:*'"ok":true'*) say "Telegram accepted the message ($event, $app)"; return 0 ;;
  esac
  say "Telegram NOT sent: $(why "$status" "$reply"). The report is in the journal only." >&2
  return 1
}

# One line per chat: its ID, then what it is called, as far as Telegram says.
chat_ids() {
  printf '%s' "$1" | grep -o '"chat":{[^}]*}' | while IFS= read -r c; do
    id=$(printf '%s' "$c" | sed -n 's/.*"id":\(-\{0,1\}[0-9]*\).*/\1/p')
    [ -n "$id" ] || continue
    who=
    for k in type title first_name last_name username; do
      v=$(printf '%s' "$c" | sed -n "s/.*\"$k\":\"\([^\"]*\)\".*/\1/p" | tr -d '\\[:cntrl:]')
      [ -n "$v" ] || continue
      if [ "$k" = username ]; then v=@$v; fi
      who="$who${who:+, }$v"
    done
    printf '%s\n' "$id${who:+ ($who)}"
  done | LC_ALL=C sort -u
}

# chat-id, run as the notifier's user
read_chats() {
  if [ -e "$ENV_FILE" ]; then read_token; else ask_token; fi
  if reply=$(call getUpdates); then status=0; else status=$?; fi
  case $status:$reply in
    0:*'"ok":true'*) ;;
    *) die 1 "could not ask Telegram: $(why "$status" "$reply")" ;;
  esac
  chats=$(chat_ids "$reply")
  if [ -z "$chats" ]; then
    say "no messages yet. Open your bot in Telegram, send it any message, and run this again (Telegram keeps them 24 hours)."
    return 1
  fi
  say "chat IDs that wrote to your bot (put yours in as GUARDIAN_CHAT_ID):"
  printf '%s\n' "$chats"
}

as_user() { setpriv --reuid="$APP" --regid="$APP" --init-groups --no-new-privs -- "$BIN" "$@"; }

# find-chat, run as the user $APP by the installer's guide: the token on standard
# input, the chat IDs alone on standard output. 0 found, 1 no message yet,
# 2 network or other trouble, 3 not a token, 4 Telegram refuses the token.
find_chat() {
  no_dump
  read -r tok || tok=
  check_token "you pasted"
  if reply=$(call getUpdates); then status=0; else status=$?; fi
  case $status:$reply in
    0:*'"ok":true'*) ;;
    0:*'"error_code":401'* | 0:*'"error_code":404'*) die 4 "$(why "$status" "$reply")" ;;
    *) die 2 "$(why "$status" "$reply")" ;;
  esac
  chats=$(chat_ids "$reply")
  [ -n "$chats" ] || return 1
  printf '%s\n' "$chats"
}

# The drift check runs a hook only if it and its directory belong to root and nobody
# else can write to them; say so before a test claims that all is well.
check_hook() {
  [ -f "$HOOK" ] || die 3 "no hook at $HOOK: run 'sudo sh telegram.sh install' first"
  for f in "$HOOK_DIR" "$HOOK"; do
    if [ "$(stat -c %u "$f")" != "$HOOK_OWNER" ] || [ -n "$(find "$f" -maxdepth 0 -perm /022)" ]; then
      die 3 "$f is not owned by root, or others can write to it: the watcher would skip the hook"
    fi
  done
  [ -x "$HOOK" ] || die 3 "$HOOK is not executable: the watcher would skip it"
  [ -x "$BIN" ] || die 3 "no sender at $BIN: run 'sudo sh telegram.sh install' again"
}

cmd_test() {
  need_root
  if [ "${1:-}" = --dry-run ]; then
    send --dry-run test "$APP" "" "" ""
    return
  fi
  check_hook
  id "$APP" > /dev/null 2>&1 || die 3 "no user $APP: run 'sudo sh telegram.sh install' first"
  # the token's own instance has a drift check too: it does not count
  others=0
  for u in "$UNIT_DIR"/*-secrets-drift.path; do
    if [ -e "$u" ] && [ "$u" != "$UNIT_DIR/$APP-secrets-drift.path" ]; then others=1; fi
  done
  [ "$others" = 1 ] ||
    say "note: no app on this server has a watcher yet, so there will be nothing to report (Section 4.6)"
  # the real path: the hook, the user, the token
  "$HOOK" test "$APP" "" "" ""
}

# 0: NAME is free, or is an account made for this: a system account of its own
# without login, which this sender made, or which has an instance of this
# pipeline, or is "guardian". 1: any other account. 2: a group only. The bot
# token is readable by this account, and the sender runs as it, so the accounts
# of the distribution (www-data, lp, messagebus) are not taken, though they look
# alike.
account() {
  if ! pw=$(getent passwd "$1" 2> /dev/null); then
    if getent group "$1" > /dev/null 2>&1; then return 2; fi
    return 0
  fi
  uid=$(printf '%s' "$pw" | cut -d: -f3)
  home=$(printf '%s' "$pw" | cut -d: -f6)
  shell=$(printf '%s' "$pw" | cut -d: -f7)
  [ "${uid:-0}" -gt 0 ] && [ "$uid" -lt 1000 ] || return 1
  case $shell in */nologin | */false) ;; *) return 1 ;; esac
  [ "$(id -gn "$1" 2> /dev/null)" = "$1" ] || return 1
  if [ -e "$CRED_DIR/$1-env" ] || [ -d "$RUN_DIR/$1-secrets" ]; then return 0; fi
  [ "$(printf '%s' "$pw" | cut -d: -f5)" = "$MARK" ] && return 0
  [ "$1" = guardian ] && [ "$home" = /nonexistent ]
}

hook_text() {
  cat <<HOOK_EOF
#!/bin/sh
# Written by ram-only-secrets-telegram install: hand a drift report (names only) to the
# sender, as the user $APP, the only one who can read the bot token.
exec setpriv --reuid=$APP --regid=$APP --init-groups --no-new-privs -- $BIN send "\$@"
HOOK_EOF
}

cmd_install() {
  # The script copies itself: from a pipe, "$0" would be the shell.
  if [ ! -f "$0" ] || ! grep -q '^cmd_install() {' "$0" 2> /dev/null; then
    die 3 "Could not read this script from '$0'. Save it to a file and run it from there, not from a pipe."
  fi
  need_root
  name=${1:-$APP}
  case $name in
    -* | *[!abcdefghijklmnopqrstuvwxyz0123456789_-]*)
      die 2 "refused: an instance name has lowercase letters, digits, - and _ only, not starting with -" ;;
  esac
  [ "${#name}" -le 32 ] || die 2 "refused: an instance name has at most 32 characters"
  APP=$name
  ENV_FILE_OF_NAME=/run/$APP-secrets/.env
  account "$APP" || die 3 "$APP cannot be the notifier: it needs an account of its own (a system account without login), or a free name"
  # Nothing that differs from what this run would write is overwritten unasked.
  if [ "${2:-}" != --replace ]; then
    other=
    if [ -e "$BIN" ] && [ "$(cd "$(dirname "$0")" && pwd)/$(basename "$0")" != "$BIN" ] &&
       ! sed "s/^APP=.*/APP=$APP/" "$0" | cmp -s - "$BIN"; then other=$BIN; fi
    if [ -e "$HOOK" ] && ! hook_text | cmp -s - "$HOOK"; then other="$other${other:+ and }$HOOK"; fi
    if [ -n "$other" ]; then
      now=
      [ ! -r "$HOOK" ] || now=$(sed -n 's/.*--reuid=\([^ ]*\) .*/\1/p' "$HOOK" | head -n 1)
      reason='changed by hand, or from another version'
      if [ -n "$now" ] && [ "$now" != "$APP" ]; then
        say "reports go to the notifier \"$now\" at the moment, not to \"$APP\"."
        reason="set up for the notifier \"$now\""
      fi
      say "not changed: $other ($reason). '--replace' overwrites, any change made by hand too."
      exit 5
    fi
  fi
  [ "${2:-}" != --check ] || return 0
  for t in curl setpriv useradd install; do
    command -v "$t" > /dev/null 2>&1 || die 3 "$t is missing (on Debian and Ubuntu: apt install curl util-linux passwd)"
  done
  getent passwd "$APP" > /dev/null 2>&1 ||
    useradd --system --user-group --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin --comment "$MARK" "$APP"
  if [ "$(cd "$(dirname "$0")" && pwd)/$(basename "$0")" != "$BIN" ]; then
    install -m 0755 -o root -g root "$0" "$BIN"
  fi
  # A new file in place of the old one: a shell that runs the old file (this one,
  # or the drift hook) keeps reading what it started with.
  if ! { sed "s/^APP=.*/APP=$APP/" "$BIN" > "$BIN.new" && chmod 0755 "$BIN.new" &&
         chown root:root "$BIN.new" && mv -f "$BIN.new" "$BIN"; }; then
    rm -f "$BIN.new"
    die 3 "could not write $BIN"
  fi
  install -d -m 0755 "$HOOK_DIR"
  hook_text > "$HOOK"
  chown root:root "$HOOK"
  chmod 0750 "$HOOK"
  say "installed $BIN and the hook $HOOK, user $APP"
  for h in "$HOOK_DIR"/*; do
    [ "$h" = "$HOOK" ] || [ ! -x "$h" ] || say "note: $h gets the reports too; two senders mean two messages"
  done
  if [ -r "$ENV_FILE" ] || [ -r "$ENV_FILE_OF_NAME" ]; then
    say "the token instance is there. Next: sudo $BIN test"
  else
    say "next: press Start in your bot's chat, then find your chat ID (Section 10.3):"
    printf '%s\n' "  sudo $BIN chat-id"
    say "then put token and chat ID into their own instance of this pipeline:"
    printf '%s\n' "  sudo ./ram-only-secrets-install.sh $APP $APP"
  fi
}

cmd_remove() {
  need_root
  rm -f "$HOOK" "$BIN"
  say "removed the hook and the sender. Reports go to the journal only."
  say "the instance $APP (with the token) is still there: Section 10.7 removes it."
}

case ${1:-} in
  install) shift; cmd_install "$@" ;;
  test) shift; cmd_test "$@" ;;
  send) shift; send "$@" ;;
  chat-id) need_root; check_hook; as_user chat-id-read ;;
  chat-id-read) read_chats ;;
  find-chat) find_chat ;;
  account) account "${2:-}" ;;
  remove) cmd_remove ;;
  *) usage ;;
esac
