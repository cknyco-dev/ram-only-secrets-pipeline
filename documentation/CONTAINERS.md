# Containers: Docker and Podman

Section 9 of the documentation. It assumes you have read
[`ABOUT.md`](ABOUT.md) and [`COMPONENTS.md`](COMPONENTS.md) Sections 4.2
to 4.4, and that a `YOUR_APP-secrets` instance is installed and running.
The placeholder convention is the same as everywhere else: `YOUR_APP`,
`YOUR_APP_USER` and the like are stand-ins for your own names.

**In short.** Docker has several ways to hand a value to a container. Most
of them write the value in clear text to Docker's own files on the
persistent disk, and one of them (`env_file:`) reads the file only when the
container is created. Both break what this pipeline promises. Sections 9.1
to 9.3 show what happens and how to check your own host in a minute. The
rest says what to do instead: mount the RAM folder into the container
read-only and start the program through a small script that reads the file
every time the container starts (Sections 9.4 to 9.8), and let a hook
restart the container after a commit (Section 9.9).

## 9.1 The problem

The pipeline keeps the plaintext in RAM: `/run/YOUR_APP-secrets/.env`
(Section 4.2). A program on the host reads it from there, and nothing
reaches the disk. A container is different. A container does not read the
host's `.env` file. Docker reads it for the container, and then Docker
**stores what it read** in the configuration of the container, on the
disk:

- With `env_file:`, `environment:`, `-e` and `--env-file`, Docker puts every
  value into the container's `Config.Env`. `docker inspect` prints it, and
  the engine keeps it in a file named `config.v2.json` inside its data
  directory (by default `/var/lib/docker/containers/CONTAINER_ID/` for
  Docker Engine, `~/.local/share/docker/containers/CONTAINER_ID/` for
  rootless Docker). That file is on the persistent disk, in clear text,
  and it is in every backup and snapshot of that disk. This is exactly
  the exposure the pipeline exists to prevent, and the pipeline's own
  scripts cannot see it.
- `env_file:` has a second problem. Compose reads the file when it
  **creates** the container. `docker restart` and `docker compose restart`
  keep the values the container was created with. After
  `YOUR_APP-secrets-commit` the file in RAM is new and the container
  still runs with the old values, with no error and no sign.

Earlier versions of this documentation named `docker compose --env-file`
as an example of an application reading the `.env`. That example was
misleading, and it is gone. The pipeline's reminder after a commit ("recreate any
already-running service that needs the new value") was also too little. The
rest of this section is the fix.

## 9.2 Where each way puts a value

