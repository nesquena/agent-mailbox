#!/usr/bin/env bats
# scripts/changes.sh: folds changes/<PR number>.md fragments into CHANGELOG.md under "## Unreleased".
# Each test uses its own temp folder under workdir(); scripts/changes.sh reads only CHANGELOG.md and changes/.

load helpers

setup_file() {
  export T; T=$(workdir)
  export SCRIPT="$ROOTDIR/scripts/changes.sh"
}

# mktree <name>: create a fresh temp folder with a minimal CHANGELOG.md and changes/README.md; prints its path
mktree() {
  local d="$T/$1"
  rm -rf "$d"
  mkdir -p "$d/changes"
  printf '# Changelog fragments\n' > "$d/changes/README.md"
  cat > "$d/CHANGELOG.md" <<'EOF'
# Changelog

## Unreleased

- **Existing entry.**

## 0.1.5 (2026-01-01)

- **Older release.**
EOF
  printf '%s\n' "$d"
}

# run_changes <dir> [args...]
run_changes() {
  local d=$1; shift
  run sh -c 'cd "$1" && shift && exec "$@"' sh "$d" "$SH" "$SCRIPT" "$@"
}

@test "folds fragments highest PR number first, whatever order they were committed in, and deletes them" {
  local d; d=$(mktree order)
  git init -q "$d"
  git -C "$d" config user.name test
  git -C "$d" config user.email test@example.invalid
  git -C "$d" add CHANGELOG.md changes/README.md
  GIT_AUTHOR_DATE="1700000000 +0000" GIT_COMMITTER_DATE="1700000000 +0000" \
    git -C "$d" commit -q -m "initial"
  printf -- '- **Older commit, higher PR.**\n' > "$d/changes/200.md"
  git -C "$d" add changes/200.md
  GIT_AUTHOR_DATE="1700000100 +0000" GIT_COMMITTER_DATE="1700000100 +0000" \
    git -C "$d" commit -q -m "add 200.md"
  printf -- '- **Newer commit, lower PR.**\n' > "$d/changes/100.md"
  git -C "$d" add changes/100.md
  GIT_AUTHOR_DATE="1700000200 +0000" GIT_COMMITTER_DATE="1700000200 +0000" \
    git -C "$d" commit -q -m "add 100.md"

  run_changes "$d"
  [ "$status" -eq 0 ]
  [ ! -e "$d/changes/100.md" ]
  [ ! -e "$d/changes/200.md" ]
  [ -f "$d/changes/README.md" ]
  [ -z "$(find "$d" -maxdepth 1 -name '.*.tmp.*')" ]

  cat > "$d/want.md" <<'EOF'
# Changelog

## Unreleased

- **Older commit, higher PR.**

- **Newer commit, lower PR.**

- **Existing entry.**

## 0.1.5 (2026-01-01)

- **Older release.**
EOF
  cmp -s "$d/CHANGELOG.md" "$d/want.md" || { diff -u "$d/want.md" "$d/CHANGELOG.md" >&2; return 1; }
}

@test "orders by PR number as a number, and needs no git" {
  local d; d=$(mktree numeric)
  printf -- '- **PR 98.**\n' > "$d/changes/98.md"
  printf -- '- **PR 100.**\n' > "$d/changes/100.md"
  printf -- '- **PR 5.**\n' > "$d/changes/5.md"
  printf -- '- **PR 20.**\n' > "$d/changes/20.md"
  printf -- '- **PR 99.**\n' > "$d/changes/99.md"

  run_changes "$d"
  [ "$status" -eq 0 ]
  for f in 5.md 20.md 98.md 99.md 100.md; do [ ! -e "$d/changes/$f" ]; done

  cat > "$d/want.md" <<'EOF'
# Changelog

## Unreleased

- **PR 100.**

- **PR 99.**

- **PR 98.**

- **PR 20.**

- **PR 5.**

- **Existing entry.**

## 0.1.5 (2026-01-01)

- **Older release.**
EOF
  cmp -s "$d/CHANGELOG.md" "$d/want.md" || { diff -u "$d/want.md" "$d/CHANGELOG.md" >&2; return 1; }
}

