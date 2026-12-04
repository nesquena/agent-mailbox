#!/usr/bin/env bats
# scripts/changes.sh: folds changes/<PR number>.md fragments into CHANGELOG.md under "## Unreleased".
# Every test uses its own temp git repo under workdir().

load helpers

setup_file() {
  export T; T=$(workdir)
  export SCRIPT="$ROOTDIR/scripts/changes.sh"
}

# mkrepo <name>: create a fresh temp git repo with a minimal CHANGELOG.md and changes/README.md; prints its path
mkrepo() {
  local d="$T/$1"
  rm -rf "$d"
  mkdir -p "$d/changes"
  git init -q "$d"
  git -C "$d" config user.name test
  git -C "$d" config user.email test@example.invalid
  printf '# Changelog fragments\n' > "$d/changes/README.md"
  cat > "$d/CHANGELOG.md" <<'EOF'
# Changelog

## Unreleased

- **Existing entry.**

## 0.1.5 (2026-01-01)

- **Older release.**
EOF
  git -C "$d" add CHANGELOG.md changes/README.md
  GIT_AUTHOR_DATE="1700000000 +0000" GIT_COMMITTER_DATE="1700000000 +0000" \
    git -C "$d" commit -q -m "initial"
  printf '%s\n' "$d"
}

# commit_frag <repo> <file> <epoch> <content>
commit_frag() {
  local d=$1 f=$2 ts=$3 body=$4
  printf '%s' "$body" > "$d/changes/$f"
  git -C "$d" add "changes/$f"
  GIT_AUTHOR_DATE="$ts +0000" GIT_COMMITTER_DATE="$ts +0000" \
    git -C "$d" commit -q -m "add $f"
}

# run_changes <repo> [args...]
run_changes() {
  local d=$1; shift
  run sh -c 'cd "$1" && shift && exec "$@"' sh "$d" "$SH" "$SCRIPT" "$@"
}

@test "folds committed fragments newest-added first above existing Unreleased entries and deletes them" {
  local d; d=$(mkrepo order)
  commit_frag "$d" "200.md" 1700000100 "$(printf -- '- **Older commit, higher PR.**\n')"
  commit_frag "$d" "100.md" 1700000200 "$(printf -- '- **Newer commit, lower PR.**\n')"

  run_changes "$d"
  [ "$status" -eq 0 ]
  [ ! -e "$d/changes/100.md" ]
  [ ! -e "$d/changes/200.md" ]
  [ -f "$d/changes/README.md" ]
  [ -z "$(find "$d" -maxdepth 1 -name '.*.tmp.*')" ]

  cat > "$d/want.md" <<'EOF'
# Changelog

## Unreleased

- **Newer commit, lower PR.**

- **Older commit, higher PR.**

- **Existing entry.**

## 0.1.5 (2026-01-01)

- **Older release.**
EOF
  cmp -s "$d/CHANGELOG.md" "$d/want.md" || { diff -u "$d/want.md" "$d/CHANGELOG.md" >&2; return 1; }
}

@test "breaks commit-time ties and orders uncommitted fragments by PR number, higher first" {
  local d; d=$(mkrepo ties)
  # three fragments at the exact same timestamp: 100 > 99 > 98 (rules out both lexical ascending and lexical descending)
  printf -- '- **PR 98.**\n' > "$d/changes/98.md"
  printf -- '- **PR 99.**\n' > "$d/changes/99.md"
  printf -- '- **PR 100.**\n' > "$d/changes/100.md"
  git -C "$d" add changes/98.md changes/99.md changes/100.md
  GIT_AUTHOR_DATE="1700000500 +0000" GIT_COMMITTER_DATE="1700000500 +0000" \
    git -C "$d" commit -q -m "add 98, 99 and 100 together"
  # three uncommitted fragments (ct=0): numeric descending puts 20, 12, 5
  printf -- '- **PR 5 uncommitted.**\n' > "$d/changes/5.md"
  printf -- '- **PR 12 uncommitted.**\n' > "$d/changes/12.md"
  printf -- '- **PR 20 uncommitted.**\n' > "$d/changes/20.md"

  run_changes "$d"
  [ "$status" -eq 0 ]
  for f in 98.md 99.md 100.md 5.md 12.md 20.md; do [ ! -e "$d/changes/$f" ]; done

  cat > "$d/want.md" <<'EOF'
# Changelog

## Unreleased

- **PR 100.**

- **PR 99.**

- **PR 98.**

- **PR 20 uncommitted.**

- **PR 12 uncommitted.**

- **PR 5 uncommitted.**

- **Existing entry.**

## 0.1.5 (2026-01-01)

- **Older release.**
EOF
  cmp -s "$d/CHANGELOG.md" "$d/want.md" || { diff -u "$d/want.md" "$d/CHANGELOG.md" >&2; return 1; }
}

@test "folds a multi-bullet fragment preserving blank lines between bullets" {
  local d; d=$(mkrepo multi)
  commit_frag "$d" "42.md" 1700000300 "$(printf -- '- **First bullet.**\n  Wrapped line.\n\n- **Second bullet.**\n')"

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
  local d; d=$(mkrepo empty-unrel)
  cat > "$d/CHANGELOG.md" <<'EOF'
# Changelog

## Unreleased
## 0.1.5 (2026-01-01)

- **Older release.**
EOF
  commit_frag "$d" "15.md" 1700000300 "$(printf -- '- **Fresh entry.**\n')"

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
  local d; d=$(mkrepo crlf)
  printf -- '- **CRLF entry.**\r\n  Second line.\r\n' > "$d/changes/71.md"
  printf -- '- **No trailing newline.**' > "$d/changes/70.md"

  run_changes "$d"
  [ "$status" -eq 0 ]
  [ ! -e "$d/changes/71.md" ]
  [ ! -e "$d/changes/70.md" ]
  # no CR byte remains in CHANGELOG.md
  ! LC_ALL=C grep -q "$(printf '\r')" "$d/CHANGELOG.md"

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
  local d; d=$(mkrepo check-mode)
  commit_frag "$d" "200.md" 1700000100 "$(printf -- '- **Older.**\n')"
  commit_frag "$d" "100.md" 1700000200 "$(printf -- '- **Newer.**\n')"
  cp "$d/CHANGELOG.md" "$d/before.md"

  run_changes "$d" --check
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | grep -E 'changes/[0-9]+\.md' | tr -d ' ' | tr '\n' ',')" = "changes/100.md,changes/200.md," ]
  cmp -s "$d/CHANGELOG.md" "$d/before.md"
  [ -f "$d/changes/100.md" ]
  [ -f "$d/changes/200.md" ]
  [ -z "$(find "$d" -maxdepth 1 -name '.*.tmp.*')" ]
}

@test "no fragments prints a note, exits 0, and changes nothing" {
  local d; d=$(mkrepo none)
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
  local d; d=$(mkrepo no-unrel)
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
  local d; d=$(mkrepo dup-unrel)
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
  local d; d=$(mkrepo bad-name)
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
  local d; d=$(mkrepo empty-frag)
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
  local d; d=$(mkrepo heading-frag)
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
  local d; d=$(mkrepo no-bullet)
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