What follows was measured, or comes from the official source named in the
last column, so you can check it. "Disk" means the engine's own files
(`config.v2.json` and the rest of the container's folder), not your
application's.

| # | Way to hand a value over | Where the value ends up | In `docker inspect` | On the engine's disk | After you change the source |
| --- | --- | --- | --- | --- | --- |
| 1 | `docker run -e KEY=value` | the container's configuration | yes | **yes**, `config.v2.json` | `docker restart` keeps the old value. Make a new container. |
| 2 | `docker run --env-file FILE` | the container's configuration | yes | **yes**, `config.v2.json` | `docker restart` does not read FILE again. Make a new container. |
| 3 | Compose `env_file:` | the container's configuration | yes | **yes**, `config.v2.json` | `docker compose restart` keeps the old value. `docker compose up -d` sees the changed file and makes a new container with the new value. |
| 4 | Compose `environment:` with the value written in the file | the container's configuration | yes | **yes**, `config.v2.json` | Make a new container (`docker compose up -d`). |
| 5 | Compose `environment:` with a name only (`- KEY`, the value comes from your shell) | the container's configuration | yes | **yes**, `config.v2.json` | Make a new container. |
| 6 | Compose `secrets:` with `file:` | a read-only bind mount of that host file at `/run/secrets/NAME` (owner and mode are the source file's) | no | no: the file stays where it is, and is as safe as the place it is in | A write in place shows at once. A file that was **replaced** (as `YOUR_APP-secrets-commit` does) stays the old file in a running container; a restart picks up the new one (row 9). |
| 7 | Compose `secrets:` with `environment:` | a file `/run/secrets/NAME` (mode 0444, owner root) that Compose puts into the container's own file system when it creates it. It is not a mount | no | **yes**: it is a change of the container's writable layer (`docker diff` lists it), and that layer is on the engine's disk | The file survives `docker compose restart`; a new value needs a new container. |
| 8 | Docker Swarm secrets | an in-memory file system in the container, at `/run/secrets/NAME`. The secret is kept encrypted in the swarm's Raft log | not stated | not on the container's disk; the encrypted Raft log is on the managers' disks | A secret cannot be changed. Create one with a new name and update the service. (From the Docker documentation, not measured.) |
| 9 | **A read-only mount of the RAM folder, and `docker/with-secrets.sh`** (this section) | the program's process memory, and `/proc/PID/environ` | **no** (only the name of the file) | **no** | A plain `docker restart` reads the new values. |

Notes on the rows:

- **Rows 1 to 7, 9 were measured** with `sh tests/docker.sh`: Docker Engine
  29.8.2 and Compose 5.5.1, on Docker Desktop (the engine runs in its own
  Linux VM, with the containerd image store), 15 December 2026. Counts and
  file names only, with made-up values. The script reads the engine's
  files (`config.v2.json` of each container) from inside that VM. Run it
  yourself to repeat it on your engine.
- **Row 8 and the sentence that `docker compose restart` ignores changed
  variables come from the official documentation**, as of 15 December 2026:
  [Swarm secrets](https://docs.docker.com/engine/swarm/secrets/) ("mounted
  into the container in an in-memory filesystem", "After you create a
  secret, you cannot update it"), and
  [`docker compose restart`](https://docs.docker.com/reference/cli/docker/compose/restart/)
  (changes to environment variables "are not updated after restarting").
  Swarm was not started for this test, because that would change the
  engine you run the tests on.
- **Row 6, a replaced file.** What a running container does with a single
  file that was replaced is a property of Linux bind mounts, not of Docker:
  the mount keeps pointing at the old file (measured in row 9's
  folder-versus-file test, Section 9.8). On Docker Desktop for Mac, where
  the host file belongs to the Mac, the file even disappeared from the
  container until a restart.
- **What was not measured in the last column:** rows 4, 5 and 7 say
  "make a new container". That follows from row 3, and from the Compose
  documentation for `restart`. Only where the value ends up was measured for
  these rows, and in row 7 that the file survives `docker compose restart`.
- **Row 7 has no mount.** Compose copies the content in, so
  the value is in the container's own layer, on the disk, for as long as
  the container exists.
- **The values in rows 1 to 5 never leave `docker inspect`.** Anyone who
  may talk to the Docker socket can read them. Treat the `docker` group as
  root.

### 9.2.1 The same for Podman

Measured with `sh tests/podman.sh`, rootless, 15 December 2026: **Podman 4.9.3** on
Ubuntu 24.04.5 (kernel 7.0.0-44, crun 1.31, network backend cni, overlay storage), and,
as a second run, **Podman 6.2.1** on Fedora 45 (inside a container, netavark). Podman keeps
its files in the user's own storage (here `~/.local/share/containers/storage`, on the
disk) and nothing is stored in a root-owned place.

| # | Way to hand a value over | Where the value ends up | In `podman inspect` | In Podman's files | After you change the source |
| --- | --- | --- | --- | --- | --- |
| P1 | `podman run -e KEY=value` | the container's configuration | yes | **yes**: `db.sql` and `overlay-containers/ID/userdata/config.json` | `podman restart` keeps the old value. |
| P2 | `podman run --env-file FILE` | the container's configuration | yes | **yes**: the same two files | `podman restart` does not read FILE again. `podman run --replace` makes a new container and reads it again. |
| P3 | `podman secret create` and `--secret NAME` (type `mount`, the default) | a file `/run/secrets/NAME` (mode 0444, owner root) | no | **yes**, twice: base64 of the value in `secrets/filedriver/secretsdata.json` (the default `file` driver; not encrypted), and a plain copy in the container's own `userdata/secrets/NAME` | A secret created again under the same name reaches **only a new container**: after `podman restart` the container still has the old value. |
| P4 | `--secret NAME,type=env,target=VAR` | an environment variable | **depends on the version**: yes on 4.9.3, no on 6.2.1 | **yes**: the value is in the container's `userdata/config.json` | like P3 |
| P5 | Quadlet `Environment=KEY=value` | `--env KEY=value` in the `ExecStart` of the generated unit | not applicable | yes, in the `.container` file you wrote (and in the generated command) | Each start of the unit runs `podman run --replace`: a new container every time. |
| P6 | Quadlet `EnvironmentFile=PATH` | `--env-file PATH` in the generated command, read at each start of the unit | after the start: yes | yes, as P2 | Restarting the unit reads the file again (it makes a new container). |
| P7 | **a read-only mount of the RAM folder, and `docker/with-secrets.sh`** | the program's process memory | no | **no** | A plain `podman restart` reads the new values. |

Notes:

- P5 and P6 were measured from the output of Quadlet's generator
  (`/usr/libexec/podman/quadlet -dryrun -user`), not from a running systemd unit.
- A rootless `podman exec` is not allowed to read `/proc/1/environ` of the main process
  (measured on 6.2.1, where the test therefore reads each program's own output).
- A `type=mount` secret and a `type=env` secret both end up in the disk files of the user's
  storage. `podman secret create` with the default driver is, in Podman's own words, a
  "read-protected" file (`podman-secret-create(1)`), not an encrypted one.
- The `file` secrets driver is the default. Other drivers (`pass`, `shell`) were not tested.

## 9.3 Check your own host

These commands print **names only**, never a value.

**What does Docker store for one container?** `docker inspect` is what
anyone in the `docker` group can run:

```bash
docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' YOUR_CONTAINER | sed 's/=.*//'
```

Expect names that are no secrets (`PATH`, `SECRETS_ENV_FILE`, ...). The name
of a secret in this list means Docker stores its value.

**Is it on the disk?** As root (or as the user of rootless Docker), find out
where the engine keeps its files and look for the name of one of your
secrets followed by `=`. `grep -l` prints only the names of the files:

```bash
ROOT=$(docker info --format '{{.DockerRootDir}}')
sudo grep -l 'YOUR_SECRET_NAME=' "$ROOT"/containers/*/config.v2.json
```

A path in the output means this container's value is on the disk. For
rootless Docker, leave out `sudo`. The same value can sit in older, removed
containers' folders only until Docker deletes them, but it also sits in every
backup and snapshot taken in between (Section 9.11).

**Is it in a running program?** This is meant to be: the program needs its
values. For comparison, a value is in `/proc/PID/environ` of the process
that got it as an environment variable, readable by that process's user and
by root (Section 9.10).

## 9.4 The three ways

Pick the way by what your software can do.

| Your software ... | Use | Needs the start script? |
| --- | --- | --- |
| reads a **secret from a file** (a `*_FILE` variable, a `--password-file` option) | Way 1 (Section 9.4.1) | yes, with `--files` |
| reads a **`.env` file itself** (a dotenv library, `docker compose --env-file` in the application, a framework) | Way 2 (Section 9.4.2) | no |
| reads **only environment variables** | Way 3 (Section 9.4.3) | yes |

All three share the same base: **mount the folder `/run/YOUR_APP-secrets`
into the container, read-only, at the same path**, and give no value to
Docker in any other way. Mount the folder, not the single file
(Section 9.8 says why).

### 9.4.1 Way 1: software that reads a secret from a file

The pipeline's file is one `.env` with many `NAME=value` lines, but such software
wants one file per secret. `with-secrets.sh --files DIR` writes
`DIR/NAME`, one file for each name, mode 0400, holding just the value, into
a directory that must be a tmpfs (it refuses anything else, because
otherwise the files would land on the container's disk layer).
Example, the `postgres` image, whose entrypoint reads
`POSTGRES_PASSWORD_FILE`:

```yaml
services:
  db:
    image: postgres:alpine
    # The image's own ENTRYPOINT is docker-entrypoint.sh and its CMD is postgres:
    entrypoint: ["/bin/sh", "/ros/with-secrets.sh", "--files", "/run/ros-files", "docker-entrypoint.sh"]
    command: ["postgres"]
    environment:
      SECRETS_ENV_FILE: /run/YOUR_APP-secrets/.env
      POSTGRES_PASSWORD_FILE: /run/ros-files/POSTGRES_PASSWORD
    tmpfs:
      - /run/ros-files:mode=0700
    volumes:
      - /run/YOUR_APP-secrets:/run/YOUR_APP-secrets:ro
      - ./with-secrets.sh:/ros/with-secrets.sh:ro
```

The pipeline's file holds the line `POSTGRES_PASSWORD=...`. The script turns
it into the file `/run/ros-files/POSTGRES_PASSWORD`, and exports nothing.

### 9.4.2 Way 2: software that reads a `.env` file itself

Nothing to start first. Mount the folder, and point the software at the
path inside the container:

```yaml
services:
  app:
    image: YOUR_IMAGE
    environment:
      DOTENV_CONFIG_PATH: /run/YOUR_APP-secrets/.env   # the name your software uses
    volumes:
      - /run/YOUR_APP-secrets:/run/YOUR_APP-secrets:ro
```

The symlink of Section 4.3 (`YOUR_APP_DIR/.env` pointing to
`/run/YOUR_APP-secrets/.env`) does not work across the container boundary:
inside the container it points to a path that does not exist unless you
mount that folder at the same place, as above. The software reads the file
when it starts, so a restart is enough. Look at how it parses the file:
the rules of the start script in Section 9.5 may differ from your library's.

### 9.4.3 Way 3: software that reads only environment variables

Start the program through [`docker/with-secrets.sh`](../docker/with-secrets.sh).
It reads the file, exports every `NAME=value` and then replaces itself with
your program. Compose example (also in `docker/compose.example.yml`):

```yaml
services:
  app:
    image: YOUR_IMAGE
    entrypoint: ["/bin/sh", "/ros/with-secrets.sh", "IMAGE_ENTRYPOINT"]
    command: ["IMAGE_CMD"]
    environment:
      SECRETS_ENV_FILE: /run/YOUR_APP-secrets/.env
    volumes:
      - /run/YOUR_APP-secrets:/run/YOUR_APP-secrets:ro
      - ./with-secrets.sh:/ros/with-secrets.sh:ro
    restart: unless-stopped
```

`docker run` takes the same, without Compose:

```bash
docker run -d --name YOUR_CONTAINER \
  -v /run/YOUR_APP-secrets:/run/YOUR_APP-secrets:ro \
  -v "$PWD/with-secrets.sh:/ros/with-secrets.sh:ro" \
  -e SECRETS_ENV_FILE=/run/YOUR_APP-secrets/.env \
  --entrypoint /bin/sh \
  YOUR_IMAGE /ros/with-secrets.sh IMAGE_ENTRYPOINT IMAGE_CMD
```

With Podman, replace `docker` by `podman`; the options are the same (Section 9.2.1
says what was measured).

**Find the image's own ENTRYPOINT and CMD**, because you replace the
ENTRYPOINT and the script must start the same thing:

```bash
docker image inspect --format 'ENTRYPOINT={{json .Config.Entrypoint}} CMD={{json .Config.Cmd}}' YOUR_IMAGE
```

Write them after the script in the same order, one word each: `["/bin/sh",
"/ros/with-secrets.sh", ENTRYPOINT words..., CMD words...]` in the long
form above, or ENTRYPOINT in `entrypoint:` and CMD in `command:`. If the
ENTRYPOINT is `null`, only the CMD follows. Replacing the
ENTRYPOINT drops the image's CMD: measured with `docker run --entrypoint`
(`tests/docker.sh` B0), and the Compose specification says the same ("If
`entrypoint` is non-null, Compose ignores any default command from the
image"). So always write the CMD yourself.

The script runs `exec`, so your program becomes the main process of the
container (PID 1) and gets the signals of `docker stop`.

## 9.5 The start script, line by line

[`docker/with-secrets.sh`](../docker/with-secrets.sh) is a POSIX `sh` script
that uses only the shell's own commands: no `eval`, no `source`, no other
program. It never prints a value. Every `NAME=value` is read by `read -r` and
set by `export "NAME=value"`, which is one quoted word, so the shell never
interprets the value again.

<!-- with-secrets: begin -->
```sh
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
```
<!-- with-secrets: end -->

What the notes on the right mean:

| Part | What it does and why |
| --- | --- |
| `set -eu` | A mistake stops the start. An unset variable is an error. |
| `bad CODE MESSAGE` | Prints one line to standard error and exits. The message names the file and the line number, never the text of the line. |
| `--files DIR` | Optional first argument: write one file per name instead of exporting. See Section 9.4.1. |
| `SECRETS_ENV_FILE` | The path of the file inside the container. No default. Without it the start stops (exit 64). |
| `[ -f ... ] && [ -r ... ]` | A missing or unreadable file stops the start (exit 66). Starting without the values would only move the failure into the application, later and harder to see. |
| mountinfo loop | Only with `--files`: finds the file system at `DIR` and refuses unless it is a `tmpfs` or a `ramfs` (exit 73). Written files would otherwise reach the container's disk layer. |
| `( umask 0377; printf ... > ... )` | Only with `--files`: writes the value into `DIR/NAME`, which the umask makes mode 0400, so no `chmod` is needed. The subshell keeps the umask from reaching your program (a `postgres` start broke on it once). A file left by an earlier start in the same directory is read-only and stops the start (exit 73): `DIR` must be empty, and the tmpfs of a container is, at every start: measured after a plain `docker restart` and after a crash that the restart policy started again, as root and as a normal user (Section 9.12). Docker's [tmpfs documentation](https://docs.docker.com/engine/storage/tmpfs/) says the same. |
| `ros_line=${ros_line%"$ros_cr"}` | Drops a carriage return at the end, for a file with Windows line endings. |
| `${ros_line#"${ros_line%%[![:space:]]*}"}` | Drops the spaces and tabs at the start of the line. |
| `case ... '' \| '#'*` | Skips empty lines and comment lines. |
| `export[[:space:]]*` | Drops a leading `export `. |
| `*=*` | A line without `=` stops the start (exit 65). |
| `${ros_line%%=*}` and `${ros_line#*=}` | The name is what is before the first `=`, the value everything after it. |
| the name `case` | A name must be letters, digits and `_`, and not start with a digit. Names starting with `ros_` are the script's own and refused. |
| the quotes `case` | Removes one pair of matching `"` or `'` around the whole value. |
| `export "$ros_name=$ros_value"` | Sets the variable. The value is one word. It is not parsed again. |
| `exec "$@"` | Replaces the script with your program. |

**What the script does with the characters in a value:**

| In the file | Result |
| --- | --- |
| `KEY=two words` | `two words` (spaces stay) |
| `KEY=a#b # c` | `a#b # c` (no comments after a value) |
| `KEY=a=b==c` | `a=b==c` (only the first `=` splits) |
| `KEY=` | set, and empty |
| `KEY="in quotes"` | `in quotes` |
| `KEY='in quotes'` | `in quotes` |
| `KEY=""` | set, and empty |
| `KEY="oops` | `"oops` (quotes that do not match stay) |
| `KEY=x ` (spaces at the end) | `x ` (they stay) |
| `KEY=$HOME`, `` `id` ``, `$(id)` | written as they are, not expanded, not run |
| `KEY=a\nb` | `a\nb` (no escapes) |
| `export KEY=x`, `  KEY=x` | `x` |
| `KEY=x` with a CR at the end of the line | `x` |
| the last line without a newline | read as the others |
| a value over several lines | not supported: the second line is a new line and stops the start if it is not `NAME=value` |
| `1KEY=x`, `A-B=x`, `KEY =x`, `ros_x=1` | stops the start (exit 65), shows the line number only |

If your software treats such characters differently (a dotenv library
may expand `$HOME`), a value can differ between the two ways. Put the value
in the file in the form the script reads, and test it with Section 9.3's
method on a test container before you rely on it.

`tests/run.sh` runs these cases with `sh`, `dash`, `bash`, `ksh` and
`busybox sh` where they are installed. `tests/docker.sh` runs the script in
real images.

## 9.6 What it takes from the image

- A `/bin/sh`. The script is run as `/bin/sh /ros/with-secrets.sh`, so it
  needs no execute permission and no `noexec`-free mount. Busybox (Alpine),
  dash (Debian, Ubuntu) and bash all work.
- Nothing else: no `env`, no `sed`, no `awk`, no `gosu`.
- **Images without a shell** (`scratch`, distroless) cannot run it; Section
  9.10 lists the options.

## 9.7 Who can read the file

The file is `-rw------- YOUR_APP_USER` on a `noswap` tmpfs, or
`-r--r----- root YOUR_APP_USER` on a ramfs (Section 4.2). The process in the
container has to be allowed to read it. What counts is the **numeric** user
and group the container's process runs as, compared with the numbers on the
file:

| Engine | Container user | Reads a 0600 file of YOUR_APP_USER? |
| --- | --- | --- |
| Docker Engine (root) | `root` (the default of most images) | yes, root reads everything |
| Docker Engine (root) | a normal user, for example `user: "1000:1000"` | only if its UID is the file's owner, or the file is group-readable and the user has that group |
| **Rootless Docker**, run by YOUR_APP_USER | `root` in the container | yes: the container's `root` **is** YOUR_APP_USER on the host |
| Rootless Docker | a normal user | no: UID 1000 in the container is not YOUR_APP_USER on the host, it is a number from `/etc/subuid` |
| Podman, rootless | `root` in the container, or a normal user with `--userns=keep-id` | measured (Podman 4.9.3, Ubuntu 24.04): container `root` reads it; `--user 1000:1000` does **not** (exit 66, a clear message); `--userns=keep-id --user HOSTUID:HOSTGID` and `--userns=keep-id:uid=1000,gid=1000 --user 1000:1000` do |

For a normal user inside the container there are two clean ways, and one
that you should not use:

1. **Run the container as the file's owner**: `user: "UID:GID"` of
   YOUR_APP_USER (`id -u YOUR_APP_USER`). Works when the image does not insist on
   its own user. This is the simplest.
2. **Let the group read the file**: on a ramfs the file is already
   `0440 root:YOUR_APP_USER`; add `group_add: ["GID"]` (the numeric GID of
   YOUR_APP_USER). On a `noswap` tmpfs the file is `0600`, so the group has no
   access, and you use way 1.
3. **Do not** change the file's owner or mode by hand to make a container
   work. The unit sets them on every boot and every commit, and a looser
   mode would widen who can read all of the secrets.

A container that starts as `root` and drops to a normal user itself (the
`postgres` and `nginx` images do) reads the file as `root` before it drops,
so it works with the default settings.

## 9.8 Folder, not file. Boot order.

**Mount the folder.** `YOUR_APP-secrets-commit` replaces the file: the new
file has a new inode. Measured (Section 9.2, `tests/docker.sh` A8):

- A **running** container with the **single file** mounted keeps seeing the
  **old** file after a commit. A container with the **folder** mounted sees
  the **new** file at once.
- After `docker restart`, a single-file mount shows the new file too,
  because Docker binds the path again when the container starts.

So for a program that reads the file only at its start, both work after a
restart, and only a folder also works for a program that reads the file
again while it runs (a dotenv library with a reload, Way 2). The folder is
also the safer mount at boot: the folder always exists, the file may not
yet. And a commit does not leave the folder's mount stale: the unit reuses
the tmpfs that is already mounted on a restart (Section 4.2).

**Boot order.** The folder must be the tmpfs **before** a container mounts it,
or the container gets the empty directory underneath, with no error. The
unit is ordered before `user@UID.service`, which is enough for rootless
Docker run by YOUR_APP_USER. For Docker Engine (root), order the engine
after the unit:

```ini
# /etc/systemd/system/docker.service.d/10-YOUR_APP-secrets.conf
[Unit]
Wants=YOUR_APP-secrets.service
After=YOUR_APP-secrets.service
```

Use `Wants=`, **not** `Requires=`. With `Requires=`, every
`YOUR_APP-secrets-commit` (which restarts the secrets unit) would restart
the Docker engine and with it every container. With `Wants=` a restart of the
secrets unit does not touch the engine.

## 9.9 After a commit: restart the container with a hook

A commit changes the file in RAM. The container started before, so it still
has the old values until it starts again. Let the commit do the restart:
`YOUR_APP-secrets-commit` runs every executable file in
`/etc/ram-only-secrets/commit.d/` after it has written the new values
(Section 4.4). The file
[`docker/restart-container.hook`](../docker/restart-container.hook) is an
example:

```sh
#!/bin/sh
[ "$1" = committed ] && [ "$2" = YOUR_APP ] || exit 0
exec docker restart YOUR_CONTAINER
```

```bash
install -m 0750 -o root -g root restart-container.hook /etc/ram-only-secrets/commit.d/50-restart-YOUR_CONTAINER
```

The hook runs as root, with no terminal and no value. For rootless Docker,
start it as YOUR_APP_USER:

```sh
exec runuser -u YOUR_APP_USER -- env DOCKER_HOST=unix:///run/user/1001/docker.sock docker restart YOUR_CONTAINER
```

(replace `1001` with the user's numeric UID). The hook has 60 seconds; for a
slow restart use `systemd-run --no-block --collect docker restart YOUR_CONTAINER`
so that the hook ends at once. The directory is shared by all instances on
the host, so a hook that only cares about one instance checks its second
argument, as above. A hook that fails is reported in the commit's output
and in the journal, and does not undo the commit.

A **plain restart is enough** for a container that reads the folder on every
start (Sections 9.4.1 to 9.4.3). A container created the old way, with
`env_file:`, needs to be **recreated**: `docker compose up -d` (Compose
notices that the file's content changed) or `docker compose up -d
--force-recreate`. Do not rely on that for a secret: migrate it (Section
9.11).

## 9.10 Limits, honestly

- **Images without a shell** (`scratch`, distroless). The start script cannot
  run there. Options: copy a static `busybox` into the image in a build step
  and use it as `/bin/sh`; or put the values into a file the program reads
  itself (Way 2); or build an image that reads the file on its own. There
  is no way to do it from outside without a program in the image.
- **`docker exec` does not have the values.** They are exported only
  inside the script, which becomes the program. `docker exec NAME env` shows
  the container's configured variables, not the program's. This is a
  feature (a stranger who can run `docker exec` does not read your
  secrets from the environment) and a surprise when you debug. Read them
  where the program has them, `/proc/1/environ`, as the same user or root,
  when you really must.
- **The values are in the program's memory and in `/proc/PID/environ`,**
  readable by root and by that user on the host (the container's PID is a
  normal process there). RAM-only means not on the disk. It does not mean
  hidden from root. Some programs (Redis, measured) rewrite their own
  environment area to change their process title, so `/proc/PID/environ`
  can be empty although the program has the values: do not use it as a test
  for those, ask the program (`redis-cli -a ... ping`).
- **Software that logs or writes its environment** (a crash reporter, a
  `phpinfo()` page, a debug endpoint, a core dump) can write the values
  back to a disk. Check what yours does. Keep core dumps of the container
  off (Section 4.5).
- **A container's writable layer is on the disk.** Anything a program writes
  into its own file system (a config file generated from a template, as the
  `nginx` image does for `envsubst`, a database's files) lands there. The
  values it generates itself, such as a template with a token in it, are not
  protected by this pipeline: write them to a `tmpfs` mount instead.
- **Restart policy and boot.** `restart: unless-stopped` starts the container
  again after a reboot, after the unit has re-created the folder (Section
  9.8). If the folder is missing or empty, the script refuses and the
  container stops with exit 66, and the restart policy retries until it works.
- **A new secret name.** The file is read at the start, so a name added by a
  commit reaches the container only at its next start.
- **Names, not values, in the script's errors.** A value that is wrong (a
  line the script refuses) never appears in output. A wrong value that the
  script accepts (a typo in the password) is the application's to report.
- **Docker Swarm** has its own secrets (Section 9.2) and is not covered by
  this pipeline. Use them as Docker documents.

## 9.11 Migrating a setup that uses `env_file:` or `environment:`

Do the steps in order. Each has a check and a way back.

1. **See what is stored now** (Section 9.3). Write down the names.
   *Undo:* nothing changed.
2. **Rotate the values that were on the disk.** The values are in
   `config.v2.json` and in every backup and snapshot of the disk made since
   the container was created. Removing the container deletes the file, but a
   delete is no proof: on an SSD, a copy-on-write or journaling file system,
   and in every snapshot, old blocks can stay. Treat the old values as known
   to anyone who could read that disk or its backups. Change each secret at
   its source (the database, the API provider), then put the new value in
   with `YOUR_APP-secrets-open` and `-commit`. *Undo:* none needed.
3. **Copy the script to the host:** `docker/with-secrets.sh` next to your
   Compose file. *Check:* `sh -n with-secrets.sh`.
4. **Change the Compose file** (Section 9.4): remove `env_file:` and every
   `environment:` entry that holds a secret, add the folder mount, the
   script mount, `entrypoint:` and `command:`, and `SECRETS_ENV_FILE`.
   *Undo:* put the old lines back (keep a copy of the old file).
5. **Recreate the container once:** `docker compose up -d --force-recreate`.
   *Check:* Section 9.3 lists no secret name. `docker logs YOUR_CONTAINER`
   shows no start script error, and the application works.
6. **Test the plain restart:** `YOUR_APP-secrets-open`, change a harmless
   test value, `YOUR_APP-secrets-commit`, then `docker restart YOUR_CONTAINER` and
   look at what the application reports (or `docker exec YOUR_CONTAINER sh -c
   'tr "\0" "\n" < /proc/1/environ | sed -n "s/^TEST_NAME=//p"'`, run
   as a user who may see that value). Then change it back.
7. **Add the commit hook** (Section 9.9) and repeat step 6 without the manual
   `docker restart`.
8. **Remove the old containers' leftovers:** `docker system prune` removes
   stopped containers, and with them their `config.v2.json`. Old backups of
   the disk still hold them (step 2).

## 9.12 Rootless Docker, Docker Engine, Podman: what was tested

All of this was run on **Docker Engine 29.8.2 with Compose 5.5.1 on
Docker Desktop** (a rootful engine in a Linux VM, containerd image store), on
15 December 2026, by `sh tests/docker.sh`:

- **Measured here:** rows 1 to 7 and 9 of Section 9.2, the folder-versus-file
  test, `--files` on a container's own tmpfs after a plain restart and after
  a crash with a restart policy (as root and as a normal user: the files
  start empty each time and hold the new value), the start script with `postgres` (`*_FILE`, through `--files`),
  `redis` (busybox `sh`), `nginx` (the image's own entrypoint filling a
  template), `node` (Debian, as root and as a normal user, with the file's
  owner, with group read, and with a file the user may not read), an image
  without a shell (`traefik/whoami`), and the missing-file stop. Also the
  whole `tests/run.sh` suite inside a Debian and an Alpine container.
- **Docker Engine on a Linux host (root):** the same engine code, the same
  files in `/var/lib/docker`. Not run as a separate test.
- **Rootless Docker:** not part of this test suite. The same mount, with an
  earlier start script of the same kind, has been used on one rootless host
  (Docker 29.9.0). The reading rules of Section 9.7 follow from how user
  namespaces map users, not from a rootless test.
- **A commit followed by only a restart, and a reboot of the host:** not
  tested on a real host yet. The commit's effect on the folder is
  tested above by replacing the file in a tmpfs; the boot order is from
  the unit's `Before=`, not from a reboot.
- **Podman, measured on rootless Podman 4.9.3 (Ubuntu 24.04.5, arm64, kernel
  7.0.0-44, crun 1.31, network backend cni, overlay) and 6.2.1 (Fedora 45, netavark),
  15 December 2026, by `sh tests/podman.sh`:** the ways of Section 9.2.1, the folder
  against single-file test, who may read the file (container `root`, `--user`,
  `--userns=keep-id`), the start script with variables (Alpine and Debian), with `--files`
  on a container tmpfs (as root and as a normal user, after a plain restart and after a
  crash with `--restart on-failure`: the files start empty and hold the new value),
  `postgres`, an image without a shell and the missing-file stop. On the Ubuntu host
  the whole `tests/run.sh` also passed natively. Everything passed except one line that
  turned out to be version dependent (a `type=env` secret in `podman inspect`, Section
  9.2.1). The start script needs only a bind mount and an `entrypoint`, which Podman
  has too.
- **Podman, not tested:** rootful Podman (run by root), Podman 5.x, the `pass` and `shell`
  secrets drivers, a running Quadlet unit under systemd (only its generated command was
  read), and **SELinux**: Ubuntu has none, so the volume options `:z` and `:Z` were not
  tried. On a host with SELinux enforcing, mount the folder with `:z` or `:Z` as Podman's
  documentation says, and test it.

## 9.13 Troubleshooting

| What you see | Meaning and fix |
| --- | --- |
| `with-secrets: cannot read /run/.../.env`, exit 66 | The file is missing, or the container's user may not read it. Missing: is the folder mounted, and was the tmpfs mounted before the container started (Section 9.8)? Not readable: Section 9.7. |
| `line N of ... is not NAME=value`, exit 65 | Line N of the file is not a `NAME=value` line. Open the edit copy with `YOUR_APP-secrets-open` and look at line N. The script never prints the line. |
| `the name is not valid` | A name has a character outside letters, digits and `_`, or starts with a digit. |
| `names starting with ros_ are reserved` | Rename the secret. |
| `SECRETS_ENV_FILE is not set`, exit 64 | The `environment:` entry is missing. |
| `... is not a tmpfs or ramfs mount`, exit 73 | `--files DIR`: add `tmpfs: ["DIR:mode=0700"]` to the container. |
| `exec ... no such file or directory` right at the start | The image has no `/bin/sh` (Section 9.10), or `entrypoint:` names a program that is not in the image. |
| The application starts but a value is old | The container was not restarted since the commit (Section 9.9), or it was created with `env_file:` and needs recreating. |
| The application has no value, `docker exec NAME env` shows nothing | Expected (Section 9.10). Look at `/proc/1/environ`, or ask the application. |
| After a reboot the container fails with exit 66, then works | The container started before the unit created the folder. Order the engine after the unit (Section 9.8). |
| The container sees an empty folder | The container mounted the directory underneath the tmpfs. Restart it after the unit is up. |
| Compose says the service has no command | You replaced `entrypoint:` and dropped the image's CMD. Write `command:` (Section 9.4.3). |
