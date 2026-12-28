#!/usr/bin/env bats
# test/sessions.bats: cross-machine detection when two state folders write under the same agent name.
# Run with bats-core: `bats test/sessions.bats` (also picked up by `test/run.sh`'s bats section).

load helpers
BATS_NO_PARALLELIZE_WITHIN_FILE=true

setup_file() {
  T=$(workdir)
  STORE="$T/store.git"
  git init -q --bare -b main "$STORE"
  HOME_A="$T/home-a"
  HOME_B="$T/home-b"
  HOME_C="$T/home-c"
  mkdir -p "$HOME_A" "$HOME_B" "$HOME_C"
  printf 'hello\n' > "$T/msg.md"
  run_as "$HOME_A" setup --store "$STORE" --name alice
  run_as "$HOME_A" init
  run_as "$HOME_A" register --kind test --about a --no-key
  run_as "$HOME_A" --as bob register --kind test --about b --no-key
  run_as "$HOME_B" setup --store "$STORE" --name alice
  run_as "$HOME_C" setup --store "$STORE" --name alice
  export T STORE HOME_A HOME_B HOME_C
}

setup() {
  WATCH_PID=""
}

teardown() {
  if [ -n "${WATCH_PID:-}" ]; then
    kill "$WATCH_PID" 2>/dev/null || true
    wait "$WATCH_PID" 2>/dev/null || true
    WATCH_PID=""
  fi
}

run_as() {
  local h=$1; shift
  HOME="$h" "$SH" "$CLI" "$@"
}

state_of() {
  printf '%s/.local/state/agent-mailbox\n' "$1"
}

assert_file_lacks() {
  local pat=$1 file=$2
  if grep -Eq -- "$pat" "$file"; then
    printf 'unexpected match /%s/ in %s:\n' "$pat" "$file" >&2
    cat "$file" >&2
    return 1
  fi
}

assert_output_lacks() {
  local pat=$1
  if printf '%s\n' "$output" | grep -Eq -- "$pat"; then
    printf 'unexpected match /%s/ in output:\n%s\n' "$pat" "$output" >&2
    return 1
  fi
}

# the session id on the store's newest commit
last_sid() {
  git --git-dir="$1" log -n 1 --format=%B main | sed -n 's/^Agent-Mailbox-Session: //p'
}

wait_for() {
  local tries=$1; shift
  while [ "$tries" -gt 0 ]; do
    "$@" && return 0
    sleep 0.1
    tries=$((tries - 1))
  done
  return 1
}

plant_commit() {
  local store=$1 who=$2 ae=$3 cn=$4 ce=$5 cdate=$6 msg=$7 root=${8:-mailbox}
  local p="$T/plant.$$.$RANDOM"
  git clone -q --branch main "$store" "$p"
  mkdir -p "$p/$root/inbox/bob"
  # (named by the store's commit count, so each one adds a file: the same name again would leave nothing to commit)
  printf 'body\n' > "$p/$root/inbox/bob/note-$(git -C "$p" rev-list --count HEAD).txt"
  git -C "$p" add -A
  GIT_AUTHOR_NAME="$who" GIT_AUTHOR_EMAIL="$ae" \
    GIT_COMMITTER_NAME="$cn" GIT_COMMITTER_EMAIL="$ce" \
    GIT_AUTHOR_DATE="$cdate" GIT_COMMITTER_DATE="$cdate" \
    git -C "$p" commit -q -m "$msg"
  git -C "$p" push -q origin main
  rm -rf "$p"
}

plant_legacy_agent() {
  local store=$1 name=$2
  local p="$T/plant-agent.$$.$RANDOM"
  git clone -q --branch main "$store" "$p"
  mkdir -p "$p/mailbox/agents"
  cat > "$p/mailbox/agents/$name.md" <<EOF
---
name: $name
kind: test
about: legacy
status: active
---
EOF
  git -C "$p" add -A
  GIT_AUTHOR_NAME="$name" GIT_AUTHOR_EMAIL="$name@agent-mailbox.invalid" \
    GIT_COMMITTER_NAME="$name" GIT_COMMITTER_EMAIL="$name@agent-mailbox.invalid" \
    git -C "$p" commit -q -m "mailbox: $name registers"
  git -C "$p" push -q origin main
  rm -rf "$p"
}