@test "folds a multi-bullet fragment preserving blank lines between bullets" {
  local d; d=$(mktree multi)
  printf -- '- **First bullet.**\n  Wrapped line.\n\n- **Second bullet.**\n' > "$d/changes/42.md"

  run_changes "$d"
  [ "$status" -eq 0 ]
  [ ! -e "$d/changes/42.md" ]

  cat > "$d/want.md" <<'EOF'
# Changelog

## Unreleased

- **First bullet.**
  Wrapped line.

- **Second bullet.**

- **Existing entry.**

## 0.1.5 (2026-01-01)

- **Older release.**
EOF
  cmp -s "$d/CHANGELOG.md" "$d/want.md" || { diff -u "$d/want.md" "$d/CHANGELOG.md" >&2; return 1; }
}

@test "folds into an empty Unreleased section with one blank line around it" {
  local d; d=$(mktree empty-unrel)
  cat > "$d/CHANGELOG.md" <<'EOF'
# Changelog

## Unreleased
## 0.1.5 (2026-01-01)

- **Older release.**
EOF
  printf -- '- **Fresh entry.**\n' > "$d/changes/15.md"

  run_changes "$d"
  [ "$status" -eq 0 ]
  [ ! -e "$d/changes/15.md" ]

  cat > "$d/want.md" <<'EOF'
# Changelog

## Unreleased

- **Fresh entry.**

## 0.1.5 (2026-01-01)

- **Older release.**
EOF
  cmp -s "$d/CHANGELOG.md" "$d/want.md" || { diff -u "$d/want.md" "$d/CHANGELOG.md" >&2; return 1; }
}

@test "normalizes CRLF line endings and missing trailing newline in fragments" {
  local d; d=$(mktree crlf)
  printf -- '- **CRLF entry.**\r\n  Second line.\r\n' > "$d/changes/71.md"
  printf -- '- **No trailing newline.**' > "$d/changes/70.md"

  run_changes "$d"
  [ "$status" -eq 0 ]
  [ ! -e "$d/changes/71.md" ]
  [ ! -e "$d/changes/70.md" ]
  # no CR byte remains in CHANGELOG.md
  if LC_ALL=C grep -q "$(printf '\r')" "$d/CHANGELOG.md"; then
    echo "CR byte remained in CHANGELOG.md" >&2
    return 1
  fi

  cat > "$d/want.md" <<'EOF'
# Changelog

## Unreleased

- **CRLF entry.**
  Second line.

- **No trailing newline.**

- **Existing entry.**

## 0.1.5 (2026-01-01)

- **Older release.**
EOF
  cmp -s "$d/CHANGELOG.md" "$d/want.md" || { diff -u "$d/want.md" "$d/CHANGELOG.md" >&2; return 1; }
}

@test "--check validates and prints fold order without writing anything" {
  local d; d=$(mktree check-mode)
  printf -- '- **Older.**\n' > "$d/changes/200.md"
  printf -- '- **Newer.**\n' > "$d/changes/100.md"
  cp "$d/CHANGELOG.md" "$d/before.md"

  run_changes "$d" --check
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | grep -E 'changes/[0-9]+\.md' | tr -d ' ' | tr '\n' ',')" = "changes/200.md,changes/100.md," ]
  cmp -s "$d/CHANGELOG.md" "$d/before.md"
  [ -f "$d/changes/100.md" ]
  [ -f "$d/changes/200.md" ]
  [ -z "$(find "$d" -maxdepth 1 -name '.*.tmp.*')" ]
}

@test "no fragments prints a note, exits 0, and changes nothing" {
  local d; d=$(mktree none)
  cp "$d/CHANGELOG.md" "$d/before.md"

  run_changes "$d"
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -qi 'no changelog fragments'
  cmp -s "$d/CHANGELOG.md" "$d/before.md"
  [ -f "$d/changes/README.md" ]

  rm -rf "$d/changes"
  run_changes "$d"
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -qi 'no changelog fragments'
  cmp -s "$d/CHANGELOG.md" "$d/before.md"
}

