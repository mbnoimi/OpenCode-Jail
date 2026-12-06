# AGENTS.md — working on this repository

Read this before changing anything. The rules are not stylistic: they protect
the machine the script runs on and the isolation guarantees it claims.
This file is the contract; `README.md` is the short user-facing readme.

Repo: `opencode-jail-installer.sh` (installer) plus the launcher it writes.
Published at <https://github.com/mbnoimi/OpenCode-Jail>. `main` is the only
branch and holds the Podman architecture.

## The split

| Command | Role |
|---------|------|
| `curl -fsSL https://raw.githubusercontent.com/mbnoimi/OpenCode-Jail/main/opencode-jail-installer.sh \| bash` | **installs**: checks Podman + git, writes the state, writes the Containerfile, writes the launcher, builds the image if missing (normal by default, full with `--full`), fetches the agents if missing. |
| `opencode-jail` | **operates**: every flag lives here. |
| `curl -fsSL https://raw.githubusercontent.com/mbnoimi/OpenCode-Jail/main/opencode-jail-uninstaller.sh \| bash` | **uninstalls**: removes containers, image, launcher; optionally removes state with `--delete-data`. |

Host dependencies: **Podman** and **git**. No host OpenCode, no npm package,
no system packages, no sudo.

## The contract

What the code does. When the code changes, this changes with it.

### Isolation

| Mechanism | What it stops |
|-----------|---------------|
| Image | OpenCode and the tools it drives run inside the container, never on the host |
| Mount namespace | Only the paths of the mount table exist inside; the rest of the host does not exist at all |
| Launcher guards | The workspace is pinned, `/` and `$HOME` (and its parents) are refused, a missing image is a hard error |

No second, OpenCode-level permission layer: the seeded configuration holds
only the plugin list and the compaction switch. The container is the boundary.

### Mount table

| Host path | Inside the container | Mode |
|-----------|----------------------|------|
| the workspace | `/workspace` | read/write |
| `~/.config/opencode-jail/opencode` | `/home/node/.config/opencode` | read/write |
| `~/.config/opencode-jail/share` | `/home/node/.local/share/opencode` | read/write |
| `~/.config/opencode-jail/state` | `/home/node/.local/state/opencode` | read/write |
| `~/.config/opencode-jail/cache` | `/home/node/.cache/opencode` | read/write |
| `~/.config/opencode-jail/npm` | `/home/node/.npm` | read/write |
| `~/.config/opencode-jail/playwright` | `/home/node/.cache/ms-playwright` | read/write |
| `~/.config/opencode-jail/fcc` | `/home/node/.fcc` | read/write |
| `~/.config/opencode-jail/magic-context.jsonc` | `/home/node/.config/cortexkit/magic-context.jsonc` | read/write |
| `~/.config/opencode-jail/cortexkit` | `/home/node/.local/share/cortexkit` | read/write |
| `~/.config/opencode-jail/sessions` | `/run/opencode-jail` | read/write |
| `~/.config/opencode-jail/gitconfig` | `/home/node/.gitconfig` | read-only |

### Guards

- The workspace is the only mounted project directory and the only one the
  agent may write to for its own work.
- `/`, `$HOME` and every parent of `$HOME` are refused; everything else is
  accepted, inside `$HOME` and outside it.
- A missing image is a hard error for the launch, `--fcc-admin`,
  `--fcc-restart` and the model refresh. Only `--update` builds it.
- The launcher forwards nothing to OpenCode — every argument it parses is
  consumed, so the container always starts the interactive TUI.

### Files