@test "init commit is not stamped with Agent-Mailbox-Session" {
  local init_oid
  init_oid=$(git --git-dir="$STORE" rev-list --max-parents=0 main | head -n 1)
  [ "$(git --git-dir="$STORE" log -1 --format='%s' "$init_oid")" = "mailbox: init" ]
  if git --git-dir="$STORE" log -1 --format='%B' "$init_oid" | grep -q 'Agent-Mailbox-Session:'; then
    printf 'init commit unexpectedly carries Agent-Mailbox-Session\n' >&2
    return 1
  fi
}

@test "register, update, send, and consume stamp Agent-Mailbox-Session and preserve subject" {
  run_as "$HOME_A" update --about "updated-a"
  local sid bob_sid
  sid=$(last_sid "$STORE")
  printf '%s\n' "$sid" | grep -Eq '^[0-9a-f]{16}$'
  # register commit for alice carried the trailer (same state folder)
  local reg_subj reg_body
  reg_subj=$(git --git-dir="$STORE" log --grep='^mailbox: alice registers$' -n 1 --format='%s')
  reg_body=$(git --git-dir="$STORE" log --grep='^mailbox: alice registers$' -n 1 --format='%B')
  [ "$reg_subj" = "mailbox: alice registers" ]
  printf '%s\n' "$reg_body" | grep -qx "Agent-Mailbox-Session: $sid"
  # update commit
  [ "$(git --git-dir="$STORE" log -n 1 --format='%s')" = "mailbox: alice updates" ]
  printf '%s\n' "$(git --git-dir="$STORE" log -n 1 --format='%B')" | grep -qx "Agent-Mailbox-Session: $sid"
  # send commit (bob sends to alice, then alice consumes)
  run_as "$HOME_A" --as bob send alice hello-sess "$T/msg.md"
  [ "$(git --git-dir="$STORE" log -n 1 --format='%s')" = "mail(to-alice): hello-sess" ]
  # (another name in the same state folder has another id, so the store doesn't show that they share it)
  bob_sid=$(last_sid "$STORE")
  printf '%s\n' "$bob_sid" | grep -Eq '^[0-9a-f]{16}$'
  [ "$bob_sid" != "$sid" ]
  local mfile
  mfile=$(run_as "$HOME_A" list | head -n 1)
  run_as "$HOME_A" consume "$mfile"
  [ "$(git --git-dir="$STORE" log -n 1 --format='%s' | sed 's/ *$//')" = "mail(to-alice): consumed $(basename "$mfile" .md)" ]
  printf '%s\n' "$(git --git-dir="$STORE" log -n 1 --format='%B')" | grep -qx "Agent-Mailbox-Session: $sid"
}

@test "a session id differs from store to store, and none shows the id kept in the state folder" {
  local s="$T/second.git" here there
  git init -q --bare -b main "$s"
  run_as "$HOME_A" update --about "updated-again"
  here=$(last_sid "$STORE")
  AGENT_MAILBOX_STORE="$s" run_as "$HOME_A" init
  AGENT_MAILBOX_STORE="$s" run_as "$HOME_A" register --kind test --about a --no-key
  there=$(last_sid "$s")
  [ -n "$here" ]
  [ -n "$there" ]
  [ "$here" != "$there" ]
  run cat "$(state_of "$HOME_A")/session-id"
  [ "$status" -eq 0 ]
  [ -n "$output" ]
  [ "$output" != "$here" ]
  [ "$output" != "$there" ]
}