@test "refuses when CHANGELOG.md has no Unreleased heading and changes nothing" {
  local d; d=$(mktree no-unrel)
  cat > "$d/CHANGELOG.md" <<'EOF'
# Changelog

## 0.1.5 (2026-01-01)

- **Older release.**
EOF
  printf -- '- **Pending.**\n' > "$d/changes/10.md"
  cp "$d/CHANGELOG.md" "$d/before.md"
  cp "$d/changes/10.md" "$d/before-10.md"

  run_changes "$d"
  [ "$status" -ne 0 ]
  printf '%s\n' "$output" | grep -qF "## Unreleased"
  cmp -s "$d/CHANGELOG.md" "$d/before.md"
  cmp -s "$d/changes/10.md" "$d/before-10.md"
}

@test "refuses when CHANGELOG.md has more than one Unreleased heading and changes nothing" {
  local d; d=$(mktree dup-unrel)
  cat > "$d/CHANGELOG.md" <<'EOF'
# Changelog

## Unreleased

- **One.**

## Unreleased

- **Two.**
EOF
  printf -- '- **Pending.**\n' > "$d/changes/10.md"
  cp "$d/CHANGELOG.md" "$d/before.md"
  cp "$d/changes/10.md" "$d/before-10.md"

  run_changes "$d"
  [ "$status" -ne 0 ]
  printf '%s\n' "$output" | grep -qF "2 '## Unreleased'"
  cmp -s "$d/CHANGELOG.md" "$d/before.md"
  cmp -s "$d/changes/10.md" "$d/before-10.md"
}

@test "refuses an unexpected file or directory in changes/ and leaves CHANGELOG.md and changes/ unchanged" {
  local d; d=$(mktree bad-name)
  printf -- '- **Valid.**\n' > "$d/changes/10.md"
  printf -- '- **Stray.**\n' > "$d/changes/notes.md"
  cp "$d/CHANGELOG.md" "$d/before.md"
  cp "$d/changes/10.md" "$d/before-10.md"
  cp "$d/changes/notes.md" "$d/before-notes.md"

  run_changes "$d"
  [ "$status" -ne 0 ]
  printf '%s\n' "$output" | grep -qF "notes.md"
  cmp -s "$d/CHANGELOG.md" "$d/before.md"
  cmp -s "$d/changes/10.md" "$d/before-10.md"
  cmp -s "$d/changes/notes.md" "$d/before-notes.md"

  rm -f "$d/changes/notes.md"
  mkdir "$d/changes/99.md"
  run_changes "$d"
  [ "$status" -ne 0 ]
  printf '%s\n' "$output" | grep -qF "99.md"
  cmp -s "$d/CHANGELOG.md" "$d/before.md"
  cmp -s "$d/changes/10.md" "$d/before-10.md"
  [ -d "$d/changes/99.md" ]
}

@test "refuses an empty or whitespace-only fragment and changes nothing" {
  local d; d=$(mktree empty-frag)
  printf -- '- **Valid.**\n' > "$d/changes/10.md"
  : > "$d/changes/11.md"
  cp "$d/CHANGELOG.md" "$d/before.md"
  cp "$d/changes/10.md" "$d/before-10.md"

  run_changes "$d"
  [ "$status" -ne 0 ]
  printf '%s\n' "$output" | grep -qF "11.md is empty"
  cmp -s "$d/CHANGELOG.md" "$d/before.md"
  cmp -s "$d/changes/10.md" "$d/before-10.md"
  [ -f "$d/changes/11.md" ]

  printf '   \r\n\t\n' > "$d/changes/11.md"
  run_changes "$d"
  [ "$status" -ne 0 ]
  printf '%s\n' "$output" | grep -qF "11.md is empty"
  cmp -s "$d/CHANGELOG.md" "$d/before.md"
  cmp -s "$d/changes/10.md" "$d/before-10.md"
}

@test "refuses a fragment with a line starting with '#' and changes nothing" {
  local d; d=$(mktree heading-frag)
  printf -- '- **Valid.**\n' > "$d/changes/10.md"
  printf -- '- **Ok line.**\n# Not allowed\n' > "$d/changes/12.md"
  cp "$d/CHANGELOG.md" "$d/before.md"
  cp "$d/changes/10.md" "$d/before-10.md"
  cp "$d/changes/12.md" "$d/before-12.md"

  run_changes "$d"
  [ "$status" -ne 0 ]
  printf '%s\n' "$output" | grep -qF "12.md has a line starting with '#'"
  cmp -s "$d/CHANGELOG.md" "$d/before.md"
  cmp -s "$d/changes/10.md" "$d/before-10.md"
  cmp -s "$d/changes/12.md" "$d/before-12.md"
}

