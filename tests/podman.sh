#!/bin/sh
# tests/podman.sh -- the Podman counterpart of tests/docker.sh: measurements and
# checks behind documentation/CONTAINERS.md (Section 9), run against rootless Podman.
#
#   sh tests/podman.sh
#
# Run it as a NORMAL user on a Linux host, preferably a throw-away user made for
# this (it refuses root). It needs:
#   podman 4.x or newer, rootless (a /etc/subuid and /etc/subgid range for the user),
#   network access to docker.io for the images, `shred`-free (it never needs root),
#   about 600 MB of disk in the user's home for the images, and a tmpfs in
#   $XDG_RUNTIME_DIR (a normal login session, or `loginctl enable-linger USER`
#   and `export XDG_RUNTIME_DIR=/run/user/$(id -u)`).
# Without podman it says so and stops with status 0.
#
# It uses only made-up values and prints counts and file kinds, never a value.
# It creates containers, secrets, a scratch folder in $XDG_RUNTIME_DIR and the
# images listed below. At the end (also on failure) it removes exactly those:
# containers and secrets it made, its scratch folder, and the images that were
# not in the user's storage before. It never runs `podman system reset`,
# `podman system prune` or `podman image prune`.
#
# Part A  where does a value end up, per way of handing it over
# Part B  restart, single file against folder, who may read the file
# Part C  docker/with-secrets.sh in the three ways, a crash and the restart policy
# Part D  tests/run.sh on this host, as it is
#
# Not tested here, on purpose: SELinux labels (:Z, :z). Ubuntu has no SELinux, so
# the options are accepted and do nothing. Rootful Podman (run by root).
#
# Images can be changed (a digest works too): IMG_BASE IMG_DEBIAN IMG_PG IMG_NOSHELL.
# $B holds several options on purpose and is expanded unquoted.
# shellcheck disable=SC2086
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(dirname "$HERE")
WS=$REPO/docker/with-secrets.sh

IMG_BASE=${IMG_BASE:-docker.io/library/alpine:3}
IMG_DEBIAN=${IMG_DEBIAN:-docker.io/library/debian:stable-slim}
IMG_PG=${IMG_PG:-docker.io/library/postgres:alpine}
IMG_NOSHELL=${IMG_NOSHELL:-docker.io/traefik/whoami:latest}

if ! command -v podman > /dev/null 2>&1; then echo "skip: podman is not installed"; exit 0; fi
if [ "$(id -u)" = 0 ]; then echo "refused: run this as a normal user, not as root"; exit 1; fi
if ! podman info > /dev/null 2>&1; then echo "skip: rootless podman does not work for this user ($(podman info 2>&1 | head -n 1 | cut -c1-120))"; exit 0; fi

pass=0 fail=0 skip=0
ok()      { pass=$((pass + 1)); printf '%s\n' "ok   $1"; }
not_ok()  { fail=$((fail + 1)); printf '%s\n' "FAIL $1"; [ -n "${2:-}" ] && printf '     %s\n' "$2"; }
skipped() { skip=$((skip + 1)); printf '%s\n' "skip $1 ($2)"; }
note()    { printf '%s\n' "note $*"; }
expect()  { en=$1; shift; if "$@"; then ok "$en"; else not_ok "$en" "condition failed: $*"; fi; }

# --- The engine ----------------------------------------------------------------
PV=$(podman version --format '{{.Client.Version}}' 2> /dev/null)
GRAPH=$(podman info --format '{{.Store.GraphRoot}}' 2> /dev/null)
RUNR=$(podman info --format '{{.Store.RunRoot}}' 2> /dev/null)
DRIVER=$(podman info --format '{{.Store.GraphDriverName}}' 2> /dev/null)
NETBACK=$(podman info --format '{{.Host.NetworkBackend}}' 2> /dev/null)
SELINUX=$(command -v getenforce > /dev/null 2>&1 && getenforce 2> /dev/null || echo "no SELinux tools")
# shellcheck disable=SC1091 # /etc/os-release is the system's own
note "engine: Podman $PV rootless, storage $DRIVER at $GRAPH, run root $RUNR, network $NETBACK, SELinux: $SELINUX, kernel $(uname -r), $(. /etc/os-release 2>/dev/null; echo "${PRETTY_NAME:-unknown}")"

