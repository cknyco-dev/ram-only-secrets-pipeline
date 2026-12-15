#!/bin/sh
# tests/docker.sh -- measurements and checks behind documentation/CONTAINERS.md
# (Section 9), run against a real Docker engine.
#
#   sh tests/docker.sh
#
# Needs a working `docker` (Docker Desktop, or Docker Engine on Linux; for the
# tests that read the engine's own files: root, or Docker Desktop, or rootless
# Docker). Without a reachable daemon it says so and stops with status 0.
# Uses only made-up values, prints counts and results, never a value. Leaves
# nothing behind: every container, volume, network and scratch folder it makes
# is removed at the end (also on failure), and so is every image it pulled.
#
# Part A  where does a value end up, per way of handing it to a container
# Part B  docker/with-secrets.sh with several different images
# Part C  tests/run.sh on Linux, in a Debian and an Alpine container
#
# Image names can be changed: IMG_BASE IMG_PG IMG_REDIS IMG_NGINX IMG_NODE
# IMG_NOSHELL IMG_DEBIAN IMG_ALPINE.
# $B holds several docker options on purpose and is expanded unquoted.
# shellcheck disable=SC2086
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(dirname "$HERE")
WS=$REPO/docker/with-secrets.sh

IMG_BASE=${IMG_BASE:-alpine:3}
IMG_PG=${IMG_PG:-postgres:alpine}
IMG_REDIS=${IMG_REDIS:-redis:alpine}
IMG_NGINX=${IMG_NGINX:-nginx:alpine}
IMG_NODE=${IMG_NODE:-node:lts-slim}
IMG_NOSHELL=${IMG_NOSHELL:-traefik/whoami}
IMG_DEBIAN=${IMG_DEBIAN:-debian:stable-slim}
IMG_ALPINE=${IMG_ALPINE:-alpine:3}

if ! command -v docker > /dev/null 2>&1; then echo "skip: docker is not installed"; exit 0; fi
if ! docker info > /dev/null 2>&1; then echo "skip: no Docker daemon is reachable (is Docker Desktop running?)"; exit 0; fi

pass=0 fail=0 skip=0
ok()      { pass=$((pass + 1)); printf '%s\n' "ok   $1"; }
not_ok()  { fail=$((fail + 1)); printf '%s\n' "FAIL $1"; [ -n "${2:-}" ] && printf '     %s\n' "$2"; }
skipped() { skip=$((skip + 1)); printf '%s\n' "skip $1 ($2)"; }
note()    { printf '%s\n' "note $*"; }
expect()  { en=$1; shift; if "$@"; then ok "$en"; else not_ok "$en" "condition failed: $*"; fi; }