@test "refuses a fragment that does not start with '- ' and changes nothing" {
  local d; d=$(mktree no-bullet)
  printf -- '- **Valid.**\n' > "$d/changes/10.md"
  printf 'Plain text without bullet.\n' > "$d/changes/13.md"
  cp "$d/CHANGELOG.md" "$d/before.md"
  cp "$d/changes/10.md" "$d/before-10.md"
  cp "$d/changes/13.md" "$d/before-13.md"

  run_changes "$d"
  [ "$status" -ne 0 ]
  printf '%s\n' "$output" | grep -qF "13.md must start with '- '"
  cmp -s "$d/CHANGELOG.md" "$d/before.md"
  cmp -s "$d/changes/10.md" "$d/before-10.md"
  cmp -s "$d/changes/13.md" "$d/before-13.md"

  printf -- '-missing-space\n' > "$d/changes/13.md"
  run_changes "$d"
  [ "$status" -ne 0 ]
  printf '%s\n' "$output" | grep -qF "13.md must start with '- '"
  cmp -s "$d/CHANGELOG.md" "$d/before.md"
  cmp -s "$d/changes/10.md" "$d/before-10.md"
}

@test "accepts an indented line starting with '#' inside a bullet" {
  local d; d=$(mktree indented-hash)
  printf -- '- **Ok line.**\n\n  ```sh\n  # a shell comment\n  ```\n' > "$d/changes/14.md"

  run_changes "$d"
  [ "$status" -eq 0 ]
  grep -qxF '  # a shell comment' "$d/CHANGELOG.md"
  [ ! -e "$d/changes/14.md" ]
}

@test "refuses a symlink in changes/ and changes nothing" {
  local d; d=$(mktree symlink-frag)
  printf -- '- **Elsewhere.**\n' > "$d/elsewhere.md"
  ln -s ../elsewhere.md "$d/changes/15.md"
  cp "$d/CHANGELOG.md" "$d/before.md"

  run_changes "$d"
  [ "$status" -ne 0 ]
  printf '%s\n' "$output" | grep -qF "15.md"
  cmp -s "$d/CHANGELOG.md" "$d/before.md"
  [ -L "$d/changes/15.md" ]
}

@test "folds into a CHANGELOG.md with CRLF line endings" {
  local d; d=$(mktree crlf-changelog)
  printf '# Changelog\r\n\r\n## Unreleased\r\n\r\n- **Existing entry.**\r\n' > "$d/CHANGELOG.md"
  printf -- '- **New.**\n' > "$d/changes/16.md"

  run_changes "$d"
  [ "$status" -eq 0 ]
  [ ! -e "$d/changes/16.md" ]
  grep -qF -- '- **New.**' "$d/CHANGELOG.md"
  [ "$(grep -c 'Unreleased' "$d/CHANGELOG.md")" -eq 1 ]
}

@test "--check validates fragments and reports, without refusing, a missing Unreleased heading" {
  local d; d=$(mktree check-no-unrel)
  printf '# Changelog\n\n## 0.1.5 (2026-01-01)\n\n- **Older release.**\n' > "$d/CHANGELOG.md"
  printf -- '- **Pending.**\n' > "$d/changes/17.md"
  cp "$d/CHANGELOG.md" "$d/before.md"

  run_changes "$d" --check
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -qF "changes/17.md"
  printf '%s\n' "$output" | grep -qF "before folding: CHANGELOG.md has no '## Unreleased' heading"
  cmp -s "$d/CHANGELOG.md" "$d/before.md"
  [ -f "$d/changes/17.md" ]

  # a bad fragment still fails --check
  printf 'Plain text.\n' > "$d/changes/18.md"
  run_changes "$d" --check
  [ "$status" -ne 0 ]
  printf '%s\n' "$output" | grep -qF "18.md must start with '- '"
}