# --- Clean up, always -----------------------------------------------------------
RUN=$$
LBL="ros-test=$RUN"
SECRET_PREFIX=ros-test-$RUN
RT=${XDG_RUNTIME_DIR:-}
if [ -z "$RT" ] || [ ! -d "$RT" ]; then echo "skip: no XDG_RUNTIME_DIR (needs a tmpfs for the RAM-only folder)"; exit 0; fi
S=$RT/ros-podman-test.$RUN                 # the "RAM folder": a tmpfs below /run/user/UID
H=$(mktemp -d "${TMPDIR:-/tmp}/ros-podman-test.XXXXXX")   # scratch on the disk, for output only
mkdir -p "$S/ram"
SO="--stop-timeout 1"
IMAGES_BEFORE=$(podman images --format '{{.ID}}' 2> /dev/null | sort -u)
cleanup() {
  for c in $(podman ps -aq --filter "label=ros-test=$RUN" 2> /dev/null); do podman rm -f -t 0 -v "$c" > /dev/null 2>&1; done
  for sname in $(podman secret ls --format '{{.Name}}' 2> /dev/null | grep "^$SECRET_PREFIX"); do podman secret rm "$sname" > /dev/null 2>&1; done
  rm -rf "$S" "$H"
  # images that were not there before this run
  for i in $(podman images --format '{{.ID}}' 2> /dev/null | sort -u); do
    case "
$IMAGES_BEFORE
" in *"
$i
"*) ;; *) podman rmi -f "$i" > /dev/null 2>&1 ;; esac
  done
}
trap cleanup EXIT
trap 'exit 1' INT TERM

# --- Helpers --------------------------------------------------------------------
rand() { od -An -N8 -tx1 /dev/urandom | tr -d ' \n'; }
sha() { printf '%s' "$1" | sha256sum | cut -d' ' -f1; }
need_image() { podman image exists "$1" 2> /dev/null || { echo "pull $1"; podman pull -q "$1" > /dev/null 2>&1; }; }
# in_inspect NAME VALUE: lines of `podman inspect NAME` holding VALUE
in_inspect() { podman inspect "$1" 2> /dev/null | grep -cF -- "$2"; }
# on_disk VALUE: the kinds of file in this user's Podman storage that hold the value.
# Names only, container and layer ids replaced by ID.
on_disk() {
  r=$( { grep -rlF -- "$1" "$GRAPH" "$RUNR" "$HOME/.config/containers" 2> /dev/null; } |
        sed -e "s#^$GRAPH/#storage:#" -e "s#^$RUNR/#runroot:#" -e 's#[0-9a-f]\{64\}#ID#g' | sort -u | tr '\n' ' ')
  echo "${r:-none}"
}
# The program reports a hash of its variable in its own output, and we read it from the
# log. (Reading /proc/1/environ from `podman exec` is refused for rootless Podman: the
# exec session has no right to look at the main process.)
# prog VARIABLE: the program's script, printing sha256 of $VARIABLE, then waiting.
prog() { printf '%s' "printf '%s' \"\$$1\" | sha256sum | cut -c1-64; exec sleep 600"; }
# lastsha NAME: the last line the program printed
lastsha() { sleep 1; podman logs "$1" 2> /dev/null | tail -n 1; }
wait_running() { i=0; while [ "$i" -lt 40 ]; do [ "$(podman inspect --format '{{.State.Running}}' "$1" 2> /dev/null)" = true ] && return 0; sleep 0.5; i=$((i + 1)); done; return 1; }

