# 💥 Gst-Crashy [WIP]

This is a Gst plugin for causing leaks and crashes.

You want to know how to debug problems before they surface. This repository's
goal is two-fold:

- provide a few elements to test debug and crash reporting infrastructure and tooling.
- provide a few tutorials and best practices on debugging gstreamer applications.

The plugin contains three filter elements based on `GstBaseTransform`:

- `leaky`: leaks memory, file descriptors and buffers in several ways.
- `faulty`: provides a few ways of crashing a pipeline.
- `mangler`: breaks timestamps and events.

The tutorials, with examples in Python, C and Rust, are at
<https://shashi.to/gst-c-crash/>:

- [Handling errors](docs/errors.md) in your application: the bus, state
  changes, retries, stalls and a bounded shutdown
- [Crashes](docs/crashes.md): debuggers, crash reports, core dumps,
  supervising the pipeline and crash reporters
- [Leaks](docs/leaks.md): the leaks tracer, checkpoints in a running
  application, and the memory tools
- [Running out of resources](docs/resources.md): file descriptors that never
  close, buffers that pile up and a pool that runs dry
- [Memory corruption](docs/memory-corruption.md),
  [Blocked pipelines](docs/blocking.md) and
  [Timestamps and events](docs/timestamps-and-events.md)

## Quickstart

### Installation

Install GStreamer with its development files, meson and ninja:

```sh
# macOS
brew install gstreamer meson ninja
# Debian/Ubuntu
sudo apt install build-essential meson ninja-build libgstreamer1.0-dev \
    libgstreamer-plugins-base1.0-dev gstreamer1.0-tools gstreamer1.0-plugins-base
```

Build the plugin and point GStreamer at it:

```sh
meson setup build
ninja -C build
export GST_PLUGIN_PATH=$PWD/build/gst
gst-inspect-1.0 faulty
```

