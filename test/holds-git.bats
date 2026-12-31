#!/usr/bin/env bats
# Git-history hold cases: unparseable holds and non-plain headers with earlier-sent later-delivered releases,
# and a hold replacing a non-file entry (typechange) before being removed.

load helpers

as() { local a=$1; shift; HOME="$T/home-$a" "$SH" "$CLI" "$@"; }

sign_file() {
  local key=$1 file=$2
  ssh-keygen -q -Y sign -n agent-mailbox -f "$key" < "$file" > "$file.sig"
}

git_push_file() {
  local msg=$1
  git -C "$W" add -A
  git -C "$W" -c user.name=tester -c user.email=tester@example.invalid -c commit.gpgsign=false -c core.hooksPath=/dev/null \
    commit -q -m "$msg"
  git -C "$W" push -q origin HEAD:main
}

setup_file() {
  export BATS_NO_PARALLELIZE_WITHIN_FILE=true
  if ! ssh-keygen -Y 2>&1 | grep -Eq 'ssh-keygen -Y (sign|verify)'; then
    export NO_SSH_Y=1
    return 0
  fi
  export NO_SSH_Y=""
  export T; T=$(workdir)
  export S="$T/store.git" W="$T/work"
  git init -q --bare "$S"
  git --git-dir="$S" symbolic-ref HEAD refs/heads/main
  for a in alice bob; do
    as "$a" setup --store "$S" --adapter git --name "$a" >/dev/null
  done
  as alice init --require-signatures >/dev/null
  for a in alice bob; do
    as "$a" register --kind tester --about "$a" >/dev/null
  done
  git clone -q -c core.autocrlf=false "$S" "$W"
  export BOB_KEY="$T/home-bob/.config/agent-mailbox/keys/bob"
}

@test "a hold that does not parse or has a non-plain header is not cleared by an earlier-sent release committed later" {
  [ -z "$NO_SSH_Y" ] || skip "ssh-keygen -Y is required (OpenSSH 8.1+)"
  local inb="$W/mailbox/inbox/alice"
  mkdir -p "$inb"

  # Case 1: unparseable hold line (extra token), then earlier-sent release in a later commit
  local f1="$inb/20260301T000000Z-bob-badhold.md"
  cat > "$f1" <<'EOF'
---
protocol: 1
from: bob
to: alice
topic: badhold
context: general
sent: 2026-03-01T00:00:00Z
in_reply_to: none
needs: none
hold: o/r#1 v1 extra
---

unparseable hold
EOF
  sign_file "$BOB_KEY" "$f1"
  git_push_file "add unparseable hold"

  local r1="$inb/20260201T000000Z-bob-earlyrel1.md"
  cat > "$r1" <<'EOF'
---
protocol: 1
from: bob
to: alice
topic: earlyrel1
context: general
sent: 2026-02-01T00:00:00Z
in_reply_to: none
needs: none
release: o/r#1 v1
---

earlier release
EOF
  sign_file "$BOB_KEY" "$r1"
  git_push_file "add earlier-sent release for o/r#1"

  expect 5 "o/r#1 has a record from bob whose hold: or release: line doesn't parse" as alice holds "o/r#1" --version v1

  # Case 2: record whose header is not plain (duplicate key), then earlier-sent release in a later commit
  local f2="$inb/20260301T000000Z-bob-dupkey.md"
  cat > "$f2" <<'EOF'
---
protocol: 1
from: bob
to: alice
topic: dupkey
topic: dupkey
context: general
sent: 2026-03-01T00:00:00Z
in_reply_to: none
needs: none
hold: o/r#2 v1
---

non-plain header hold
EOF
  sign_file "$BOB_KEY" "$f2"
  git_push_file "add non-plain header hold"

  local r2="$inb/20260201T000000Z-bob-earlyrel2.md"
  cat > "$r2" <<'EOF'
---
protocol: 1
from: bob
to: alice
topic: earlyrel2
context: general
sent: 2026-02-01T00:00:00Z
in_reply_to: none
needs: none
release: o/r#2 v1
---

earlier release
EOF
  sign_file "$BOB_KEY" "$r2"
  git_push_file "add earlier-sent release for o/r#2"

  expect 5 "o/r#2 has a record from bob whose header isn't plain" as alice holds "o/r#2" --version v1
}