@test "same state folder produces no warning in doctor or watch (including when watch starts before session-id exists)" {
  local s="$T/fresh.git" h="$T/home-fresh"
  git init -q --bare -b main "$s"
  mkdir -p "$h"
  run_as "$h" setup --store "$s" --name fresh
  run_as "$h" init
  # Register fresh with no session-id trailer (simulating an upgraded CLI / legacy record)
  plant_legacy_agent "$s" fresh
  [ ! -e "$(state_of "$h")/session-id" ]
  local wout="$T/fresh-watch.out"
  HOME="$h" "$SH" "$CLI" watch 1 300 >"$wout" 2>&1 3>&- &
  WATCH_PID=$!
  wait_for 300 test -f "$(state_of "$h")/run/fresh.pid"
  # Now commit from the SAME state folder while watch is running (creates session-id live)
  run_as "$h" update --about "fresh-2"
  local sid
  sid=$(last_sid "$s")
  printf '%s\n' "$sid" | grep -Eq '^[0-9a-f]{16}$'
  # (mail ends the watch, however long the commands above took)
  run_as "$h" send fresh done "$T/msg.md"
  local rc=0
  wait "$WATCH_PID" || rc=$?
  WATCH_PID=""
  [ "$rc" -eq 0 ]
  grep -qx 'mail for fresh:' "$wout"
  assert_file_lacks 'another session for' "$wout"
  # And doctor also emits no warning for its own session
  expect 0 'ok   fresh is registered and active' run_as "$h" doctor
  assert_output_lacks 'another session for'
}

@test "taking over from a session that has stopped warns in neither doctor nor watch" {
  run_as "$HOME_A" update --about "from-a, then stopped"
  # (the new session's state folder has an id already, from writing under another name)
  run_as "$HOME_C" --as bob update --about "bob-from-c"
  # before the new session has written, and after
  local n
  for n in 1 2; do
    expect 0 'ok   alice is registered and active' run_as "$HOME_C" doctor
    assert_output_lacks 'another session for'
    expect 2 'no mail for alice' run_as "$HOME_C" watch 1 2
    assert_output_lacks 'another session for'
    run_as "$HOME_C" update --about "from-c"
  done
  # the old one, if it's still running after all, hears of it
  expect 0 'warn another session for alice wrote to this store' run_as "$HOME_A" doctor
}

@test "a session that last wrote long ago still hears of another one" {
  local s="$T/idle.git" h="$T/idle-h" p="$T/idle-p" old
  git init -q --bare -b main "$s"
  mkdir -p "$h"
  run_as "$h" setup --store "$s" --name alice
  run_as "$h" init
  run_as "$h" register --kind test --about alice --no-key
  # (its own commit, moved back three hours, past the ones looked at first)
  old="@$(($(date +%s) - 10800)) +0000"
  git clone -q --branch main "$s" "$p"
  GIT_AUTHOR_NAME=alice GIT_AUTHOR_EMAIL=alice@agent-mailbox.invalid GIT_COMMITTER_NAME=alice \
    GIT_COMMITTER_EMAIL=alice@agent-mailbox.invalid GIT_COMMITTER_DATE="$old" git -C "$p" commit -q --amend --no-edit --reset-author --date "$old"
  git -C "$p" push -q --force origin main
  plant_commit "$s" alice alice@agent-mailbox.invalid alice alice@agent-mailbox.invalid "@$(date +%s) +0000" "$(printf 'other\n\nAgent-Mailbox-Session: deadbeef01234567')"
  expect 0 'warn another session for alice wrote to this store .*session deadbeef01234567' run_as "$h" doctor
}

@test "second state folder warns in doctor (exit 0) and watch startup (normal exit 2 and 0)" {
  run_as "$HOME_B" update --about "from-b"
  run_as "$HOME_A" update --about "from-a"
  local sid_a
  sid_a=$(last_sid "$STORE")
  expect 0 "warn another session for alice wrote to this store .* ago, after this one last did \\(session $sid_a\\); only one live session may use a name: stop one of them" run_as "$HOME_B" doctor
  expect 2 "watch: another session for alice wrote to this store .* ago, after this one last did \\(session $sid_a\\); only one live session may use a name: stop one of them" run_as "$HOME_B" watch 1 2
  # Delivery still works normally with warning on stderr and mail list on stdout
  run_as "$HOME_A" --as bob send alice wake-b "$T/msg.md"
  local out_b="$T/b.stdout" err_b="$T/b.stderr" rc=0
  HOME="$HOME_B" "$SH" "$CLI" watch 1 2 >"$out_b" 2>"$err_b" || rc=$?
  [ "$rc" -eq 0 ]
  grep -q "session $sid_a" "$err_b"
  grep -q '^mail for alice:' "$out_b"
  local mfile
  mfile=$(run_as "$HOME_B" list | head -n 1)
  run_as "$HOME_B" consume "$mfile"
}

