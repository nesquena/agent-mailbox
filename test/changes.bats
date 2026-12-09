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

@test "accepts an indented line starting with '#' inside a bullet" {
  local d; d=$(mkrepo indented-hash)
  commit_frag "$d" "14.md" 1700000100 "$(printf -- '- **Ok line.**\n\n  ```sh\n  # a shell comment\n  ```\n')"

  run_changes "$d"
  [ "$status" -eq 0 ]
  grep -qxF '  # a shell comment' "$d/CHANGELOG.md"
  [ ! -e "$d/changes/14.md" ]
}

@test "refuses a symlink in changes/ and changes nothing" {
  local d; d=$(mkrepo symlink-frag)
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
  local d; d=$(mkrepo crlf-changelog)
  printf '# Changelog\r\n\r\n## Unreleased\r\n\r\n- **Existing entry.**\r\n' > "$d/CHANGELOG.md"
  commit_frag "$d" "16.md" 1700000100 "$(printf -- '- **New.**\n')"

  run_changes "$d"
  [ "$status" -eq 0 ]
  [ ! -e "$d/changes/16.md" ]
  grep -qF -- '- **New.**' "$d/CHANGELOG.md"
  [ "$(grep -c 'Unreleased' "$d/CHANGELOG.md")" -eq 1 ]
}

@test "--check validates fragments and reports, without refusing, a missing Unreleased heading" {
  local d; d=$(mkrepo check-no-unrel)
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

@test "refuses to fold in a shallow clone, where --check still works" {
  local d; d=$(mkrepo shallow-src)
  commit_frag "$d" "19.md" 1700000100 "$(printf -- '- **One.**\n')"
  commit_frag "$d" "20.md" 1700000200 "$(printf -- '- **Two.**\n')"
  local c="$T/shallow-clone"
  rm -rf "$c"
  git clone -q --depth 1 "file://$d" "$c"
  [ "$(git -C "$c" rev-parse --is-shallow-repository)" = true ]
  cp "$c/CHANGELOG.md" "$c/../shallow-before.md"

  run_changes "$c"
  [ "$status" -ne 0 ]
  printf '%s\n' "$output" | grep -qF "shallow clone"
  cmp -s "$c/CHANGELOG.md" "$c/../shallow-before.md"
  [ -f "$c/changes/19.md" ]
  [ -f "$c/changes/20.md" ]

  run_changes "$c" --check
  [ "$status" -eq 0 ]
}

@test "keeps the newest-first order when git shows commit signatures" {
  command -v ssh-keygen >/dev/null 2>&1 || skip "needs ssh-keygen"
  local d; d=$(mkrepo signed)
  ssh-keygen -q -t ed25519 -N '' -C t@example.invalid -f "$d/../signed-key" >/dev/null
  printf 't@example.invalid %s\n' "$(cat "$d/../signed-key.pub")" > "$d/../signed-allowed"
  git -C "$d" config gpg.format ssh
  git -C "$d" config gpg.ssh.program ssh-keygen
  git -C "$d" config user.signingkey "$d/../signed-key"
  git -C "$d" config gpg.ssh.allowedSignersFile "$d/../signed-allowed"
  git -C "$d" config commit.gpgsign true
  commit_frag "$d" "300.md" 1700000100 "$(printf -- '- **Older commit, higher PR.**\n')"
  commit_frag "$d" "200.md" 1700000200 "$(printf -- '- **Newer commit, lower PR.**\n')"
  git -C "$d" config log.showSignature true
  git -C "$d" log -1 --format=%ct -- changes/200.md | grep -q 'signature'

  run_changes "$d" --check
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | grep -E 'changes/[0-9]+\.md' | tr -d ' ' | tr '\n' ',')" = "changes/200.md,changes/300.md," ]
}

@test "names every fragment it couldn't remove after folding, and says not to run it again" {
  local d; d=$(mkrepo rm-fails)
  commit_frag "$d" "21.md" 1700000100 "$(printf -- '- **One.**\n')"
  commit_frag "$d" "22.md" 1700000200 "$(printf -- '- **Two.**\n')"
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

@test "refuses to fold without readable git history, where --check says the order is by PR number" {
  local d; d=$(mkrepo no-git)
  commit_frag "$d" "300.md" 1700000100 "$(printf -- '- **Older.**\n')"
  commit_frag "$d" "200.md" 1700000200 "$(printf -- '- **Newer.**\n')"
  cp "$d/CHANGELOG.md" "$d/before.md"
  mv "$d/.git" "$d/../no-git.git"

  run_changes "$d"
  [ "$status" -ne 0 ]
  printf '%s\n' "$output" | grep -qF "comes from git history"
  cmp -s "$d/CHANGELOG.md" "$d/before.md"
  [ -f "$d/changes/200.md" ]
  [ -f "$d/changes/300.md" ]

  run_changes "$d" --check
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -qF "by PR number only"
}

@test "refuses when git can't read the time of a fragment's commit, and changes nothing" {
  local d; d=$(mkrepo log-fails)
  commit_frag "$d" "23.md" 1700000100 "$(printf -- '- **One.**\n')"
  cp "$d/CHANGELOG.md" "$d/before.md"
  local real_git; real_git=$(command -v git)
  mkdir -p "$d/../log-fails-bin"
  cat > "$d/../log-fails-bin/git" <<SHIM
#!/bin/sh
case "\$1" in (log) exit 128 ;; esac
exec "$real_git" "\$@"
SHIM
  chmod +x "$d/../log-fails-bin/git"

  for mode in "" --check; do
    run env PATH="$d/../log-fails-bin:$PATH" sh -c 'cd "$1" && shift && exec "$@"' sh "$d" "$SH" "$SCRIPT" $mode
    [ "$status" -ne 0 ]
    printf '%s\n' "$output" | grep -qF "can't read the time of the commit that added changes/23.md"
  done
  cmp -s "$d/CHANGELOG.md" "$d/before.md"
  [ -f "$d/changes/23.md" ]
}
