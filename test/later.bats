#!/usr/bin/env bats
# Deferring mail locally with `later`: marking, listing, watch skipping, --undo, consume/reply clearing, stale pruning,
# and own-inbox path validation.

load helpers

as() { local ad=$1 a=$2; shift 2
  HOME="$T/home-$ad-$a" AGENT_MAILBOX_NAME= "$SH" "$CLI" "$@"; }

sent_id() { printf '%s\n' "$1" | sed -n 's/^sent .*\///p' | head -n 1; }

setup_file() {
  export BATS_NO_PARALLELIZE_WITHIN_FILE=true
  export T; T=$(workdir)
  git init -q --bare "$T/git.git"
  git --git-dir="$T/git.git" symbolic-ref HEAD refs/heads/main
  for ad in dir git; do
    local st="$T/dir"; [ "$ad" = dir ] || st="$T/git.git"
    for a in alice bob carol; do
      as "$ad" "$a" setup --store "$st" --adapter "$ad" --name "$a" >/dev/null
    done
    as "$ad" alice init >/dev/null
    for a in alice bob carol; do
      as "$ad" "$a" register --kind test --about "agent $a" --no-key >/dev/null
    done
  done
  printf 'body\n' > "$T/body.md"
}

teardown() {
  # on a passing (or skipped) test, the test cleaned up its mail and state; on a failure, restore permissions, clear
  # leaked later marks/dirs, and drain any leaked mail from the shared stores so one failure never cascades
  [ -z "${BATS_TEST_COMPLETED:-}" ] && [ -z "${BATS_TEST_SKIPPED:-}" ] || return 0
  [ -z "${wp:-}" ] || { kill "$wp" 2>/dev/null || true; wait "$wp" 2>/dev/null || true; wp=""; }
  local ad a ids f ld
  local -a files
  for ad in dir git; do
    for a in alice bob carol; do
      ld="$T/home-$ad-$a/.local/state/agent-mailbox/later"
      if [ -d "$ld" ]; then
        chmod -R u+rwX "$ld" 2>/dev/null || true
        find "$ld" -type f -exec rm -f -- {} + 2>/dev/null || true
        find "$ld" -depth -mindepth 1 -type d -exec rmdir -- {} + 2>/dev/null || true
      fi
      ids=$(as "$ad" "$a" list 2>/dev/null) || continue
      files=()
      while IFS= read -r f; do [ -n "$f" ] && files+=("$f"); done <<< "$ids"
      [ "${#files[@]}" -eq 0 ] || as "$ad" "$a" consume -- "${files[@]}" >/dev/null 2>&1 || true
    done
  done
}

@test "later with no marks exits 3, and marking leaves the git store untouched" {
  for ad in dir git; do
    expect 3 "no mail marked for later for bob" as "$ad" bob later
    run as "$ad" alice send bob m1 "$T/body.md"; [ "$status" -eq 0 ]
    id=$(sent_id "$output")
    local tip_before=""
    [ "$ad" != git ] || tip_before=$(git --git-dir="$T/git.git" rev-parse refs/heads/main)
    expect 0 "$id" as "$ad" bob later "$id"
    if [ "$ad" = git ]; then
      [ "$(git --git-dir="$T/git.git" rev-parse refs/heads/main)" = "$tip_before" ] ||
        { echo "later changed the git store" >&2; return 1; }
    fi
    expect 0 "^mailbox/inbox/bob/$id$" as "$ad" bob later
    as "$ad" bob consume "$id" >/dev/null
  done
}

@test "list still shows deferred messages as plain paths, and list --long marks them later" {
  run as dir alice send bob keep1 "$T/body.md"; id1=$(sent_id "$output")
  run as dir alice send bob keep2 "$T/body.md"; id2=$(sent_id "$output")
  expect 0 "$id1" as dir bob later "mailbox/inbox/bob/$id1"
  run as dir bob list
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'mailbox/inbox/bob/%s\nmailbox/inbox/bob/%s\n' "$id1" "$id2")" ] ||
    { printf 'list got:\n%s\n' "$output" >&2; return 1; }
  run as dir bob list --long
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -Eq "^mailbox/inbox/bob/$id1 from alice topic keep1 age [^ ]+ later$" ||
    { printf 'list --long got:\n%s\n' "$output" >&2; return 1; }
  printf '%s\n' "$output" | grep -Eq "^mailbox/inbox/bob/$id2 from alice topic keep2 age [^ ]+$" ||
    { printf 'list --long unmarked got:\n%s\n' "$output" >&2; return 1; }
  as dir bob consume "$id1" "$id2" >/dev/null
}