@test "--check with no fragments still reports a missing or repeated Unreleased heading; fold exits 0" {
  local d; d=$(mktree empty-no-unrel)
  printf '# Changelog\n\n## 0.1.6 (2026-12-04)\n\n- **Released.**\n' > "$d/CHANGELOG.md"
  cp "$d/CHANGELOG.md" "$d/before.md"

  # empty changes/: --check prints both no-fragments and the heading note
  run_changes "$d" --check
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -qF "no changelog fragments to fold"
  printf '%s\n' "$output" | grep -qF "before folding: CHANGELOG.md has no '## Unreleased' heading"
  cmp -s "$d/CHANGELOG.md" "$d/before.md"

  # empty changes/: fold with nothing to fold exits 0 without requiring ## Unreleased
  run_changes "$d"
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -qF "no changelog fragments to fold"
  cmp -s "$d/CHANGELOG.md" "$d/before.md"

  # absent changes/: same for both --check and fold
  rm -rf "$d/changes"
  run_changes "$d" --check
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -qF "no changelog fragments to fold"
  printf '%s\n' "$output" | grep -qF "before folding: CHANGELOG.md has no '## Unreleased' heading"

  run_changes "$d"
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -qF "no changelog fragments to fold"

  # repeated Unreleased heading with no fragments: --check reports it, fold exits 0
  mkdir -p "$d/changes"
  printf '# Changelog\n\n## Unreleased\n\n## Unreleased\n' > "$d/CHANGELOG.md"
  run_changes "$d" --check
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -qF "no changelog fragments to fold"
  printf '%s\n' "$output" | grep -qF "before folding: CHANGELOG.md has 2 '## Unreleased' headings"

  run_changes "$d"
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -qF "no changelog fragments to fold"
}

@test "names every fragment it couldn't remove after folding, and says not to run it again" {
  local d; d=$(mktree rm-fails)
  printf -- '- **One.**\n' > "$d/changes/21.md"
  printf -- '- **Two.**\n' > "$d/changes/22.md"
  local real_rm; real_rm=$(command -v rm)
  mkdir -p "$d/../rm-fails-bin"
  cat > "$d/../rm-fails-bin/rm" <<SHIM
#!/bin/sh
case "\$*" in (*changes/22.md*) exit 1 ;; esac
exec "$real_rm" "\$@"
SHIM
  chmod +x "$d/../rm-fails-bin/rm"

  run env PATH="$d/../rm-fails-bin:$PATH" sh -c 'cd "$1" && shift && exec "$@"' sh "$d" "$SH" "$SCRIPT"
  [ "$status" -ne 0 ]
  printf '%s\n' "$output" | grep -qF "couldn't remove: changes/22.md."
  printf '%s\n' "$output" | grep -qF "don't run changes.sh again"
  grep -qF -- '- **One.**' "$d/CHANGELOG.md"
  grep -qF -- '- **Two.**' "$d/CHANGELOG.md"
  [ ! -e "$d/changes/21.md" ]
  [ -f "$d/changes/22.md" ]
}

@test "refuses a file name with a newline in it, and changes nothing" {
  local d; d=$(mktree newline-name)
  printf -- '- **Five.**\n' > "$d/changes/5.md"
  printf -- '- **Odd.**\n' > "$d/changes/5.md
README.md"
  cp "$d/CHANGELOG.md" "$d/before.md"

  run_changes "$d"
  [ "$status" -ne 0 ]
  printf '%s\n' "$output" | grep -qF "unexpected file in changes/"
  cmp -s "$d/CHANGELOG.md" "$d/before.md"
  [ -f "$d/changes/5.md" ]
}

@test "refuses a dotfile, a '..x' name, and a dangling symlink in changes/, leaving everything unchanged" {
  local d; d=$(mktree hidden-and-dangling)
  printf -- '- **Valid.**\n' > "$d/changes/10.md"
  cp "$d/CHANGELOG.md" "$d/before.md"
  cp "$d/changes/10.md" "$d/before-10.md"

  # dotfile
  printf -- '- **Hidden.**\n' > "$d/changes/.hidden"
  run_changes "$d"
  [ "$status" -ne 0 ]
  printf '%s\n' "$output" | grep -qF ".hidden"
  cmp -s "$d/CHANGELOG.md" "$d/before.md"
  cmp -s "$d/changes/10.md" "$d/before-10.md"
  rm -f "$d/changes/.hidden"

  # ..x name
  printf -- '- **Dotdot.**\n' > "$d/changes/..extra"
  run_changes "$d"
  [ "$status" -ne 0 ]
  printf '%s\n' "$output" | grep -qF "..extra"
  cmp -s "$d/CHANGELOG.md" "$d/before.md"
  cmp -s "$d/changes/10.md" "$d/before-10.md"
  rm -f "$d/changes/..extra"

  # dangling symlink in changes/
  ln -s no-such-target "$d/changes/19.md"
  run_changes "$d"
  [ "$status" -ne 0 ]
  printf '%s\n' "$output" | grep -qF "19.md"
  cmp -s "$d/CHANGELOG.md" "$d/before.md"
  cmp -s "$d/changes/10.md" "$d/before-10.md"
  rm -f "$d/changes/19.md"

  # dangling symlink at changes itself
  rm -rf "$d/changes"
  ln -s no-such-dir "$d/changes"
  run_changes "$d"
  [ "$status" -ne 0 ]
  printf '%s\n' "$output" | grep -qF "changes is not a directory"
  cmp -s "$d/CHANGELOG.md" "$d/before.md"
}