# --- The engine ----------------------------------------------------------------
INFO=$(docker info --format '{{.OperatingSystem}}|{{.DockerRootDir}}|{{.SecurityOptions}}|{{.ServerVersion}}' 2>/dev/null)
OSNAME=${INFO%%'|'*}; REST=${INFO#*'|'}
DOCKER_ROOT=${REST%%'|'*}; REST=${REST#*'|'}
SECOPT=${REST%%'|'*}; SERVER_VERSION=${REST#*'|'}
DESKTOP=0 ROOTLESS=0
case $OSNAME in *[Dd]ocker\ [Dd]esktop*) DESKTOP=1 ;; esac
case $SECOPT in *rootless*) ROOTLESS=1 ;; esac
COMPOSE_VERSION=$(docker compose version --short 2>/dev/null || echo none)
note "engine: Docker $SERVER_VERSION, compose $COMPOSE_VERSION, desktop=$DESKTOP rootless=$ROOTLESS, data root $DOCKER_ROOT"

# vm SCRIPT: run SCRIPT with sh, as root, on the machine the engine runs on
# (for Docker Desktop that is its Linux VM). Prints nothing and fails when
# that is not possible.
vm() {
  if [ "$DESKTOP" = 1 ]; then
    docker run --rm -i --privileged --pid=host "$IMG_BASE" nsenter -t 1 -m -u -n -i -- sh -c "$1"
  elif [ "$ROOTLESS" = 1 ] || [ "$(id -u)" = 0 ]; then
    sh -c "$1"
  else
    return 1
  fi
}
CAN_VM=0
if vm 'true' > /dev/null 2>&1; then CAN_VM=1; fi

# --- Clean up, always -----------------------------------------------------------
RUN=$$
# Scratch folder on the engine's machine. Docker Desktop for Mac and Windows
# maps /tmp, /Users, /private and /Volumes from the host into bind mounts, so
# there it has to be a folder that only the VM has.
if [ "$DESKTOP" = 1 ]; then S=/var/lib/ros-docker-test.$RUN; else S=/tmp/ros-docker-test.$RUN; fi
H=$(mktemp -d "${TMPDIR:-/tmp}/ros-docker-test.XXXXXX")   # scratch folder on this machine
PULLED=
have_image() { docker image inspect "$1" > /dev/null 2>&1; }
need_image() {
  if ! have_image "$1"; then
    echo "pull $1"
    if docker pull -q "$1" > /dev/null 2>&1; then PULLED="$PULLED $1"; else return 1; fi
  fi
}
cleanup() {
  for c in $(docker ps -aq --filter "label=ros-test=$RUN" 2> /dev/null); do docker rm -fv "$c" > /dev/null 2>&1; done
  for p in $(docker compose ls -aq --filter name="ros$RUN" 2> /dev/null); do docker compose -p "$p" down -v > /dev/null 2>&1; done
  docker volume rm -f "ros-test-$RUN" > /dev/null 2>&1
  if [ "$CAN_VM" = 1 ]; then vm "umount $S/ram 2>/dev/null; rm -rf $S" > /dev/null 2>&1; fi
  rm -rf "$H"
  # The helper containers above may still be going away: try twice.
  for i in $PULLED; do docker image rm "$i" > /dev/null 2>&1 || { sleep 2; docker image rm "$i" > /dev/null 2>&1; }; done
  for i in $PULLED; do if have_image "$i"; then echo "note: the image $i is still there; remove it with: docker image rm $i"; fi; done
}
trap cleanup EXIT
trap 'exit 1' INT TERM

# --- Helpers --------------------------------------------------------------------
rand() { od -An -N8 -tx1 /dev/urandom | tr -d ' \n'; }
sha() { printf '%s' "$1" | sha256sum | cut -d' ' -f1; }
LBL="ros-test=$RUN"
# cid NAME: the container's id
cid() { docker inspect --format '{{.Id}}' "$1" 2> /dev/null; }
# in_inspect NAME VALUE: how many lines of `docker inspect NAME` hold VALUE
in_inspect() { docker inspect "$1" 2> /dev/null | grep -cF -- "$2"; }
# on_disk NAME VALUE: the files in the container's folder of the engine that hold VALUE (names only)
on_disk() {
  [ "$CAN_VM" = 1 ] || { echo "not-readable"; return; }
  r=$(vm "grep -rlF -- '$2' '$DOCKER_ROOT/containers/$(cid "$1")' 2>/dev/null" | sed 's#.*/##' | sort | tr '\n' ' ')
  echo "${r:-none}"
}
# exec_sha NAME VARIABLE: sha256 of the value of VARIABLE in the main process of the
# container, read from /proc/1/environ
env1_sha() {
  docker exec "$1" sh -c "tr '\\0' '\\n' < /proc/1/environ | sed -n 's/^$2=//p' | head -n 1 | tr -d '\\n' | sha256sum" 2> /dev/null | cut -d' ' -f1
}
wait_running() { i=0; while [ "$i" -lt 40 ]; do [ "$(docker inspect --format '{{.State.Running}}' "$1" 2> /dev/null)" = true ] && return 0; sleep 0.5; i=$((i + 1)); done; return 1; }

need_image "$IMG_BASE" || { echo "skip: cannot pull $IMG_BASE"; exit 0; }
[ "$CAN_VM" = 1 ] && vm "mkdir -p $S" > /dev/null 2>&1

###############################################################################
echo "# Part A: where does a value end up?"
###############################################################################
V1=ros-test-$(rand)
H1=$(sha "$V1")

# A1: docker run -e
docker run -d --name "ros-a1-$RUN" --label "$LBL" -e "ROS_KEY=$V1" "$IMG_BASE" sleep 600 > /dev/null
expect "A1 docker run -e: the value is in docker inspect" [ "$(in_inspect "ros-a1-$RUN" "$V1")" -ge 1 ]
if [ "$CAN_VM" = 1 ]; then
  d=$(on_disk "ros-a1-$RUN" "$V1"); note "A1 docker run -e: files of the engine that hold the value: $d"
  case $d in *config.v2.json*) ok "A1 docker run -e: the value is on the disk of the engine (config.v2.json)" ;; *) not_ok "A1 docker run -e: expected config.v2.json to hold the value" "$d" ;; esac
else skipped "A1 disk check" "cannot read the engine's data root"; fi
expect "A1 docker exec sees the variable" [ "$(docker exec "ros-a1-$RUN" printenv ROS_KEY | sha256sum | cut -d' ' -f1)" = "$(sha "$V1
")" ]
# a restart keeps what was given at creation
docker restart "ros-a1-$RUN" > /dev/null
expect "A1 docker restart keeps the value given at creation" [ "$(env1_sha "ros-a1-$RUN" ROS_KEY)" = "$H1" ]
docker rm -fv "ros-a1-$RUN" > /dev/null

# A2: docker run --env-file
printf 'ROS_KEY=%s\n' "$V1" > "$H/a2.env"
docker run -d --name "ros-a2-$RUN" --label "$LBL" --env-file "$H/a2.env" "$IMG_BASE" sleep 600 > /dev/null
expect "A2 docker run --env-file: the value is in docker inspect" [ "$(in_inspect "ros-a2-$RUN" "$V1")" -ge 1 ]
if [ "$CAN_VM" = 1 ]; then
  d=$(on_disk "ros-a2-$RUN" "$V1"); note "A2 docker run --env-file: files of the engine that hold the value: $d"
  case $d in *config.v2.json*) ok "A2 docker run --env-file: the value is on the disk of the engine" ;; *) not_ok "A2 expected config.v2.json to hold the value" "$d" ;; esac