@test "a hold that replaced a symlink at the same path and was then removed is still seen by holds" {
  [ -z "$NO_SSH_Y" ] || skip "ssh-keygen -Y is required (OpenSSH 8.1+)"
  local inb="$W/mailbox/inbox/alice"
  mkdir -p "$inb"

  # Older release present
  local r3="$inb/20260101T000000Z-bob-oldrel3.md"
  cat > "$r3" <<'EOF'
---
protocol: 1
from: bob
to: alice
topic: oldrel3
context: general
sent: 2026-01-01T00:00:00Z
in_reply_to: none
needs: none
release: o/r#3 v1
---

older release
EOF
  sign_file "$BOB_KEY" "$r3"
  git_push_file "add older release for o/r#3"

  # Prepare the real hold and its signature first, then commit a symlink at the hold's path alongside the .sig
  local h3="$inb/20260401T000000Z-bob-typehold.md"
  cat > "$T/real-h3.md" <<'EOF'
---
protocol: 1
from: bob
to: alice
topic: typehold
context: general
sent: 2026-04-01T00:00:00Z
in_reply_to: none
needs: none
hold: o/r#3 v1
---

real hold
EOF
  sign_file "$BOB_KEY" "$T/real-h3.md"
  ln -s placeholder "$h3"
  cp "$T/real-h3.md.sig" "$h3.sig"
  git_push_file "add symlink at hold path"

  # Replace only the symlink with the real signed hold (pure git typechange T, no A/M changes)
  rm "$h3"
  cp "$T/real-h3.md" "$h3"
  git_push_file "replace symlink with real hold"

  # Remove the hold and its signature
  rm "$h3" "$h3.sig"
  git_push_file "remove hold"

  expect 5 "o/r#3 is held by bob" as alice holds "o/r#3" --version v1
}

# rec <file> <sent, or none> <hold|release> <record>: a message from bob to alice, signed, in $W
rec() {
  local f="$W/mailbox/inbox/alice/$1"
  mkdir -p "${f%/*}"
  { printf -- '---\nprotocol: 1\nfrom: bob\nto: alice\ntopic: t\n'
    [ "$2" = none ] || printf 'sent: %s\n' "$2"
    printf '%s: %s\n---\n\nx\n' "$3" "$4"; } > "$f"
  sign_file "$BOB_KEY" "$f"
}

# at <hour> <git command...>: git in $W, any commit it makes dated that hour
at() {
  local d="2026-04-01T$1:00:00Z"; shift
  GIT_AUTHOR_DATE=$d GIT_COMMITTER_DATE=$d git -C "$W" -c user.name=tester -c user.email=tester@example.invalid \
    -c commit.gpgsign=false -c core.hooksPath=/dev/null -c merge.ff=true "$@"
}

@test "a hold with no sent time counts from its commit's place in history, whatever the commit dates" {
  [ -z "$NO_SSH_Y" ] || skip "ssh-keygen -Y is required (OpenSSH 8.1+)"
  local rel
  rec 20260401T100000Z-bob-t.md 2026-04-01T10:00:00Z release "o/r#10 v1"
  at 10 add -A; at 10 commit -q -m release; rel=$(git -C "$W" rev-parse HEAD)
  # the hold's commit follows the release's, and is dated before it
  rec 20260401T110000Z-bob-t.md none hold "o/r#10 v2"
  at 09 add -A; at 09 commit -q -m hold
  git -C "$W" push -q origin HEAD:main
  expect 5 "o/r#10 has a record from bob whose sent: time doesn't parse" as alice holds "o/r#10" --version v1

  # a merge of a branch that starts at the release changes nothing
  at 12 checkout -q -b side "$rel"; at 12 commit -q --allow-empty -m side
  at 13 checkout -q -; at 13 merge -q --no-edit side; at 13 branch -q -D side
  git -C "$W" push -q origin HEAD:main
  expect 5 "o/r#10 has a record from bob whose sent: time doesn't parse" as alice holds "o/r#10" --version v1

  # a later release still clears it
  rec 20260401T140000Z-bob-t.md 2026-04-01T14:00:00Z release "o/r#10 v2"
  at 14 add -A; at 14 commit -q -m release2; git -C "$W" push -q origin HEAD:main
  expect 0 "o/r#10 released by bob at v2" as alice holds "o/r#10" --version v2
}

