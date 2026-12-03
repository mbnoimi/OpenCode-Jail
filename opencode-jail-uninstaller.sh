#!/usr/bin/env bash
# The installer needs bash. The check comes before "set" so that a
# "curl ... | sh" gets this message instead of a parse error.
if [ -z "${BASH_VERSION:-}" ]; then
  echo "ERROR: this uninstaller needs bash." >&2
  echo "       Run it with: bash opencode-jail-uninstaller.sh" >&2
  exit 1
fi
set -euo pipefail

# opencode-jail-uninstaller.sh — uninstall the OpenCode 2 jail from this machine.
#
#   curl -fsSL https://raw.githubusercontent.com/mbnoimi/OpenCode-Jail/main/opencode-jail-uninstaller.sh | bash
#
# The uninstaller takes no positional argument. It:
#   - checks that Podman is available,
#   - stops and removes the managed fcc-server container (opencode-jail-fcc-admin),
#   - stops and removes every jail session container (running or stopped),
#   - removes every jail image (the current tag and the older builds),
#   - removes the launcher (~/.local/bin/opencode-jail),
#   - with --delete-data: also removes the jail state (~/.config/opencode-jail).
#
# Options:
#   --delete-data    Also remove ~/.config/opencode-jail (sessions, credentials, agents, FCC config)
#   --dry-run        Show what would be done without executing
#   -h, --help       Show this help
#
# The script never reads stdin, so it can be piped from curl.

JAIL_IMAGE="${OPENCODE_JAIL_IMAGE:-opencode-jail:latest}"
ADMIN_CONTAINER="opencode-jail-fcc-admin"
WRAPPER_PATH="$HOME/.local/bin/opencode-jail"
JAIL_HOME="$HOME/.config/opencode-jail"

DELETE_DATA=0
DRY_RUN=0

usage() {
  cat <<EOF
opencode-jail-uninstaller.sh — uninstall the OpenCode 2 jail

Usage:
  curl -fsSL https://raw.githubusercontent.com/mbnoimi/OpenCode-Jail/main/opencode-jail-uninstaller.sh | bash
  curl -fsSL https://raw.githubusercontent.com/mbnoimi/OpenCode-Jail/main/opencode-jail-uninstaller.sh | bash -s -- --delete-data
  curl -fsSL https://raw.githubusercontent.com/mbnoimi/OpenCode-Jail/main/opencode-jail-uninstaller.sh | bash -s -- --dry-run
  bash opencode-jail-uninstaller.sh [--delete-data] [--dry-run]

Options:
  --delete-data    Also remove the jail state directory (~/.config/opencode-jail)
                   This deletes your sessions, credentials, agents and FCC config.
  --dry-run        Show what would be done without executing.
  -h, --help       Show this help.

The uninstaller takes no positional argument.

What is removed by default:
  - Container: $ADMIN_CONTAINER (managed fcc-server)
  - Containers: every opencode-jail session (running or stopped)
  - Images:    $JAIL_IMAGE and every older jail image left on the disk
  - Launcher:  $WRAPPER_PATH

What is removed with --delete-data:
  - State dir: $JAIL_HOME (sessions, auth.json, agents, FCC config, caches)

EOF
  exit "${1:-0}"
}

if [[ $# -gt 0 ]]; then
  case "$1" in
    -h|--help) usage 0 ;;
    --delete-data) DELETE_DATA=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    *)
      echo "ERROR: unknown argument: $1" >&2
      usage 1 ;;
  esac
fi