fi
V2=ros-test-$(rand); H2=$(sha "$V2")
printf 'ROS_KEY=%s\n' "$V2" > "$H/a2.env"
docker restart "ros-a2-$RUN" > /dev/null
expect "A2 docker restart does not read the --env-file again" [ "$(env1_sha "ros-a2-$RUN" ROS_KEY)" = "$H1" ]
docker rm -fv "ros-a2-$RUN" > /dev/null

# A3 to A6: Compose
if [ "$COMPOSE_VERSION" = none ]; then
  skipped "A3-A6 Compose" "docker compose is not installed"
else
  P=ros$RUN
  mkdir -p "$H/c"
  cd "$H/c" || exit 1

  # A3: env_file
  printf 'ROS_KEY=%s\n' "$V1" > a3.env
  cat > compose.yml <<EOF
services:
  app:
    image: $IMG_BASE
    command: sleep 600
    labels: ["ros-test=$RUN"]
    env_file: [a3.env]
EOF
  docker compose -p "$P" up -d > /dev/null 2>&1
  C=$(docker compose -p "$P" ps -q app)
  expect "A3 Compose env_file: the value is in docker inspect" [ "$(docker inspect "$C" | grep -cF -- "$V1")" -ge 1 ]
  if [ "$CAN_VM" = 1 ]; then
    d=$(vm "grep -rlF -- '$V1' '$DOCKER_ROOT/containers/$C' 2>/dev/null" | sed 's#.*/##' | sort | tr '\n' ' ')
    note "A3 Compose env_file: files of the engine that hold the value: ${d:-none}"
    case $d in *config.v2.json*) ok "A3 Compose env_file: the value is on the disk of the engine" ;; *) not_ok "A3 expected config.v2.json to hold the value" "$d" ;; esac
  fi
  printf 'ROS_KEY=%s\n' "$V2" > a3.env
  docker compose -p "$P" restart > /dev/null 2>&1
  expect "A3 Compose env_file: docker compose restart keeps the old value" [ "$(env1_sha "$C" ROS_KEY)" = "$H1" ]
  docker compose -p "$P" up -d > /dev/null 2>&1
  C2=$(docker compose -p "$P" ps -q app)
  expect "A3 Compose env_file: docker compose up -d makes a new container" [ "$C2" != "$C" ]
  expect "A3 Compose env_file: the new container has the new value" [ "$(env1_sha "$C2" ROS_KEY)" = "$H2" ]
  docker compose -p "$P" down -v > /dev/null 2>&1

  # A4: environment: with the value in the file
  cat > compose.yml <<EOF
services:
  app:
    image: $IMG_BASE
    command: sleep 600
    labels: ["ros-test=$RUN"]
    environment:
      ROS_KEY: $V1
EOF
  docker compose -p "$P" up -d > /dev/null 2>&1
  C=$(docker compose -p "$P" ps -q app)
  expect "A4 Compose environment: the value is in docker inspect" [ "$(docker inspect "$C" | grep -cF -- "$V1")" -ge 1 ]
  if [ "$CAN_VM" = 1 ]; then
    d=$(vm "grep -rlF -- '$V1' '$DOCKER_ROOT/containers/$C' 2>/dev/null" | sed 's#.*/##' | sort | tr '\n' ' ')
    note "A4 Compose environment: files of the engine that hold the value: ${d:-none}"
    case $d in *config.v2.json*) ok "A4 Compose environment: the value is on the disk of the engine" ;; *) not_ok "A4 expected config.v2.json to hold the value" "$d" ;; esac
  fi
  docker compose -p "$P" down -v > /dev/null 2>&1

  # A4b: environment: with a name only, the value comes from the shell
  cat > compose.yml <<EOF
services:
  app:
    image: $IMG_BASE
    command: sleep 600
    labels: ["ros-test=$RUN"]
    environment:
      - ROS_KEY
EOF
  ROS_KEY=$V1 docker compose -p "$P" up -d > /dev/null 2>&1
  C=$(docker compose -p "$P" ps -q app)
  expect "A4b Compose environment (name only): the value is in docker inspect" [ "$(docker inspect "$C" | grep -cF -- "$V1")" -ge 1 ]
  if [ "$CAN_VM" = 1 ]; then
    d=$(vm "grep -rlF -- '$V1' '$DOCKER_ROOT/containers/$C' 2>/dev/null" | sed 's#.*/##' | sort | tr '\n' ' ')
    note "A4b Compose environment (name only): files of the engine that hold the value: ${d:-none}"
  fi
  docker compose -p "$P" down -v > /dev/null 2>&1

  # A5: secrets: with file:
  printf '%s' "$V1" > "$H/c/a5.secret"
  cat > compose.yml <<EOF
services:
  app:
    image: $IMG_BASE
    command: sleep 600
    labels: ["ros-test=$RUN"]
    secrets: [tok]
secrets:
  tok:
    file: ./a5.secret
