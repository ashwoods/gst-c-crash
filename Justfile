# Common tasks. `just` lists them.

set positional-arguments

repo := "ashwoods/gst-c-crash"
site := "https://shashi.to/gst-c-crash/"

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

# Build the plugin in Docker (Debian bookworm), into build/
docker-build:
    docker compose run --rm build

# Run the tests in Docker
docker-test:
    docker compose run --rm test

# Open a shell in Docker, with GST_PLUGIN_PATH set
docker-shell:
    docker compose run --rm shell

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

# Wait for the GitHub Actions runs of a commit or tag (default HEAD) and print their conclusions; fails if one fails or timeout (seconds) passes
wait-ci sha="HEAD" timeout="1800":
    #!/bin/sh
    sha=$(git rev-parse --verify --quiet "$1^{commit}") || { echo "Unknown commit: $1" >&2; exit 2; }
    # Every workflow runs on every push: wait for a run of each one the commit has
    expected=$(git ls-tree --name-only "$sha" .github/workflows/ | while read -r f; do
      git show "$sha:$f" | sed -n 's/^name: *//p' | head -n 1
    done)
    [ -n "$expected" ] || { echo "$(git rev-parse --short "$sha") has no workflows"; exit 0; }
    # A tag's push runs the workflows again: wait for those runs, not only the branch's
    tag=$(git show-ref --verify --quiet "refs/tags/$1" && echo "$1")
    tab=$(printf '\t')
    deadline=$(($(date +%s) + $2))
    echo "Waiting for the runs of $(git rev-parse --short "$sha"): $(echo "$expected" | paste -sd, - | sed 's/,/, /g')"
    last=
    while :; do
      runs=$(gh run list -R {{repo}} --commit "$sha" -L 50 --json workflowName,status,conclusion,headBranch,url \
        --jq '.[] | [.workflowName, .status, (if .conclusion == "" then "-" else .conclusion end), .headBranch, .url] | @tsv') || exit 1
      waiting=$({
        echo "$runs" | awk -F'\t' '$1 != "" && $2 != "completed" { print $1 " (" $2 ")" }'
        echo "$expected" | while IFS= read -r w; do
          echo "$runs" | awk -F'\t' -v w="$w" -v t="$tag" '$1 == w && (t == "" || $4 == t) { f = 1 } END { exit !f }' ||
            echo "$w (no run yet)"
        done
      } | paste -sd, - | sed 's/,/, /g')
      [ -z "$waiting" ] || [ "$(date +%s)" -ge "$deadline" ] && break
      [ "$waiting" = "$last" ] || echo "  waiting for $waiting"
      last=$waiting
      left=$((deadline - $(date +%s)))
      sleep $((left < 25 ? left : 25))
    done
    echo "$runs" | while IFS=$tab read -r name state conclusion ref url; do
      [ -n "$name" ] || continue
      [ "$state" = completed ] || conclusion=$state
      printf '  %-8s %-11s %-8s %s\n' "$name" "$conclusion" "$ref" "$url"
    done
    [ -z "$waiting" ] || { echo "Timed out after $2 s, still waiting for $waiting" >&2; exit 1; }
    if echo "$runs" | cut -f3 | grep -qvxE 'success|skipped|neutral'; then
      echo "CI failed" >&2
      exit 1
    fi
    echo "CI passed"

# Check that the docs site's pages (default: home and the tutorials) answer 200 with their title, and that their GitHub source links resolve
verify-site *paths:
    #!/bin/sh
    [ $# -gt 0 ] || set -- "" errors/ crashes/ leaks/ blocking/ memory-corruption/ timestamps-and-events/
    tmp=$(mktemp -d) && trap 'rm -rf "$tmp"' EXIT
    status=0
    touch "$tmp/links"
    for p in "$@"; do
      code=$(curl -sS -o "$tmp/page" -w '%{http_code}' "{{site}}$p")
      title=$(sed -n 's:.*<title>\(.*\)</title>.*:\1:p' "$tmp/page" | head -n 1)
      case "$code $title" in
        "200 "*gst-c-crash) ok=ok ;;
        *) ok=FAIL status=1 ;;
      esac
      printf '%-4s %s %-24s %s\n' "$ok" "$code" "/${p}" "${title:-(no title)}"
      grep -o 'href="https://github.com/{{repo}}/[^"#]*' "$tmp/page" | cut -d'"' -f2 >>"$tmp/links"
    done
    links=$(sort -u "$tmp/links")
    bad=0
    for url in $links; do
      code=$(curl -sS -I -o /dev/null -w '%{http_code}' "$url")
      [ "$code" = 200 ] || { echo "FAIL $code $url"; bad=$((bad + 1)); status=1; }
    done
    echo "Source links: $(($(echo "$links" | grep -c .) - bad)) of $(echo "$links" | grep -c .) resolve"
    exit $status

# Install the pre-commit style check (uses .venv's gst-indent, from just setup)
install-hook:
    install -m 755 hooks/pre-commit.hook "$(git rev-parse --git-path hooks)/pre-commit"
