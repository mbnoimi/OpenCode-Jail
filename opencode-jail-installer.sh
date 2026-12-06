#!/usr/bin/env bash
# The installer needs bash. The check comes before "set" so that a
# "curl ... | sh" gets this message instead of a parse error.
if [ -z "${BASH_VERSION:-}" ]; then
  echo "ERROR: this installer needs bash." >&2
  echo "       Run it with: bash opencode-jail-installer.sh" >&2
  exit 1
fi
set -euo pipefail

# opencode-jail-installer.sh — install the OpenCode 2 jail on this machine.
#
#   curl -fsSL https://raw.githubusercontent.com/mbnoimi/OpenCode-Jail/main/opencode-jail-installer.sh | bash
#
# The installer takes no option. It checks the host requirements, writes the
# jail state, builds the image when it is missing and installs the launcher
# `opencode-jail` in ~/.local/bin.
#
# Everything else is done by the launcher itself:
#   opencode-jail --update                 new OpenCode, Free Claude Code, agents (normal image)
#   opencode-jail --update --full          the same plus Go, Flutter, Android SDK (full image)
#   opencode-jail --agents-update          new Agency Agents only
#   opencode-jail --fcc-refresh-models     test the models of the local FCC proxy
#                                          (starts the proxy when it is not running)
#   opencode-jail --help                   every option of the launcher
#
# The script never reads stdin, so it can be piped from curl.

JAIL_HOME="$HOME/.config/opencode-jail"
JAIL_IMAGE="${OPENCODE_JAIL_IMAGE:-opencode-jail:latest}"
JAIL_CONTAINERFILE="$JAIL_HOME/Containerfile"
WRAPPER_PATH="$HOME/.local/bin/opencode-jail"
AGENTS_DIR="$JAIL_HOME/opencode/agents"
FCC_DIR="$JAIL_HOME/fcc"
MAGIC_CONTEXT_FILE="$JAIL_HOME/magic-context.jsonc"

usage_installer() {
  cat <<EOF
opencode-jail-installer.sh — install the OpenCode 2 sandbox

Usage:
  curl -fsSL https://raw.githubusercontent.com/mbnoimi/OpenCode-Jail/main/opencode-jail-installer.sh | bash
  curl -fsSL https://raw.githubusercontent.com/mbnoimi/OpenCode-Jail/main/opencode-jail-installer.sh | bash -s -- --help
  bash opencode-jail-installer.sh
  bash opencode-jail-installer.sh --full

Arguments:
  --full    Build the full image (with Go, Flutter/Dart, Android SDK, JDK, Chromium)
            instead of the normal image. The normal image is smaller and faster to build.

The installer:
  - checks that Podman and git are available,
  - creates the jail state in $JAIL_HOME,
  - writes the image definition to $JAIL_CONTAINERFILE,
  - builds the image $JAIL_IMAGE (normal or full),
  - fetches the Agency Agents when none are installed yet,
  - installs the launcher $WRAPPER_PATH.

Everything else is done by the launcher:
  opencode-jail --help
EOF
}

INSTALL_FULL=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) usage_installer; exit 0 ;;
    --full)    INSTALL_FULL=1; shift ;;
    *)         echo "ERROR: unknown argument: $1" >&2
               echo "       See: opencode-jail-installer.sh --help" >&2
               exit 1 ;;
  esac
done

command -v podman >/dev/null 2>&1 || {
  echo "ERROR: Podman is required. Install it first." >&2
  exit 1
}

command -v git >/dev/null 2>&1 || {
  echo "ERROR: git is required (the Agency Agents are installed from GitHub). Install it first." >&2
  exit 1
}

mkdir -p "$JAIL_HOME"

# Magic Context (https://github.com/cortexkit/magic-context) keeps its user
# config in ~/.config/cortexkit/magic-context.jsonc. The jail mounts the copy
# from its state directory; seed it once and never overwrite the user's edits.
seed_magic_context() {
  local file="$1" tmp
  if [[ -f "$file" ]]; then
    return 0
  fi
  tmp="$file.tmp.$$"
  printf '%s\n' \
    '{' \
    '  // Magic Context user config — https://github.com/cortexkit/magic-context' \
    '  //' \
    '  // OpenCode inherits the session model for the historian and the dreamer' \
    '  // when no model is set here. To run them on a cheaper model, add e.g.' \
    '  //   "historian": { "opencode": { "model": "provider/model-id" } },' \
    '  "$schema": "https://raw.githubusercontent.com/cortexkit/magic-context/master/assets/magic-context.schema.json"' \
    '}' > "$tmp"
  mv "$tmp" "$file"
}

ensure_dirs() {
  mkdir -p "$JAIL_HOME"/{opencode,share,state,cache,npm,playwright,fcc,cortexkit}
  mkdir -p "$AGENTS_DIR"
  if [[ ! -f "$FCC_DIR/.env" ]]; then
    printf 'FCC_OPEN_BROWSER=false\n' > "$FCC_DIR/.env"
  fi
  seed_magic_context "$MAGIC_CONTEXT_FILE"
  touch "$JAIL_HOME/gitconfig"
  if [[ ! -s "$JAIL_HOME/gitconfig" ]] && [[ -s "$HOME/.gitconfig" ]]; then
    cp "$HOME/.gitconfig" "$JAIL_HOME/gitconfig"
  fi
}