EOF
  docker compose -p "$P" up -d > /dev/null 2>&1
  C=$(docker compose -p "$P" ps -q app)
  note "A5 Compose secrets (file): mounts: $(docker inspect --format '{{range .Mounts}}{{.Type}}:{{.Destination}}:rw={{.RW}} {{end}}' "$C")"
  note "A5 Compose secrets (file): file seen in the container: $(docker exec "$C" sh -c 'ls -ln /run/secrets/tok' 2>&1 | sed 's/ [^ ]*$//')"
  expect "A5 Compose secrets (file): the value is not in docker inspect" [ "$(docker inspect "$C" | grep -cF -- "$V1")" = 0 ]
  if [ "$CAN_VM" = 1 ]; then
    d=$(vm "grep -rlF -- '$V1' '$DOCKER_ROOT/containers/$C' 2>/dev/null" | sed 's#.*/##' | sort | tr '\n' ' ')
    expect "A5 Compose secrets (file): the value is not in the engine's folder of the container" [ -z "$d" ]
  fi
  expect "A5 Compose secrets (file): the container sees the value in /run/secrets/tok" \
    [ "$(docker exec "$C" sh -c 'cat /run/secrets/tok' | sha256sum | cut -d' ' -f1)" = "$H1" ]
  # change in place (same inode), then with a new file (new inode)
  printf '%s' "$V2" > "$H/c/a5.secret"
  note "A5 Compose secrets (file): after a write in place the container sees the new value: $([ "$(docker exec "$C" cat /run/secrets/tok | sha256sum | cut -d' ' -f1)" = "$H2" ] && echo yes || echo no)"
  V3=ros-test-$(rand); H3=$(sha "$V3")
  printf '%s' "$V3" > "$H/c/a5.new"; mv "$H/c/a5.new" "$H/c/a5.secret"
  note "A5 Compose secrets (file): after replacing the file the container sees the new value: $([ "$(docker exec "$C" cat /run/secrets/tok | sha256sum | cut -d' ' -f1)" = "$H3" ] && echo yes || echo no)"
  docker compose -p "$P" restart > /dev/null 2>&1
  note "A5 Compose secrets (file): after docker compose restart the container sees the new value: $([ "$(docker exec "$C" cat /run/secrets/tok | sha256sum | cut -d' ' -f1)" = "$H3" ] && echo yes || echo no)"
  docker compose -p "$P" down -v > /dev/null 2>&1

  # A6: secrets: with environment:
  cat > compose.yml <<EOF
services:
  app:
    image: $IMG_BASE
    command: sleep 600
    labels: ["ros-test=$RUN"]
    secrets: [tok]
secrets:
  tok:
    environment: ROS_SECRET_SRC
EOF
  ROS_SECRET_SRC=$V1 docker compose -p "$P" up -d > /dev/null 2>&1
  C=$(docker compose -p "$P" ps -q app)
  note "A6 Compose secrets (environment): mounts: $(docker inspect --format '{{range .Mounts}}{{.Type}}:{{.Destination}}:rw={{.RW}} {{end}}' "$C")"
  note "A6 Compose secrets (environment): file seen in the container: $(docker exec "$C" sh -c 'ls -ln /run/secrets/tok' 2>&1 | sed 's/ [^ ]*$//')"
  expect "A6 Compose secrets (environment): the value is not in docker inspect" [ "$(docker inspect "$C" | grep -cF -- "$V1")" = 0 ]
  if [ "$CAN_VM" = 1 ]; then
    d=$(vm "grep -rlF -- '$V1' '$DOCKER_ROOT/containers/$C' 2>/dev/null" | sed 's#.*/##' | sort | tr '\n' ' ')
    note "A6 Compose secrets (environment): files of the engine's folder of the container that hold the value: ${d:-none}"
  fi
  note "A6 Compose secrets (environment): docker diff lists the file as a change of the container's own file system: $(docker diff "$C" 2>/dev/null | grep -c 'secrets')"
  up=$(docker inspect --format '{{.GraphDriver.Data.UpperDir}}' "$C" 2>/dev/null)
  if [ "$CAN_VM" = 1 ] && [ -n "$up" ] && [ "$up" != "<no value>" ]; then
    note "A6 Compose secrets (environment): the file is in the container's writable layer on the engine's disk: $(vm "grep -rlF -- '$V1' '$up' 2>/dev/null | wc -l | tr -d ' '") file(s) hold the value"
  else
    note "A6 Compose secrets (environment): writable layer not found (image store: $(docker info --format '{{.DriverStatus}}' 2>/dev/null | head -c 80))"
  fi
  docker compose -p "$P" restart > /dev/null 2>&1
  note "A6 Compose secrets (environment): after docker compose restart the file is still there: $(docker exec "$C" sh -c 'test -s /run/secrets/tok && echo yes || echo no' 2>&1)"
  docker compose -p "$P" down -v > /dev/null 2>&1
  cd "$HERE" || exit 1
fi

