#!/bin/sh
# with-secrets.sh -- start a program with the values from a RAM-only .env
# file (documentation/CONTAINERS.md, Section 9).
#
# Usage:
#   SECRETS_ENV_FILE=/run/YOUR_APP-secrets/.env with-secrets.sh COMMAND [ARG...]
#   SECRETS_ENV_FILE=/run/YOUR_APP-secrets/.env with-secrets.sh --files DIR COMMAND [ARG...]
#
# Default mode: reads the file, exports every NAME=value line, then replaces
# itself with COMMAND. COMMAND sees the values as environment variables.
# --files DIR: writes every value to its own file DIR/NAME (mode 0400, made by
# the umask, so no chmod) instead, exports nothing, then starts COMMAND. For
# software that reads a secret from a file, such as the *_FILE variables of
# the postgres image. DIR must be a tmpfs or ramfs, or the files would reach
# the disk, and must be empty: the container's own tmpfs is, at every start.
#
# Meant for a container's start, where it runs every time the container
# starts, so a plain restart reads the current values. POSIX sh, builtins
# only: no eval, no sourcing, no other program. Never prints a value.
#
# The file is read like this, one line at a time:
#   - empty lines and lines starting with # are skipped
#   - an optional "export " in front of NAME is dropped
#   - NAME is letters, digits and _, and does not start with a digit
#   - everything after the first = is the value, as it is: spaces, # and
#     further = stay in it. No $ expansion, no escapes, no comments after
#     the value, no values over several lines
#   - one pair of matching " or ' around the whole value is removed
#   - a CR at the end of the line (a file with Windows line endings) is dropped
# Any other line stops the start (exit 65) and names its number, never its text.
# Names starting with ros_ are reserved for this script and refused.
set -eu

SELF=with-secrets
# bad EXITCODE MESSAGE
bad() { ros_rc=$1; shift; printf '%s\n' "$SELF: $*" >&2; exit "$ros_rc"; }

ros_files=
if [ "${1:-}" = --files ]; then
  if [ $# -lt 2 ] || [ -z "$2" ]; then bad 64 "--files needs a directory"; fi
  # /proc/self/mountinfo names a mount point without a slash at the end.
  ros_files=${2%/}
  [ -n "$ros_files" ] || ros_files=/
  shift 2
fi

ros_file=${SECRETS_ENV_FILE:-}
[ -n "$ros_file" ] || bad 64 "SECRETS_ENV_FILE is not set"
[ $# -gt 0 ] || bad 64 "no command to start"
# Fail closed: a missing file stops the start. Starting without the values
# would only move the failure into the application.
if ! { [ -f "$ros_file" ] && [ -r "$ros_file" ]; }; then bad 66 "cannot read $ros_file"; fi

if [ -n "$ros_files" ]; then
  # Is DIR a mount point of a tmpfs or ramfs? /proc/self/mountinfo lines are
  #   ID PARENT MAJ:MIN ROOT MOUNTPOINT OPTIONS [FIELDS...] - FSTYPE SOURCE SUPEROPTIONS
  ros_fs=
  while IFS=' ' read -r _ _ _ _ ros_mp ros_rest; do
    [ "$ros_mp" = "$ros_files" ] || continue
    case $ros_rest in
      *' - '*) ros_t=${ros_rest#* - }; ros_fs=${ros_t%% *} ;;
    esac
  done < /proc/self/mountinfo
  case $ros_fs in
    tmpfs|ramfs) ;;
    *) bad 73 "$ros_files is not a tmpfs or ramfs mount, so the files would reach the disk (give the container a tmpfs there)" ;;
  esac
fi

ros_cr=$(printf '\r')
ros_n=0
while IFS= read -r ros_line || [ -n "$ros_line" ]; do
  ros_n=$((ros_n + 1))
  ros_line=${ros_line%"$ros_cr"}
  ros_line=${ros_line#"${ros_line%%[![:space:]]*}"}
  case $ros_line in '' | '#'*) continue ;; esac
  case $ros_line in
    export[[:space:]]*)
      ros_line=${ros_line#export}
      ros_line=${ros_line#"${ros_line%%[![:space:]]*}"} ;;
  esac
  case $ros_line in
    *=*) ;;
    *) bad 65 "line $ros_n of $ros_file is not NAME=value (the line is not shown)" ;;
  esac
  ros_name=${ros_line%%=*}
  ros_value=${ros_line#*=}
  case $ros_name in
    '' | [0-9]* | *[!A-Za-z0-9_]*) bad 65 "line $ros_n of $ros_file: the name is not valid (the line is not shown)" ;;
    ros_*) bad 65 "line $ros_n of $ros_file: names starting with ros_ are reserved" ;;
  esac
  case $ros_value in
    \"*\") ros_value=${ros_value#?}; ros_value=${ros_value%?} ;;
    \'*\') ros_value=${ros_value#?}; ros_value=${ros_value%?} ;;
  esac
  if [ -n "$ros_files" ]; then
    # Created with mode 0400 by the umask. A subshell, so that the umask does
    # not reach the program started below.
    ( umask 0377; printf '%s' "$ros_value" > "$ros_files/$ros_name" ) ||
      bad 73 "cannot write $ros_files/$ros_name (DIR must be empty when the script starts: a file of an earlier start is read-only)"
  else
    export "$ros_name=$ros_value"
  fi
done < "$ros_file"

exec "$@"