need_image "$IMG_BASE" || { echo "skip: cannot pull $IMG_BASE"; exit 0; }

###############################################################################
echo "# Part A: where does a value end up?"
###############################################################################
V1=ros-test-$(rand); H1=$(sha "$V1")
V2=ros-test-$(rand); H2=$(sha "$V2")

# A1: podman run -e
podman run -d --name "ros-a1-$RUN" --label "$LBL" $SO -e "ROS_KEY=$V1" "$IMG_BASE" sh -c "$(prog ROS_KEY)" > /dev/null
expect "A1 podman run -e: the value is in podman inspect" [ "$(in_inspect "ros-a1-$RUN" "$V1")" -ge 1 ]
note "A1 podman run -e: kinds of file in this user's Podman storage that hold the value: $(on_disk "$V1")"
podman restart -t 1 "ros-a1-$RUN" > /dev/null
expect "A1 podman restart keeps the value given at creation" [ "$(lastsha "ros-a1-$RUN")" = "$H1" ]
podman rm -f -t 0 -v "ros-a1-$RUN" > /dev/null

# A2: podman run --env-file
printf 'ROS_KEY=%s\n' "$V1" > "$S/a2.env"
podman run -d --name "ros-a2-$RUN" --label "$LBL" $SO --env-file "$S/a2.env" "$IMG_BASE" sh -c "$(prog ROS_KEY)" > /dev/null
expect "A2 podman run --env-file: the value is in podman inspect" [ "$(in_inspect "ros-a2-$RUN" "$V1")" -ge 1 ]
note "A2 podman run --env-file: kinds of file in this user's Podman storage that hold the value: $(on_disk "$V1")"
printf 'ROS_KEY=%s\n' "$V2" > "$S/a2.env"
podman restart -t 1 "ros-a2-$RUN" > /dev/null
expect "A2 podman restart does not read the --env-file again" [ "$(lastsha "ros-a2-$RUN")" = "$H1" ]
podman rm -f -t 0 -v "ros-a2-$RUN" > /dev/null
# --replace makes a new container and reads the file again (what a Quadlet unit does at each start)
printf 'ROS_KEY=%s\n' "$V1" > "$S/a2.env"
podman run -d --replace --name "ros-a2r-$RUN" --label "$LBL" $SO --env-file "$S/a2.env" "$IMG_BASE" sh -c "$(prog ROS_KEY)" > /dev/null
printf 'ROS_KEY=%s\n' "$V2" > "$S/a2.env"
podman run -d --replace --name "ros-a2r-$RUN" --label "$LBL" $SO --env-file "$S/a2.env" "$IMG_BASE" sh -c "$(prog ROS_KEY)" > /dev/null
expect "A2 podman run --replace reads the --env-file again" [ "$(lastsha "ros-a2r-$RUN")" = "$H2" ]
podman rm -f -t 0 -v "ros-a2r-$RUN" > /dev/null

# A3: podman secret, type=mount (the default)
SN=$SECRET_PREFIX-tok
printf '%s' "$V1" | podman secret create "$SN" - > /dev/null
expect "A3 podman secret: the value is not in podman secret inspect" [ "$(podman secret inspect "$SN" 2> /dev/null | grep -cF -- "$V1")" = 0 ]
b64=$(printf '%s' "$V1" | base64 | tr -d '\n')
note "A3 podman secret (file driver): kinds of file that hold the value as it is: $(on_disk "$V1")"
note "A3 podman secret (file driver): kinds of file that hold the value in base64: $(on_disk "$b64")"
podman run -d --name "ros-a3-$RUN" --label "$LBL" $SO --secret "$SN" "$IMG_BASE" sleep 600 > /dev/null
expect "A3 podman secret (mount): the container sees the value in /run/secrets/NAME" \
  [ "$(podman exec "ros-a3-$RUN" cat "/run/secrets/$SN" | sha256sum | cut -d' ' -f1)" = "$H1" ]
