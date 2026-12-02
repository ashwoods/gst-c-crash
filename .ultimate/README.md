# Ultimate setup for gst-c-crash

- **Worktree setup** (`worktree-setup.sh`): every branch gets its own `.venv` (mixtape for `test_0.py`, current pytest, pytest-asyncio, gst-indent, mkdocs-material, with system PyGObject/GStreamer) and its own `build/` meson folder, built with `CC=cc` because sccache's socket path breaks under the lander's long `TMPDIR`.
- **Lander checks** (`settings.json`): `just indent`, `ninja -C build`, then the full pytest suite with `GST_PLUGIN_PATH=build/gst` (300 s; it takes about 100 s). The pytest check takes a filter, so `test { filter: 'stall' }` runs `pytest … -k stall`. After the checks pass, the lander pushes master to `origin` (github.com/ashwoods/gst-c-crash). Tags and releases are only made when Ashley asks.
- **`release` skill** (`skills/release/SKILL.md`): the release steps (Changelog section, meson version, tag, GitHub release, `just wait-ci`, `just verify-site`), used only when Ashley asks for a release.
- **`failure-verifier` agent**: runs leaky, faulty and mangler pipelines under lldb, `leaks`, ASan, a muxer, identity or gst-validate, and confirms each one fails as intended, with evidence.