# The image definition. It is written into the jail state and read back by
# `opencode-jail --update`, so there is exactly one definition.
write_containerfile() {
  local tmp="$JAIL_CONTAINERFILE.tmp.$$"
  cat > "$tmp" <<'CONTAINERFILE'
FROM node:lts-bookworm

ARG HOST_UID=1000
ARG HOST_GID=1000
# Image flavor. 0 is the normal image: OpenCode, uv, Free Claude Code and
# their base tools. 1 is the full image: the normal image plus Go,
# Flutter/Dart, the Android SDK, OpenJDK 17, Chromium and the native
# toolchain they need. `opencode-jail --update --full` builds the full one;
# plain `--update` builds the normal one.
ARG JAIL_FULL=0

ENV OPENCODE_DISABLE_AUTOUPDATE=1
ENV DEBIAN_FRONTEND=noninteractive

RUN groupmod -g "$HOST_GID" --non-unique node \
 && usermod -u "$HOST_UID" --non-unique -g "$HOST_GID" node

# Base tools, in both flavors: OpenCode, the Free Claude Code proxy and the
# model test need them.
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates curl git jq unzip zip findutils xz-utils util-linux \
      python3 python3-dev python3-venv \
 && rm -rf /var/lib/apt/lists/*

# Full image only: the JDK, Chromium and the native libraries behind Go/cgo
# and Flutter's Linux desktop target.
RUN if [ "$JAIL_FULL" = "1" ]; then \
      apt-get update \
      && apt-get install -y --no-install-recommends \
           openjdk-17-jdk-headless chromium libusb-1.0-0 fonts-liberation libglu1-mesa \
           build-essential clang cmake ninja-build pkg-config \
           libgtk-3-dev liblzma-dev libstdc++-12-dev \
      && java_home="$(dirname "$(dirname "$(readlink -f /usr/bin/java)")")" \
      && test -n "$java_home" \
      && rm -f /usr/lib/jvm/default-java \
      && ln -s "$java_home" /usr/lib/jvm/default-java \
      && rm -rf /var/lib/apt/lists/*; \
    fi

# Go (full image only): the latest stable release, downloaded from go.dev.
# `--update` bypasses the build cache, so a rebuild picks up the current
# version.
RUN if [ "$JAIL_FULL" = "1" ]; then \
      curl -fsSL 'https://go.dev/VERSION?m=text' -o /tmp/go-version.txt \
      && GO_VERSION="$(head -n 1 /tmp/go-version.txt)" \
      && test -n "$GO_VERSION" \
      && case "$(uname -m)" in \
           x86_64) GO_ARCH=amd64 ;; \
           aarch64|arm64) GO_ARCH=arm64 ;; \
           *) echo "ERROR: unsupported architecture: $(uname -m)" >&2; exit 1 ;; \
         esac \
      && curl -fsSL "https://go.dev/dl/${GO_VERSION}.linux-${GO_ARCH}.tar.gz" -o /tmp/go.tar.gz \
      && tar -C /usr/local -xzf /tmp/go.tar.gz \
      && rm -f /tmp/go.tar.gz /tmp/go-version.txt \
      && /usr/local/go/bin/go version; \
    fi

# Flutter (full image only): the current stable release, resolved from
# Flutter's release index so that `--update` picks up a new stable without
# editing this file. The index carries one archive per host architecture;
# pick the matching one.
RUN if [ "$JAIL_FULL" = "1" ]; then \
      set -eu; \
      case "$(uname -m)" in \
        x86_64) FLUTTER_ARCH=x64 ;; \
        aarch64|arm64) FLUTTER_ARCH=arm64 ;; \
        *) echo "ERROR: unsupported architecture: $(uname -m)" >&2; exit 1 ;; \
      esac; \
      curl -fsSL https://storage.googleapis.com/flutter_infra_release/releases/releases_linux.json \
        -o /tmp/flutter-releases.json; \
      FLUTTER_ARCHIVE="$(python3 -c 'import json, sys; d = json.load(open(sys.argv[1])); h = d["current_release"]["stable"]; a = sys.argv[2]; m = [r["archive"] for r in d["releases"] if r["hash"] == h and r.get("dart_sdk_arch") == a]; sys.exit("ERROR: no Flutter stable linux/%s archive in the release index" % a) if not m else print(m[0])' /tmp/flutter-releases.json "$FLUTTER_ARCH")"; \
      FLUTTER_ARCHIVE="${FLUTTER_ARCHIVE#/}"; \
      test -n "$FLUTTER_ARCHIVE"; \
      curl -fsSL "https://storage.googleapis.com/flutter_infra_release/releases/${FLUTTER_ARCHIVE}" -o /tmp/flutter.tar.xz; \
      tar -C /opt -xJf /tmp/flutter.tar.xz; \
      rm -f /tmp/flutter.tar.xz /tmp/flutter-releases.json; \
      chown -R node:node /opt/flutter; \
    fi

# Full image only: the Go and Android SDK directories.
RUN if [ "$JAIL_FULL" = "1" ]; then \
      mkdir -p /opt/android-sdk /home/node/go; \
    fi

RUN mkdir -p /opt/opencode-jail/seed /workspace /home/node/.fcc \
      /home/node/.config/cortexkit /home/node/.local/share/cortexkit \
 && chown -R node:node /opt/opencode-jail /workspace /home/node/.fcc \
      /home/node/.config/cortexkit /home/node/.local/share/cortexkit /home/node \
 && if [ -d /opt/android-sdk ]; then chown -R node:node /opt/android-sdk; fi

ENV ANDROID_HOME=/opt/android-sdk
ENV ANDROID_SDK_ROOT=/opt/android-sdk
ENV CHROME_EXECUTABLE=/usr/bin/chromium
ENV JAVA_HOME=/usr/lib/jvm/default-java
ENV GOROOT=/usr/local/go
ENV GOPATH=/home/node/go
ENV PATH="/usr/local/go/bin:/opt/flutter/bin:/opt/android-sdk/cmdline-tools/latest/bin:/opt/android-sdk/platform-tools:/home/node/go/bin:/home/node/.pub-cache/bin:/home/node/.opencode/bin:/home/node/.local/bin:/home/node/.local/share/uv/tools/free-claude-code/bin:${PATH}"

# Debian's /etc/profile resets PATH for login shells; keep the toolchains
# reachable there too, not only in the image's ENV PATH.
RUN mkdir -p /etc/profile.d \
 && printf '%s\n' \
      'export PATH="/usr/local/go/bin:/opt/flutter/bin:/opt/android-sdk/cmdline-tools/latest/bin:/opt/android-sdk/platform-tools:/home/node/go/bin:/home/node/.pub-cache/bin:/home/node/.opencode/bin:/home/node/.local/bin:/home/node/.local/share/uv/tools/free-claude-code/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$PATH"' \
      > /etc/profile.d/opencode-jail-toolchains.sh \
 && chmod 644 /etc/profile.d/opencode-jail-toolchains.sh

USER node

# Android SDK (full image only): a pinned, known-good command-line tools
# release, licenses accepted, the platform Flutter's stable pins as compileSdk
# (read from the SDK, so it follows a Flutter update) and the newest stable
# build-tools for that platform.
#
# The pin matters: the XML listing also offers a newer command-line tools
# archive whose sdkmanager is built for a newer JVM and exits with status 1
# here. The build-tools version is read from the same repository XML instead
# of `sdkmanager --list`, whose output format changes between releases.
RUN if [ "$JAIL_FULL" = "1" ]; then \
      set -eux; \
      CMDLINE_TOOLS=13114758; \
      curl -fsSL "https://dl.google.com/android/repository/commandlinetools-linux-${CMDLINE_TOOLS}_latest.zip" -o /tmp/android-cmdline-tools.zip; \
      mkdir -p /opt/android-sdk/cmdline-tools; \
      unzip -q /tmp/android-cmdline-tools.zip -d /tmp/android-cmdline-tools; \
      mv /tmp/android-cmdline-tools/cmdline-tools /opt/android-sdk/cmdline-tools/latest; \
      chmod +x /opt/android-sdk/cmdline-tools/latest/bin/sdkmanager \
        /opt/android-sdk/cmdline-tools/latest/bin/avdmanager; \
      rm -rf /tmp/android-cmdline-tools /tmp/android-cmdline-tools.zip; \
      yes | /opt/android-sdk/cmdline-tools/latest/bin/sdkmanager --sdk_root=/opt/android-sdk --licenses >/dev/null; \
      SDKMANAGER=/opt/android-sdk/cmdline-tools/latest/bin/sdkmanager; \
      FLUTTER_COMPILE_SDK="$(sed -n 's/.*val compileSdkVersion: Int = \([0-9][0-9]*\).*/\1/p' \
        /opt/flutter/packages/flutter_tools/gradle/src/main/kotlin/FlutterExtension.kt | head -n 1)"; \
      test -n "$FLUTTER_COMPILE_SDK" || (echo "ERROR: Could not determine Flutter compileSdkVersion" >&2; exit 1); \
      echo "Flutter compileSdkVersion: $FLUTTER_COMPILE_SDK"; \
      REPO_XML=/tmp/android-repository2-3.xml; \
      curl -fsSL https://dl.google.com/android/repository/repository2-3.xml -o "$REPO_XML"; \
      BUILD_TOOLS="$(grep -o 'path="build-tools;[0-9][0-9.]*\.[0-9][0-9.]*\.[0-9][0-9.]*"' "$REPO_XML" \
        | sed 's/.*path="build-tools;//; s/"$//' | sort -V | tail -n 1 || true)"; \
      if [ -z "$BUILD_TOOLS" ]; then \
        BUILD_TOOLS="$(grep -o 'path="build-tools;[0-9][0-9.]*\.[0-9][0-9.]*"' "$REPO_XML" \
          | sed 's/.*path="build-tools;//; s/"$//' | sort -V | tail -n 1 || true)"; \
      fi; \
      if [ -z "$BUILD_TOOLS" ]; then \
        BUILD_TOOLS="$(grep -o 'path="build-tools;[0-9][0-9.]*"' "$REPO_XML" \
          | sed 's/.*path="build-tools;//; s/"$//' | sort -V | tail -n 1 || true)"; \
      fi; \
      test -n "$BUILD_TOOLS" || (echo "ERROR: Could not determine build-tools version from repository XML" >&2; exit 1); \
      echo "Selected build-tools: $BUILD_TOOLS"; \
      rm -f "$REPO_XML"; \
      "$SDKMANAGER" --sdk_root=/opt/android-sdk --install \
        "platform-tools" "platforms;android-${FLUTTER_COMPILE_SDK}" "build-tools;${BUILD_TOOLS}" >/dev/null; \
    fi

# Warm the Flutter cache (Dart SDK, engine artifacts) inside the image so the
# first session does not have to download it.
RUN if [ "$JAIL_FULL" = "1" ]; then \
      /opt/flutter/bin/flutter config --no-analytics \
      && /opt/flutter/bin/flutter --version \
      && /opt/flutter/bin/flutter precache --android --web \
      && if [ "$(uname -m)" = "x86_64" ]; then /opt/flutter/bin/flutter precache --linux; fi; \
    fi

RUN curl -fsSL https://opencode.ai/v2/install -o /tmp/opencode-install.sh \
 && bash /tmp/opencode-install.sh \
 && rm -f /tmp/opencode-install.sh
RUN curl -LsSf https://astral.sh/uv/install.sh -o /tmp/uv-install.sh \
 && sh /tmp/uv-install.sh \
 && rm -f /tmp/uv-install.sh
RUN ~/.local/bin/uv tool install free-claude-code
RUN ~/.local/bin/uv tool install "headroom-ai[all]"

RUN printf '%s\n' '{"plugins":[{"package":"headroom-opencode@latest","options":{"proxyUrl":"http://127.0.0.1:8787"}},{"package":"@cortexkit/opencode-magic-context@latest"}],"compaction":{"auto":false}}' \
      > /opt/opencode-jail/seed/opencode.json

RUN printf '%s\n' \
      '#!/bin/bash' \
      'set -e' \
      'CFG="/home/node/.config/opencode"' \
      'mkdir -p "$CFG/agents"' \
      '[ -f "$CFG/opencode.json" ] || cp /opt/opencode-jail/seed/opencode.json "$CFG/opencode.json"' \
      'if [ "${JAIL_START_FCC_SERVER:-0}" = "1" ]; then' \
      '  if curl -s -o /dev/null --max-time 1 --connect-timeout 1 http://127.0.0.1:8082/ 2>/dev/null; then' \
      '    echo "[opencode-jail] Using existing fcc-server on :8082" >&2' \
      '  else' \
      '    echo "[opencode-jail] Starting fcc-server..." >&2' \
      '    fcc-server > /tmp/fcc-server.log 2>&1 &' \
      '    FCC_PID=$!' \
      '    trap "kill $FCC_PID 2>/dev/null || true" EXIT' \
      '    for i in $(seq 1 30); do' \
      '      if curl -s -o /dev/null --max-time 1 --connect-timeout 1 http://127.0.0.1:8082/ 2>/dev/null; then' \
      '        echo "[opencode-jail] fcc-server ready. Admin: http://localhost:8082/admin" >&2' \
      '        break' \
      '      fi' \
      '      sleep 1' \
      '    done' \
      '    if ! kill -0 $FCC_PID 2>/dev/null; then' \
      '      echo "[opencode-jail] fcc-server failed to start. Log:" >&2' \
      '      cat /tmp/fcc-server.log >&2' \
      '      exit 1' \
      '    fi' \
      '  fi' \
      'fi' \
      'if [ "${JAIL_START_HEADROOM:-1}" = "1" ]; then' \
      '  if curl -s -o /dev/null --max-time 1 --connect-timeout 1 http://127.0.0.1:8787/ 2>/dev/null; then' \
      '    echo "[opencode-jail] Using existing headroom proxy on :8787" >&2' \
      '  else' \
      '    echo "[opencode-jail] Starting headroom proxy..." >&2' \
      '    headroom proxy --port 8787 > /tmp/headroom-proxy.log 2>&1 &' \
      '    HEADROOM_PID=$!' \
      '    trap "kill $HEADROOM_PID 2>/dev/null || true" EXIT' \
      '    for i in $(seq 1 30); do' \
      '      if curl -s -o /dev/null --max-time 1 --connect-timeout 1 http://127.0.0.1:8787/ 2>/dev/null; then' \
      '        echo "[opencode-jail] headroom proxy ready" >&2' \
      '        break' \
      '      fi' \
      '      sleep 1' \
      '    done' \
      '    if ! kill -0 $HEADROOM_PID 2>/dev/null; then' \
      '      echo "[opencode-jail] headroom proxy failed to start. Log:" >&2' \
      '      cat /tmp/headroom-proxy.log >&2' \
      '      exit 1' \
      '    fi' \
      '  fi' \
      'fi' \
      '# OpenCode runs as a child so that this script (pid 1) can end the' \
      '# session when the launcher is gone: a process inside its own pid' \
      '# namespace cannot SIGKILL pid 1, it can kill a child. fd 3 keeps the' \
      '# terminal as stdin: a non-interactive shell gives a background job' \
      '# /dev/null instead.' \
      'exec 3<&0' \
      '"${OPENCODE_BIN:-/home/node/.opencode/bin/opencode}" "$@" <&3 &' \
      'SESSION_PID=$!' \
      'if [ -n "${JAIL_SESSION_LOCK:-}" ] && command -v flock >/dev/null 2>&1; then' \
      '  (' \
      '    gone=0' \
      '    while :; do' \
      '      sleep 2' \
      '      if [ ! -e "$JAIL_SESSION_LOCK" ]; then' \
      '        kill -TERM "$SESSION_PID" 2>/dev/null || true' \
      '        exit 0' \
      '      fi' \
      '      if flock -n "$JAIL_SESSION_LOCK" true 2>/dev/null; then' \
      '        gone=$((gone + 1))' \
      '        if [ "$gone" -ge 3 ]; then' \
      '          echo "[opencode-jail] The launcher is gone; stopping the session." >&2' \
      '          kill -TERM "$SESSION_PID" 2>/dev/null || true' \
      '          sleep 2' \
      '          kill -KILL "$SESSION_PID" 2>/dev/null || true' \
      '          exit 0' \
      '        fi' \
      '      else' \
      '        gone=0' \
      '      fi' \
      '    done' \
      '  ) &' \
      'fi' \
      'status=0' \
      'wait "$SESSION_PID" || status=$?' \
      'exit "$status"' \
      > /opt/opencode-jail/init.sh \
  && chmod +x /opt/opencode-jail/init.sh

WORKDIR /workspace
ENTRYPOINT ["/opt/opencode-jail/init.sh"]
CONTAINERFILE
  mv "$tmp" "$JAIL_CONTAINERFILE"
}

