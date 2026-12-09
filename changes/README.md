# Changelog fragments

Pull requests with user-visible changes add a fragment here instead of editing `CHANGELOG.md`, so open PRs don't
conflict on it.

- **File name:** `<PR number>.md` (digits only, e.g. `262.md`). Add the file once the PR has its number.
- **Content:** one or more `- **...**` bullets in `CHANGELOG.md` style, separated by a blank line. No line may start
  with `#`.
- **No user-visible change** (tests, comments, internal refactors): add no fragment.
- **Check it:** `sh scripts/changes.sh --check` validates every fragment and lists them in the order they'd be folded.

At release time, `sh scripts/changes.sh` folds every fragment under `## Unreleased` in `CHANGELOG.md` (highest PR number
first) and deletes the folded files. This `README.md` is the only file the release check allows to remain in `changes/`.