@test "refuses a symlinked changes/ pointing to a real directory holding a fragment, on fold and --check" {
  local d; d=$(mktree symlink-changes-dir)
  rm -rf "$d/changes"
  mkdir -p "$d/real"
  printf -- '- **X.**\n' > "$d/real/5.md"
  ln -s real "$d/changes"
  cp "$d/CHANGELOG.md" "$d/before.md"

  run_changes "$d"
  [ "$status" -ne 0 ]
  printf '%s\n' "$output" | grep -qF "changes is not a directory"
  cmp -s "$d/CHANGELOG.md" "$d/before.md"
  [ -f "$d/real/5.md" ]

  run_changes "$d" --check
  [ "$status" -ne 0 ]
  printf '%s\n' "$output" | grep -qF "changes is not a directory"
  cmp -s "$d/CHANGELOG.md" "$d/before.md"
  [ -f "$d/real/5.md" ]
}

@test "folds cleanly under bash with SHELLOPTS=noglob:keyword and BASHOPTS=failglob:dotglob:nullglob exported" {
  local d; d=$(mktree bash-opts)
  printf -- '- **PR 10.**\n' > "$d/changes/10.md"
  printf -- '- **PR 20.**\n' > "$d/changes/20.md"

  run env SHELLOPTS=noglob:keyword BASHOPTS=failglob:dotglob:nullglob sh -c 'cd "$1" && shift && exec "$@"' sh "$d" bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -e "$d/changes/10.md" ]
  [ ! -e "$d/changes/20.md" ]
  [ -f "$d/changes/README.md" ]
  grep -qF -- '- **PR 20.**' "$d/CHANGELOG.md"
  grep -qF -- '- **PR 10.**' "$d/CHANGELOG.md"
}

@test "refuses a truncated temp CHANGELOG write even when awk exits 0, leaving CHANGELOG.md and fragments untouched" {
  local d; d=$(mktree trunc-out)
  printf -- '- **PR 10.**\n' > "$d/changes/10.md"
  cp "$d/CHANGELOG.md" "$d/before.md"
  cp "$d/changes/10.md" "$d/before-10.md"
  local real_awk; real_awk=$(command -v awk)
  mkdir -p "$d/../trunc-out-bin"
  cat > "$d/../trunc-out-bin/awk" <<SHIM
#!/bin/sh
case " \$* " in
  (*" -v bf="*) "$real_awk" "\$@" | head -n 3; exit 0 ;;
esac
exec "$real_awk" "\$@"
SHIM
  chmod +x "$d/../trunc-out-bin/awk"

  run env PATH="$d/../trunc-out-bin:$PATH" sh -c 'cd "$1" && shift && exec "$@"' sh "$d" "$SH" "$SCRIPT"
  [ "$status" -ne 0 ]
  printf '%s\n' "$output" | grep -qi 'incomplete\|write'
  cmp -s "$d/CHANGELOG.md" "$d/before.md"
  cmp -s "$d/changes/10.md" "$d/before-10.md"
  [ -z "$(find "$d" -maxdepth 1 -name '.*.tmp.*')" ]
}