| Path | Purpose |
|------|---------|
| `~/.local/bin/opencode-jail` | the launcher — generated, never edited by hand |
| `~/.config/opencode-jail/Containerfile` | the image definition, read back by `--update` |
| `~/.config/opencode-jail/opencode/opencode.json` | global config — seeded from the image on the first launch |
| `~/.config/opencode-jail/opencode/agents/*.md` | the Agency Agents |
| `~/.config/opencode-jail/agency-agents/` | shallow checkout of the Agency Agents repository |
| `~/.config/opencode-jail/share/` | sessions, storage, the OpenCode credentials (`auth.json`) |
| `~/.config/opencode-jail/state/` | OpenCode runtime state |
| `~/.config/opencode-jail/cache/` | OpenCode cache and the plugin packages |
| `~/.config/opencode-jail/npm/` | npm cache of the container |
| `~/.config/opencode-jail/playwright/` | Playwright browsers |
| `~/.config/opencode-jail/fcc/.env` | Free Claude Code config (`FCC_OPEN_BROWSER=false`) |
| `~/.config/opencode-jail/fcc/fcc-models.txt` | models that answered the last random test |
| `~/.config/opencode-jail/fcc/fcc-all-models.txt` | models that answered the last full test (all providers, random order, shows provider count) |
| `~/.config/opencode-jail/fcc/.refresh-models.sh` | the model test — it runs inside the image |
| `~/.config/opencode-jail/magic-context.jsonc` | Magic Context user config, seeded once and never overwritten |
| `~/.config/opencode-jail/cortexkit/` | Magic Context shared store (`magic-context/context.db`) |
| `~/.config/opencode-jail/sessions/` | one lock and one cid file per session — the session lifetime check |
| `~/.config/opencode-jail/gitconfig` | git identity, mounted read-only |

Nothing else on the host is touched: no `~/.config/opencode`, no `~/.bashrc`,
no system packages.

Removal is handled by the uninstaller script (`opencode-jail-uninstaller.sh`):
it stops and removes every jail container (the managed proxy, every session —
running or stopped), removes every jail image (the current tag, the labelled
builds and the untagged leftovers), removes the launcher, and optionally
removes the state directory with `--delete-data`. Manual removal is still
possible — see the README (*Uninstall*). The jail creates no named volume;
every mount is a bind mount of a directory in the state.

### Image

`FROM node:lts-bookworm` (Node LTS), `node` remapped to the host UID/GID
(`HOST_UID` / `HOST_GID` build args), with a `JAIL_FULL` build arg that selects
the flavor:

- **normal** (`JAIL_FULL=0`, the default, built by plain `--update`):
  `ca-certificates`, `curl`, `git`, `jq`, `python3` (`python3-dev`,
  `python3-venv`), `unzip`, `zip`, `findutils`, `xz-utils`, `util-linux`
  (`flock`, the session lifetime check); OpenCode 2
  (`https://opencode.ai/v2/install`, `OPENCODE_DISABLE_AUTOUPDATE=1`); `uv`
  (`https://astral.sh/uv/install.sh`), Free Claude Code
  (`uv tool install free-claude-code`), and Headroom
  (`uv tool install "headroom-ai[all]"`).
- **full** (`JAIL_FULL=1`, built by `--update --full`): the normal image plus
  OpenJDK 17 (headless), Chromium, `libusb-1.0-0`, `fonts-liberation`,
  `libglu1-mesa`, the native toolchain for Go/cgo and Flutter's Linux desktop
  target (`build-essential`, `clang`, `cmake`, `ninja-build`, `pkg-config`,
  `libgtk-3-dev`, `liblzma-dev`, `libstdc++-12-dev`), and the toolchains
  below.

Toolchains, all on `PATH` in the full image:

| Tool | Version | Source |
|------|---------|--------|
| Go | latest stable at build time | `https://go.dev/VERSION?m=text`, `https://go.dev/dl/` |
| Flutter / Dart | current stable channel | `https://storage.googleapis.com/flutter_infra_release/releases/releases_linux.json` |
| Android SDK | pinned command-line tools 19.0, the platform Flutter's stable pins as `compileSdk` (read from the SDK), the newest stable build-tools for that platform (read from the repository XML) | `https://dl.google.com/android/repository/repository2-3.xml`, `sdkmanager` |

