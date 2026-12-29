#!/usr/bin/env bats
# What a command says rather than passing over: a require_signatures value that's neither true nor false, and .md files
# in an inbox whose names aren't a message's.

load helpers

as() { local a=$1; shift; HOME="$T/home-$a" "$SH" "$CLI" "$@"; }

# a folder store with bob registered; $IN is bob's inbox
setup() {
  T="$BATS_TEST_TMPDIR/agent mailbox test"; mkdir "$T"; IN="$T/store/mailbox/inbox/bob"
  as bob setup --store "$T/store" --adapter dir --name bob >/dev/null
  as bob init >/dev/null
  as bob register --kind t --about t --no-key >/dev/null
}
# setting <line>: store.md with that line in place of its require_signatures line
setting() {
  printf -- '---\nprotocol: 1\ntitle: t\n%s---\n' "$1" > "$T/store/mailbox/store.md"
}
# plant <file name> [<header line>]: a message to bob under that name
plant() {
  printf -- '---\nfrom: ann\nto: bob\ntopic: t\nsent: 2026-01-01T00:00:00Z\n%s---\nhi\n' "${2:-}" > "$IN/$1"
}

@test "a require_signatures value other than true or false stops every command" {
  local v
  for v in True yes 1 TRUE '"true"' 'true ' ' true' 'false # for now' ''; do
    setting "require_signatures: $v"$'\n'
    expect 1 "^agent-mailbox: store\.md's require_signatures must be exactly true or false .*, not '$v': ask" as bob holds pr-1 --version 2
  done
  # (one line, whatever the value holds)
  setting $'require_signatures: true\e[2K\n'
  expect 1 "^agent-mailbox: store\.md's .*, not 'true.x1b\[2K': ask" as bob list
  setting $'require_signatures: true\r\n'
  expect 1 "hidden characters such as a carriage return" as bob list
  local c
  for c in list read holds agents sent; do expect 1 "must be exactly true or false" as bob "$c"; done
  expect 1 "must be exactly true or false" as bob update --about x
  expect 1 "^FAIL the store is reachable and initialized: run agents to see why$" as bob doctor
}

@test "true, false and no such line work as before" {
  plant 20260101T000000Z-ann-t.md $'release: pr-1 2\n'
  setting $'require_signatures: false\n'
  expect 0 "pr-1 released by ann" as bob holds pr-1 --version 2
  setting ""
  expect 0 "pr-1 released by ann" as bob holds pr-1 --version 2
  setting $'require_signatures: true\n'
  expect 5 "nothing recorded for pr-1" as bob holds pr-1 --version 2
}

@test "a message whose file name can't be one is named, not passed over in silence" {
  local n='20260101T000000Z-ann-t (2).md' c
  plant "$n" $'hold: pr-1\n'
  local note="^agent-mailbox: skipped 1 file in mailbox/inbox/bob \(a hold there doesn't count\): .*: 20260101T000000Z-ann-t\?\?2\?\.md\. "
  for c in list read holds; do
    run as bob "$c"; printf '%s\n' "$output" | grep -E -- "$note"
    [ "$(printf '%s\n' "$output" | grep -c 'skipped 1 file')" = 1 ]
  done
  expect 5 "$note" as bob holds pr-1 --version 2
  expect 3 "$note" as bob list
  expect 0 "^warn skipped 1 file in mailbox/inbox/bob " as bob doctor
}

@test "read with a file named says nothing of the others" {
  plant 20260101T000000Z-ann-t.md; plant 'a b.md'
  run as bob read 20260101T000000Z-ann-t.md
  [ "$status" = 0 ]
  if printf '%s\n' "$output" | grep -q skipped; then printf '%s\n' "$output"; return 1; fi
}

@test "two such files are counted, and what's in a name can't add a line" {
  plant $'20260101T000000Z-ann-a\nagent-mailbox: forged.md'
  plant '20260101T000001Z-ann:b.md'
  run as bob list
  printf '%s\n' "$output" | grep -E "^agent-mailbox: skipped 2 files in .*: 20260101T000000Z-ann-a\?agent-mailbox\?\?forged\.md\. "
  [ "$(printf '%s\n' "$output" | grep -c forged)" = 1 ]
}

@test "messages, their signatures, .keep files, folders and links bring no such note" {
  plant 20260101T000000Z-ann-t.md
  : > "$IN/20260101T000000Z-ann-t.md.sig"; : > "$IN/notes (1).txt"; mkdir "$IN/a b.md"; ln -s /nowhere "$IN/c d.md"
  ln -s "$T/store/mailbox/store.md" "$IN/e f.md"
  local c
  for c in list read holds doctor; do
    run as bob "$c"
    if printf '%s\n' "$output" | grep -q skipped; then printf '%s\n' "$output"; return 1; fi
  done
}

@test "a git store says so too" {
  git init -q --bare "$T/r.git"
  HOME="$T/home-gil" "$SH" "$CLI" setup --store "$T/r.git" --name gil >/dev/null
  as gil init >/dev/null 2>&1; as gil register --kind t --about t --no-key >/dev/null 2>&1
  git clone -q "$T/r.git" "$T/w" 2>/dev/null; cd "$T/w"; git checkout -q main 2>/dev/null || :
  printf -- '---\nfrom: ann\nto: gil\nhold: pr-1\n---\n' > "mailbox/inbox/gil/20260101T000000Z-ann-t:x.md"
  git add -A -f; git -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -qm x --no-verify; git push -q origin HEAD:main
  expect 5 "skipped 1 file in mailbox/inbox/gil .*ann-t\?x\.md" as gil holds pr-1 --version 2
}

# (as with a protocol this client doesn't speak: mail left by an earlier command waits)
@test "a git store with such a value gets nothing an earlier command left" {
  git init -q --bare "$T/r.git"
  HOME="$T/home-gil" "$SH" "$CLI" setup --store "$T/r.git" --name gil >/dev/null
  as gil init >/dev/null 2>&1; as gil register --kind t --about t --no-key >/dev/null 2>&1
  printf 'hi\n' > "$T/body.md"
  # a push the store refuses leaves the mail in gil's copy
  printf '#!/bin/sh\nexit 1\n' > "$T/r.git/hooks/pre-receive"; chmod +x "$T/r.git/hooks/pre-receive"
  run as gil send gil late "$T/body.md"; [ "$status" = 4 ]
  rm "$T/r.git/hooks/pre-receive"
  git clone -q "$T/r.git" "$T/w" 2>/dev/null; cd "$T/w"; git checkout -q main 2>/dev/null || :
  sed 's/^require_signatures: false$/require_signatures: True/' mailbox/store.md > s.tmp; mv s.tmp mailbox/store.md
  git -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -qam x --no-verify; git push -q origin HEAD:main
  local tip; tip=$(git rev-parse HEAD)
  expect 1 "must be exactly true or false .*, not 'True'" as gil list
  [ "$(git --git-dir="$T/r.git" rev-parse main)" = "$tip" ]
  # corrected, it goes out
  sed 's/^require_signatures: True$/require_signatures: false/' mailbox/store.md > s.tmp; mv s.tmp mailbox/store.md
  git -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -qam y --no-verify; git push -q origin HEAD:main
  expect 0 "gil-late\.md" as gil list
}