note "A3 podman secret (mount): file seen in the container: $(podman exec "ros-a3-$RUN" sh -c "ls -ln /run/secrets/$SN" 2>&1 | sed 's/ [^ ]*$//')"
expect "A3 podman secret (mount): the value is not in podman inspect" [ "$(in_inspect "ros-a3-$RUN" "$V1")" = 0 ]
note "A3 podman secret (mount): kinds of file of the CONTAINER that hold the value: $(on_disk "$V1")"
# change the secret: remove and create it again under the same name
podman secret rm "$SN" > /dev/null 2>&1
printf '%s' "$V2" | podman secret create "$SN" - > /dev/null
podman restart -t 1 "ros-a3-$RUN" > /dev/null
r=old; [ "$(podman exec "ros-a3-$RUN" cat "/run/secrets/$SN" 2> /dev/null | sha256sum | cut -d' ' -f1)" = "$H2" ] && r=new
note "A3 podman secret (mount): after the secret was created again and podman restart the container sees the $r value"
podman rm -f -t 0 -v "ros-a3-$RUN" > /dev/null
podman run -d --name "ros-a3b-$RUN" --label "$LBL" $SO --secret "$SN" "$IMG_BASE" sleep 600 > /dev/null
expect "A3 podman secret (mount): a NEW container sees the new value" \
  [ "$(podman exec "ros-a3b-$RUN" cat "/run/secrets/$SN" | sha256sum | cut -d' ' -f1)" = "$H2" ]
podman rm -f -t 0 -v "ros-a3b-$RUN" > /dev/null

# A4: podman secret, type=env
podman run -d --name "ros-a4-$RUN" --label "$LBL" $SO --secret "$SN,type=env,target=ROS_KEY" "$IMG_BASE" sh -c "$(prog ROS_KEY)" > /dev/null
expect "A4 podman secret (env): the program has the value" [ "$(lastsha "ros-a4-$RUN")" = "$H2" ]
note "A4 podman secret (env): lines of podman inspect that hold the value: $(in_inspect "ros-a4-$RUN" "$V2") (Podman 4.9.3: 1, 6.2.1: 0; it depends on the version)"
note "A4 podman secret (env): kinds of file of the CONTAINER that hold the value: $(on_disk "$V2")"
podman rm -f -t 0 -v "ros-a4-$RUN" > /dev/null
podman secret rm "$SN" > /dev/null 2>&1

# A5: Quadlet, as the generator prints it (no systemd needed)
QG=
for c in /usr/libexec/podman/quadlet /usr/lib/podman/quadlet /usr/lib/systemd/user-generators/podman-user-generator; do [ -x "$c" ] && QG=$c && break; done
if [ -n "$QG" ]; then
  mkdir -p "$S/q"
  printf '[Container]\nImage=%s\nEnvironment=ROS_KEY=%s\nEnvironmentFile=%s/a2.env\n' "$IMG_BASE" "$V1" "$S" > "$S/q/ros-test.container"
  note "A5 Quadlet generator: $QG"
  if QUADLET_UNIT_DIRS="$S/q" "$QG" -dryrun -user > "$H/quadlet.out" 2>&1; then
    note "A5 Quadlet: the generated ExecStart lines: $(grep -c '^ExecStart=' "$H/quadlet.out"), of them with the value written out: $(grep '^ExecStart=' "$H/quadlet.out" | grep -cF -- "$V1")"
    note "A5 Quadlet: Environment= becomes: $(grep '^ExecStart=' "$H/quadlet.out" | grep -o -e '--env [A-Za-z_]*=' -e ' -e [A-Za-z_]*=' -e '--env-file [^ ]*' | sed 's#--env-file .*/#--env-file .../#' | tr '\n' ' ')"
    note "A5 Quadlet: the generated command uses --replace: $(grep -c -e '--replace' "$H/quadlet.out")"
  else
    note "A5 Quadlet generator did not run (output: $(head -c 120 "$H/quadlet.out" | tr '\n' ' '))"
  fi