The command-line tools are pinned to 19.0
(`commandlinetools-linux-13114758_latest.zip`) on purpose: the repository
also lists a newer archive whose `sdkmanager` exits with status 1 in this
image. The build-tools version is parsed from the repository XML instead of
`sdkmanager --list`, whose output format changes between releases.

The Android SDK lives in `/opt/android-sdk`; `ANDROID_HOME` and
`ANDROID_SDK_ROOT` point at it, `CHROME_EXECUTABLE` at `/usr/bin/chromium` and
`JAVA_HOME` at `/usr/lib/jvm/default-java` (a symlink to the installed JDK).
Go is `/usr/local/go` (`GOROOT`) with its workspace in `/home/node/go`
(`GOPATH`); Flutter is `/opt/flutter`, with the Dart/engine cache warmed at
build time. The Flutter release index carries Linux `x64` archives only
today: on another host architecture the full build fails at the Flutter step
rather than producing a broken SDK. `--update --full` rebuilds without the
layer cache, so a rebuild installs the then-current Go and Flutter stable
releases and the current Android SDK packages.

The launcher records which flavor the current image was built with in
`~/.config/opencode-jail/image-flavor`. `--update` without `--full` rebuilds
the normal image; when the recorded flavor was `full` it warns that the
toolchains are about to be dropped.

Seed `/opt/opencode-jail/seed/opencode.json`:
`{"plugins":[{"package":"headroom-opencode","options":{"proxyUrl":"http://127.0.0.1:8787"}},{"package":"@cortexkit/opencode-magic-context@latest"}],"compaction":{"auto":false}}`
— the plugin list (Headroom context compression + Magic Context), and OpenCode's own compaction off so Magic Context owns the context.