# A7: a folder of a tmpfs, mounted read-only, and the start script
if [ "$CAN_VM" = 1 ]; then
  vm "mkdir -p $S/ram && mount -t tmpfs -o size=1m,mode=0755 tmpfs $S/ram && cp /dev/null $S/ram/.env" > /dev/null 2>&1
  vm "printf 'ROS_KEY=%s\n' '$V1' > $S/ram/.env; chmod 600 $S/ram/.env" > /dev/null 2>&1
  # the start script lives on the engine's machine too (on Docker Desktop the
  # host's home is shared, but keep the test independent of that)
  vm "cat > $S/with-secrets.sh" < "$WS" > /dev/null 2>&1
  vm "chmod 644 $S/with-secrets.sh" > /dev/null 2>&1
  docker run -d --name "ros-a7-$RUN" --label "$LBL" -v "$S/ram:/run/ros:ro" -v "$S/with-secrets.sh:/ros/with-secrets.sh:ro" \
    -e SECRETS_ENV_FILE=/run/ros/.env --entrypoint /bin/sh "$IMG_BASE" /ros/with-secrets.sh sleep 600 > /dev/null
  wait_running "ros-a7-$RUN"
  expect "A7 start script: the value is not in docker inspect" [ "$(in_inspect "ros-a7-$RUN" "$V1")" = 0 ]
  d=$(on_disk "ros-a7-$RUN" "$V1")
  expect "A7 start script: the value is not in the engine's folder of the container" [ "$d" = none ]
  expect "A7 start script: the program has the value (read from /proc/1/environ)" [ "$(env1_sha "ros-a7-$RUN" ROS_KEY)" = "$H1" ]
  expect "A7 start script: docker exec does not have the value" [ "$(docker exec "ros-a7-$RUN" sh -c 'printenv ROS_KEY | wc -c')" = 0 ]
  expect "A7 start script: docker inspect lists the file name variable only" \
    [ "$(docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "ros-a7-$RUN" | sed 's/=.*//' | grep -c '^ROS_KEY$')" = 0 ]
  # a commit replaces the file; the folder mount sees it
  vm "printf 'ROS_KEY=%s\n' '$V2' > $S/ram/.env.new; chmod 600 $S/ram/.env.new; mv $S/ram/.env.new $S/ram/.env" > /dev/null 2>&1
  expect "A7 start script: without a restart the program keeps its old value" [ "$(env1_sha "ros-a7-$RUN" ROS_KEY)" = "$H1" ]
  docker restart "ros-a7-$RUN" > /dev/null; wait_running "ros-a7-$RUN"
  expect "A7 start script: after a plain docker restart the program has the new value" [ "$(env1_sha "ros-a7-$RUN" ROS_KEY)" = "$H2" ]
  docker rm -fv "ros-a7-$RUN" > /dev/null

  # A8: a single file mounted, and the folder mounted, while the file is replaced
  docker run -d --name "ros-a8f-$RUN" --label "$LBL" -v "$S/ram/.env:/run/ros-file/.env:ro" "$IMG_BASE" sleep 600 > /dev/null
  docker run -d --name "ros-a8d-$RUN" --label "$LBL" -v "$S/ram:/run/ros-dir:ro" "$IMG_BASE" sleep 600 > /dev/null
  wait_running "ros-a8f-$RUN"; wait_running "ros-a8d-$RUN"
  seen() { docker exec "$1" sh -c "cat $2 2>/dev/null | sed -n 's/^ROS_KEY=//p' | tr -d '\\n' | sha256sum" | cut -d' ' -f1; }
  V3=ros-test-$(rand); H3=$(sha "$V3")
  vm "printf 'ROS_KEY=%s\n' '$V3' > $S/ram/.env.new; chmod 600 $S/ram/.env.new; mv $S/ram/.env.new $S/ram/.env" > /dev/null 2>&1
  r=no; [ "$(seen "ros-a8f-$RUN" /run/ros-file/.env)" = "$H3" ] && r=yes
  note "A8 running container, single file mounted: sees a file that was replaced: $r"
  expect "A8 running container, single file mounted: does NOT see the replaced file (it keeps the old inode)" [ "$r" = no ]
  r=no; [ "$(seen "ros-a8d-$RUN" /run/ros-dir/.env)" = "$H3" ] && r=yes
  note "A8 running container, folder mounted: sees a file that was replaced: $r"
  expect "A8 running container, folder mounted: sees the replaced file" [ "$r" = yes ]
  docker restart "ros-a8f-$RUN" > /dev/null; wait_running "ros-a8f-$RUN"
  r=no; [ "$(seen "ros-a8f-$RUN" /run/ros-file/.env)" = "$H3" ] && r=yes
  note "A8 single file mounted: after docker restart it sees the replaced file: $r"
  docker rm -fv "ros-a8f-$RUN" "ros-a8d-$RUN" > /dev/null
else
  skipped "A7-A8 folder and file mounts" "cannot work on the engine's machine (needs Docker Desktop, rootless Docker or root)"
fi

###############################################################################
echo "# Part B: docker/with-secrets.sh with different images"
###############################################################################
if [ "$CAN_VM" != 1 ]; then
  skipped "Part B" "needs a folder on the engine's machine"
