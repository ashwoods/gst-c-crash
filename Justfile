# Common tasks. `just` lists them.

set positional-arguments

[private]
default:
    @just --list --unsorted

# Create .venv and a meson build/ folder (CC=cc, no sccache); safe to repeat
setup:
    sh -e .ultimate/worktree-setup.sh

# Build the plugin into build/gst
build:
    ninja -C build

# Build, then run pytest; extra arguments go to pytest (default: tests)
test *args: build
    [ $# -gt 0 ] || set -- tests; GST_PLUGIN_PATH="$PWD/build/gst" .venv/bin/pytest -q -p no:cacheprovider "$@"

# Show an element (leaky, faulty, mangler) with gst-inspect-1.0
inspect element: build
    GST_PLUGIN_PATH="$PWD/build/gst" gst-inspect-1.0 "$1"

# Build the plugin in Docker (Debian bookworm), in a throwaway copy of the tree
docker-build: (_docker "build")

# Build and run the tests in Docker, in a throwaway copy of the tree
docker-test: (_docker "build" "test")

# Build, then open a shell in Docker, in a throwaway copy of the tree (edits there are lost)
docker-shell: (_docker "build" "shell")

# Run docker-compose.yml services one after another in a copy of the tracked
# and new files, so the container's build/ never meets a native one; the copy
# goes on exit. Refuses below DOCKER_MIN_FREE_GB (default 15) of free disk.
_docker +services:
    #!/usr/bin/env bash
    set -euo pipefail
    min=${DOCKER_MIN_FREE_GB:-15}
    # Docker in a VM (colima, Docker Desktop) keeps its disk image under ~
    dir=$(docker info --format '{{{{.DockerRootDir}}' 2>/dev/null || true)
    [ -d "$dir" ] || dir=$HOME
    read -r free mount < <(df -Pk "$dir" | awk 'NR == 2 { print int($4 / 1048576), $6 }')
    if [ "$free" -lt "$min" ]; then
      echo "Only $free GB free on $mount, below the $min GB Docker needs here." >&2
      echo "Free some with docker system prune, or set DOCKER_MIN_FREE_GB to go on anyway." >&2
      exit 1
    fi
    image=gst-c-crash-test:local
    # under ~, not $TMPDIR: a Docker VM shares the home folder only
    cache=${XDG_CACHE_HOME:-$HOME/.cache}
    mkdir -p "$cache"
    tmp=$(mktemp -d "$cache/gst-c-crash-docker-XXXXXX")
    cleanup() {
      cd /
      (cd "$tmp" && docker compose down --remove-orphans) >/dev/null 2>&1 || true
      chmod -R u+w "$tmp" 2>/dev/null || true
      # on a Linux host, what the container wrote as root needs root to go
      rm -rf "$tmp" 2>/dev/null || {
        docker run --rm -v "$tmp:/scratch" "$image" find /scratch -mindepth 1 -delete
        rm -rf "$tmp"
      }
    }
    trap cleanup EXIT
    trap 'exit 130' INT TERM HUP
    git ls-files -z --cached --others --exclude-standard \
      | while IFS= read -r -d '' f; do if [ -e "$f" ]; then printf '%s\0' "$f"; fi; done \
      | tar --null -T - -cf - | tar -xf - -C "$tmp"
    cd "$tmp"
    export COMPOSE_PROJECT_NAME=$(basename "$tmp" | tr '[:upper:]' '[:lower:]')
    docker compose build "$1"
    # a rebuild leaves the image it replaces untagged
    docker image prune --force --filter label=gst-c-crash-test >/dev/null
    for service; do docker compose run --rm "$service"; done

# Check C files (default: gst/*.c and examples/c/*.c) against GStreamer's style with gst-indent, as the pre-commit hook does
indent *files:
    #!/bin/sh
    [ -x .venv/bin/gst-indent-1.0 ] || { echo "gst-indent not found: run just setup" >&2; exit 1; }
    [ $# -gt 0 ] || set -- gst/*.c examples/c/*.c
    status=0
    for f in "$@"; do
      # gst-indent applies GStreamer's style by default; run it twice, as it
      # can break lines differently on a second run
      .venv/bin/gst-indent-1.0 -st <"$f" | .venv/bin/gst-indent-1.0 -st | diff -u -p -L "$f" -L "$f (gst-indent)" "$f" - || status=1
    done
    [ $status = 0 ] && echo "Style OK" || echo "Style errors: fix them with just fix-indent" >&2
    exit $status

# Serve the docs site with live reload at http://127.0.0.1:8000
docs:
    .venv/bin/mkdocs serve

# Rewrite C files (default: gst/*.c and examples/c/*.c) in GStreamer's style with gst-indent
fix-indent *files:
    #!/bin/sh -e
    [ -x .venv/bin/gst-indent-1.0 ] || { echo "gst-indent not found: run just setup" >&2; exit 1; }
    [ $# -gt 0 ] || set -- gst/*.c examples/c/*.c
    tmp=$(mktemp -d) && trap 'rm -rf "$tmp"' EXIT
    for f in "$@"; do
      # stdin to stdout: given a file, gst-indent leaves a file~ backup beside it
      .venv/bin/gst-indent-1.0 -st <"$f" >"$tmp/1"
      .venv/bin/gst-indent-1.0 -st <"$tmp/1" >"$tmp/2"
      cmp -s "$f" "$tmp/2" || { cat "$tmp/2" >"$f"; echo "Reformatted $f"; }
    done

# Remove build/
clean:
    rm -rf build

# Install the pre-commit style check (uses .venv's gst-indent, from just setup)
install-hook:
    install -m 755 hooks/pre-commit.hook "$(git rev-parse --git-path hooks)/pre-commit"