Or build and test in Docker (Debian bookworm) with [just](https://just.systems).
The recipes run in a throwaway copy of the checkout, so they leave a native
`build/` alone:

```sh
just docker-build   # meson + ninja, to check the Linux build
just docker-test    # build, then pytest
just docker-shell   # build, then bash, with GST_PLUGIN_PATH set
```

### Overview

All three elements pass buffers through untouched until `num-buffers` buffers
(default 100) have gone by, then misbehave on every buffer after that, the way
`method` (`mode` for mangler) says.

#### Leaky

<!-- --8<-- [start:leaky] -->
| `method`           | Leaks, per buffer                                                          |
|--------------------|----------------------------------------------------------------------------|
| `malloc` (default) | a 4-byte `malloc()` that is never freed                                    |
| `ref`              | an extra reference on the buffer, so the whole frame and its memory stay alive |
| `fd`               | opens `/dev/null` and never closes it, until other elements fail with `Too many open files` |
| `flood`            | holds every buffer until the element stops: memory grows, but nothing leaks at exit |
| `pool`             | offers upstream a pool of `pool-size` buffers (default 4) and holds them, so the source waits for a free buffer and data stops |
<!-- --8<-- [end:leaky] -->

A `ref` leak is a full video frame, so bound the source: with 110 buffers and
the default `num-buffers`, `malloc` and `ref` leak 10 times.

```sh
gst-launch-1.0 videotestsrc num-buffers=110 ! leaky method=ref ! fakesink
```

GStreamer's leaks tracer finds `ref` leaks, and macOS `leaks`, valgrind or
AddressSanitizer find `malloc` ones: [docs/leaks.md](docs/leaks.md) shows
each, and how to watch for leaks in a running application. `fd`, `flood` and
`pool` use up files, memory and buffers instead, and the leaks tracer at exit
misses them: [docs/resources.md](docs/resources.md) shows the tools that catch
each.

#### Faulty

<!-- --8<-- [start:faulty] -->
| `method`            | What it does                                                    | What gst-launch-1.0 or an app sees |
|---------------------|-----------------------------------------------------------------|------------------------------------|
| `sigsegv` (default) | `raise(SIGSEGV)` in the streaming thread                         | the process dies of SIGSEGV (exit 139) |
| `sigbus`            | `raise(SIGBUS)`                                                  | dies of SIGBUS (exit 138 on macOS, 135 on Linux) |
| `sigabrt`           | `raise(SIGABRT)`                                                 | dies of SIGABRT (exit 134) |
| `custom`            | writes to a null pointer, a placeholder for your own crash       | dies of SIGSEGV (exit 139) |
| `gst`               | posts a `GST_ELEMENT_ERROR` and returns `GST_FLOW_ERROR`          | an error from faulty on the bus: `Cannot do this anymore.` |
| `flow-error`        | logs `Boom!` with `GST_ERROR_OBJECT` and returns `GST_FLOW_ERROR` without posting an error | only the source's `Internal data stream error`; `Boom!` shows with `GST_DEBUG=faulty:1`, and gst-validate reports `buffer::flow-error-without-error-message` |
| `unref`             | unrefs the buffer once too often, then pushes it on             | CRITICALs from other elements and an `Internal data stream error`, or a crash elsewhere |
| `double-free`       | frees a `malloc()` block twice                                   | dies of SIGABRT in `free()`; on macOS sometimes SIGTRAP |
| `use-after-free`    | writes to a freed `malloc()` block                               | a crash later in the allocator, or nothing until a tool catches it |
| `hang`              | logs `Hanging the streaming thread.` and blocks it forever       | data stops and the pipeline cannot shut down: Ctrl-C does nothing, the process has to be killed. For testing watchdogs |
| `stall`             | sleeps in the streaming thread for `stall-time` ms (default 2000), once, then passes buffers again | a pause: no data for `stall-time`, then the stream goes on to EOS. `Stalling the streaming thread for N ms.` shows with `GST_DEBUG=faulty:1`; the `watchdog` element reports `Watchdog triggered` |
| `spin`              | busy-loops in the streaming thread for `stall-time` ms, once, then passes buffers again | the same pause, but with a CPU core at 100%: user time equals wall time. `Spinning the streaming thread for N ms.` shows with `GST_DEBUG=faulty:1` |
| `deadlock`          | the streaming thread and a helper thread, `faulty-deadlock`, take two locks in opposite orders. Logs `Deadlocking the streaming thread.` | data stops for good, with no CPU use, and so does the app's `g_object_get()` on faulty: Ctrl-C does nothing, the process has to be killed. Needs a debugger to see why |
| `start`             | `start()` fails, whatever `num-buffers` is                       | `Failed to set pipeline to PAUSED.` (exit 255) |
| `stop`              | the READY→NULL state change fails, every time                    | the stream runs to EOS, then `Failed to stop.` (exit 1); an app's `set_state(NULL)` returns `FAILURE` |
<!-- --8<-- [end:faulty] -->

```sh
gst-launch-1.0 videotestsrc ! faulty num-buffers=5 method=sigabrt ! fakesink
```

The memory corruption methods rarely crash where the bug is:
[docs/memory-corruption.md](docs/memory-corruption.md) shows how valgrind,
AddressSanitizer and `G_DEBUG=fatal-criticals` find them.

The blocking methods (`stall`, `spin`, `deadlock`) never crash:
[docs/blocking.md](docs/blocking.md) shows how the watchdog element, the
latency and rusage tracers, `top` and a debugger find each. `stall-time` sets
how long `stall` and `spin` block, in milliseconds.

On Linux gst-launch-1.0 catches SIGSEGV and waits for a debugger
(`Spinning. Please run 'gdb gst-launch-1.0 <pid>'`); pass `--no-fault` to let
the signal kill it. [docs/crashes.md](docs/crashes.md) shows how to get the
stack of each crash, and [docs/errors.md](docs/errors.md) how an application
should handle `gst`, `flow-error`, `start`, `stop` and `hang`.

#### Mangler

mangler breaks timestamps and events instead of crashing, so a muxer, a sink,
an app or gst-validate has something to notice. It logs what it does once, at
ERROR level (`GST_DEBUG=mangler:1`).

<!-- --8<-- [start:mangler] -->
| `mode`                | What it does                                                  | What an app, muxer or tool sees |
|-----------------------|---------------------------------------------------------------|---------------------------------|
| `no-pts` (default)    | clears PTS and DTS                                            | qtmux fails with `Buffer has no PTS.` (exit 1); matroskamux only warns `Invalid buffer timestamp` |
| `backwards`           | starts the timestamps over from the first buffer's            | qtmux logs `decreasing DTS value` errors but exits 0; identity's `check-imperfect-timestamp` posts one message, `delta=(gint64)-166666666` |
| `gap`                 | moves the timestamps 1 s ahead, without a DISCONT flag        | identity posts `delta=(gint64)1000000000`; a sink with `sync=true` waits a second: 20 buffers take 1.8 s instead of 0.8 s |
| `bad-duration`        | doubles every duration                                        | each buffer overlaps the next: identity posts `delta=(gint64)-33333333` for each; muxers say nothing |
| `before-segment`      | pushes a new segment that starts 1 s after the buffer         | the sink drops the next second of buffers silently; `GST_DEBUG=basesink:5` logs `dropping buffer, out of clipping segment` |
| `drop-eos`            | swallows EOS                                                  | the pipeline never ends (kill it); an mp4 has no `moov` atom, so it does not play |
| `drop-segment`        | swallows segment events                                       | `Got data flow before segment event` warnings; gst-validate reports `buffer::before-segment` and `event::eos-without-segment` |
| `drop-stream-start`   | swallows stream-start events                                  | `Got data flow before stream-start event` warnings, and no stream-start message on the bus |
| `sticky-storm`        | sends the caps again before every buffer                      | gst-validate reports `event::caps-duplicate`; `fakesink silent=false` lists 16 caps events |
<!-- --8<-- [end:mangler] -->

```sh
gst-launch-1.0 videotestsrc num-buffers=20 ! jpegenc ! mangler num-buffers=5 mode=no-pts ! qtmux ! fakesink
```

[docs/timestamps-and-events.md](docs/timestamps-and-events.md) shows the
command and output that catches each mode.

The stream's first segment and stream-start come before any buffer, so
`drop-segment` and `drop-stream-start` do something only with `num-buffers=0`.
`backwards` shifts by the distance from the first buffer, so it needs
`num-buffers=2` or more: at 0 nothing moves, at 1 the second buffer repeats
the first one's timestamp.

## Contributing

The [Justfile](Justfile) wraps the common tasks: run `just` to list them.
`just setup` creates the virtualenv and `build/`, `just test` builds and runs
the tests (extra arguments go to pytest: `just test -k stall`), `just indent`
checks the style, `just fix-indent` fixes it and `just docker-test` runs the
tests in Docker. After a push, `just wait-ci` waits for the GitHub Actions
runs of `HEAD` (or of a commit or tag you name) and fails if one fails, and
`just verify-site` checks that the docs site's pages and their GitHub source
links answer.

Run the tests in a virtualenv that sees the system's PyGObject and GStreamer
bindings (Homebrew `pygobject3`, Debian `python3-gst-1.0`). Install `mixtape`
on its own: its `[test]` extra pins a pytest that breaks on current Python.

```sh
python3 -m venv --system-site-packages .venv
.venv/bin/pip install mixtape==0.5.1 pytest pytest-asyncio
GST_PLUGIN_PATH=$PWD/build/gst .venv/bin/pytest tests
```

Each faulty method runs in a `gst-launch-1.0 --no-fault` subprocess, and the
test checks its exit signal or error message: a crashing pipeline inside
pytest would kill the test run. Each leaky method runs in one too, and the test
counts its leaked buffers with the leaks tracer (`ref`) or its lost blocks with
macOS `leaks` (`malloc`, skipped elsewhere). The `fd` test lowers the open
file limit to 64 and checks that a `multifilesink` fails with `Too many open
files`, the `flood` test counts the buffers it holds with the leaks tracer's
SIGUSR1 mode, and the `pool` test checks that a watchdog downstream fires
after `num-buffers` plus `pool-size` buffers. The memory corruption tests run
under valgrind where it is installed. The blocking tests check that `stall`
triggers a watchdog and recovers, that `spin` burns CPU time and that
`deadlock` blocks the pipeline and a property read. Each mangler mode runs in
one too, and the test checks what an element or muxer downstream sees; the
gst-validate tests skip where `gst-validate-1.0` is missing, as in Docker
(Debian has no package for it). `tests/test_doc_samples.py` runs the commands
in the docs and in this README and checks the output they show. GitHub
Actions runs `just docker-test`, valgrind included, on every push.

The Docker recipes copy the tracked files, and the untracked ones git does not
ignore, to `~/.cache/gst-c-crash-docker-XXXXXX` and run there. The copy is under
your home folder, not `$TMPDIR`, because colima and Docker Desktop share only
the home folder with their VM. The container's Linux `build/` never touches
your checkout. The copy, the run's containers and its compose network are
removed on exit, whether it succeeds, fails or you press Ctrl-C: edits made in
the shell's `/src` go with them. `docker-build` discards its outputs, and
`docker-shell` adds `SYS_PTRACE` so gdb can attach.

Every run rebuilds one image, `gst-c-crash-test:local`, in place (the layer
cache keeps it quick) and prunes the untagged images it replaces. A recipe
refuses to start when the volume Docker stores its data on (the home folder's
volume on macOS) has less than 15 GB free: it prints the free space and points
at `docker system prune`. `DOCKER_MIN_FREE_GB` changes the threshold; CI sets
it to 5. `docker compose run …` in the checkout still works, but it writes
`build/` into it: use the recipes.

The code follows GStreamer's style, checked with GStreamer's own
[gst-indent](https://gitlab.freedesktop.org/gstreamer/gst-indent), a fork of
GNU indent 2.2.12 with that style built in. `just setup` installs it into
`.venv` from PyPI (`pip install gst-indent==1.0.0`; wheels for macOS, x86
Linux and Windows), so every platform checks with the same version.
`just indent` checks `gst/*.c` and `examples/c/*.c`, `just fix-indent` rewrites them in place, and
GitHub Actions runs `just indent` on every push. `hooks/pre-commit.hook` checks
the staged `.c` files with `.venv`'s `gst-indent-1.0`, or the one on `PATH`,
and refuses to commit without it. Install the hook with:

```sh
install -m 755 hooks/pre-commit.hook "$(git rev-parse --git-path hooks)/pre-commit"
```

Record changes in [Changelog.md](Changelog.md). Coding agents follow
[AGENTS.md](AGENTS.md) too.