else
  # a fresh tmpfs folder with the bundle
  PW=ros-test-$(rand)
  TOK=ros-test-$(rand); TOKH=$(sha "$TOK")
  vm "printf 'POSTGRES_PASSWORD=%s\nROS_TEST_TOKEN=%s\nREDIS_PASSWORD=%s\n' '$PW' '$TOK' '$PW' > $S/ram/.env; chmod 600 $S/ram/.env" > /dev/null 2>&1
  B="-v $S/ram:/run/ros:ro -v $S/with-secrets.sh:/ros/with-secrets.sh:ro -e SECRETS_ENV_FILE=/run/ros/.env"

  # B0: what is an image's own ENTRYPOINT and CMD?
  for i in "$IMG_REDIS" "$IMG_NGINX" "$IMG_NODE" "$IMG_PG"; do
    if need_image "$i"; then
      note "B0 $i: ENTRYPOINT CMD = $(docker image inspect --format '{{json .Config.Entrypoint}} {{json .Config.Cmd}}' "$i")"
    fi
  done
  if need_image "$IMG_REDIS"; then
    r=$(docker run --rm --entrypoint /bin/echo "$IMG_REDIS" 2>&1 | wc -c | tr -d ' ')
    note "B0 docker run --entrypoint X IMAGE: the image's CMD is passed on to X: $([ "$r" -gt 1 ] && echo yes || echo no) (output bytes $r)"
  fi

  # B1: postgres, a program that reads *_FILE
  if need_image "$IMG_PG"; then
    docker run -d --name "ros-b1-$RUN" --label "$LBL" $B --tmpfs /run/ros-files:rw,mode=0700 \
      -e POSTGRES_PASSWORD_FILE=/run/ros-files/POSTGRES_PASSWORD --entrypoint /bin/sh "$IMG_PG" \
      /ros/with-secrets.sh --files /run/ros-files docker-entrypoint.sh postgres > /dev/null
    i=0; while [ "$i" -lt 60 ]; do docker exec "ros-b1-$RUN" pg_isready -h 127.0.0.1 -q 2> /dev/null && break; sleep 1; i=$((i + 1)); done
    expect "B1 postgres: the server is up" docker exec "ros-b1-$RUN" pg_isready -h 127.0.0.1 -q
    # The image trusts 127.0.0.1 and asks for the password on the container's own address.
    # shellcheck disable=SC2016 # expands inside the container
    pg_login() { docker exec -e "PGPASSWORD=$1" "ros-b1-$RUN" sh -c 'psql -h "$(hostname -i)" -U postgres -tAc "select 1" > /dev/null 2>&1'; }
    pg_login_fails() { ! pg_login "$1"; }
    expect "B1 postgres: the right password logs in" pg_login "$PW"
    expect "B1 postgres: a wrong password is refused" pg_login_fails "wrong-$PW"
    expect "B1 postgres: the value is not in docker inspect" [ "$(in_inspect "ros-b1-$RUN" "$PW")" = 0 ]
    expect "B1 postgres: the value is not in the engine's folder of the container" [ "$(on_disk "ros-b1-$RUN" "$PW")" = none ]
    expect "B1 postgres: the files are in a tmpfs" docker exec "ros-b1-$RUN" sh -c "grep -q ' /run/ros-files .* - tmpfs ' /proc/self/mountinfo"
    docker rm -fv "ros-b1-$RUN" > /dev/null
    # the same without a tmpfs: the script refuses
    docker run --rm $B -e POSTGRES_PASSWORD_FILE=/x --entrypoint /bin/sh "$IMG_PG" /ros/with-secrets.sh --files /tmp true > "$H/b1.out" 2>&1
    expect "B1 postgres: --files on a directory that is not a tmpfs is refused" grep -q 'not a tmpfs or ramfs' "$H/b1.out"
  else skipped "B1 postgres" "cannot pull $IMG_PG"; fi

  # B2: redis on busybox sh
  if need_image "$IMG_REDIS"; then
    docker run -d --name "ros-b2-$RUN" --label "$LBL" $B --entrypoint /bin/sh "$IMG_REDIS" \
      /ros/with-secrets.sh sh -c 'exec redis-server --requirepass "$REDIS_PASSWORD"' > /dev/null
    sleep 2
    expect "B2 redis (busybox sh): the right password works" [ "$(docker exec "ros-b2-$RUN" redis-cli -a "$PW" --no-auth-warning ping 2>&1)" = PONG ]
    expect "B2 redis (busybox sh): no password is refused" sh -c "docker exec ros-b2-$RUN redis-cli ping 2>&1 | grep -q NOAUTH"
    expect "B2 redis (busybox sh): the value is not in docker inspect" [ "$(in_inspect "ros-b2-$RUN" "$PW")" = 0 ]
    note "B2 redis: the program's own /proc/1/environ still holds REDIS_PASSWORD: $(docker exec "ros-b2-$RUN" sh -c 'tr "\\0" "\\n" < /proc/1/environ | grep -c "^REDIS_PASSWORD="')"
    docker rm -fv "ros-b2-$RUN" > /dev/null
  else skipped "B2 redis" "cannot pull $IMG_REDIS"; fi

  # B3: nginx on alpine, values in a template through the image's own entrypoint
  if need_image "$IMG_NGINX"; then
    vm "mkdir -p $S/tpl && printf 'server { listen 8080; add_header X-Ros-Test \"\${ROS_TEST_TOKEN}\"; location / { return 200 ok; } }\n' > $S/tpl/default.conf.template" > /dev/null 2>&1
    docker run -d --name "ros-b3-$RUN" --label "$LBL" $B -v "$S/tpl:/etc/nginx/templates:ro" --entrypoint /bin/sh "$IMG_NGINX" \
      /ros/with-secrets.sh /docker-entrypoint.sh nginx -g 'daemon off;' > /dev/null
    sleep 3
    hdr=$(docker exec "ros-b3-$RUN" wget -q -S -O /dev/null http://127.0.0.1:8080/ 2>&1 | sed -n 's/^ *X-Ros-Test: //p' | tr -d '\r\n')
    expect "B3 nginx (alpine): the image's own entrypoint filled the template with the value" [ "$(sha "$hdr")" = "$TOKH" ]
    expect "B3 nginx (alpine): the value is not in docker inspect" [ "$(in_inspect "ros-b3-$RUN" "$TOK")" = 0 ]
    note "B3 nginx: the generated configuration file holds the value, on the container's own layer: $(docker exec "ros-b3-$RUN" sh -c 'grep -c X-Ros-Test /etc/nginx/conf.d/default.conf')"
    docker rm -fv "ros-b3-$RUN" > /dev/null
  else skipped "B3 nginx" "cannot pull $IMG_NGINX"; fi

  # B4/B5: node on Debian, as root and as a normal user
  if need_image "$IMG_NODE"; then
    JS='process.stdout.write(require("crypto").createHash("sha256").update(process.env.ROS_TEST_TOKEN||"").digest("hex"))'
    r=$(docker run --rm $B --entrypoint /bin/sh "$IMG_NODE" /ros/with-secrets.sh docker-entrypoint.sh node -e "$JS" 2>&1)
    expect "B4 node (Debian, root): the program has the value" [ "$r" = "$TOKH" ]
    # B5: a normal user. The file belongs to root, mode 600: not readable.
    r=$(docker run --rm $B --user 1000:1000 --entrypoint /bin/sh "$IMG_NODE" /ros/with-secrets.sh node -e "$JS" 2>&1)
    case $r in *"cannot read"*) ok "B5 node as uid 1000: a file of root, mode 600, stops the start with a clear message" ;; *) not_ok "B5 expected 'cannot read'" "$r" ;; esac
    vm "chown 1000:1000 $S/ram/.env" > /dev/null 2>&1
    r=$(docker run --rm $B --user 1000:1000 --entrypoint /bin/sh "$IMG_NODE" /ros/with-secrets.sh node -e "$JS" 2>&1)
    expect "B5 node as uid 1000: a file owned by uid 1000 works" [ "$r" = "$TOKH" ]
    vm "chown 0:4242 $S/ram/.env; chmod 440 $S/ram/.env" > /dev/null 2>&1
    r=$(docker run --rm $B --user 1000:1000 --group-add 4242 --entrypoint /bin/sh "$IMG_NODE" /ros/with-secrets.sh node -e "$JS" 2>&1)
    expect "B5 node as uid 1000: group read (0440, root:GID) works with --group-add" [ "$r" = "$TOKH" ]
    vm "chown 0:0 $S/ram/.env; chmod 600 $S/ram/.env" > /dev/null 2>&1
  else skipped "B4/B5 node" "cannot pull $IMG_NODE"; fi

  # B6: an image without a shell
  if need_image "$IMG_NOSHELL"; then
    docker run --rm $B --entrypoint /bin/sh "$IMG_NOSHELL" /ros/with-secrets.sh true > "$H/b6.out" 2>&1
    note "B6 image without a shell: the start script cannot run: $(head -c 160 "$H/b6.out" | tr '\n' ' ')"
    expect "B6 image without a shell: Docker refuses to start /bin/sh" sh -c "grep -qiE 'no such file|not found|executable file' '$H/b6.out'"
    note "B6 image without a shell: ENTRYPOINT CMD = $(docker image inspect --format '{{json .Config.Entrypoint}} {{json .Config.Cmd}}' "$IMG_NOSHELL")"
  else skipped "B6 no shell" "cannot pull $IMG_NOSHELL"; fi

  # B7: a missing file stops the start
  vm "mv $S/ram/.env $S/ram/.env.gone" > /dev/null 2>&1
  docker run --rm $B --entrypoint /bin/sh "$IMG_BASE" /ros/with-secrets.sh true > "$H/b7.out" 2>&1; rc=$?
  expect "B7 missing file: the container stops with exit status 66" [ "$rc" = 66 ]
  vm "mv $S/ram/.env.gone $S/ram/.env" > /dev/null 2>&1