@test "a message added again on another branch counts at each commit that adds it" {
  [ -z "$NO_SSH_Y" ] || skip "ssh-keygen -Y is required (OpenSSH 8.1+)"
  local base main n=20 way with m f
  # with: the messages the other branch adds, in order (1: the hold, 0: the release); way: which side
  # of the merge is its first parent
  for with in "1" "1 0"; do for way in ours theirs; do
    n=$((n + 1))
    base=$(git -C "$W" rev-parse HEAD)
    rec "20260401T100000Z-bob-$n.md" 2026-04-01T10:00:00Z release "o/r#$n v1"
    at 10 add -A; at 10 commit -q -m release
    rec "20260401T110000Z-bob-$n.md" none hold "o/r#$n v2"
    at 11 add -A; at 11 commit -q -m hold
    main=$(git -C "$W" rev-parse HEAD)
    at 08 checkout -q -b side "$base"
    for m in $with; do
      f=mailbox/inbox/alice/20260401T1${m}0000Z-bob-$n.md
      at 08 checkout -q "$main" -- "$f" "$f.sig"; at 08 commit -q -m "add $f"
    done
    case $way in
      (ours) at 12 checkout -q --detach "$main"; at 12 merge -q --no-edit side ;;
      (theirs) at 12 checkout -q --detach side; at 12 merge -q --no-edit "$main" ;;
    esac
    at 12 branch -q -D side
    git -C "$W" push -q origin HEAD:main
    expect 5 "o/r#$n has a record from bob whose sent: time doesn't parse" as alice holds "o/r#$n" --version v1
  done; done
}

@test "a merge that brings a hold's file to an older branch doesn't bring back a hold released since" {
  [ -z "$NO_SSH_Y" ] || skip "ssh-keygen -Y is required (OpenSSH 8.1+)"
  local base; base=$(git -C "$W" rev-parse HEAD)
  rec 20260401T150000Z-bob-t.md none hold "o/r#30 v1"
  at 15 add -A; at 15 commit -q -m hold
  rec 20260401T160000Z-bob-t.md 2026-04-01T16:00:00Z release "o/r#30 v2"
  at 16 add -A; at 16 commit -q -m release
  local main; main=$(git -C "$W" rev-parse HEAD)
  at 17 checkout -q --detach "$base"; at 17 commit -q --allow-empty -m side
  at 18 merge -q --no-edit "$main"; git -C "$W" push -q origin HEAD:main
  expect 0 "o/r#30 released by bob at v2" as alice holds "o/r#30" --version v2
}

@test "a hold with no sent time blocks a release on another branch, whichever is merged into the other" {
  [ -z "$NO_SSH_Y" ] || skip "ssh-keygen -Y is required (OpenSSH 8.1+)"
  local base side n=40 way
  for way in release hold; do
    n=$((n + 1)); base=$(git -C "$W" rev-parse HEAD)
    rec "20260401T190000Z-bob-$n.md" 2026-04-01T19:00:00Z release "o/r#$n v1"
    at 19 add -A; at 19 commit -q -m release; side=$(git -C "$W" rev-parse HEAD)
    at 20 checkout -q --detach "$base"
    rec "20260401T200000Z-bob-$n.md" none hold "o/r#$n v2"
    at 20 add -A; at 20 commit -q -m hold
    [ "$way" = hold ] || { base=$side side=$(git -C "$W" rev-parse HEAD); at 21 checkout -q --detach "$base"; }
    at 21 merge -q --no-edit "$side"; git -C "$W" push -q origin HEAD:main
    expect 5 "o/r#$n has a record from bob whose sent: time doesn't parse" as alice holds "o/r#$n" --version v1
  done
}

@test "a message added again counts at the commit that adds its signature" {
  [ -z "$NO_SSH_Y" ] || skip "ssh-keygen -Y is required (OpenSSH 8.1+)"
  local f="$W/mailbox/inbox/alice/20260401T220000Z-bob-t.md"
  local hold main
  rec "${f##*/}" none hold "o/r#50 v2"; cp "$f" "$T/again"; cp "$f.sig" "$T/again.sig"
  at 22 add -A; at 22 commit -q -m hold; hold=$(git -C "$W" rev-parse HEAD)
  rec 20260401T221000Z-bob-t.md 2026-04-01T22:10:00Z release "o/r#50 v1"
  at 22 add -A; at 22 commit -q -m release; git -C "$W" push -q origin HEAD:main
  expect 0 "o/r#50 released by bob at v1" as alice holds "o/r#50" --version v1
  at 22 rm -q "$f" "$f.sig"; at 22 commit -q -m removed
  cp "$T/again" "$f"; at 22 add -A; at 22 commit -q -m again
  cp "$T/again.sig" "$f.sig"; at 22 add -A; at 22 commit -q -m "its signature"; git -C "$W" push -q origin HEAD:main
  expect 5 "o/r#50 has a record from bob whose sent: time doesn't parse" as alice holds "o/r#50" --version v1

  # and after a merge of a branch that starts at the hold
  main=$(git -C "$W" rev-parse HEAD)
  at 23 checkout -q --detach "$hold"; at 23 commit -q --allow-empty -m side; hold=$(git -C "$W" rev-parse HEAD)
  at 23 checkout -q --detach "$main"; at 23 merge -q --no-edit "$hold"; git -C "$W" push -q origin HEAD:main
  expect 5 "o/r#50 has a record from bob whose sent: time doesn't parse" as alice holds "o/r#50" --version v1
}