else
  skipped "A5 Quadlet" "no quadlet generator found"
fi

###############################################################################
echo "# Part B: files, folders and who may read"
###############################################################################
# B1: a running container, a single file mounted, and the folder mounted, while the file is replaced
printf 'ROS_KEY=%s\n' "$V1" > "$S/ram/.env"; chmod 600 "$S/ram/.env"
podman run -d --name "ros-b1f-$RUN" --label "$LBL" $SO -v "$S/ram/.env:/run/ros-file/.env:ro" "$IMG_BASE" sleep 600 > /dev/null
podman run -d --name "ros-b1d-$RUN" --label "$LBL" $SO -v "$S/ram:/run/ros-dir:ro" "$IMG_BASE" sleep 600 > /dev/null
seen() { podman exec "$1" sh -c "cat $2 2>/dev/null | sed -n 's/^ROS_KEY=//p' | tr -d '\\n' | sha256sum" | cut -d' ' -f1; }
printf 'ROS_KEY=%s\n' "$V2" > "$S/ram/.env.new"; chmod 600 "$S/ram/.env.new"; mv "$S/ram/.env.new" "$S/ram/.env"
r=no; [ "$(seen "ros-b1f-$RUN" /run/ros-file/.env)" = "$H2" ] && r=yes
note "B1 running container, single file mounted: sees a file that was replaced: $r"
expect "B1 running container, single file mounted: does NOT see the replaced file" [ "$r" = no ]
r=no; [ "$(seen "ros-b1d-$RUN" /run/ros-dir/.env)" = "$H2" ] && r=yes
note "B1 running container, folder mounted: sees a file that was replaced: $r"
expect "B1 running container, folder mounted: sees the replaced file" [ "$r" = yes ]
podman restart -t 1 "ros-b1f-$RUN" > /dev/null; wait_running "ros-b1f-$RUN"
r=no; [ "$(seen "ros-b1f-$RUN" /run/ros-file/.env)" = "$H2" ] && r=yes
note "B1 single file mounted: after podman restart it sees the replaced file: $r"
podman rm -f -t 0 -v "ros-b1f-$RUN" "ros-b1d-$RUN" > /dev/null

# B2: who may read a 0600 file of the host user (rootless: container root IS the host user)
ME=$(id -u)
printf 'ROS_KEY=%s\n' "$V1" > "$S/ram/.env"; chmod 600 "$S/ram/.env"
BASEOPT="$SO -v $S/ram:/run/ros:ro -v $WS:/ros/with-secrets.sh:ro -e SECRETS_ENV_FILE=/run/ros/.env"
B=$BASEOPT
podman run --rm $B --entrypoint /bin/sh "$IMG_BASE" /ros/with-secrets.sh sh -c 'printf "%s" "$ROS_KEY" | sha256sum | cut -d" " -f1' > "$H/b2a.out" 2>&1
expect "B2 container root reads a 0600 file of the host user (rootless: root in the container is the host user)" [ "$(cut -d' ' -f1 < "$H/b2a.out")" = "$H1" ]
podman run --rm $B --user 1000:1000 --entrypoint /bin/sh "$IMG_BASE" /ros/with-secrets.sh true > "$H/b2b.out" 2>&1; rc=$?
note "B2 --user 1000:1000 reads the 0600 file of the host user: exit status $rc (the host user is $ME; UID 1000 in the container maps to a subordinate ID, unless the host user is 1000 itself)"
if [ "$ME" != 1000 ]; then
  expect "B2 --user 1000:1000 may NOT read it (exit status 66, a clear message)" sh -c "[ $rc = 66 ] && grep -q 'cannot read' '$H/b2b.out'"