fi

# B8: --files on a container's own tmpfs: a restart, and a crash with a restart policy,
# as root and as a normal user. The files must hold the NEW value each time.
if [ "$CAN_VM" = 1 ]; then
  for who in root user; do
    if [ "$who" = root ]; then
      UOPT=""; TOPT="mode=0700"; OWN="0:0"
    else
      UOPT="--user 1000:1000"; TOPT="mode=0700,uid=1000,gid=1000"; OWN="1000:1000"
    fi
    fsha() { docker exec "$1" sh -c 'sha256sum < /run/ros-files/ROS_KEY' 2> /dev/null | cut -d' ' -f1; }
    VA=ros-test-$(rand); HA=$(sha "$VA"); VB=ros-test-$(rand); HB=$(sha "$VB")
    vm "printf 'ROS_KEY=%s\n' '$VA' > $S/ram/.env; chown $OWN $S/ram/.env; chmod 600 $S/ram/.env" > /dev/null 2>&1
    docker run -d --name "ros-b8-$who-$RUN" --label "$LBL" $B $UOPT --tmpfs "/run/ros-files:rw,$TOPT" --entrypoint /bin/sh \
      "$IMG_BASE" /ros/with-secrets.sh --files /run/ros-files sleep 600 > /dev/null
    wait_running "ros-b8-$who-$RUN"; sleep 1
    expect "B8 --files ($who): the first start writes the value" [ "$(fsha "ros-b8-$who-$RUN")" = "$HA" ]
    vm "printf 'ROS_KEY=%s\n' '$VB' > $S/ram/.env.new; chown $OWN $S/ram/.env.new; chmod 600 $S/ram/.env.new; mv $S/ram/.env.new $S/ram/.env" > /dev/null 2>&1
    docker restart "ros-b8-$who-$RUN" > /dev/null; wait_running "ros-b8-$who-$RUN"; sleep 1
    expect "B8 --files ($who): after a plain docker restart the program is running" \
      [ "$(docker inspect --format '{{.State.Running}}' "ros-b8-$who-$RUN")" = true ]
    expect "B8 --files ($who): after a plain docker restart the file holds the NEW value" [ "$(fsha "ros-b8-$who-$RUN")" = "$HB" ]
    docker rm -fv "ros-b8-$who-$RUN" > /dev/null
    # a crash and the restart policy
    vm "printf 'ROS_KEY=%s\n' '$VA' > $S/ram/.env; chown $OWN $S/ram/.env; chmod 600 $S/ram/.env" > /dev/null 2>&1
    docker run -d --name "ros-b8c-$who-$RUN" --label "$LBL" $B $UOPT --restart on-failure:3 --tmpfs "/run/ros-files:rw,$TOPT" --entrypoint /bin/sh \
      "$IMG_BASE" /ros/with-secrets.sh --files /run/ros-files sh -c 'sha256sum < /run/ros-files/ROS_KEY | cut -c1-64; if [ -e /run/ros-files/seen ]; then echo SURVIVED; fi; : > /run/ros-files/seen; sleep 6; exit 1' > /dev/null
    sleep 1
    vm "printf 'ROS_KEY=%s\n' '$VB' > $S/ram/.env.new; chown $OWN $S/ram/.env.new; chmod 600 $S/ram/.env.new; mv $S/ram/.env.new $S/ram/.env" > /dev/null 2>&1
    i=0; while [ "$i" -lt 40 ]; do [ "$(docker inspect --format '{{.RestartCount}}' "ros-b8c-$who-$RUN" 2> /dev/null)" -ge 1 ] 2> /dev/null && break; sleep 1; i=$((i + 1)); done
    sleep 2
    docker logs "ros-b8c-$who-$RUN" > "$H/b8c.out" 2>&1
    expect "B8 --files ($who): the restart policy started the program again after a crash" \
      [ "$(docker inspect --format '{{.RestartCount}}' "ros-b8c-$who-$RUN")" -ge 1 ]
    expect "B8 --files ($who): after the crash the program saw the NEW value" sh -c "grep -qx '$HB' '$H/b8c.out'"
    expect "B8 --files ($who): the files of the first start did not survive the crash" sh -c "! grep -q SURVIVED '$H/b8c.out'"
    expect "B8 --files ($who): the script did not stop with exit 73" sh -c "! grep -q 'cannot write' '$H/b8c.out'"
    docker rm -fv "ros-b8c-$who-$RUN" > /dev/null
  done
  vm "chown 0:0 $S/ram/.env; chmod 600 $S/ram/.env" > /dev/null 2>&1