@test "watch skips marked messages (plain and --also), new mail still wakes, and --undo restores the wake" {
  for ad in dir git; do
    run as "$ad" alice send bob defer1 "$T/body.md"; id1=$(sent_id "$output")
    expect 0 "$id1" as "$ad" bob later "./mailbox/inbox/bob/$id1"
    expect 2 "^no mail for bob after 1s$" as "$ad" bob watch 1 1
    expect 2 "^no mail for bob after 1s$" as "$ad" bob watch 1 1 --also
    # new unmarked mail still wakes watch, listing only the new message
    run as "$ad" alice send bob fresh1 "$T/body.md"; id2=$(sent_id "$output")
    run as "$ad" bob watch 1 2
    [ "$status" -eq 0 ]
    printf '%s\n' "$output" | grep -q "mailbox/inbox/bob/$id2" || { printf 'watch missed fresh mail:\n%s\n' "$output" >&2; return 1; }
    ! printf '%s\n' "$output" | grep -q "$id1" || { printf 'watch reported deferred mail:\n%s\n' "$output" >&2; return 1; }
    as "$ad" bob consume "$id2" >/dev/null
    # --undo wakes an already-running plain watch (no --except for it) with no store change, and restores list/watch
    # started directly, not through `as`: then $! is the watch itself (the teardown's kill reaches it) and 3>&- closes
    # bats' fd 3 in it (a function call run in the background keeps a copy)
    rm -f "$T/home-$ad-bob/.local/state/agent-mailbox/run"/bob@*.health
    HOME="$T/home-$ad-bob" AGENT_MAILBOX_NAME= "$SH" "$CLI" watch 1 15 > "$T/watch-$ad.out" 2>&1 3>&- &
    wp=$!
    local waited=0 ready="" hf
    while [ "$waited" -lt 150 ]; do
      for hf in "$T/home-$ad-bob/.local/state/agent-mailbox/run"/bob@*.health; do
        [ -f "$hf" ] || continue
        if grep -qx "pid $wp" "$hf" 2>/dev/null && grep -Eq '^last_ok [1-9][0-9]*$' "$hf" 2>/dev/null; then
          ready=1; break
        fi
      done
      [ -n "$ready" ] && break
      sleep 0.1
      waited=$((waited + 1))
    done
    [ -n "$ready" ] || { printf 'watch %s never finished its first check (%s)\n' "$wp" "$ad" >&2; return 1; }
    expect 0 "$id1" as "$ad" bob later --undo "$id1"
    wrc=0; wait "$wp" || wrc=$?; wp=""
    [ "$wrc" -eq 0 ] && grep -q "mailbox/inbox/bob/$id1" "$T/watch-$ad.out" ||
      { printf 'running watch after undo (rc=%s):\n%s\n' "$wrc" "$(cat "$T/watch-$ad.out")" >&2; return 1; }
    expect 3 "no mail marked for later for bob" as "$ad" bob later
    run as "$ad" bob list
    [ "$status" -eq 0 ] && [ "$output" = "mailbox/inbox/bob/$id1" ] || { printf 'list after undo:\n%s\n' "$output" >&2; return 1; }
    expect 0 "mailbox/inbox/bob/$id1" as "$ad" bob watch 1 2
    as "$ad" bob consume "$id1" >/dev/null
  done
}

# marks <ad> <agent>: the agent's marks file, as written (no list or later call, which would prune it)
marks() { local f; f=$(find "$T/home-$1-$2/.local/state/agent-mailbox/later" -type f ! -name '.*' 2>/dev/null)
  [ -z "$f" ] || cat "$f"; }