fi
podman run --rm $B --userns=keep-id --user "$ME:$(id -g)" --entrypoint /bin/sh "$IMG_BASE" /ros/with-secrets.sh sh -c 'printf "%s" "$ROS_KEY" | sha256sum | cut -d" " -f1' > "$H/b2c.out" 2>&1
expect "B2 --userns=keep-id with the host user's UID reads the file" [ "$(cut -d' ' -f1 < "$H/b2c.out")" = "$H1" ]
podman run --rm $B --userns=keep-id:uid=1000,gid=1000 --user 1000:1000 --entrypoint /bin/sh "$IMG_BASE" /ros/with-secrets.sh sh -c 'printf "%s" "$ROS_KEY" | sha256sum | cut -d" " -f1' > "$H/b2d.out" 2>&1
expect "B2 --userns=keep-id:uid=1000,gid=1000 --user 1000:1000 reads the file (the host user appears as 1000)" [ "$(cut -d' ' -f1 < "$H/b2d.out")" = "$H1" ]

###############################################################################
echo "# Part C: docker/with-secrets.sh with Podman"
###############################################################################
BASEOPT="$SO -v $S/ram:/run/ros:ro -v $WS:/ros/with-secrets.sh:ro -e SECRETS_ENV_FILE=/run/ros/.env"
B=$BASEOPT
PW=ros-test-$(rand); TOK=ros-test-$(rand); TOKH=$(sha "$TOK")
printf 'POSTGRES_PASSWORD=%s\nROS_TEST_TOKEN=%s\nROS_KEY=%s\n' "$PW" "$TOK" "$V1" > "$S/ram/.env"; chmod 600 "$S/ram/.env"

# C1: way 3, variables, on busybox sh (Alpine) and dash (Debian)
for img in "$IMG_BASE" "$IMG_DEBIAN"; do
  if need_image "$img"; then
    podman run -d --name "ros-c1-$RUN" --label "$LBL" $B --entrypoint /bin/sh "$img" /ros/with-secrets.sh sh -c "$(prog ROS_TEST_TOKEN)" > /dev/null
    wait_running "ros-c1-$RUN"
    expect "C1 variables ($img): the program has the value" [ "$(lastsha "ros-c1-$RUN")" = "$TOKH" ]
    expect "C1 variables ($img): the value is not in podman inspect" [ "$(in_inspect "ros-c1-$RUN" "$TOK")" = 0 ]
    expect "C1 variables ($img): the value is not in this user's Podman storage" [ "$(on_disk "$TOK")" = none ]
    expect "C1 variables ($img): podman exec does not have the value" [ "$(podman exec "ros-c1-$RUN" sh -c 'printenv ROS_TEST_TOKEN | wc -c')" = 0 ]
    printf 'POSTGRES_PASSWORD=%s\nROS_TEST_TOKEN=%s\nROS_KEY=%s\n' "$PW" "$V2" "$V1" > "$S/ram/.env.new"; chmod 600 "$S/ram/.env.new"; mv "$S/ram/.env.new" "$S/ram/.env"
    podman restart -t 1 "ros-c1-$RUN" > /dev/null; wait_running "ros-c1-$RUN"
    expect "C1 variables ($img): after a plain podman restart the program has the NEW value" [ "$(lastsha "ros-c1-$RUN")" = "$H2" ]
    podman rm -f -t 0 -v "ros-c1-$RUN" > /dev/null
    printf 'POSTGRES_PASSWORD=%s\nROS_TEST_TOKEN=%s\nROS_KEY=%s\n' "$PW" "$TOK" "$V1" > "$S/ram/.env.new"; chmod 600 "$S/ram/.env.new"; mv "$S/ram/.env.new" "$S/ram/.env"
  else skipped "C1 $img" "cannot pull"; fi
done