fi

###############################################################################
echo "# Part C: tests/run.sh on Linux"
###############################################################################
for img in "$IMG_DEBIAN" "$IMG_ALPINE"; do
  if need_image "$img"; then
    case $img in
      *alpine*) setup='apk add -q --no-progress bash dash coreutils findutils util-linux shellcheck busybox-extras >/dev/null 2>&1 || apk add -q bash dash coreutils findutils util-linux shellcheck >/dev/null 2>&1' ;;
      # Debian stable's shellcheck 0.10 reports style notes on code that was in the suite before this one; leave it out here.
      *)        setup='apt-get update -qq >/dev/null 2>&1 && apt-get install -y -qq bash dash coreutils findutils util-linux >/dev/null 2>&1' ;;
    esac
    # a copy of the repository without .git, so that nothing is written into it
    rm -rf "$H/repo"; mkdir -p "$H/repo"
    (cd "$REPO" && tar cf - --exclude .git --exclude receipts --exclude archive .) | (cd "$H/repo" && tar xf -)
    docker run --rm --label "$LBL" -v "$H/repo:/repo:ro" "$img" sh -c "$setup; cd /repo && sh tests/run.sh" > "$H/c.out" 2>&1
    rc=$?
    summary=$(grep -E '^passed=' "$H/c.out" | tail -n 1)
    if [ "$rc" = 0 ]; then ok "C tests/run.sh on $img: $summary"; else not_ok "C tests/run.sh on $img" "$(grep -E '^FAIL' "$H/c.out" | head -n 5 | tr '\n' ' ') $summary"; fi
    # the Linux-only tests must have run, not been skipped
    expect "C $img: the Linux-only hook tests ran" sh -c "grep -q 'ok   commit hooks: one hook runs' '$H/c.out'"
    expect "C $img: the drift tests ran" sh -c "grep -q 'ok   drift: in sync, silent' '$H/c.out'"
  else skipped "C $img" "cannot pull"; fi
done

echo "passed=$pass failed=$fail skipped=$skip"
[ "$fail" -eq 0 ]