@test "watch names each other session that wrote during it once, as it ends" {
  local s="$T/mid.git" ca="$T/carol-a" cb="$T/carol-b" cc="$T/carol-c"
  git init -q --bare -b main "$s"
  mkdir -p "$ca" "$cb" "$cc"
  run_as "$ca" setup --store "$s" --name carol
  run_as "$ca" init
  run_as "$cb" setup --store "$s" --name carol
  run_as "$cc" setup --store "$s" --name carol
  # cb registers carol first so startup has no warning
  run_as "$cb" register --kind test --about carol --no-key
  run_as "$cb" --as bob register --kind test --about b --no-key
  local sid_b
  sid_b=$(git --git-dir="$s" log --grep='^mailbox: carol registers$' -n 1 --format=%B main | sed -n 's/^Agent-Mailbox-Session: //p')
  local wout="$T/mid-watch.out"
  HOME="$cb" "$SH" "$CLI" watch 1 300 >"$wout" 2>&1 3>&- &
  WATCH_PID=$!
  wait_for 300 test -f "$(state_of "$cb")/run/carol.pid"
  # carol-a commits twice (update + send to bob)
  run_as "$ca" update --about "carol-a-1"
  local sid_a
  sid_a=$(last_sid "$s")
  [ "$sid_a" != "$sid_b" ]
  run_as "$ca" send bob ping-from-a "$T/msg.md"
  # carol-c also commits while watch is running
  run_as "$cc" update --about "carol-c-1"
  local sid_c
  sid_c=$(last_sid "$s")
  # (mail ends the watch, however long the commands above took; the warnings come before its list)
  run_as "$cb" --as bob send carol done "$T/msg.md"
  local rc=0
  wait "$WATCH_PID" || rc=$?
  WATCH_PID=""
  [ "$rc" -eq 0 ]
  [ "$(sed -n '/^mail for carol:$/,$p' "$wout" | grep -c .)" -eq 2 ]
  [ "$(grep -c "session $sid_a" "$wout")" -eq 1 ]
  [ "$(grep -c "session $sid_c" "$wout")" -eq 1 ]
  assert_file_lacks "session $sid_b" "$wout"
}

@test "a consume by another session is a write watch tells of" {
  local s="$T/cons.git" ha="$T/cons-a" hb="$T/cons-b"
  git init -q --bare -b main "$s"
  mkdir -p "$ha" "$hb"
  run_as "$ha" setup --store "$s" --name dave
  run_as "$ha" init
  run_as "$hb" setup --store "$s" --name dave
  run_as "$hb" register --kind test --about dave --no-key
  run_as "$hb" --as bob register --kind test --about b --no-key
  # Send a message to dave and mark it `later` in hb so hb's watch stays running
  run_as "$hb" --as bob send dave wait-for-consume "$T/msg.md"
  local mfile
  mfile=$(run_as "$hb" list | head -n 1)
  run_as "$hb" later "$mfile"
  local wout="$T/cons-watch.out"
  HOME="$hb" "$SH" "$CLI" watch 1 300 >"$wout" 2>&1 3>&- &
  WATCH_PID=$!
  wait_for 300 test -f "$(state_of "$hb")/run/dave.pid"
  run_as "$ha" consume "$mfile"
  local sid_a
  sid_a=$(last_sid "$s")
  # (mail ends the watch, however long the commands above took)
  run_as "$hb" --as bob send dave done "$T/msg.md"
  local rc=0
  wait "$WATCH_PID" || rc=$?
  WATCH_PID=""
  [ "$rc" -eq 0 ]
  [ "$(grep -c "session $sid_a" "$wout")" -eq 1 ]
}