# The launcher. It owns the whole life of the jail: the launch itself, the
# maintenance of the image, the Agency Agents and the Free Claude Code proxy.
write_wrapper() {
  local tmp="$WRAPPER_PATH.tmp.$$"
  mkdir -p "$(dirname "$WRAPPER_PATH")"
  cat > "$tmp" <<'WRAPPER'
#!/usr/bin/env bash
set -euo pipefail

# opencode-jail — run OpenCode 2 in a sandboxed Podman container and
# maintain the jail (image, Agency Agents, Free Claude Code proxy).
#
# This file is written by opencode-jail-installer.sh — do not edit it by hand.

JAIL_HOME="$HOME/.config/opencode-jail"
JAIL_IMAGE="${OPENCODE_JAIL_IMAGE:-opencode-jail:latest}"
JAIL_CONTAINERFILE="$JAIL_HOME/Containerfile"
ADMIN_CONTAINER="opencode-jail-fcc-admin"
ADMIN_URL="http://localhost:8082/admin"
FCC_PORT=8082

# --- Agency Agents ------------------------------------------------------------
# The agents are installed on the host, not baked into the image: the jail
# mounts ~/.config/opencode-jail/opencode into the container, so the agents
# live there and stay up to date without a rebuild.
AGENCY_REPO_URL="https://github.com/msitarzewski/agency-agents.git"
AGENCY_DIR="$JAIL_HOME/agency-agents"
AGENTS_DIR="$JAIL_HOME/opencode/agents"

# --- Free Claude Code (FCC) ---------------------------------------------------
# The model refresh runs inside the jail image (it has curl and jq), so the
# host needs nothing beyond Podman for it.
FCC_DIR="$JAIL_HOME/fcc"
FCC_ENV_FILE="$FCC_DIR/.env"
FCC_MODELS_FILE="$FCC_DIR/fcc-models.txt"
FCC_ALL_MODELS_FILE="$FCC_DIR/fcc-all-models.txt"
FCC_REFRESH_SCRIPT="$FCC_DIR/.refresh-models.sh"
FCC_MODEL_COUNT="${FCC_MODEL_COUNT:-50}"
FCC_ALL_MODEL_COUNT="${FCC_ALL_MODEL_COUNT:-}"
FCC_REQUEST_TIMEOUT="${FCC_REQUEST_TIMEOUT:-45}"
FCC_MAX_FALLBACKS="${FCC_MAX_FALLBACKS:-120}"
FCC_BASE_URL="${FCC_BASE_URL:-http://127.0.0.1:8082}"

# --- Magic Context ------------------------------------------------------------
# Config and the shared store live in the jail state so they survive a
# container. The launcher mounts them into the container at the paths the
# plugin expects.
MAGIC_CONTEXT_FILE="$JAIL_HOME/magic-context.jsonc"
CORTEXKIT_DIR="$JAIL_HOME/cortexkit"

# --- image flavor -------------------------------------------------------------
# The installer records which flavor the current image was built with; plain
# `--update` rebuilds the normal image, `--update --full` the full one.
IMAGE_FLAVOR_FILE="$JAIL_HOME/image-flavor"

# Labels that mark an image or container as belonging to the jail. They let
# the launcher find every historical image and every session container, even
# after the tag moved to a new build.
IMAGE_LABEL="io.opencode-jail.image=true"
SESSION_LABEL="io.opencode-jail.role=session"
SESSION_DIR="$JAIL_HOME/sessions"

usage() {
  cat <<EOF
opencode-jail — launch OpenCode 2 in a sandboxed Podman container

Usage:
  opencode-jail [OPTIONS] [WORKSPACE]

Arguments:
  WORKSPACE              Project directory (default: current directory)

Jail maintenance:
      --update                 Rebuild the normal image (fresh pull, no build cache; OpenCode, FCC) and refresh the agents
      --update --full          The same build plus Go, Flutter/Dart, the Android SDK and their native toolchain
      --agents-update          Refresh the Agency Agents only
      --fcc-refresh-models        Test $FCC_MODEL_COUNT random models of the local FCC proxy (starts it when needed)
      --fcc-refresh-all-models    Test all models from all providers (random order, starts the proxy when needed)

Free Claude Code:
      --fcc                    Launch through Free Claude Code (auto-starts fcc-server)
      --fcc-admin              Start fcc-server and open the admin UI in your browser
      --fcc-restart            Restart fcc-server to apply config changes from admin

Other:
  -w, --workspace <dir>  Project directory (same as positional argument)
  -h, --help             Show this help

Image flavors:
  The normal image (the default) runs OpenCode, uv and Free Claude Code.
  --update --full adds Go, Flutter/Dart, the Android SDK, OpenJDK 17 and
  Chromium: several GB more and a longer build. A plain --update rebuilds
  the normal image; pass --full to keep the toolchains.

Examples:
  opencode-jail                          Current directory, plain OpenCode
  opencode-jail ~/Projects/myapp         Specific project, plain OpenCode
  opencode-jail --fcc .                  With FCC proxy (ephemeral fcc-server)
  opencode-jail --fcc-admin              Configure FCC providers and keys
  opencode-jail --fcc-restart            Apply config changes saved in admin
  opencode-jail --update                 New OpenCode and FCC, new agents (normal image)
  opencode-jail --update --full          The same plus Go, Flutter and the Android SDK
  opencode-jail --agents-update          New Agency Agents only
  opencode-jail --fcc-refresh-models     New fallback list for the proxy (random 50)
  opencode-jail --fcc-refresh-all-models New fallback list for the proxy (all models, random order)

FCC workflow:
  1. opencode-jail --fcc-admin           First-time setup
  2. opencode-jail --fcc <workspace>     Use the proxy
  3. (change config in admin) opencode-jail --fcc-restart
  4. opencode-jail --fcc <workspace>     Use the updated config

FCC admin UI: $ADMIN_URL

Lifecycle:
  A session container is temporary: it stops when this terminal closes or the
  launcher dies. A leftover from a crash is removed on the next run.
  Every invocation deletes the older jail images. A container that still uses
  one (the old fcc-server, an old session) is force-stopped and removed
  first — automatically, without asking.
EOF
  exit "${1:-0}"
}

# --- the jail state ----------------------------------------------------------
# Magic Context keeps its user config in ~/.config/cortexkit/magic-context.jsonc.
# The jail mounts the copy from its state directory; seed it once and never
# overwrite the user's edits.
seed_magic_context() {
  local file="$MAGIC_CONTEXT_FILE" tmp
  if [[ -f "$file" ]]; then
    return 0
  fi
  tmp="$file.tmp.$$"
  printf '%s\n' \
    '{' \
    '  // Magic Context user config — https://github.com/cortexkit/magic-context' \
    '  //' \
    '  // OpenCode inherits the session model for the historian and the dreamer' \
    '  // when no model is set here. To run them on a cheaper model, add e.g.' \
    '  //   "historian": { "opencode": { "model": "provider/model-id" } },' \
    '  "$schema": "https://raw.githubusercontent.com/cortexkit/magic-context/master/assets/magic-context.schema.json"' \
    '}' > "$tmp"
  mv "$tmp" "$file"
}

ensure_state() {
  mkdir -p "$JAIL_HOME"/{opencode,share,state,cache,npm,playwright,fcc,cortexkit}
  mkdir -p "$SESSION_DIR"
  [[ -f "$FCC_ENV_FILE" ]] || printf 'FCC_OPEN_BROWSER=false\n' > "$FCC_ENV_FILE"
  seed_magic_context
  [[ -f "$JAIL_HOME/gitconfig" ]] || : > "$JAIL_HOME/gitconfig"
}

require_image() {
  podman image exists "$JAIL_IMAGE" 2>/dev/null || {
    echo "ERROR: image $JAIL_IMAGE not built. Run: opencode-jail --update (or --update --full)" >&2
    exit 1
  }
}

# --- image and container cleanup ----------------------------------------------
# Every image built by this launcher is labelled, so a historical image can be
# found after the tag has moved to a new build. A container keeps the image it
# was created from: the managed fcc-server and a running session both pin the
# previous image. Deleting an image Podman still considers in use fails with
# "image is in use by a container", and a failure that is ignored leaves a
# 1 GB image behind on every update. The removal therefore force-stops and
# removes every container that uses the image first, without a prompt.

# All jail image IDs: the labelled builds and the untagged leftovers of
# builds made before the label existed (identifiable by the entrypoint).
jail_image_ids() {
  local id
  {
    podman image ls --filter "label=$IMAGE_LABEL" --format '{{.Id}}' 2>/dev/null | while read -r id; do
      [[ -n "$id" ]] && printf '%s\n' "${id#sha256:}"
    done || true
    podman image ls --filter dangling=true --format '{{.Id}}' 2>/dev/null | while read -r id; do
      [[ -n "$id" ]] || continue
      case "$(podman image inspect --format '{{join .Config.Entrypoint " "}}' "$id" 2>/dev/null || true)" in
        *init.sh*) printf '%s\n' "${id#sha256:}" ;;
      esac
    done || true
  } | sort -u
}