Magic Context's user config is not in the image: the installer seeds
`~/.config/opencode-jail/magic-context.jsonc` (only when it is missing, so the
user's edits survive) and the launcher mounts it at
`/home/node/.config/cortexkit/magic-context.jsonc`, the path the plugin reads.
The shared store (`~/.local/share/cortexkit/magic-context/context.db`) lives
in `~/.config/opencode-jail/cortexkit` so sessions, memories and notes survive
a container. The seeded file carries only `$schema`: with no
`historian.opencode.model`, OpenCode inherits the session model for the
historian and the dreamer, so the plugin works without a provider guess.

Entrypoint `/opt/opencode-jail/init.sh`: ensures the config directory
exists, copies the seed when there is none, starts `fcc-server` when
`JAIL_START_FCC_SERVER=1` and nothing answers on port 8082 yet, starts the
Headroom proxy on port 8787 when `JAIL_START_HEADROOM=1` (default) and nothing
answers there yet, then runs `${OPENCODE_BIN}` as a child and re-exits with its
status (the entrypoint must stay alive as pid 1 to be able to end it). With
`JAIL_SESSION_LOCK` set it also starts the watchdog described below. The Agency
Agents are **not** in the image.

The build is `podman build --pull=always --no-cache`, with the labels
`io.opencode-jail.image=true` and `io.opencode-jail.flavor=<normal|full>`: the
install steps are `RUN` lines with fixed command lines and OpenCode's
auto-update is disabled, so a cached build would silently reuse the old
OpenCode, FCC and toolchains. A container keeps the image it was created from,
so `--update` also recreates a running `opencode-jail-fcc-admin`; a stopped one
is removed. `cleanup_old_images` then deletes every older jail image, after
force-stopping and removing every container that still uses it (the managed
proxy, an old session) — automatically, without a prompt. The sweep also runs
on every other invocation (and after `--fcc-restart`), so an image pinned by a
session is collected once that session is gone. Untagged leftovers from builds
made before the labels existed are recognised by the jail entrypoint.

A session container is temporary. The launcher stamps
`io.opencode-jail.owner=<pid>` and `io.opencode-jail.lock=<file>` on it, holds
a `flock` on that file while it lives and mounts `sessions/` into the
container; `/opt/opencode-jail/init.sh` stops the container when the lock can
be taken (the launcher is gone). The launcher traps `EXIT`, so a clean quit and
`HUP`/`INT`/`TERM` all remove the container at once. Leftovers from a `SIGKILL`
or a crash are removed on the next invocation, where the owner pid is dead.

### Flags

| Flag | Effect |
|------|--------|
| `--update` | rebuild the normal image (`--pull=always --no-cache`: new base image, OpenCode, FCC), refresh the Agency Agents, recreate a running managed `fcc-server` (or remove a stopped one), force-stop every container that still uses an older jail image, delete those images |
| `--full` | with `--update`, build the full image instead: the normal image plus Go, Flutter/Dart, the Android SDK, OpenJDK 17, Chromium and the native toolchain. Standalone it is an error |
| `--agents-update` | refresh the Agency Agents only |
| `--fcc-refresh-models` | start `fcc-server` when nothing answers on port 8082, test `FCC_MODEL_COUNT` (50) random proxy models, keep the working ones in `fcc-models.txt`, rewrite `MODEL_FALLBACKS` in `fcc/.env` |
| `--fcc-refresh-all-models` | the same for all models from all providers in random order (`fcc-all-models.txt`; limit via `FCC_ALL_MODEL_COUNT`) |
| `--fcc` | launch through Free Claude Code, starting `fcc-server` when nothing answers on port 8082 yet |
| `--fcc-admin` | make sure `fcc-server` runs in the container `opencode-jail-fcc-admin`, open the admin UI |
| `--fcc-restart` | recreate that container so it picks up the config saved in the admin UI |
| `-w`, `--workspace <dir>` | project directory — same as the positional argument |
| `-h`, `--help` | usage |

Knobs at the top of the launcher: `OPENCODE_JAIL_IMAGE` (`opencode-jail:latest`),
`FCC_MODEL_COUNT` (50), `FCC_ALL_MODEL_COUNT` (unset = test all), `FCC_REQUEST_TIMEOUT` (45),
`FCC_MAX_FALLBACKS` (120), `FCC_BASE_URL` (`http://127.0.0.1:8082`).

### Honest limits

- The jail state is reachable and writable from inside — the agent's `bash`
  can read `auth.json`, the seeded config and the FCC config. OpenCode has
  to write there (sessions, caches, plugins). Keep your provider keys out
  of the global config and rotate what the container can reach.
- The network is not isolated: `--network=host` shares the host's network
  namespace, so the container reaches the proxy on `127.0.0.1:8082` and every
  other service the host listens on. Deliberate — the proxy must be
  reachable.
- The workspace is fully writable by the agent, by design.
- `~/.gitconfig` is readable (usually a name and an e-mail) and read-only
  inside.
- The image is an artifact you trust; the build downloads its content.
- The full image is large: the JDK, Chromium, the Android SDK and the warmed
  Flutter cache are all in it, and every rebuild downloads them again. The
  normal image is much smaller; `--update --full` is the only way to get the
  toolchains.
- Flutter's Linux SDK is published for x86_64 only; the full image build fails
  at the Flutter step on another host architecture. Go and Node themselves are
  multi-architecture.
- The jail state now also holds the Magic Context config and store, so the
  agent can read and rewrite the user's Magic Context notes and memories —
  same reachability as the rest of the state, documented in the README.
- Your host OpenCode is never used — the jail runs the one from the image.
- The UID/GID is baked into the image: after a UID change, `opencode-jail --update`.
- The launcher needs a terminal (`-it`). Headless:
  `script -qec 'opencode-jail <path>' /dev/null`.
- `--fcc-restart` stops a running jail session on purpose: a session with its
  own `fcc-server` would keep the old configuration alive.
- A session dies with its terminal by design, and any jail invocation
  force-stops a container that still uses an image it is deleting. An image
  kept alive by a session that never exits is collected on the next run once
  that session is gone.
- The cleanup trusts the host PID stamped on a session as its owner. A reused
  PID can keep a leftover alive (it is never the other way round: a live
  session is not removed because of it). Without `flock` on the host the
  in-terminal watchdog is unavailable and the session is only reaped on the
  next invocation.

## Testing rules (mandatory)

1. **Never execute `opencode-jail-installer.sh` or `opencode-jail-uninstaller.sh`** — not locally, not over
   SSH, not via `nohup`, not through a subagent, not with
   `bash opencode-jail-installer.sh`. Same for everything they do on the
   host: the launcher it writes, `podman build` / `podman run` of the jail
   image, any write into `~/.config/opencode-jail/`. **The user runs them by
   hand after each change** and reports what happened.
2. **Static checks only:** `bash -n opencode-jail-installer.sh` and
   `bash -n opencode-jail-uninstaller.sh` (parse only),
   `shellcheck` when installed, and reading the
   generated `Containerfile` and launcher (both heredocs in the installer)
   against the tables above. Extracting a heredoc to a file and running
   `bash -n` on it is fine — do not run it.
3. **No verification by proxy:** no simulated `podman` commands, no package
   installs, no containers started from the jail image. Behaviour that was
   not observed is not verified.
4. **Report what the user has to run:** the exact commands and what a good
   result looks like.
5. **Never hardcode credentials** in the script, the docs or a commit.

## Invariants that must not regress

- **Fail closed.** Missing Podman, missing git, missing image or empty agent
  install → `ERROR:` and a non-zero exit. No host-side fallback, no "run it
  without the container" path.
- **The container denies the whole host filesystem** — only the mount table
  exists inside; `~/.ssh`, `~/.aws`, `~/.gnupg`, `/root` and every other
  project cannot be read, written or listed.
- **The jail state is reachable by design** (read/write) — a real limit, not a
  bug; the README must keep saying so.
- **`~/.gitconfig` is read-only** — the identity is readable, not rewritable.
- **`--network=host` is on purpose** — the FCC proxy listens on
  `127.0.0.1:8082` of the host and the container must reach it. The
  consequence is documented, not hidden.
- **The config key set must fit OpenCode 2** — its schema is strict, one
  unknown key refuses the whole file. Only `plugins` and `compaction.auto`.
- **Magic Context needs `compaction.auto = false`** — do not remove it.

- **The UID/GID is baked into the image** — after a UID change, rebuild with
  `opencode-jail --update`.
- **The Agency Agents are not in the image** — host clone, convert, mount.
  An embedded copy cannot be refreshed without a rebuild.
- **The agent install must not be empty** — `--agents-update` fails when the
  conversion produces no agent file.
- **The image flavor is explicit** — plain `--update` builds the normal image;
  only `--update --full` adds Go, Flutter/Dart and the Android SDK. The
  launcher records the built flavor in `image-flavor` and warns before a
  rebuild that would drop the toolchains. `--full` without `--update` is an
  error, never a silent launch option.
- **`--update` really updates** — the build pulls the base image and bypasses
  the layer cache (`--pull=always --no-cache`). A cached download step
  must never pass for a new OpenCode or FCC, a full rebuild
  re-downloads the current Go, Flutter and Android SDK packages, and a
  running managed `fcc-server` is recreated so the proxy does not keep the
  old image.
- **An image is never leaked** — every jail image is labelled, every removal
  force-stops and removes the containers that use the image first (the managed
  proxy, a stopped one, an old session) and is verified; a failed removal is
  reported, never swallowed. The sweep runs after an update, on every other
  invocation and after `--fcc-restart`; the uninstaller removes all jail
  images, not only the current tag. The one exception is deliberate: an image
  that also carries a tag the user created (a backup) is reported and kept.
- **A session never outlives its terminal** — the launcher holds a `flock`
  that the container watches and traps HUP/INT/TERM; leftovers are reaped by
  the next invocation from the dead owner pid. `--update` and every other
  invocation force-stop a container that still uses an image being deleted.
- **A restart must never report a false success** — `--fcc-restart` proves
  a new instance id took the port and errors out when it did not. Same for
  every step that claims something is running.
- **Provenance is explicit** — the build pulls `node:lts-bookworm`,
  `https://opencode.ai/v2/install`, `https://astral.sh/uv/install.sh`,
  `free-claude-code` from PyPI, `headroom-ai` from PyPI, Go from `https://go.dev/dl/`, the current
  Flutter stable from
  `https://storage.googleapis.com/flutter_infra_release/releases/`, and the
  pinned Android command-line tools plus the SDK packages from
  `https://dl.google.com/android/repository/`; the host pulls
  `msitarzewski/agency-agents` from GitHub; the installer itself is
  distributed from
  `https://raw.githubusercontent.com/mbnoimi/OpenCode-Jail/main/opencode-jail-installer.sh`.
  No new source without a line in the tech stack.
- **No secrets in the repository** — no passwords, tokens or private keys in
  code, comments, logs or docs.

## Implementation rules

- **The installer must stay pipe-safe** — it is published as
  `curl -fsSL … | bash`: it never reads stdin, never uses `$0`, and every
  child that could prompt gets an explicit `</dev/null`. The canonical URL
  is `https://raw.githubusercontent.com/mbnoimi/OpenCode-Jail/main/opencode-jail-installer.sh`.
- Bash only, `set -euo pipefail`, no unbound variables, no reliance on the
  caller's `PATH` beyond the documented ones.
- **The installer must not modify the host** — no `sudo`, no `apt`, no
  `npm`/`pip`, no writes outside `~/.config/opencode-jail/` and
  `~/.local/bin/opencode-jail`. The host's own `~/.config/opencode` is none
  of our business.
- **Host dependencies are Podman and git** — `jq`, `node`, `npm`, `python`
  and `curl` live in the image; work that needs them (the FCC model test)
  runs inside the jail image with the state directory mounted.
- **Never swallow a command that starts something** — `podman run`,
  `podman build` and `git clone` either succeed visibly or abort with an
  `ERROR:` line, never fail silently and leave an old process serving.
- Every step prints a `==>` line; every failure prints `ERROR:` to stderr
  and exits non-zero.
- **Idempotent** — running the installer twice converges on the same state,
  a failed run leaves no half-written config and no stale launcher behind.
  Write through a temporary file plus `mv` so a failure cannot truncate.
- The image definition and the launcher are heredocs in the installer, kept
  in sync with the mount table above. The definition is written to
  `~/.config/opencode-jail/Containerfile` and read back by `--update`, so
  there is exactly one copy of it.
- **The operational logic lives in the launcher** (build, agents, model
  test). The installer must not duplicate it — it calls the launcher it has
  just written.
- Prefer `jq` for JSON inside the image; the installer writes the seeded
  JSON with `printf`, so the host needs no `jq`.
- **Do not silently change the security posture** — a changed mount, flag or
  default goes into this file, into the README and into the summary the
  script prints.

## Documentation rules

- **This file is the contract** — architecture, mount table, flags, limits,
  invariants. Every change to behaviour, flags, files, defaults or the
  isolation model lands here in the same change.
- **`README.md` is the short user readme** — what it is, install, use, what
  the agent sees, limits, troubleshooting, tech stack. Keep it short; do not
  grow it into a copy of this file.
- The README must never describe behaviour the script does not implement.
- The last section of the README is the **tech stack** with links — add a
  link for every new tool, package, service or upstream project, keep them
  alive.
- Document the honest limits: the reachable jail state, the shared network,
  the read-only `gitconfig`, the writable workspace, the image you trust.

## Workflow

1. Read `README.md` and this file.
2. Change `opencode-jail-installer.sh` (or `opencode-jail-uninstaller.sh`).
3. `bash -n <script>` (parse only, nothing is executed).
4. Update this file (contract) and the README (behaviour, tech stack).
5. Tell the user the exact command to run and what to check — the user runs
   it, the agent never does.
6. **Never `git commit` without explicit user permission.**