@test "a hold with no sent time blocks when it shares a commit with a release" {
  [ -z "$NO_SSH_Y" ] || skip "ssh-keygen -Y is required (OpenSSH 8.1+)"
  rec 20260401T100000Z-bob-t60.md none hold "o/r#60 v2"
  rec 20260401T110000Z-bob-t60.md 2026-04-01T11:00:00Z release "o/r#60 v1"
  at 11 add -A; at 11 commit -q -m both; git -C "$W" push -q origin HEAD:main
  expect 5 "o/r#60 has a record from bob whose sent: time doesn't parse" as alice holds "o/r#60" --version v1
  # and the exported page says the same
  as alice export "$T/page60" --days 7 >/dev/null
  grep -q '"kind":"malformed","item":"o/r#60","version":"v2"' "$T/page60/data.js"
  # a copy of that release committed later doesn't lift it, and a new one does
  cp "$W/mailbox/inbox/alice/20260401T110000Z-bob-t60.md" "$W/mailbox/inbox/alice/20260401T110001Z-bob-t60.md"
  cp "$W/mailbox/inbox/alice/20260401T110000Z-bob-t60.md.sig" "$W/mailbox/inbox/alice/20260401T110001Z-bob-t60.md.sig"
  at 12 add -A; at 12 commit -q -m copy; git -C "$W" push -q origin HEAD:main
  expect 5 "o/r#60 has a record from bob whose sent: time doesn't parse" as alice holds "o/r#60" --version v1
  rec 20260401T130000Z-bob-t60.md 2026-04-01T13:00:00Z release "o/r#60 v1"
  at 13 add -A; at 13 commit -q -m again; git -C "$W" push -q origin HEAD:main
  expect 0 "o/r#60 released by bob at v1" as alice holds "o/r#60" --version v1
}

@test "a hold with no sent time blocks a release on another branch, even when its commit is dated first" {
  [ -z "$NO_SSH_Y" ] || skip "ssh-keygen -Y is required (OpenSSH 8.1+)"
  local base side
  base=$(git -C "$W" rev-parse HEAD)
  rec 20260401T140000Z-bob-t61.md 2026-04-01T14:00:00Z release "o/r#61 v1"
  at 14 add -A; at 14 commit -q -m release; side=$(git -C "$W" rev-parse HEAD)
  at 13 checkout -q --detach "$base"
  rec 20260401T130000Z-bob-t61.md none hold "o/r#61 v2"
  at 13 add -A; at 13 commit -q -m hold
  at 16 merge -q --no-edit "$side"; git -C "$W" push -q origin HEAD:main
  expect 5 "o/r#61 has a record from bob whose sent: time doesn't parse" as alice holds "o/r#61" --version v1
  # a release sent once the branches are merged lifts it
  rec 20260401T170000Z-bob-t61.md 2026-04-01T17:00:00Z release "o/r#61 v1"
  at 17 add -A; at 17 commit -q -m again; git -C "$W" push -q origin HEAD:main
  expect 0 "o/r#61 released by bob at v1" as alice holds "o/r#61" --version v1
}

