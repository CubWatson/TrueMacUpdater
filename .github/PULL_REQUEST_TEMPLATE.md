<!-- Thanks for contributing. CONTRIBUTING.md explains how the project is organised and how to test. -->

## What this changes

<!-- What does this do, and why? Link the issue it addresses, e.g. "Closes #12". -->

## How it was tested

<!-- What you ran and what you saw. For a change to the window, a screenshot helps. -->

## Checklist

- [ ] `swift build` reports no errors
- [ ] `swift run tmu-selftest` passes
- [ ] `swift run tmu check` still produces a sensible list
- [ ] A change to the interface was looked at in the running app
- [ ] New parsing or comparison logic has a test using real command output
- [ ] A new source for apps hands its download to `Installer` (no second install path) and was
      run end to end with `swift run tmu-selftest --live-e2e` on a scratch copy
- [ ] Nothing that decides what may replace an app, or what ties a source to an app, was loosened
- [ ] `CHANGELOG.md` has a line for anything a user would notice
