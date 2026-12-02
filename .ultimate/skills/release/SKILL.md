---
name: release
description: Release a new gst-c-crash version (Changelog section, meson version bump, annotated tag, GitHub release, then CI and docs site checks). Use only when Ashley asks for a release or a tag; the lander already pushes master after every landing, so a normal landing needs none of this.
---

# Release

Earlier releases: v0.1.0 (c89caa2) and v0.2.0 (6809a70). Run every command from the checkout of the commit you
release; `X.Y.Z` is the new version, `P.Q.R` the previous one.

1. **Pick the version** with SemVer from `## [Unreleased]` in `Changelog.md`. While in 0.x, a breaking change (a
   renamed method or property, a removed mode) bumps the minor; added and fixed only bump the patch, unless Ashley
   asks for a minor.
2. **Changelog:** rename `## [Unreleased]` to `## [X.Y.Z] - YYYY-MM-DD` (today) and put an empty `## [Unreleased]`
   above it. At the bottom, point `[Unreleased]` at `compare/vX.Y.Z...HEAD` and add
   `[X.Y.Z]: https://github.com/ashwoods/gst-c-crash/compare/vP.Q.R...vX.Y.Z` above `[P.Q.R]`.
3. **Version:** set `version : 'X.Y.Z'` in the `project()` call of `meson.build`.
4. **Commit** both as `Release X.Y.Z`. On a branch, `workspace submit` it: the lander runs the checks and pushes
   master. When @ultimate does it directly on master, commit there and push master with the tag in step 6.
5. **Check the landed commit in a clean worktree:**

   ```sh
   T=$(mktemp -d) && git worktree add --detach "$T/w" master && cd "$T/w" &&
     just setup && just indent && just test && just inspect faulty | grep Version
   ```

   The last line must read `Version  X.Y.Z`. Then `git worktree remove --force "$T/w"`.
6. **Tag and push:** `git tag -a vX.Y.Z -m "gst-c-crash X.Y.Z" master && git push origin vX.Y.Z` (add `master` to the
   push when the lander did not push it).
7. **GitHub release** from the Changelog section:

   ```sh
   awk '/^## \[X\.Y\.Z\]/{f=1;next} /^(## \[|\[Unreleased\]:)/{f=0} f' Changelog.md >"$T/notes.md" &&
     gh release create vX.Y.Z -R ashwoods/gst-c-crash --title "X.Y.Z" --notes-file "$T/notes.md"
   ```

8. **Confirm:** `just wait-ci vX.Y.Z` waits for the runs of the tagged commit (the master push and the tag push) and
   fails if one fails; then `just verify-site` checks the live docs at https://shashi.to/gst-c-crash/. Report the
   release URL, the CI result and the site summary.