# C2: way 1, files on the container's own tmpfs, as root and as a normal user, restart and crash
for who in root user; do
  if [ "$who" = root ]; then UOPT=""; TOPT="mode=0700"; else UOPT="--user 1000:1000 --userns=keep-id:uid=1000,gid=1000"; TOPT="mode=1777"; fi
  fsha() { podman exec "$1" sh -c 'sha256sum < /run/ros-files/ROS_KEY' 2> /dev/null | cut -d' ' -f1; }
  VA=ros-test-$(rand); HA=$(sha "$VA"); VB=ros-test-$(rand); HB=$(sha "$VB")
  printf 'ROS_KEY=%s\n' "$VA" > "$S/ram/.env.new"; chmod 600 "$S/ram/.env.new"; mv "$S/ram/.env.new" "$S/ram/.env"
  podman run -d --name "ros-c2-$who-$RUN" --label "$LBL" $B $UOPT --tmpfs "/run/ros-files:rw,$TOPT" --entrypoint /bin/sh \
    "$IMG_BASE" /ros/with-secrets.sh --files /run/ros-files sleep 600 > /dev/null
  wait_running "ros-c2-$who-$RUN"; sleep 1
  expect "C2 --files ($who): the first start writes the value" [ "$(fsha "ros-c2-$who-$RUN")" = "$HA" ]
  printf 'ROS_KEY=%s\n' "$VB" > "$S/ram/.env.new"; chmod 600 "$S/ram/.env.new"; mv "$S/ram/.env.new" "$S/ram/.env"
  podman restart -t 1 "ros-c2-$who-$RUN" > /dev/null; wait_running "ros-c2-$who-$RUN"; sleep 1
  expect "C2 --files ($who): after a plain podman restart the program is running" \
    [ "$(podman inspect --format '{{.State.Running}}' "ros-c2-$who-$RUN")" = true ]
  expect "C2 --files ($who): after a plain podman restart the file holds the NEW value" [ "$(fsha "ros-c2-$who-$RUN")" = "$HB" ]
  podman rm -f -t 0 -v "ros-c2-$who-$RUN" > /dev/null
  # a crash and the restart policy
  printf 'ROS_KEY=%s\n' "$VA" > "$S/ram/.env.new"; chmod 600 "$S/ram/.env.new"; mv "$S/ram/.env.new" "$S/ram/.env"
  podman run -d --name "ros-c2c-$who-$RUN" --label "$LBL" $B $UOPT --restart on-failure:3 --tmpfs "/run/ros-files:rw,$TOPT" --entrypoint /bin/sh \
    "$IMG_BASE" /ros/with-secrets.sh --files /run/ros-files sh -c 'sha256sum < /run/ros-files/ROS_KEY | cut -c1-64; if [ -e /run/ros-files/seen ]; then echo SURVIVED; fi; : > /run/ros-files/seen; sleep 6; exit 1' > /dev/null
  sleep 1
  printf 'ROS_KEY=%s\n' "$VB" > "$S/ram/.env.new"; chmod 600 "$S/ram/.env.new"; mv "$S/ram/.env.new" "$S/ram/.env"
  i=0; while [ "$i" -lt 40 ]; do [ "$(podman inspect --format '{{.RestartCount}}' "ros-c2c-$who-$RUN" 2> /dev/null)" -ge 1 ] 2> /dev/null && break; sleep 1; i=$((i + 1)); done
  sleep 2
  podman logs "ros-c2c-$who-$RUN" > "$H/c2c.out" 2>&1
  rc_count=$(podman inspect --format '{{.RestartCount}}' "ros-c2c-$who-$RUN" 2> /dev/null)
  note "C2 --files ($who): RestartCount after the crash: ${rc_count:-unknown}"
  expect "C2 --files ($who): the restart policy started the program again after a crash" [ "${rc_count:-0}" -ge 1 ]
  expect "C2 --files ($who): after the crash the program saw the NEW value" sh -c "grep -qx '$HB' '$H/c2c.out'"
  expect "C2 --files ($who): the files of the first start did not survive the crash" sh -c "! grep -q SURVIVED '$H/c2c.out'"
  podman rm -f -t 0 -v "ros-c2c-$who-$RUN" > /dev/null