@test "consume, send --consume, and reply clear only their own mark, and stale marks drop on next list or later" {
  # a second marked message stays marked each time, so a command that dropped every mark would fail too
  run as dir alice send bob stay "$T/body.md"; ids=$(sent_id "$output")
  as dir bob later "$ids" >/dev/null

  # consume clears its mark
  run as dir alice send bob c1 "$T/body.md"; id1=$(sent_id "$output")
  as dir bob later "$id1" >/dev/null
  as dir bob consume "$id1" >/dev/null
  [ "$(marks dir bob)" = "$ids" ] || { printf 'marks after consume:\n%s\n' "$(marks dir bob)" >&2; return 1; }

  # send --consume clears its mark
  run as dir alice send bob c2 "$T/body.md"; id2=$(sent_id "$output")
  as dir bob later "$id2" >/dev/null
  as dir bob send alice re-c2 "$T/body.md" --consume "$id2" >/dev/null
  [ "$(marks dir bob)" = "$ids" ] || { printf 'marks after send --consume:\n%s\n' "$(marks dir bob)" >&2; return 1; }
  as dir alice consume "$(as dir alice list)" >/dev/null

  # reply clears its mark
  run as dir alice send bob c3 "$T/body.md"; id3=$(sent_id "$output")
  as dir bob later "$id3" >/dev/null
  as dir bob reply "$id3" "$T/body.md" >/dev/null
  [ "$(marks dir bob)" = "$ids" ] || { printf 'marks after reply:\n%s\n' "$(marks dir bob)" >&2; return 1; }
  as dir alice consume "$(as dir alice list)" >/dev/null
  as dir bob consume "$ids" >/dev/null
  [ -z "$(marks dir bob)" ] || { printf 'marks after the last consume:\n%s\n' "$(marks dir bob)" >&2; return 1; }

  # externally removed file's stale mark is dropped on next list / later
  run as dir alice send bob c4 "$T/body.md"; id4=$(sent_id "$output")
  as dir bob later "$id4" >/dev/null
  rm -f "$T/dir/mailbox/inbox/bob/$id4"
  expect 3 "no mail for bob" as dir bob list
  expect 3 "no mail marked for later for bob" as dir bob later
  [ -z "$(find "$T/home-dir-bob/.local/state/agent-mailbox/later" -type f 2>/dev/null)" ] ||
    { echo "stale later state file remained after pruning" >&2; return 1; }
}

@test "a marks file that can't be read is left alone: later stops, list and consume keep it" {
  [ "$(id -u)" != 0 ] || skip "root reads any file"
  run as dir alice send bob u1 "$T/body.md"; id1=$(sent_id "$output")
  run as dir alice send bob u2 "$T/body.md"; id2=$(sent_id "$output")
  as dir bob later "$id1" "$id2" >/dev/null
  local f; f=$(find "$T/home-dir-bob/.local/state/agent-mailbox/later" -type f ! -name '.*')
  chmod 000 "$f"
  expect 1 "can't read" as dir bob later
  expect 1 "can't read" as dir bob later "$id1"
  expect 1 "can't read" as dir bob later --undo "$id1"
  run as dir bob list; [ "$status" -eq 0 ]
  as dir bob consume "$id1" >/dev/null
  chmod 600 "$f"
  [ "$(cat "$f")" = "$(printf '%s\n%s\n' "$id1" "$id2" | LC_ALL=C sort)" ] ||
    { printf 'marks file changed:\n%s\n' "$(cat "$f")" >&2; return 1; }
  as dir bob consume "$id2" >/dev/null
  expect 3 "no mail marked for later for bob" as dir bob later
}

@test "a marks file edited by hand (a blank or stray last line) still reads" {
  run as dir alice send bob h1 "$T/body.md"; id1=$(sent_id "$output")
  run as dir alice send bob h2 "$T/body.md"; id2=$(sent_id "$output")
  as dir bob later "$id1" >/dev/null
  local f; f=$(find "$T/home-dir-bob/.local/state/agent-mailbox/later" -type f ! -name '.*')
  for tail in '' 'not a message name'; do
    printf '%s\n' "$tail" >> "$f"
    expect 0 "^mailbox/inbox/bob/$id1$" as dir bob later
    expect 0 "marked for later: $id2" as dir bob later "$id2"
    expect 0 "unmarked $id2" as dir bob later --undo "$id2"
  done
  as dir bob consume "$id1" "$id2" >/dev/null
  expect 3 "no mail marked for later for bob" as dir bob later
}