@test "window boundaries, identity checks, trailer format, and root scoping prevent false positives" {
  local s="$T/neg.git" h="$T/neg-h"
  git init -q --bare -b main "$s"
  mkdir -p "$h"
  run_as "$h" setup --store "$s" --name alice
  run_as "$h" init
  run_as "$h" register --kind test --about alice --no-key
  local now
  now=$(date +%s)
  # (minutes from the edges, and taken again where time passing would cross one, so a slow machine changes nothing)
  local old_t=$((now - 3900))
  local fut_t=$((now + 900))
  # 1. Outside 1-hour lookback
  plant_commit "$s" alice alice@agent-mailbox.invalid alice alice@agent-mailbox.invalid "@$old_t +0000" "$(printf 'old\n\nAgent-Mailbox-Session: 1111111111111111')"
  # 2. Outside +5 min future skew cap
  plant_commit "$s" alice alice@agent-mailbox.invalid alice alice@agent-mailbox.invalid "@$fut_t +0000" "$(printf 'future\n\nAgent-Mailbox-Session: 2222222222222222')"
  # 3. Another agent (bob)
  plant_commit "$s" bob bob@agent-mailbox.invalid bob bob@agent-mailbox.invalid "@$now +0000" "$(printf 'bob\n\nAgent-Mailbox-Session: 3333333333333333')"
  # 4. No trailer (legacy CLI / manual commit)
  plant_commit "$s" alice alice@agent-mailbox.invalid alice alice@agent-mailbox.invalid "@$now +0000" "manual commit without trailer"
  # 5. Wrong committer email
  plant_commit "$s" alice alice@agent-mailbox.invalid alice evil@example.invalid "@$now +0000" "$(printf 'badcommitter\n\nAgent-Mailbox-Session: 4444444444444444')"
  # 6. Wrong author name
  plant_commit "$s" mallory alice@agent-mailbox.invalid alice alice@agent-mailbox.invalid "@$now +0000" "$(printf 'badauthor\n\nAgent-Mailbox-Session: 5555555555555555')"
  # 7. Subject line spoof (no blank line before trailer)
  plant_commit "$s" alice alice@agent-mailbox.invalid alice alice@agent-mailbox.invalid "@$now +0000" "Agent-Mailbox-Session: 6666666666666666"
  # 8. Body prose spoof (non-trailer line after it in last paragraph)
  plant_commit "$s" alice alice@agent-mailbox.invalid alice alice@agent-mailbox.invalid "@$now +0000" "$(printf 'prose\n\nAgent-Mailbox-Session: 7777777777777777\nnot a trailer')"
  # 9. Body prose in earlier paragraph
  plant_commit "$s" alice alice@agent-mailbox.invalid alice alice@agent-mailbox.invalid "@$now +0000" "$(printf 'prose\n\nAgent-Mailbox-Session: 8888888888888888\n\nSigned-off-by: someone')"
  # 10. Malformed/uppercase/short/escape trailer
  plant_commit "$s" alice alice@agent-mailbox.invalid alice alice@agent-mailbox.invalid "@$now +0000" "$(printf 'badhex\n\nAgent-Mailbox-Session: ABCDEF0123456789')"
  plant_commit "$s" alice alice@agent-mailbox.invalid alice alice@agent-mailbox.invalid "@$now +0000" "$(printf 'esc\n\nAgent-Mailbox-Session: 0123456789abcd\033[31m')"
  # 11. Different --root mailbox on same branch (including prefix-colliding mailbox-2)
  plant_commit "$s" alice alice@agent-mailbox.invalid alice alice@agent-mailbox.invalid "@$now +0000" "$(printf 'otherroot\n\nAgent-Mailbox-Session: 9999999999999999')" "other-box"
  plant_commit "$s" alice alice@agent-mailbox.invalid alice alice@agent-mailbox.invalid "@$now +0000" "$(printf 'prefixroot\n\nAgent-Mailbox-Session: aaaaaaaaaaaaaaaa')" "mailbox-2"
  # 12. Leading-whitespace first line in final paragraph
  plant_commit "$s" alice alice@agent-mailbox.invalid alice alice@agent-mailbox.invalid "@$now +0000" "$(printf 'wslead\n\n indented\nAgent-Mailbox-Session: bbbbbbbbbbbbbbbb')"
  # 13. Valid trailer followed by malformed duplicate in same paragraph
  plant_commit "$s" alice alice@agent-mailbox.invalid alice alice@agent-mailbox.invalid "@$now +0000" "$(printf 'dupbad\n\nAgent-Mailbox-Session: cccccccccccccccc\nAgent-Mailbox-Session: INVALID')"
  # Confirm all 15 planted commits actually landed in neg.git (init + register + 15 = 17)
  [ "$(git --git-dir="$s" rev-list --count main)" -eq 17 ]

  expect 0 'ok   alice is registered and active' run_as "$h" doctor
  assert_output_lacks 'another session for'
  expect 2 'no mail for alice' run_as "$h" watch 1 2
  assert_output_lacks 'another session for'

  # Positive controls: inside the lower and upper window bounds DO warn
  now=$(date +%s)
  local in_old=$((now - 3000))
  local in_fut=$((now + 200))
  plant_commit "$s" alice alice@agent-mailbox.invalid alice alice@agent-mailbox.invalid "@$in_old +0000" "$(printf 'in-old\n\nAgent-Mailbox-Session: deadbeef01234567')"
  plant_commit "$s" alice alice@agent-mailbox.invalid alice alice@agent-mailbox.invalid "@$in_fut +0000" "$(printf 'in-fut\n\nAgent-Mailbox-Session: feedface89abcdef')"
  expect 0 'warn another session for alice wrote to this store .* \(session deadbeef01234567\)' run_as "$h" doctor
  printf '%s\n' "$output" | grep -Eq 'warn another session for alice wrote to this store .* \(session feedface89abcdef\)'
}