done

# C3: way 1 with postgres, a program that reads *_FILE
printf 'POSTGRES_PASSWORD=%s\nROS_TEST_TOKEN=%s\nROS_KEY=%s\n' "$PW" "$TOK" "$V1" > "$S/ram/.env.new"; chmod 600 "$S/ram/.env.new"; mv "$S/ram/.env.new" "$S/ram/.env"
if need_image "$IMG_PG"; then
  podman run -d --name "ros-c3-$RUN" --label "$LBL" $B --tmpfs /run/ros-files:rw,mode=0700 \
    -e POSTGRES_PASSWORD_FILE=/run/ros-files/POSTGRES_PASSWORD --entrypoint /bin/sh "$IMG_PG" \
    /ros/with-secrets.sh --files /run/ros-files docker-entrypoint.sh postgres > /dev/null
  i=0; while [ "$i" -lt 90 ]; do podman exec "ros-c3-$RUN" pg_isready -h 127.0.0.1 -q 2> /dev/null && break; sleep 1; i=$((i + 1)); done
  expect "C3 postgres: the server is up" podman exec "ros-c3-$RUN" pg_isready -h 127.0.0.1 -q
  # shellcheck disable=SC2016 # expands inside the container
  pg_login() { podman exec -e "PGPASSWORD=$1" "ros-c3-$RUN" sh -c 'psql -h "$(hostname -i)" -U postgres -tAc "select 1" > /dev/null 2>&1'; }
  pg_login_fails() { ! pg_login "$1"; }
  expect "C3 postgres: the right password logs in" pg_login "$PW"
  expect "C3 postgres: a wrong password is refused" pg_login_fails "wrong-$PW"
  expect "C3 postgres: the value is not in podman inspect" [ "$(in_inspect "ros-c3-$RUN" "$PW")" = 0 ]
  podman rm -f -t 0 -v "ros-c3-$RUN" > /dev/null
else skipped "C3 postgres" "cannot pull $IMG_PG"; fi

# C4: an image without a shell; and a missing file
if need_image "$IMG_NOSHELL"; then
  podman run --rm $B --entrypoint /bin/sh "$IMG_NOSHELL" /ros/with-secrets.sh true > "$H/c4.out" 2>&1
  note "C4 image without a shell: $(head -c 160 "$H/c4.out" | tr '\n' ' ')"
  expect "C4 image without a shell: Podman refuses to start /bin/sh" sh -c "grep -qiE 'no such file|not found|executable file' '$H/c4.out'"
else skipped "C4 no shell" "cannot pull $IMG_NOSHELL"; fi
mv "$S/ram/.env" "$S/ram/.env.gone"
podman run --rm $B --entrypoint /bin/sh "$IMG_BASE" /ros/with-secrets.sh true > "$H/c5.out" 2>&1; rc=$?
expect "C5 missing file: the container stops with exit status 66" [ "$rc" = 66 ]
mv "$S/ram/.env.gone" "$S/ram/.env"

###############################################################################
echo "# Part D: tests/run.sh on this host"
###############################################################################
if [ -f "$REPO/tests/run.sh" ]; then
  sh "$REPO/tests/run.sh" > "$H/d.out" 2>&1; rc=$?
  summary=$(grep -E '^passed=' "$H/d.out" | tail -n 1)
  if [ "$rc" = 0 ]; then ok "D tests/run.sh on this host: $summary"; else not_ok "D tests/run.sh on this host" "$(grep -E '^FAIL' "$H/d.out" | head -n 5 | tr '\n' ' ') $summary"; fi
  expect "D the Linux-only hook tests ran" sh -c "grep -q 'ok   commit hooks: one hook runs' '$H/d.out'"
  note "D skipped tests: $(grep -c '^skip' "$H/d.out")"
fi

echo "passed=$pass failed=$fail skipped=$skip"
[ "$fail" -eq 0 ]