# Every container (running, stopped or created) that uses the image. Matched on
# the image ID of the container: the `ancestor` filter only takes an image
# name, and an older jail image has none any more.
containers_using_image() {
  local want="${1#sha256:}" cid cimage cname
  [[ ${#want} -ge 12 ]] || return 0
  while IFS='|' read -r cid cimage cname; do
    [[ -n "$cid" ]] || continue
    cimage="${cimage#sha256:}"
    [[ ${#cimage} -ge 12 ]] || continue
    if [[ "$cimage" == "$want" || "$cimage" == "$want"* || "$want" == "$cimage"* ]]; then
      printf '%s %s\n' "$cid" "$cname"
    fi
  done < <(podman ps -a --format '{{.ID}}|{{.ImageID}}|{{.Names}}' 2>/dev/null || true)
}

# Force-stop and remove every container that uses the image, then remove the
# image. Returns non-zero when the image is still there, so the caller can
# report it instead of claiming a success.
remove_image_force() {
  local image_id="$1" id name tags tag extra=""
  [[ -n "$image_id" ]] || return 0

  # A tag the user created on purpose is a backup, not a leftover: keep the
  # image and say so instead of deleting their tag with it.
  tags="$(podman image inspect --format '{{range .RepoTags}}{{.}} {{end}}' "$image_id" 2>/dev/null || true)"
  for tag in $tags; do
    [[ "$tag" == "<none>:<none>" || "$tag" == "$JAIL_IMAGE" ]] && continue
    extra="$tag"
    break
  done
  if [[ -n "$extra" ]]; then
    echo "WARNING: the image $image_id also carries the tag $extra; keeping it." >&2
    return 1
  fi

  while read -r id name; do
    [[ -n "$id" ]] || continue
    echo "    -> force-removing the container $name ($id): it uses the image"
    podman rm -f -t 2 "$id" >/dev/null 2>&1 || true
  done < <(containers_using_image "$image_id")

  if podman image rm -f "$image_id" >/dev/null 2>&1; then
    echo "    -> image $image_id removed"
    return 0
  fi

  echo "WARNING: the image $image_id could not be removed." >&2
  if [[ -n "$(containers_using_image "$image_id")" ]]; then
    echo "         Containers still using it:" >&2
    containers_using_image "$image_id" | sed 's/^/           /' >&2
  fi
  return 1
}

# Remove every jail image except the one the tag points at now. Called after
# the managed containers have been recreated and on every other invocation,
# so an image that a session kept alive is collected once the session is gone.
cleanup_old_images() {
  local current_id ref resolved
  current_id="$(podman image inspect --format '{{.ID}}' "$JAIL_IMAGE" 2>/dev/null || true)"
  current_id="${current_id#sha256:}"
  [[ -n "$current_id" ]] || return 0

  while read -r ref; do
    [[ -n "$ref" ]] || continue
    # Resolve the candidate through inspect: the listing may return a short
    # form. The current image must never be touched.
    resolved="$(podman image inspect --format '{{.ID}}' "$ref" 2>/dev/null || true)"
    resolved="${resolved#sha256:}"
    [[ -n "$resolved" ]] || continue
    [[ "$resolved" == "$current_id" ]] && continue
    echo "==> Removing the old jail image $resolved"
    remove_image_force "$resolved" || true
  done < <(jail_image_ids)
  return 0
}

# --- session lifetime ---------------------------------------------------------
# A session container is a temporary container: it must die with the terminal
# that started it. `podman run` alone does not guarantee that — a closed
# terminal, a killed client or a crash leaves the container running. The
# launcher therefore holds a lock on a per-session file for as long as it
# lives. The file is mounted into the container; init.sh watches it and stops
# the container when the lock can be taken, which can only happen once the
# launcher is gone.

session_lock_new() {
  mkdir -p "$SESSION_DIR"
  SESSION_LOCK="$(mktemp "$SESSION_DIR/session.XXXXXX.lock")"
  : > "$SESSION_LOCK"
}

# Hold the lock (fd 9) while this launcher lives: the holder exits when the
# launcher process is gone, which releases the lock for the container to see.
acquire_session_lock() {
  local launcher_pid=$$
  (
    exec 9>"$SESSION_LOCK"
    flock -x 9
    while kill -0 "$launcher_pid" 2>/dev/null; do
      sleep 1
    done
  ) &
  SESSION_LOCK_HOLDER=$!
}

# Stop the container and release the lock on exit and on a signal. The
# in-container watchdog covers the cases where this never runs (SIGKILL of the
# launcher, terminal closed under the client).
session_cleanup() {
  local cid="${SESSION_CID:-}"
  if [[ -z "$cid" && -n "${SESSION_CID_FILE:-}" && -f "$SESSION_CID_FILE" ]]; then
    cid="$(<"$SESSION_CID_FILE")"
  fi
  if [[ -n "$cid" ]]; then
    podman rm -f -t 2 "$cid" >/dev/null 2>&1 || true
  fi
  if [[ -n "${SESSION_LOCK_HOLDER:-}" ]]; then
    kill "$SESSION_LOCK_HOLDER" 2>/dev/null || true
    wait "$SESSION_LOCK_HOLDER" 2>/dev/null || true
  fi
  [[ -n "${SESSION_CID_FILE:-}" ]] && rm -f "$SESSION_CID_FILE"
  [[ -n "${SESSION_LOCK:-}" ]] && rm -f "$SESSION_LOCK"
  return 0
}

# Remove session containers that no launcher owns any more: stopped ones and
# ones whose launcher process is gone. They would otherwise keep their (old)
# image pinned and the port 8082 held. The owner is the launcher pid stamped on
# the container; the lock is the weaker signal used by the in-container
# watchdog. A running container with neither mark comes from an older launcher
# and is left alone: a session that may still be in use is never killed on a
# guess — an `--update` force-removes it with its image.
reap_orphaned_sessions() {
  local id name lock owner state alive stem keep=" "
  while read -r id name; do
    [[ -n "$id" ]] || continue
    state="$(podman inspect --format '{{.State.Status}}' "$id" 2>/dev/null || true)"
    owner="$(podman inspect --format '{{index .Config.Labels "io.opencode-jail.owner"}}' "$id" 2>/dev/null || true)"
    lock="$(podman inspect --format '{{index .Config.Labels "io.opencode-jail.lock"}}' "$id" 2>/dev/null || true)"
    # A missing label renders as "<no value>" on some Podman versions.
    [[ "$owner" =~ ^[0-9]+$ ]] || owner=""
    [[ "$lock" == /* ]] || lock=""
    alive=1
    if [[ -n "$owner" ]]; then
      kill -0 "$owner" 2>/dev/null && alive=1 || alive=0
    elif [[ -n "$lock" ]]; then
      # The lock file exists only while its launcher runs, and the launcher
      # holds the lock: a missing file or a free lock means it is gone.
      if [[ -e "$lock" ]] && ! flock -n "$lock" true 2>/dev/null; then
        alive=1
      else
        alive=0
      fi
    fi
    if [[ "$state" != "running" || "$alive" -eq 0 ]]; then
      echo "==> Removing the leftover session container $name ($id)"
      podman rm -f -t 2 "$id" >/dev/null 2>&1 || true
      if [[ -n "$lock" && "$lock" == "$SESSION_DIR"/* ]]; then
        rm -f "$lock"
      fi
    elif [[ -n "$lock" ]]; then
      stem="${lock##*/}"
      keep+="${stem%.lock} "
    fi
  done < <(jail_containers)

  # The state files of sessions that no longer exist (a container that ended
  # on its own leaves them behind). Only old ones: a lock is created a moment
  # before its container, and a concurrent launcher must not delete it.
  local f
  while IFS= read -r f; do
    [[ -e "$f" ]] || continue
    stem="${f##*/}"
    stem="${stem%.lock}"
    stem="${stem%.cid}"
    case "$keep" in
      *" $stem "*) continue ;;
    esac
    rm -f "$f"
  done < <(find "$SESSION_DIR" -maxdepth 1 -type f \
             \( -name '*.lock' -o -name '*.cid' \) -mmin +60 2>/dev/null || true)
  return 0
}

# --- the image ----------------------------------------------------------------
# The image definition lives in the jail state; the installer writes it.
#
# The build must not reuse cached layers: every install step is a RUN with a
# fixed command line (`curl ... opencode.ai/v2/install`, `uv tool install
# free-claude-code`, the Go/Flutter/Android downloads), so a cached build
# silently keeps the old OpenCode, FCC and toolchains. OpenCode's own
# auto-update is disabled in the image, which makes this build the only
# update path. `--pull=always` refreshes the base image too; without it Podman
# only pulls it when it is missing.
# After a successful build, `cleanup_old_images` removes every older jail image
# once the managed containers have been recreated; a container that still uses
# one is force-stopped first. `flavor` is `normal` (OpenCode, uv, FCC) or
# `full` (plus Go, Flutter/Dart and the Android SDK); the caller passes it
# from the `--full` flag.
build_image() {
  local flavor="${1:-normal}"
  local full_arg=0
  if [[ "$flavor" == "full" ]]; then
    full_arg=1
  fi

  if [[ ! -f "$JAIL_CONTAINERFILE" ]]; then
    echo "ERROR: $JAIL_CONTAINERFILE is missing." >&2
    echo "       Run the installer again: bash opencode-jail-installer.sh" >&2
    exit 1
  fi

  local previous_flavor=""
  if [[ -f "$IMAGE_FLAVOR_FILE" ]]; then
    previous_flavor="$(<"$IMAGE_FLAVOR_FILE")"
  fi
  if [[ "$flavor" == "normal" && "$previous_flavor" == "full" ]]; then
    echo "==> The previous image was the full image; this build produces the normal image."
    echo "    Use 'opencode-jail --update --full' to keep Go, Flutter and the Android SDK."
  fi

  echo "==> Building $JAIL_IMAGE ($flavor image: fresh base image, no build cache)"
  if ! podman build \
    --pull=always \
    --no-cache \
    --label "$IMAGE_LABEL" \
    --label "io.opencode-jail.flavor=$flavor" \
    --build-arg "JAIL_FULL=$full_arg" \
    --build-arg "HOST_UID=$(id -u)" \
    --build-arg "HOST_GID=$(id -g)" \
    -t "$JAIL_IMAGE" \
    -f "$JAIL_CONTAINERFILE" \
    "$JAIL_HOME"; then
    echo "ERROR: the image $JAIL_IMAGE could not be built." >&2
    exit 1
  fi

  local created
  if created="$(podman image inspect --format '{{.Created}}' "$JAIL_IMAGE" 2>/dev/null)"; then
    echo "    -> image created: $created"
  fi

  # Record the flavor only after a successful build, so a failed build cannot
  # claim a toolchain the image does not have.
  local flavor_tmp="$IMAGE_FLAVOR_FILE.tmp.$$"
  printf '%s\n' "$flavor" > "$flavor_tmp"
  mv "$flavor_tmp" "$IMAGE_FLAVOR_FILE"

  # The old image is not removed here: a container still holds it (the managed
  # fcc-server, a running session). cleanup_old_images runs after
  # refresh_fcc_container and force-removes those containers first, so the
  # removal can never fail silently and leave a 1 GB image behind.

  return 0
}

# --- Agency Agents: clone or update the upstream repository and install the
# converted OpenCode agents into the jail state directory. The jail mounts
# that directory into the container, so no image rebuild is needed.
update_agents() {
  command -v git >/dev/null 2>&1 || {
    echo "ERROR: git is required (the Agency Agents are installed from GitHub). Install it first." >&2
    return 1
  }

  echo "==> Refreshing the Agency Agents"
  if [[ ! -d "$AGENCY_DIR/.git" ]]; then
    rm -rf "$AGENCY_DIR"
    echo "    -> cloning $AGENCY_REPO_URL"
    # The stdin of the installer can be a pipe (curl | bash): no child may
    # read from it. Ignore Windows/Mac system files.
    if ! git -c core.excludesfile=/dev/null -c core.protectNTFS=false \
         clone --depth 1 "$AGENCY_REPO_URL" "$AGENCY_DIR" </dev/null; then
      echo "ERROR: could not clone $AGENCY_REPO_URL" >&2
      return 1
    fi
    # Configure the local repo to ignore Windows/Mac system files
    git -C "$AGENCY_DIR" config core.excludesfile /dev/null
    git -C "$AGENCY_DIR" config core.protectNTFS false
  else
    echo "    -> updating the checkout in $AGENCY_DIR"
    if ! git -C "$AGENCY_DIR" fetch --depth 1 origin main; then
      echo "ERROR: could not fetch $AGENCY_REPO_URL" >&2
      return 1
    fi
    if ! git -C "$AGENCY_DIR" reset --hard FETCH_HEAD; then
      echo "ERROR: could not reset $AGENCY_DIR" >&2
      return 1
    fi
  fi

  echo "    -> converting the agents for OpenCode"
  if ! ( cd "$AGENCY_DIR" && ./scripts/convert.sh --tool opencode >/dev/null ); then
    echo "ERROR: the conversion of the Agency Agents failed." >&2
    return 1
  fi

  rm -rf "$AGENTS_DIR"
  mkdir -p "$AGENTS_DIR"
  local file base target index
  while IFS= read -r -d '' file; do
    base="$(basename "$file")"
    # Skip Windows/Mac system files
    case "$base" in
      .DS_Store|Thumbs.db|Desktop.ini|ehthumbs.db|*.lnk) continue ;;
    esac
    target="$AGENTS_DIR/$base"
    index=1
    while [[ -e "$target" ]]; do
      target="$AGENTS_DIR/${base%.md}-$index.md"
      index=$((index + 1))
    done
    cp "$file" "$target"
  done < <(find "$AGENCY_DIR/integrations/opencode" -type f -name '*.md' ! -name 'README.md' ! -name '.DS_Store' ! -name 'Thumbs.db' ! -name 'Desktop.ini' ! -name 'ehthumbs.db' ! -name '*.lnk' -print0)

  local count
  count="$(find "$AGENTS_DIR" -maxdepth 1 -name '*.md' | wc -l)"
  if [[ "$count" -eq 0 ]]; then
    echo "ERROR: no agent file was produced from $AGENCY_REPO_URL" >&2
    return 1
  fi
  echo "    -> $count agent file(s) installed in $AGENTS_DIR"
}

# --- Free Claude Code: test the models of the local proxy ---------------------
# The work happens inside the jail image, which has curl and jq; the host only
# needs Podman. The script is mounted into the container together with the
# FCC configuration directory, so it reads and writes the same files the
# admin UI uses.
write_fcc_refresh_script() {
  mkdir -p "$FCC_DIR"
  local tmp="$FCC_REFRESH_SCRIPT.tmp.$$"
  cat > "$tmp" <<'REFRESH'
#!/usr/bin/env bash
set -euo pipefail

MODE="${1:-random}"
FCC_DIR="${FCC_DIR:-/fcc}"
ENV_FILE="$FCC_DIR/.env"
MODELS_FILE="$FCC_DIR/fcc-models.txt"
ALL_MODELS_FILE="$FCC_DIR/fcc-all-models.txt"
BASE_URL="${FCC_BASE_URL:-http://127.0.0.1:8082}"
MODEL_COUNT="${FCC_MODEL_COUNT:-50}"
ALL_MODEL_COUNT="${FCC_ALL_MODEL_COUNT:-}"
REQUEST_TIMEOUT="${FCC_REQUEST_TIMEOUT:-45}"
MAX_FALLBACKS="${FCC_MAX_FALLBACKS:-120}"

# The proxy token of the managed configuration. The proxy only checks it when
# PROXY_AUTH_ENABLED is set, sending it is harmless in every case.
auth_token() {
  local token=""
  if [[ -f "$ENV_FILE" ]]; then
    token="$(grep -m1 '^ANTHROPIC_AUTH_TOKEN=' "$ENV_FILE" | cut -d= -f2- | head -n1)"
    token="${token%\"}"; token="${token#\"}"
    token="${token%\'}"; token="${token#\'}"
  fi
  printf '%s' "${token:-freecc}"
}

TOKEN="$(auth_token)"

fetch_models() {
  curl -sS --max-time "$REQUEST_TIMEOUT" \
    -H "x-api-key: $TOKEN" \
    -H "anthropic-version: 2023-06-01" \
    "$BASE_URL/v1/models" 2>/dev/null | jq -r '
      (if type == "array" then . else (.data // .models // []) end)
      | map(if type == "string" then . else (.id // .model // .name // .slug // "") end)
      | map(select(length > 0))
      | map(sub("^anthropic/"; "") | sub("^claude-3-freecc-no-thinking/"; ""))
      | map(select(test("^[^/]+/.+$")))
      | unique
      | .[]
    ' 2>/dev/null
}

# Test one model with a minimal request; returns 0 when the model works.
test_model() {
  local model="$1" out status
  out="$(mktemp)"
  status="$(curl -sS --max-time "$REQUEST_TIMEOUT" -o "$out" -w '%{http_code}' \
    -H "x-api-key: $TOKEN" \
    -H "anthropic-version: 2023-06-01" \
    -H "content-type: application/json" \
    -d "{\"model\":\"$model\",\"max_tokens\":16,\"messages\":[{\"role\":\"user\",\"content\":\"Hi\"}]}" \
    "$BASE_URL/v1/messages" 2>/dev/null)" || status="000"

  local result=1
  if [[ "$status" == "200" ]] && ! grep -q '"type":"error"' "$out"; then
    result=0
  fi
  rm -f "$out"
  return "$result"
}

write_models() {
  local file="$1"; shift
  local model
  : > "$file.tmp"
  for model in "$@"; do
    [[ -n "$model" ]] && printf '%s\n' "$model" >> "$file.tmp"
  done
  mv "$file.tmp" "$file"
}

# Rewrite MODEL_FALLBACKS in the managed configuration. The primary MODEL
# stays untouched and is never repeated in the fallback list.
update_env() {
  if [[ ! -f "$ENV_FILE" ]]; then
    echo "ERROR: $ENV_FILE not found; nothing to update." >&2
    return 1
  fi

  local primary=""
  primary="$(grep -m1 '^MODEL=' "$ENV_FILE" | cut -d= -f2- | head -n1)"
  primary="${primary%\"}"; primary="${primary#\"}"
  primary="${primary%\'}"; primary="${primary#\'}"

  local -a candidates=()
  local model
  for model in "$@"; do
    [[ -n "$model" ]] || continue
    [[ "$model" == "$primary" ]] && continue
    candidates+=("$model")
  done

  local -a entries=()
  while IFS= read -r model; do
    [[ -n "$model" ]] && entries+=("$model")
  done < <(printf '%s\n' "${candidates[@]}" | shuf | head -n "$MAX_FALLBACKS")

  if [[ ${#entries[@]} -eq 0 ]]; then
    echo "ERROR: no working model; MODEL_FALLBACKS was left untouched." >&2
    return 1
  fi

  # The .env stores the value in double quotes with escaped inner quotes.
  local json
  json="$(printf '%s\n' "${entries[@]}" | jq -R . \
    | jq -s '[.[] | {model: ., reasoning: "inherit", api_key_number: 1}]' | jq -c .)"
  json="${json//\"/\\\"}"

  local backup tmp
  backup="$ENV_FILE.$(date +%Y%m%d-%H%M%S).bak"
  cp -p "$ENV_FILE" "$backup"
  tmp="$ENV_FILE.tmp"

  # A shell loop is used on purpose: awk would interpret the backslashes of
  # the escaped JSON value.
  local -a new_lines=()
  local line replaced=0
  while IFS= read -r line; do
    if [[ "$line" =~ ^[[:space:]]*MODEL_FALLBACKS[[:space:]]*= ]]; then
      new_lines+=("MODEL_FALLBACKS=\"$json\"")
      replaced=1
    else
      new_lines+=("$line")
    fi
  done < "$ENV_FILE"
  if [[ $replaced -eq 0 ]]; then
    new_lines+=("MODEL_FALLBACKS=\"$json\"")
  fi
  printf '%s\n' "${new_lines[@]}" > "$tmp"

  chmod --reference="$ENV_FILE" "$tmp" 2>/dev/null || chmod 600 "$tmp"
  mv "$tmp" "$ENV_FILE"

  echo "    -> MODEL_FALLBACKS in $ENV_FILE rewritten with ${#entries[@]} model(s)"
  echo "    -> backup: $backup"
  [[ -n "$primary" ]] && echo "    -> MODEL ($primary) kept as the primary model"
  return 0
}

if ! curl -sS --max-time 15 -o /dev/null \
    -H "x-api-key: $TOKEN" \
    "$BASE_URL/v1/models" 2>/dev/null; then
  echo "ERROR: cannot reach the Free Claude Code proxy at $BASE_URL." >&2
  echo "       Start it with: opencode-jail --fcc-admin" >&2
  exit 1
fi

echo "==> Fetching the model list from $BASE_URL"
models=()
while IFS= read -r model; do
  [[ -n "$model" ]] && models+=("$model")
done < <(fetch_models)

if [[ ${#models[@]} -eq 0 ]]; then
  echo "ERROR: no models found at $BASE_URL/v1/models." >&2
  echo "       Is Free Claude Code running? Start it with: opencode-jail --fcc-admin" >&2
  exit 1
fi

# Count unique providers (prefix before first /)
provider_count=$(printf '%s\n' "${models[@]}" | cut -d'/' -f1 | sort -u | wc -l)
echo "    -> ${#models[@]} routable model(s) from ${provider_count} provider(s)"

if [[ "$MODE" == "random" ]]; then
  mapfile -t models < <(printf '%s\n' "${models[@]}" | shuf | head -n "$MODEL_COUNT")
  echo "    -> testing ${#models[@]} random model(s)"
  out_file="$MODELS_FILE"
elif [[ "$MODE" == "all-random" ]]; then
  if [[ -n "$ALL_MODEL_COUNT" ]]; then
    mapfile -t models < <(printf '%s\n' "${models[@]}" | shuf | head -n "$ALL_MODEL_COUNT")
    echo "    -> testing ${#models[@]} random model(s) from all providers (limited to $ALL_MODEL_COUNT)"
  else
    mapfile -t models < <(printf '%s\n' "${models[@]}" | shuf)
    echo "    -> testing all ${#models[@]} model(s) from all providers (random order)"
  fi
  out_file="$ALL_MODELS_FILE"
else
  echo "    -> testing all ${#models[@]} model(s)"
  out_file="$ALL_MODELS_FILE"
fi

working=()
index=0
failed=0
total=${#models[@]}
for model in "${models[@]}"; do
  index=$((index + 1))
  if test_model "$model"; then
    working+=("$model")
    printf '    [%d/%d] %s OK\n' "$index" "$total" "$model"
  else
    failed=$((failed + 1))
    printf '    [%d/%d] %s FAIL\n' "$index" "$total" "$model"
  fi
  # Keep the file current, so an interrupted run still has a result.
  write_models "$out_file" "${working[@]}"
done

echo ""
echo "    -> working models: ${#working[@]}   failed: $failed"
if [[ ${#working[@]} -eq 0 ]]; then
  echo "ERROR: no working model found; the configuration was left untouched." >&2
  exit 1
fi
echo "    -> working models written to $out_file"
update_env "${working[@]}"
REFRESH
  chmod +x "$tmp"
  mv "$tmp" "$FCC_REFRESH_SCRIPT"
}

refresh_fcc_models() {
  local mode="$1" started=0 status=0
  require_image
  mkdir -p "$FCC_DIR"

  # The test talks to the proxy over HTTP: start the managed fcc-server when
  # nothing answers on the port yet. A proxy that is already running is used
  # as it is and left alone.
  if ! fcc_server_running; then
    echo "==> The Free Claude Code proxy is not running, starting it"
    if ! start_fcc_server; then
      echo "ERROR: could not start the Free Claude Code proxy." >&2
      exit 1
    fi
    started=1
  fi

  write_fcc_refresh_script
  echo "==> Testing the models of the local Free Claude Code proxy ($mode)"
  podman run --rm --network=host --userns=keep-id \
    -e "FCC_BASE_URL=$FCC_BASE_URL" \
    -e "FCC_MODEL_COUNT=$FCC_MODEL_COUNT" \
    -e "FCC_ALL_MODEL_COUNT=$FCC_ALL_MODEL_COUNT" \
    -e "FCC_REQUEST_TIMEOUT=$FCC_REQUEST_TIMEOUT" \
    -e "FCC_MAX_FALLBACKS=$FCC_MAX_FALLBACKS" \
    -v "$FCC_DIR:/fcc:z" \
    --entrypoint /bin/bash \
    "$JAIL_IMAGE" "/fcc/.refresh-models.sh" "$mode" || status=$?

  if [[ $status -ne 0 ]]; then
    # Leave the machine as it was found: the server existed only for the test.
    if [[ $started -eq 1 ]]; then
      echo "[opencode-jail] Stopping the fcc-server that was started for the test"
      stop_fcc_container >/dev/null 2>&1 || true
    fi
    return "$status"
  fi

  if [[ $started -eq 1 ]]; then
    # The proxy reads MODEL_FALLBACKS when it starts, so the server started
    # for the test is restarted to make the new list take effect.
    echo "==> Applying the new fallback list to the proxy"
    if ! restart_fcc_server; then
      echo "ERROR: the new MODEL_FALLBACKS is written, but the proxy still runs the old one." >&2
      echo "       Run: opencode-jail --fcc-restart" >&2
      return 1
    fi
  else
    echo "[opencode-jail] The proxy was already running and keeps its old list in memory."
    echo "[opencode-jail] Apply the new one with: opencode-jail --fcc-restart"
  fi
  return 0
}

# --- the Free Claude Code proxy -----------------------------------------------
fcc_server_running() {
  curl -s -o /dev/null --max-time 1 --connect-timeout 1 "http://127.0.0.1:${FCC_PORT}/" 2>/dev/null
}

fcc_container_exists() {
  podman container exists "$ADMIN_CONTAINER" >/dev/null 2>&1
}

fcc_container_running() {
  podman inspect --format '{{.State.Running}}' "$ADMIN_CONTAINER" 2>/dev/null | grep -q '^true$'
}

# The id of the server instance that currently serves the port. It changes
# with every start of a new server, so it proves that a fresh server took
# over the port.
fcc_instance_id() {
  curl -s --max-time 3 "http://127.0.0.1:${FCC_PORT}/admin/api/status" 2>/dev/null \
    | sed -n 's/.*"instance_id"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1
}

# The settings the server says it still needs a restart for.
fcc_pending_fields() {
  curl -s --max-time 3 "http://127.0.0.1:${FCC_PORT}/admin/api/status" 2>/dev/null \
    | sed -n 's/.*"pending_fields"[[:space:]]*:[[:space:]]*\[\([^]]*\)\].*/\1/p' \
    | head -n1 | sed 's/", "/, /g; s/^"//; s/"$//'
}

start_fcc_container() {
  podman rm -f "$ADMIN_CONTAINER" >/dev/null 2>&1 || true
  if ! podman run -d \
    --name "$ADMIN_CONTAINER" \
    --restart=always \
    --network=host \
    --userns=keep-id \
    -v "$JAIL_HOME/fcc:/home/node/.fcc:z" \
    --entrypoint /bin/bash \
    "$JAIL_IMAGE" -c 'exec fcc-server' >/dev/null; then
    echo "[opencode-jail] ERROR: could not start the container $ADMIN_CONTAINER." >&2
    return 1
  fi
}

# Stop the managed container and make sure it is really gone.
stop_fcc_container() {
  if podman container exists "$ADMIN_CONTAINER" 2>/dev/null; then
    podman stop -t 5 "$ADMIN_CONTAINER" >/dev/null 2>&1 || true
    podman rm -f "$ADMIN_CONTAINER" >/dev/null 2>&1 || true
  fi
  local i
  for ((i=0; i<20; i++)); do
    podman container exists "$ADMIN_CONTAINER" 2>/dev/null || return 0
    sleep 0.5
  done
  return 1
}

# The state of the managed container ("running", "exited", ...).
fcc_container_state() {
  podman inspect --format '{{.State.Status}}' "$ADMIN_CONTAINER" 2>/dev/null || true
}

# Every session container — running or stopped, labelled by this version or
# recognised by the jail entrypoint when it was started by an older launcher
# (the admin container uses /bin/bash as its entrypoint).
jail_containers() {
  local id name entrypoint
  {
    podman ps -a --filter "label=$SESSION_LABEL" --format '{{.ID}} {{.Names}}' 2>/dev/null || true
    podman ps -a --format '{{.ID}} {{.Names}}' 2>/dev/null || true
  } | sort -u | while read -r id name; do
    [[ -n "$id" ]] || continue
    entrypoint="$(podman inspect --format '{{join .Config.Entrypoint " "}}' "$id" 2>/dev/null || true)"
    case "$entrypoint" in
      *init.sh*) printf '%s %s\n' "$id" "$name" ;;
    esac
  done
}

# The jail sessions that are running: a session can run its own fcc-server and
# hold the port with a server that still runs the old configuration.
jail_sessions() {
  local id name state
  while read -r id name; do
    state="$(podman inspect --format '{{.State.Status}}' "$id" 2>/dev/null || true)"
    [[ "$state" == "running" ]] && printf '%s %s\n' "$id" "$name"
  done < <(jail_containers)
}

# Wait until nothing answers on the port any more.
wait_for_free_port() {
  local i
  for ((i=0; i<30; i++)); do
    fcc_server_running || return 0
    sleep 0.5
  done
  return 1
}

wait_for_fcc() {
  local tries="${1:-60}" i state
  for ((i=0; i<tries; i++)); do
    # The server process died: waiting for the port would be pointless.
    state="$(fcc_container_state)"
    case "$state" in
      exited|stopped|dead) return 1 ;;
    esac
    fcc_server_running && return 0
    sleep 1
  done
  return 1
}

print_fcc_logs() {
  podman logs --tail 30 "$ADMIN_CONTAINER" 2>&1 || true
}

open_browser() {
  local url="$1"
  if command -v xdg-open >/dev/null 2>&1; then
    xdg-open "$url" >/dev/null 2>&1 &
  elif command -v open >/dev/null 2>&1; then
    open "$url" >/dev/null 2>&1 &
  elif command -v sensible-browser >/dev/null 2>&1; then
    sensible-browser "$url" >/dev/null 2>&1 &
  else
    return 1
  fi
}

# Start the managed fcc-server and make sure it really serves the port.
start_fcc_server() {
  echo "[opencode-jail] Starting the fcc-server..."
  if ! start_fcc_container; then
    return 1
  fi
  if ! wait_for_fcc 60; then
    echo "[opencode-jail] fcc-server failed to start. Logs:" >&2
    print_fcc_logs >&2
    return 1
  fi
  return 0
}

# Restart the managed fcc-server so that it reads the configuration that was
# saved in the admin UI. Every server that holds the port is stopped first:
# a jail session that runs its own fcc-server would keep the old
# configuration alive otherwise.
restart_fcc_server() {
  local before_id after_id pending
  before_id="$(fcc_instance_id || true)"

  echo "[opencode-jail] Stopping the managed fcc-server..."
  if ! stop_fcc_container; then
    echo "[opencode-jail] ERROR: the container $ADMIN_CONTAINER could not be removed." >&2
    return 1
  fi

  if ! wait_for_free_port; then
    local id name
    while read -r id name; do
      [[ -n "$id" ]] || continue
      echo "[opencode-jail] Stopping the jail session $name ($id): it runs an fcc-server with the old configuration."
      podman stop -t 5 "$id" >/dev/null 2>&1 || true
    done < <(jail_sessions)
    if ! wait_for_free_port; then
      echo "[opencode-jail] ERROR: port $FCC_PORT is still in use by a process outside the jail." >&2
      return 1
    fi
  fi

  if ! start_fcc_server; then
    return 1
  fi

  after_id="$(fcc_instance_id || true)"
  if [[ -n "$before_id" && -n "$after_id" && "$before_id" == "$after_id" ]]; then
    echo "[opencode-jail] ERROR: the server on port $FCC_PORT still runs the old instance ($before_id)." >&2
    return 1
  fi

  echo "[opencode-jail] fcc-server restarted (instance ${after_id:-unknown})."
  pending="$(fcc_pending_fields || true)"
  if [[ -n "$pending" ]]; then
    echo "[opencode-jail] Settings that still wait for a restart: $pending"
  fi
  return 0
}

# A container keeps the image it was created from, even after the tag points
# at a new build. After `--update` the managed fcc-server is therefore
# recreated, so the proxy really runs the new Free Claude Code. A session that
# still runs the old image is left to cleanup_old_images, which force-stops it
# so the image can be deleted.
refresh_fcc_container() {
  if fcc_container_exists; then
    if ! fcc_container_running; then
      # A stopped container cannot be moved to the new image and keeps it
      # pinned; remove it. It stays stopped, exactly as the user left it.
      echo "==> Removing the stopped container $ADMIN_CONTAINER (it pins the old image)"
      if ! stop_fcc_container; then
        echo "ERROR: the container $ADMIN_CONTAINER could not be removed; it keeps the old image." >&2
        return 1
      fi
      return 0
    fi
    echo "==> Recreating $ADMIN_CONTAINER on the new image"
    if ! stop_fcc_container; then
      echo "ERROR: the container $ADMIN_CONTAINER could not be stopped; it keeps the old image." >&2
      echo "       Run: opencode-jail --fcc-restart" >&2
      return 1
    fi
    if ! wait_for_free_port; then
      echo "ERROR: port $FCC_PORT is still in use; the proxy keeps the old image." >&2
      echo "       Run: opencode-jail --fcc-restart" >&2
      return 1
    fi
    if ! start_fcc_server; then
      echo "ERROR: the fcc-server could not be started on the new image." >&2
      return 1
    fi
    echo "[opencode-jail] fcc-server now runs the new image."
  elif fcc_server_running; then
    echo "[opencode-jail] a fcc-server outside $ADMIN_CONTAINER still serves :$FCC_PORT"
    echo "[opencode-jail] it keeps its own image until you run: opencode-jail --fcc-restart"
  fi
  return 0
}

# --- the options --------------------------------------------------------------
USE_FCC=0
FCC_ADMIN=0
FCC_RESTART=0
UPDATE=0
FULL=0
AGENTS_UPDATE=0
FCC_REFRESH_MODELS=0
FCC_REFRESH_ALL_MODELS=0
WORKSPACE=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    -w|--workspace)
      [[ -n "${2:-}" ]] || { echo "ERROR: $1 requires a path argument" >&2; exit 1; }
      WORKSPACE="$2"; shift 2 ;;
    --fcc)         USE_FCC=1; shift ;;
    --fcc-admin)   FCC_ADMIN=1; shift ;;
    --fcc-restart) FCC_RESTART=1; shift ;;
    --update)      UPDATE=1; shift ;;
    --full)        FULL=1; shift ;;
    --agents-update) AGENTS_UPDATE=1; shift ;;
    --fcc-refresh-models) FCC_REFRESH_MODELS=1; shift ;;
    --fcc-refresh-all-models) FCC_REFRESH_ALL_MODELS=1; shift ;;
    -h|--help)     usage 0 ;;
    -*)            echo "ERROR: unknown option: $1" >&2; usage 1 ;;
    *)             WORKSPACE="$1"; shift ;;
  esac
done

if [[ $FULL -eq 1 && $UPDATE -eq 0 ]]; then
  echo "ERROR: --full only applies to --update (run: opencode-jail --update --full)" >&2
  exit 1
fi

ensure_state

# Leftovers from a closed terminal or a killed launcher: they pin an image and
# hold port 8082. Remove them, then collect every image the tag no longer
# points at (force-stopping whatever container still uses it).
reap_orphaned_sessions
cleanup_old_images

# --- --update: rebuild the image and refresh the agents ----------------------
if [[ $UPDATE -eq 1 ]]; then
  if [[ $FULL -eq 1 ]]; then
    build_image full
  else
    build_image normal
  fi
  update_agents
  refresh_status=0
  refresh_fcc_container || refresh_status=$?
  # The old image is free only after every container that used it is gone.
  # This force-stops a session that still runs the previous image.
  cleanup_old_images
  if [[ $refresh_status -ne 0 ]]; then
    exit "$refresh_status"
  fi
fi

# --- --agents-update: refresh the Agency Agents only -------------------------
if [[ $AGENTS_UPDATE -eq 1 ]]; then
  update_agents
fi

# --- --fcc-refresh-models: test the models of the local proxy ----------------
if [[ $FCC_REFRESH_MODELS -eq 1 ]]; then
  refresh_fcc_models random
fi

if [[ $FCC_REFRESH_ALL_MODELS -eq 1 ]]; then
  refresh_fcc_models all-random
fi

if [[ $UPDATE -eq 1 || $AGENTS_UPDATE -eq 1 || $FCC_REFRESH_MODELS -eq 1 || $FCC_REFRESH_ALL_MODELS -eq 1 ]]; then
  exit 0
fi

# --- --fcc-admin: ensure fcc-server is up, open browser, exit ---------------
if [[ $FCC_ADMIN -eq 1 ]]; then
  require_image
  if fcc_server_running; then
    if fcc_container_running; then
      echo "[opencode-jail] fcc-server already running (managed container)"
    else
      echo "[opencode-jail] fcc-server already running on :$FCC_PORT (not managed by opencode-jail)"
      echo "[opencode-jail] It keeps its own configuration in memory; run --fcc-restart to apply new settings."
    fi
  else
    if ! start_fcc_server; then
      exit 1
    fi
  fi

  echo "[opencode-jail] Admin UI: $ADMIN_URL"
  if open_browser "$ADMIN_URL"; then
    echo "[opencode-jail] Browser opened."
  else
    echo "[opencode-jail] Open this URL in your browser: $ADMIN_URL"
  fi
  echo
  echo "[opencode-jail] Configure providers and keys, then run:"
  echo "  opencode-jail --fcc <workspace>"
  echo
  echo "[opencode-jail] Container: $ADMIN_CONTAINER"
  echo "[opencode-jail] To stop it: podman stop $ADMIN_CONTAINER"
  exit 0
fi

# --- --fcc-restart: recreate the fcc-server container ---------------------
if [[ $FCC_RESTART -eq 1 ]]; then
  require_image
  if ! restart_fcc_server; then
    exit 1
  fi
  # The old container and its image are gone from the port: collect them.
  cleanup_old_images
  echo "[opencode-jail] Config applied. If opencode is already running, restart it too."
  exit 0
fi

# --- Normal launch ------------------------------------------------------
require_image

WORKSPACE="${WORKSPACE:-$PWD}"
[[ -d "$WORKSPACE" ]] || { echo "ERROR: workspace not found: $WORKSPACE" >&2; exit 1; }
WORKSPACE="$(cd "$WORKSPACE" && pwd -P)"

if [[ "$WORKSPACE" == "/" || "$WORKSPACE" == "$HOME" || "$HOME" == "$WORKSPACE"/* ]]; then
  echo "ERROR: refusing workspace $WORKSPACE (choose a project subdirectory)" >&2
  exit 1
fi

if [[ $USE_FCC -eq 1 ]]; then
  OPENCODE_BIN=/home/node/.local/bin/fcc-opencode
  START_FCC=1
  EXTRA_ENV=()
else
  OPENCODE_BIN=/home/node/.opencode/bin/opencode
  START_FCC=0
  EXTRA_ENV=(-e "OPENCODE_CONFIG_CONTENT={}")
fi

# A session is temporary: it must not survive the terminal that started it.
# The lock file is mounted into the container; init.sh stops the container as
# soon as the lock is free, i.e. when this launcher is gone — a closed
# terminal, a killed client, a crash.
SESSION_LOCK=""
SESSION_LOCK_HOLDER=""
SESSION_CID_FILE=""
SESSION_CID=""
SESSION_ARGS=()
if command -v flock >/dev/null 2>&1; then
  session_lock_new
  acquire_session_lock
  SESSION_ARGS=(
    --label "io.opencode-jail.lock=$SESSION_LOCK"
    -e "JAIL_SESSION_LOCK=/run/opencode-jail/$(basename "$SESSION_LOCK")"
    -v "$SESSION_DIR:/run/opencode-jail:z"
  )
else
  echo "WARNING: flock is not available; a closed terminal may leave the session running." >&2
fi
SESSION_NAME="opencode-jail-$(date +%Y%m%d-%H%M%S)-$$"
SESSION_CID_FILE="$SESSION_DIR/$(basename "${SESSION_LOCK:-session.$$.lock}" .lock).cid"
# A clean exit removes the container at once. Any other death (SIGKILL, a
# closed terminal, a crash) is covered by the lock: the container stops itself
# within a few seconds and the next run reaps what is left.
trap session_cleanup EXIT

# fd 3 keeps the terminal as stdin: bash gives a background job /dev/null.
exec 3<&0

podman run --rm -it \
  --name "$SESSION_NAME" \
  --cidfile "$SESSION_CID_FILE" \
  --label "$SESSION_LABEL" \
  --label "io.opencode-jail.owner=$$" \
  --network=host \
  --userns=keep-id \
  "${EXTRA_ENV[@]}" \
  -e "OPENCODE_BIN=$OPENCODE_BIN" \
  -e "JAIL_START_FCC_SERVER=$START_FCC" \
  "${SESSION_ARGS[@]}" \
  -v "$WORKSPACE:/workspace:z" \
  -v "$JAIL_HOME/opencode:/home/node/.config/opencode:z" \
  -v "$JAIL_HOME/share:/home/node/.local/share/opencode:z" \
  -v "$JAIL_HOME/state:/home/node/.local/state/opencode:z" \
  -v "$JAIL_HOME/cache:/home/node/.cache/opencode:z" \
  -v "$JAIL_HOME/npm:/home/node/.npm:z" \
  -v "$JAIL_HOME/playwright:/home/node/.cache/ms-playwright:z" \
  -v "$JAIL_HOME/fcc:/home/node/.fcc:z" \
  -v "$MAGIC_CONTEXT_FILE:/home/node/.config/cortexkit/magic-context.jsonc:z" \
  -v "$CORTEXKIT_DIR:/home/node/.local/share/cortexkit:z" \
  -v "$JAIL_HOME/gitconfig:/home/node/.gitconfig:ro,z" \
  -w /workspace \
  "$JAIL_IMAGE" "$@" <&3 &
PODMAN_PID=$!

# Wait in the foreground so that a signal (Ctrl-C, a closed terminal) runs the
# cleanup immediately instead of after the client has finished on its own.
status=0
while :; do
  wait "$PODMAN_PID" || status=$?
  kill -0 "$PODMAN_PID" 2>/dev/null || break
done
exit "$status"
WRAPPER
  chmod +x "$tmp"
  mv "$tmp" "$WRAPPER_PATH"
}

# --- install ------------------------------------------------------------------
echo "==> Creating the jail state in $JAIL_HOME"
ensure_dirs

echo "==> Writing the image definition to $JAIL_CONTAINERFILE"
write_containerfile

echo "==> Installing the launcher $WRAPPER_PATH"
write_wrapper

if ! podman image exists "$JAIL_IMAGE" 2>/dev/null; then
  echo "==> Image $JAIL_IMAGE not found, building it"
  if [[ $INSTALL_FULL -eq 1 ]]; then
    echo "==> Building the full image (with Go, Flutter/Dart, Android SDK)"
    if ! "$WRAPPER_PATH" --update --full; then
      if ! podman image exists "$JAIL_IMAGE" 2>/dev/null; then
        echo "ERROR: the image $JAIL_IMAGE could not be built." >&2
        exit 1
      fi
      echo "WARNING: the Agency Agents could not be installed." >&2
      echo "         Run 'opencode-jail --agents-update' to retry." >&2
    fi
  else
    if ! "$WRAPPER_PATH" --update; then
      if ! podman image exists "$JAIL_IMAGE" 2>/dev/null; then
        echo "ERROR: the image $JAIL_IMAGE could not be built." >&2
        exit 1
      fi
      echo "WARNING: the Agency Agents could not be installed." >&2
      echo "         Run 'opencode-jail --agents-update' to retry." >&2
    fi
  fi
elif [[ -z "$(ls -A "$AGENTS_DIR" 2>/dev/null)" ]]; then
  echo "==> No agents installed yet, fetching the Agency Agents"
  if ! "$WRAPPER_PATH" --agents-update; then
    echo "WARNING: the Agency Agents could not be installed." >&2
    echo "         Run 'opencode-jail --agents-update' to retry." >&2
  fi
else
  echo "==> Agents already installed ($(find "$AGENTS_DIR" -maxdepth 1 -name '*.md' | wc -l) file(s))"
fi

echo
echo "======================================================================"
echo " OpenCode jail ready"
echo "======================================================================"
IMAGE_FLAVOR="normal"
if [[ -f "$JAIL_HOME/image-flavor" ]]; then
  IMAGE_FLAVOR="$(<"$JAIL_HOME/image-flavor")"
fi
if [[ "$IMAGE_FLAVOR" == "full" ]]; then
  TOOLCHAIN_LINE="Node LTS, Go, Flutter/Dart, Python, Android SDK"
else
  TOOLCHAIN_LINE="Node LTS, Python, OpenCode, FCC (--update --full adds Go/Flutter/Android SDK)"
fi
echo "  Image    : $JAIL_IMAGE ($IMAGE_FLAVOR)"
echo "  Home     : $JAIL_HOME"
echo "  Toolchain: $TOOLCHAIN_LINE"
echo "  Config   : $JAIL_HOME/opencode/opencode.json"
echo "  Magic ctx: $MAGIC_CONTEXT_FILE"
echo "  Agents   : $AGENTS_DIR"
echo "  Auth/DB  : $JAIL_HOME/share/"
echo "  FCC env  : $FCC_DIR/.env"
echo "  Launcher : $WRAPPER_PATH"
echo "  Docs     : https://github.com/mbnoimi/OpenCode-Jail"
echo
echo "  Run 'opencode-jail --help' for the launch options."
echo "  Update the image with: opencode-jail --update [--full]"
echo "  Update the agents with: opencode-jail --agents-update"
echo "======================================================================"
