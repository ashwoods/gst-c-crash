# Agent instructions

gst-c-crash is a GStreamer plugin (C, meson) whose `leaky`, `faulty` and
`mangler` elements fail on purpose, plus tutorials in `docs/` with examples in
Python, C and Rust. The [README](README.md) describes the elements; this file
holds the rules for agents working on the code.

## Build and test

- Run `just setup` once, then `just build` and `just test` (extra arguments go
  to pytest). `just` lists every recipe; the README's Contributing section
  explains them. Don't call meson, ninja or pytest by hand when a recipe does it.
- Build with `CC=cc`, as `just setup` does: Homebrew's sccache puts its socket
  under the lander's long `TMPDIR`, overflows `SUN_LEN` and breaks the build.

## Rules

- **Cap GStreamer output.** Keep `GST_DEBUG` per-category and low
  (`faulty:1`, never `*:6`), bound every pipeline with `num-buffers` or a
  timeout, capture output inside tests, and pipe long command output through
  `tail`. A 5.3 GB debug log once filled the disk. `tests/conftest.py` clears
  inherited `GST_DEBUG`, `GST_DEBUG_FILE` and `GST_TRACERS`, so a test that
  needs debug output sets it itself.
- **Probe in a temporary folder.** Try tools in a `mktemp -d` folder, never in
  the checkout. gst-indent writes `file.c~` backups beside its input even with
  `-o`: check and fix style only with `just indent` and `just fix-indent`.
- **Docker through just.** Run Docker only with `just docker-build`,
  `just docker-test` and `just docker-shell`, never on hand-made copies of the
  tree. Check free disk (`df -h`) first: the machine is often near full.
- **Crash tests in a subprocess.** A test whose pipeline crashes, hangs or
  leaks runs `gst-launch-1.0 --no-fault` or a helper in a subprocess with a
  timeout, never in-process: a real SIGSEGV kills the whole pytest run.
- **Real, tested samples.** Every code block in `README.md` and `docs/*.md`
  has an entry in `tests/test_doc_samples.py` that runs it and checks the
  output the page shows; output that cannot be checked is titled
  `Illustrative output: …`, or the suite fails. Every example section the
  docs include has a test marked `@pytest.mark.covers("file:section")`;
  `mkdocs build --strict` fails otherwise.

## Style

- C follows GStreamer's style, checked by `just indent` (the lander's first
  check); fix it with `just fix-indent`.
- Append new `method` or `mode` values to the end of their enum, so existing
  values keep their numbers.
- Add an entry under `[Unreleased]` in [Changelog.md](Changelog.md) for every
  change. Commit messages are short and imperative.