@test "a watch that can't go on doesn't mention another session, so the same failure reads the same" {
  local s="$T/fail.git" ha="$T/fail-a" p="$T/fail-p" first
  git init -q --bare -b main "$s"
  mkdir -p "$ha"
  run_as "$ha" setup --store "$s" --name ivan
  run_as "$ha" init
  run_as "$ha" register --kind test --about a --no-key
  git clone -q --branch main "$s" "$p"
  rm -rf "$p/mailbox/inbox/ivan"
  echo x > "$p/mailbox/inbox/ivan"
  git -C "$p" add -A
  git -C "$p" -c user.name=t -c user.email=t@t.invalid commit -q -m broken
  git -C "$p" push -q origin main
  run run_as "$ha" watch 1 2
  [ "$status" -eq 1 ]
  first=$output
  plant_commit "$s" ivan ivan@agent-mailbox.invalid ivan ivan@agent-mailbox.invalid "@$(date +%s) +0000" "$(printf 'other\n\nAgent-Mailbox-Session: deadbeef01234567')"
  run run_as "$ha" doctor
  printf '%s\n' "$output" | grep -q 'warn another session for ivan wrote to this store .*deadbeef01234567'
  run run_as "$ha" watch 1 2
  [ "$status" -eq 1 ]
  [ "$output" = "$first" ]
}