if [[ $# -gt 0 ]]; then
  echo "ERROR: unexpected argument: $1" >&2
  usage 1
fi

command -v podman >/dev/null 2>&1 || {
  echo "ERROR: Podman is required. Install it first." >&2
  exit 1
}

run() {
  if [[ $DRY_RUN -eq 1 ]]; then
    echo "[dry-run] $*"
  else
    eval "$@"
  fi
}

echo "==> OpenCode Jail Uninstaller"
[[ $DRY_RUN -eq 1 ]] && echo "    (dry-run mode — no changes will be made)"

# 1. Stop and remove the managed fcc-server container
if podman container exists "$ADMIN_CONTAINER" >/dev/null 2>&1; then
  echo "==> Stopping and removing container: $ADMIN_CONTAINER"
  run "podman stop -t 5 '$ADMIN_CONTAINER' >/dev/null 2>&1 || true"
  run "podman rm -f '$ADMIN_CONTAINER' >/dev/null 2>&1 || true"
else
  echo "==> Container $ADMIN_CONTAINER not found"
fi

# 2. Collect every jail image: the current tag, the labelled builds and the
#    untagged leftovers of builds made before the label existed. Removing the
#    tag alone leaves those images on the disk for good.
echo "==> Collecting the jail images..."
image_ids=()
if podman image exists "$JAIL_IMAGE" >/dev/null 2>&1; then
  current_id="$(podman image inspect --format '{{.ID}}' "$JAIL_IMAGE" 2>/dev/null || true)"
  [[ -n "$current_id" ]] && image_ids+=("${current_id#sha256:}")
fi
while IFS= read -r id; do
  [[ -n "$id" ]] && image_ids+=("${id#sha256:}")
done < <(podman image ls --filter "label=io.opencode-jail.image=true" --format '{{.Id}}' 2>/dev/null || true)
while IFS= read -r id; do
  [[ -n "$id" ]] || continue
  case "$(podman image inspect --format '{{join .Config.Entrypoint " "}}' "$id" 2>/dev/null || true)" in
    *init.sh*) image_ids+=("${id#sha256:}") ;;
  esac
done < <(podman image ls --filter dangling=true --format '{{.Id}}' 2>/dev/null || true)
if [[ ${#image_ids[@]} -gt 0 ]]; then
  mapfile -t image_ids < <(
    for id in "${image_ids[@]}"; do
      [[ -n "$id" ]] || continue
      podman image inspect --format '{{.ID}}' "$id" 2>/dev/null | sed 's/^sha256://' || true
    done | sort -u
  )
fi

# 3. Stop and remove every session container — running or stopped. A stopped
#    session still pins its image. A container is a session when it was created
#    from a jail image, or (older sessions, whose image was already dropped)
#    when it runs the jail entrypoint and its image was a jail image.
echo "==> Checking for jail sessions..."
session_ids=()
while IFS='|' read -r id cimage cname; do
  [[ -n "$id" ]] || continue
  [[ "$cname" == "$ADMIN_CONTAINER" ]] && continue
  cimage="${cimage#sha256:}"
  [[ ${#cimage} -ge 12 ]] || continue
  jail=0
  for known in "${image_ids[@]}"; do
    [[ -n "$known" ]] || continue
    if [[ "$cimage" == "$known" || "$cimage" == "$known"* || "$known" == "$cimage"* ]]; then
      jail=1
      break
    fi
  done
  if [[ $jail -eq 0 ]]; then
    case "$(podman inspect --format '{{join .Config.Entrypoint " "}}' "$id" 2>/dev/null || true)" in
      *init.sh*)
        case "$(podman inspect --format '{{.ImageName}}' "$id" 2>/dev/null || true)" in
          opencode-jail*) jail=1 ;;
        esac ;;
    esac
  fi
  [[ $jail -eq 1 ]] && session_ids+=("$id|$cname")
done < <(podman ps -a --format '{{.ID}}|{{.ImageID}}|{{.Names}}' 2>/dev/null || true)

if [[ ${#session_ids[@]} -gt 0 ]]; then
  echo "    Found ${#session_ids[@]} session container(s)"
  for entry in "${session_ids[@]}"; do
    id="${entry%%|*}"
    name="${entry#*|}"
    echo "==> Stopping and removing jail session: $name ($id)"
    run "podman stop -t 5 '$id' >/dev/null 2>&1 || true"
    run "podman rm -f '$id' >/dev/null 2>&1 || true"
  done
else
  echo "    No jail sessions found"
fi

# 4. Remove the images. A tag the user created on purpose is a backup: it is
#    reported and kept, never deleted with the image.
if [[ ${#image_ids[@]} -gt 0 ]]; then
  for id in "${image_ids[@]}"; do
    [[ -n "$id" ]] || continue
    extra=""
    for tag in $(podman image inspect --format '{{range .RepoTags}}{{.}} {{end}}' "$id" 2>/dev/null || true); do
      [[ "$tag" == "<none>:<none>" || "$tag" == "$JAIL_IMAGE" ]] && continue
      extra="$tag"
      break
    done
    if [[ -n "$extra" ]]; then
      echo "==> Keeping image $id: it also carries the tag $extra"
      continue
    fi
    echo "==> Removing image: $id"
    run "podman image rm -f '$id'"
  done
else
  echo "    No jail images found"
fi

# 5. Remove the launcher
if [[ -f "$WRAPPER_PATH" ]]; then
  echo "==> Removing launcher: $WRAPPER_PATH"
  run "rm -f '$WRAPPER_PATH'"
else
  echo "==> Launcher $WRAPPER_PATH not found"
fi

# 6. Remove the jail state directory (optional)
if [[ $DELETE_DATA -eq 1 ]]; then
  if [[ -d "$JAIL_HOME" ]]; then
    echo "==> Removing jail state directory: $JAIL_HOME"
    run "rm -rf '$JAIL_HOME'"
  else
    echo "==> Jail state directory $JAIL_HOME not found"
  fi
else
  echo "==> Keeping jail state directory: $JAIL_HOME"
  echo "       (use --delete-data to remove it)"
fi

if [[ $DRY_RUN -eq 1 ]]; then
  echo
  echo "Dry run complete. No changes were made."
  echo "Run without --dry-run to execute."
else
  echo
  echo "======================================================================"
  echo " OpenCode Jail uninstalled"
  echo "======================================================================"
  [[ $DELETE_DATA -eq 1 ]] && echo "  State directory removed: $JAIL_HOME" || echo "  State directory kept:    $JAIL_HOME"
  echo "  Image removed:           $JAIL_IMAGE and the older jail images"
  echo "  Launcher removed:        $WRAPPER_PATH"
  echo "  Containers removed:      $ADMIN_CONTAINER + every jail session"
  echo
  echo "Optional: clean up unused Podman data (images, containers, networks, build cache):"
  echo "  podman system prune"
  echo "======================================================================"
fi