@test "--undo leaves a name that wasn't marked in the session's wake list" {
  run as dir alice send bob w1 "$T/body.md"; id1=$(sent_id "$output")
  run as dir alice send bob w2 "$T/body.md"; id2=$(sent_id "$output")
  as dir bob later "$id1" >/dev/null
  local sid; sid=$(basename "$(find "$T/home-dir-bob/.local/state/agent-mailbox/later" -mindepth 1 -maxdepth 1 -type d)")
  local wd="$T/home-dir-bob/.local/state/agent-mailbox/rewake/bob/sess-w@$sid"
  mkdir -p "$wd"; printf '%s\n%s\n' "$id1" "$id2" > "$wd/woke"
  run env AGENT_MAILBOX_SESSION=sess-w HOME="$T/home-dir-bob" AGENT_MAILBOX_NAME= "$SH" "$CLI" later --undo "$id1" "$id2"
  [ "$status" -eq 0 ] || { printf 'undo got (%s):\n%s\n' "$status" "$output" >&2; return 1; }
  [ "$(cat "$wd/woke")" = "$id2" ] || { printf 'woke after undo:\n%s\n' "$(cat "$wd/woke")" >&2; return 1; }
  as dir bob consume "$id1" "$id2" >/dev/null
}

@test "--undo stopped part-way is finished by running it again, and the wake list loses the name" {
  run as dir alice send bob k1 "$T/body.md"; id1=$(sent_id "$output")
  run as dir alice send bob k2 "$T/body.md"; id2=$(sent_id "$output")
  as dir bob later "$id1" "$id2" >/dev/null
  local sid wd bin="$T/mv-bin"; sid=$(basename "$(find "$T/home-dir-bob/.local/state/agent-mailbox/later" -mindepth 1 -maxdepth 1 -type d)")
  wd="$T/home-dir-bob/.local/state/agent-mailbox/rewake/bob/sess-k@$sid"
  mkdir -p "$wd" "$bin"; printf '%s\n%s\n' "$id1" "$id2" > "$wd/woke"
  # (mv that stops the whole command as soon as either list is in place)
  cat > "$bin/mv" <<EOF
#!/bin/sh
"$(command -v mv)" "\$@" || exit
case "\$*" in (*/later/*|*/woke*) kill -9 "\$(cat "$T/undo-pid")" ;; esac
EOF
  chmod +x "$bin/mv"
  run env AGENT_MAILBOX_SESSION=sess-k HOME="$T/home-dir-bob" AGENT_MAILBOX_NAME= PATH="$bin:$PATH" \
    sh -c 'echo $$ > "$1"; shift; exec "$@"' sh "$T/undo-pid" "$SH" "$CLI" later --undo "$id1"
  [ "$status" -eq 137 ] || { printf 'the undo was not stopped (%s):\n%s\n' "$status" "$output" >&2; return 1; }
  run env AGENT_MAILBOX_SESSION=sess-k HOME="$T/home-dir-bob" AGENT_MAILBOX_NAME= "$SH" "$CLI" later --undo "$id1"
  [ "$status" -eq 0 ] || { printf 'undo again got (%s):\n%s\n' "$status" "$output" >&2; return 1; }
  [ "$(cat "$wd/woke")" = "$id2" ] || { printf 'woke after undo:\n%s\n' "$(cat "$wd/woke")" >&2; return 1; }
  as dir bob consume "$id1" "$id2" >/dev/null
}

@test "doctor counts later as activity, so deferred mail doesn't read as an agent that didn't wake" {
  run as dir alice send bob d1 "$T/body.md"; id1=$(sent_id "$output")
  expect 0 "$id1" as dir bob watch 1 1
  local hf; hf=$(find "$T/home-dir-bob/.local/state/agent-mailbox/run" -name '*.health' | head -n 1)
  [ -n "$hf" ]
  local old=$(( $(date +%s) - 700 ))
  sed "s/^last_mail [0-9]*/last_mail $old/" "$hf" > "$hf.new" && mv "$hf.new" "$hf"
  # (as if bob last acted long ago: the earlier tests' reads and consumes are recent)
  printf 'last_read 1\n' > "${hf%.health}.activity"
  # (listing marks, and a later that fails, don't count)
  as dir bob later >/dev/null 2>&1 || :
  as dir bob later 20990101T000000Z-alice-gone.md >/dev/null 2>&1 || :
  as dir bob later --undo "$id1" >/dev/null 2>&1 || :
  [ "$(cat "${hf%.health}.activity")" = "last_read 1" ] ||
    { printf 'activity after listing or failing:\n%s\n' "$(cat "${hf%.health}.activity")" >&2; return 1; }
  run as dir bob doctor
  printf '%s\n' "$output" | grep -q "the agent may not have woken" ||
    { printf 'doctor before later (control):\n%s\n' "$output" >&2; return 1; }
  as dir bob later "$id1" >/dev/null
  run as dir bob doctor
  ! printf '%s\n' "$output" | grep -q "the agent may not have woken" ||
    { printf 'doctor after later:\n%s\n' "$output" >&2; return 1; }
  as dir bob consume "$id1" >/dev/null
}