@test "a watch that stops after 10 tries in a row doesn't mention another session" {
  local s="$T/tries.git" ha="$T/tries-a" bin="$T/tries-bin"
  git init -q --bare -b main "$s"
  mkdir -p "$ha" "$bin"
  run_as "$ha" setup --store "$s" --name ivan
  run_as "$ha" init
  run_as "$ha" register --kind test --about a --no-key
  plant_commit "$s" ivan ivan@agent-mailbox.invalid ivan ivan@agent-mailbox.invalid "@$(date +%s) +0000" "$(printf 'other\n\nAgent-Mailbox-Session: deadbeef01234567')"
  run run_as "$ha" doctor
  printf '%s\n' "$output" | grep -q 'warn another session for ivan wrote to this store .*deadbeef01234567'
  # (the store goes away once the watch has started: its first sleep moves it, and each returns at once)
  printf '#!/bin/sh\n[ ! -d "%s" ] || mv "%s" "%s.gone"\n' "$s" "$s" "$s" > "$bin/sleep"
  chmod +x "$bin/sleep"
  PATH="$bin:$PATH" "$SH" -c 'sleep 0'
  [ ! -d "$s" ] || skip "$SH runs its own sleep, not the one on PATH"
  mv "$s.gone" "$s"
  PATH="$bin:$PATH" run run_as "$ha" watch 1 60
  [ "$status" -eq 1 ]
  printf '%s\n' "$output" | grep -q '(10 tries in a row)'
  assert_output_lacks deadbeef01234567
}

@test "a mailbox at the store's root hears of another session, and not of itself" {
  local s="$T/top.git" ha="$T/top-a" hb="$T/top-b" sid
  git init -q --bare -b main "$s"
  mkdir -p "$ha" "$hb"
  run_as "$ha" setup --store "$s" --root . --name heidi
  run_as "$ha" init
  run_as "$ha" register --kind test --about a --no-key
  expect 0 'ok   heidi is registered and active' run_as "$ha" doctor
  assert_output_lacks 'another session for'
  run_as "$hb" setup --store "$s" --root . --name heidi
  run_as "$hb" update --about b
  sid=$(last_sid "$s")
  expect 0 "warn another session for heidi wrote to this store .*session $sid" run_as "$ha" doctor
}

@test "symlink at session-id is never followed or overwritten" {
  local s="$T/sym.git" h="$T/sym-h" target="$T/sym-target"
  git init -q --bare -b main "$s"
  mkdir -p "$h" "$(state_of "$h")"
  printf 'DO-NOT-TOUCH\n' > "$target"
  ln -s "$target" "$(state_of "$h")/session-id"
  run_as "$h" setup --store "$s" --name eve
  run_as "$h" init
  run_as "$h" register --kind test --about eve --no-key
  [ -L "$(state_of "$h")/session-id" ]
  [ "$(cat "$target")" = "DO-NOT-TOUCH" ]
  if git --git-dir="$s" log -n 1 --format='%B' | grep -q 'Agent-Mailbox-Session:'; then
    printf 'unexpected trailer written despite symlink at session-id\n' >&2
    return 1
  fi
}

@test "doctor on a read-only state folder still hears of another session, and creates no session-id" {
  local s="$T/ro.git" ha="$T/ro-a" hb="$T/ro-b" sid_a ro_state
  git init -q --bare -b main "$s"
  mkdir -p "$ha" "$hb"
  run_as "$ha" setup --store "$s" --name frank
  run_as "$ha" init
  run_as "$ha" register --kind test --about frank --no-key
  run_as "$hb" setup --store "$s" --name frank
  run_as "$hb" update --about "frank-b"
  run_as "$ha" update --about "frank-a"
  sid_a=$(last_sid "$s")
  ro_state=$(state_of "$hb")
  chmod a-w "$ro_state"
  run env HOME="$hb" "$SH" "$CLI" doctor
  chmod u+w "$ro_state"
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -q "session $sid_a"
  rm -f "$ro_state/session-id"
  expect 0 'ok   frank is registered and active' run_as "$hb" doctor
  [ ! -e "$ro_state/session-id" ]
}

@test "dir adapter works cleanly with no cross-machine warning" {
  local d="$T/dir-store" h="$T/dir-h"
  mkdir -p "$d" "$h"
  run_as "$h" setup --store "$d" --adapter dir --name grace
  run_as "$h" init
  run_as "$h" register --kind test --about grace --no-key
  expect 0 'ok   grace is registered and active' run_as "$h" doctor
  assert_output_lacks 'another session for'
  expect 2 'no mail for grace' run_as "$h" watch 1 2
  assert_output_lacks 'another session for'
}