@test "a release has to come after every hold with no sent time, not only the last" {
  [ -z "$NO_SSH_Y" ] || skip "ssh-keygen -Y is required (OpenSSH 8.1+)"
  local base side n=62 way
  for way in other-first other-last; do
    n=$((n + 1)); base=$(git -C "$W" rev-parse HEAD)
    rec "20260401T100000Z-bob-other$n.md" none hold "o/r#$n v2"
    at "$([ "$way" = other-first ] && echo 10 || echo 15)" add -A
    at "$([ "$way" = other-first ] && echo 10 || echo 15)" commit -q -m "other hold"; side=$(git -C "$W" rev-parse HEAD)
    at 11 checkout -q --detach "$base"
    rec "20260401T110000Z-bob-hold$n.md" none hold "o/r#$n v2"
    at 11 add -A; at 11 commit -q -m hold
    rec "20260401T200000Z-bob-rel$n.md" 2026-04-01T20:00:00Z release "o/r#$n v1"
    at 20 add -A; at 20 commit -q -m release
    at 21 merge -q --no-edit "$side"; git -C "$W" push -q origin HEAD:main
    expect 5 "o/r#$n has a record from bob whose sent: time doesn't parse" as alice holds "o/r#$n" --version v1
  done
}

@test "a record still counts when the last line of holds' list is cut short" {
  [ -z "$NO_SSH_Y" ] || skip "ssh-keygen -Y is required (OpenSSH 8.1+)"
  rec 20260401T100000Z-bob-t70.md 2026-04-01T10:00:00Z hold "o/r#70 v1"
  at 10 add -A; at 10 commit -q -m hold; git -C "$W" push -q origin HEAD:main
  # an awk that leaves out the newline at the end of that list
  local real; real=$(command -v awk); mkdir -p "$T/cut"
  printf '#!/bin/sh\ncase "$*" in (*"function note("*) printf %%s "$("%s" "$@")" ;; (*) exec "%s" "$@" ;; esac\n' \
    "$real" "$real" > "$T/cut/awk"; chmod +x "$T/cut/awk"
  expect 5 "o/r#70 is held by bob at v1" env PATH="$T/cut:$PATH" HOME="$T/home-alice" "$SH" "$CLI" holds "o/r#70" --version v1
  # and a release in that line lifts nothing
  rec 20260401T110000Z-bob-t71.md none hold "o/r#71 v1"
  at 11 add -A; at 11 commit -q -m hold
  rec 20260401T120000Z-bob-t71.md 2026-04-01T12:00:00Z release "o/r#71 v1"
  at 12 add -A; at 12 commit -q -m release; git -C "$W" push -q origin HEAD:main
  expect 0 "o/r#71 released by bob" as alice holds "o/r#71" --version v1
  expect 5 "o/r#71 has a record from bob" env PATH="$T/cut:$PATH" HOME="$T/home-alice" "$SH" "$CLI" holds "o/r#71" --version v1
}

@test "holds stops with an error when git can't say which of two commits came first" {
  [ -z "$NO_SSH_Y" ] || skip "ssh-keygen -Y is required (OpenSSH 8.1+)"
  rec 20260401T100000Z-bob-t80.md none hold "o/r#80 v1"
  at 10 add -A; at 10 commit -q -m hold
  rec 20260401T110000Z-bob-t80.md 2026-04-01T11:00:00Z release "o/r#80 v1"
  at 11 add -A; at 11 commit -q -m release; git -C "$W" push -q origin HEAD:main
  expect 0 "o/r#80 released by bob at v1" as alice holds "o/r#80" --version v1
  local real; real=$(command -v git); mkdir -p "$T/nogit"
  printf '#!/bin/sh\ncase "$*" in (*"merge-base --is-ancestor"*) exit 128 ;; esac\nexec "%s" "$@"\n' "$real" > "$T/nogit/git"
  chmod +x "$T/nogit/git"
  expect 1 "can't tell the order of this store's records" \
    env PATH="$T/nogit:$PATH" HOME="$T/home-alice" "$SH" "$CLI" holds "o/r#80" --version v1
}

@test "a release committed on top of a hold with no sent time clears it, though dated before it" {
  [ -z "$NO_SSH_Y" ] || skip "ssh-keygen -Y is required (OpenSSH 8.1+)"
  local hold rel
  rec 20260401T030000Z-bob-top.md none hold "o/r#90 v1"
  at 03 add -A; at 03 commit -q -m hold; hold=$(git -C "$W" rev-parse HEAD)
  rec 20260401T040000Z-bob-top.md 2026-04-01T04:00:00Z release "o/r#90 v1"
  at 01 add -A; at 01 commit -q -m release; rel=$(git -C "$W" rev-parse HEAD)
  at 05 checkout -q --detach "$hold"; at 05 commit -q --allow-empty -m side
  at 06 merge -q --no-edit "$rel"
  git -C "$W" push -q origin HEAD:main
  expect 0 "o/r#90 released by bob at v1" as alice holds "o/r#90" --version v1
}