@test "later enforces own-inbox path rules, usage, unknown/misplaced options, and leading-dash file names" {
  run as dir alice send bob own1 "$T/body.md"; id=$(sent_id "$output")
  mkdir -p "$T/dir/mailbox/inbox/carol"
  cp "$T/dir/mailbox/inbox/bob/$id" "$T/dir/mailbox/inbox/carol/$id"
  expect 1 "not in your inbox: $id" as dir bob later "../carol/$id"
  expect 1 "not in your inbox: $id" as dir bob later "mailbox/inbox/carol/$id"
  expect 1 "not in your inbox: $id" as dir bob later --undo "../carol/$id"
  expect 3 "no mail marked for later for bob" as dir bob later
  expect 1 "not in your inbox: 20990101T000000Z-alice-none\.md" as dir bob later 20990101T000000Z-alice-none.md
  expect 1 "isn't a message file name" as dir bob later notes.txt
  expect 1 "exact names, not globs; run 'agent-mailbox list' to see names" as dir bob later '*.md'
  expect 1 "exact names, not globs; run 'agent-mailbox list' to see names" as dir bob later '[ab].md'
  expect 1 "\.keep isn't a message" as dir bob later .keep
  expect 1 "usage: later" as dir bob later --undo
  expect 1 "unknown option --bogus" as dir bob later --bogus
  expect 1 "goes before the command" as dir bob later --as alice
  # leading-dash file name works with or without --
  cp "$T/dir/mailbox/inbox/bob/$id" "$T/dir/mailbox/inbox/bob/-dash.md"
  expect 0 "-dash\.md" as dir bob later -- -dash.md
  expect 0 "^mailbox/inbox/bob/-dash\.md$" as dir bob later
  expect 0 "-dash\.md" as dir bob later --undo -dash.md
  expect 3 "no mail marked for later for bob" as dir bob later
  # --undo of a name that isn't marked warns and changes nothing; with others marked, those are unmarked
  expect 1 "not marked for later: $id" as dir bob later --undo "$id"
  expect 1 "not marked for later: 20990101T000000Z-alice-gone.md" as dir bob later --undo 20990101T000000Z-alice-gone.md
  expect 0 "$id" as dir bob later "$id"
  run as dir bob later --undo "$id" -dash.md
  [ "$status" -eq 0 ] && printf '%s\n' "$output" | grep -qxF "unmarked $id" &&
    printf '%s\n' "$output" | grep -qF "not marked for later: -dash.md" &&
    ! printf '%s\n' "$output" | grep -qxF "unmarked -dash.md" ||
    { printf 'undo of one marked, one not:\n%s\n' "$output" >&2; return 1; }
  # a folder at the marks path makes marking fail, rather than report a mark it didn't keep
  local lf; lf=$(find "$T/home-dir-bob/.local/state/agent-mailbox/later" -mindepth 1 -maxdepth 1 -type d | head -n 1)
  [ -d "$lf" ]
  mkdir "$lf/bob"
  expect 1 "can't write" as dir bob later "$id"
  [ -z "$(ls -A "$lf/bob")" ] || { echo "a temp was left in the folder" >&2; ls -A "$lf/bob" >&2; return 1; }
  rmdir "$lf/bob"
  rm -f "$T/dir/mailbox/inbox/carol/$id" "$T/dir/mailbox/inbox/bob/-dash.md"
  as dir bob consume "$id" >/dev/null
}

@test "help lists later" {
  expect 0 "^  later " as dir bob help
}