@test "refuses a truncated fragment block write even when awk exits 0, leaving CHANGELOG.md and fragments untouched" {
  local d; d=$(mktree trunc-block)
  printf -- '- **PR 10 line 1.**\n  PR 10 line 2.\n' > "$d/changes/10.md"
  cp "$d/CHANGELOG.md" "$d/before.md"
  cp "$d/changes/10.md" "$d/before-10.md"
  local real_awk; real_awk=$(command -v awk)
  mkdir -p "$d/../trunc-block-bin"
  : > "$d/../trunc-block-bin/seen"
  cat > "$d/../trunc-block-bin/awk" <<SHIM
#!/bin/sh
case " \$* " in
  (*" changes/10.md "*)
    echo x >> "$d/../trunc-block-bin/seen"
    if [ "\$(grep -c . < "$d/../trunc-block-bin/seen")" -eq 2 ]; then
      "$real_awk" "\$@" | head -n 1
      exit 0
    fi ;;
esac
exec "$real_awk" "\$@"
SHIM
  chmod +x "$d/../trunc-block-bin/awk"

  run env PATH="$d/../trunc-block-bin:$PATH" sh -c 'cd "$1" && shift && exec "$@"' sh "$d" "$SH" "$SCRIPT"
  [ "$status" -ne 0 ]
  printf '%s\n' "$output" | grep -qi 'incomplete\|write'
  cmp -s "$d/CHANGELOG.md" "$d/before.md"
  cmp -s "$d/changes/10.md" "$d/before-10.md"
  [ -z "$(find "$d" -maxdepth 1 -name '.*.tmp.*')" ]
}

@test "leaves CHANGELOG.md and fragments untouched under a file-size limit (ulimit -f 1)" {
  local d; d=$(mktree fsize-limit)
  local i=0
  while [ "$i" -lt 40 ]; do
    printf -- '- **Old entry %02d padding text for size limit.**\n' "$i" >> "$d/CHANGELOG.md"
    i=$((i + 1))
  done
  printf -- '- **PR 10.**\n' > "$d/changes/10.md"
  cp "$d/CHANGELOG.md" "$d/before.md"
  cp "$d/changes/10.md" "$d/before-10.md"

  run sh -c 'cd "$1" && shift && ( trap "" XFSZ; ulimit -f 1 && exec "$@" ) 2>&1' sh "$d" "$SH" "$SCRIPT"
  [ "$status" -ne 0 ]
  cmp -s "$d/CHANGELOG.md" "$d/before.md"
  cmp -s "$d/changes/10.md" "$d/before-10.md"
  [ -z "$(find "$d" -maxdepth 1 -name '.*.tmp.*')" ]
}

@test "folds a CHANGELOG.md whose last line also appears earlier, and still catches truncation at the earlier line" {
  local d; d=$(mktree repeat-tail)
  cat > "$d/CHANGELOG.md" <<'EOF'
# Changelog

## Unreleased

- **Repeated line.**

## 0.1.5 (2026-01-01)

- **Older release.**
- **Repeated line.**
EOF
  printf -- '- **PR 30.**\n' > "$d/changes/30.md"
  cp "$d/CHANGELOG.md" "$d/before.md"
  cp "$d/changes/30.md" "$d/before-30.md"
  # truncation stopping right at the first occurrence of the repeated last line must still be refused
  local real_awk; real_awk=$(command -v awk)
  mkdir -p "$d/../repeat-tail-bin"
  cat > "$d/../repeat-tail-bin/awk" <<SHIM
#!/bin/sh
case " \$* " in
  (*" -v bf="*) "$real_awk" "\$@" | head -n 7; exit 0 ;;
esac
exec "$real_awk" "\$@"
SHIM
  chmod +x "$d/../repeat-tail-bin/awk"
  run env PATH="$d/../repeat-tail-bin:$PATH" sh -c 'cd "$1" && shift && exec "$@"' sh "$d" "$SH" "$SCRIPT"
  [ "$status" -ne 0 ]
  cmp -s "$d/CHANGELOG.md" "$d/before.md"
  cmp -s "$d/changes/30.md" "$d/before-30.md"

  # normal fold succeeds and keeps both occurrences plus the folded fragment
  run_changes "$d"
  [ "$status" -eq 0 ]
  [ ! -e "$d/changes/30.md" ]
  [ "$(grep -cxF -- '- **Repeated line.**' "$d/CHANGELOG.md")" -eq 2 ]
  grep -qxF -- '- **PR 30.**' "$d/CHANGELOG.md"
}
