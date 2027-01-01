#!/usr/bin/env bats
# agent-mailbox export: two-file data.js/status.js, parity with read/holds, read-only/no-pin, hostile bytes,
# private folder checks, credential redaction, both adapters, and --watch refresh + error handling.

load helpers

stop_tree() {
  local c
  for c in $(ps -eo pid=,ppid= | awk -v p="$1" '$2 == p { print $1 }'); do stop_tree "$c"; done
  kill -KILL "$1" 2>/dev/null || true
}

within() {
  local n=$(($1 * 10)); shift
  while ! "$@"; do [ "$n" -gt 0 ] || return 1; n=$((n - 1)); sleep 0.1; done
}

# own_sleep: $SH runs a sleep of its own (busybox ash does), so one put on PATH is never run
own_sleep() { [ "$("$SH" -c 'command -v sleep')" = sleep ]; }

# load_export <data.js> <status.js> <js-expr>: run JS in node (reads files as UTF-8, as browsers do)
seq_in() { head -c 80 "$1" | sed 's/.*"seq":\([0-9]*\),.*/\1/'; }
load_export() {
  command -v node >/dev/null 2>&1 || skip "node is required to verify JS output"
  node -e '
    const fs = require("fs"), vm = require("vm");
    let data = null, status = null;
    if (process.argv[1] && fs.existsSync(process.argv[1]))
      vm.runInNewContext(fs.readFileSync(process.argv[1], "utf8"), { window: { __agentMailboxData(v) { data = v; } } });
    if (process.argv[2] && fs.existsSync(process.argv[2]))
      vm.runInNewContext(fs.readFileSync(process.argv[2], "utf8"), { window: { __agentMailboxStatus(v) { status = v; } } });
    const fn = new Function("data", "status", "fs", "dataPath", "statusPath", process.argv[3]);
    fn(data, status, fs, process.argv[1], process.argv[2]);
  ' "$1" "$2" "$3"
}

setup_file() {
  export BATS_NO_PARALLELIZE_WITHIN_FILE=true
  export T; T=$(workdir)
  export HOME_A="$T/home-alice" HOME_B="$T/home-bob" HOME_V="$T/home-viewer"
  mkdir -p "$HOME_A" "$HOME_B" "$HOME_V"
  git init --bare -q "$T/bare.git"
  git -C "$T/bare.git" symbolic-ref HEAD refs/heads/main

  # Set up git store with alice (signed) and bob (signed), viewer (no name needed for export)
  HOME="$HOME_A" "$SH" "$CLI" setup --store "$T/bare.git" --adapter git --name alice --human owner >/dev/null
  HOME="$HOME_B" "$SH" "$CLI" setup --store "$T/bare.git" --adapter git --name bob >/dev/null
  HOME="$HOME_V" "$SH" "$CLI" setup --store "$T/bare.git" --adapter git >/dev/null
  HOME="$HOME_A" "$SH" "$CLI" init >/dev/null
  HOME="$HOME_A" "$SH" "$CLI" register --kind assistant --about "agent alice" --runs-on mac --watch hook --env local --groups "core ops" >/dev/null
  HOME="$HOME_B" "$SH" "$CLI" register --kind worker --about "agent bob" --no-key >/dev/null
  printf 'hello from alice\n' > "$T/body.md"
  printf 'reply from bob\n' > "$T/reply.md"
}

teardown() {
  local p
  for p in ${BG_PIDS:-}; do stop_tree "$p"; done
  BG_PIDS=""
}

@test "git export writes data.js and status.js, matches read/holds parity, keeps consumed mail, and pins nothing" {
  # Send a signed message with a hold to bob, an unsigned reply to alice, and consume one
  HOME="$HOME_A" "$SH" "$CLI" send bob build-gate "$T/body.md" --needs "check" --hold "rel/1 v1" >/dev/null
  HOME="$HOME_B" "$SH" "$CLI" send alice ping "$T/reply.md" --needs "none" >/dev/null
  local m_bob; m_bob=$(HOME="$HOME_B" "$SH" "$CLI" list | head -n 1)
  HOME="$HOME_B" "$SH" "$CLI" consume "$(basename "$m_bob")" >/dev/null

  # Plant an older message (10 days ago) directly in git history with a hold so --days 7 excludes the message
  # from `messages` while full-history `holds` STILL includes its hold
  git clone -q "$T/bare.git" "$T/old-wt"
  local old_fn="20200101T000000Z-bob-old-hold.md"
  mkdir -p "$T/old-wt/mailbox/inbox/alice"
  cat > "$T/old-wt/mailbox/inbox/alice/$old_fn" <<'EOF'
---
protocol: 1
from: bob
to: alice
topic: old-hold
context: general
sent: 2020-01-01T00:00:00Z
in_reply_to: none
needs: none
hold: legacy/item v0
---

old body
EOF
  git -C "$T/old-wt" add "mailbox/inbox/alice/$old_fn"
  GIT_AUTHOR_DATE="2020-01-01T00:00:00Z" GIT_COMMITTER_DATE="2020-01-01T00:00:00Z" \
    git -C "$T/old-wt" -c user.name=t -c user.email=t@example.com commit -q -m "old hold"
  git -C "$T/old-wt" push -q origin main
  rm -rf "$T/old-wt"

  # Leave an unpublished commit in alice's own checkout to prove export never pushes it
  local sid; sid=$(printf '%s' "$T/bare.git|mailbox|main" | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-16)
  local a_co="$HOME_A/.local/state/agent-mailbox/checkouts/$sid-alice"
  printf 'unpublished\n' > "$a_co/mailbox/inbox/bob/20261223T000001Z-alice-local.md"
  git -C "$a_co" add mailbox/inbox/bob/20261223T000001Z-alice-local.md
  git -C "$a_co" -c user.name=t -c user.email=t@example.com commit -q -m "unpublished local"
  local tip_before; tip_before=$(git -C "$T/bare.git" rev-parse refs/heads/main)

  local out="$T/exp-git"
  expect 0 "^$" env HOME="$HOME_V" "$SH" "$CLI" export "$out" --days 7
  [ -f "$out/data.js" ]
  [ -f "$out/status.js" ]
  [ -f "$out/.agent-mailbox-export" ]

  # Verify viewer saved ZERO pins and did not push alice's unpublished commit
  [ ! -e "$HOME_V/.local/state/agent-mailbox/pins" ]
  [ "$(git -C "$T/bare.git" rev-parse refs/heads/main)" = "$tip_before" ]
  # Reset alice's unpublished commit so later tests stay clean
  git -C "$a_co" reset --hard -q HEAD~1

  # Compare exported statuses and holds with real CLI verify / holds
  local want_bob_status; want_bob_status=$(HOME="$HOME_A" "$SH" "$CLI" verify "$HOME_A/.local/state/agent-mailbox/checkouts/$sid-alice/mailbox/inbox/alice/$(basename "$(HOME="$HOME_A" "$SH" "$CLI" list | grep ping)")" 2>/dev/null || true)
  local want_hold_status="verified"
  command -v ssh-keygen >/dev/null 2>&1 || want_hold_status="unsigned"

  load_export "$out/data.js" "$out/status.js" "
    if (data.format !== 1 || status.format !== 1) throw new Error('bad format');
    if (!(data.seq > 1700000000) || status.seq !== data.seq) throw new Error('bad seq');
    if (status.error !== null || status.interval !== null) throw new Error('bad status');
    if (data.store.adapter !== 'git' || data.store.history !== 'full') throw new Error('bad store meta');
    if (data.members.length !== 2) throw new Error('expected 2 members, got ' + data.members.length);
    const alice = data.members.find(m => m.name === 'alice');
    if (!alice || alice.human !== 'owner' || alice.groups.join(',') !== 'core,ops') throw new Error('bad alice member');
    const cons = data.messages.find(m => m.topic === 'build-gate');
    if (!cons || cons.state !== 'consumed' || cons.status !== '$want_hold_status' || cons.hold !== 'rel/1 v1')
      throw new Error('bad consumed msg: ' + JSON.stringify(cons));
    const unrd = data.messages.find(m => m.topic === 'ping');
    if (!unrd || unrd.state !== 'unread' || unrd.status !== '$want_bob_status')
      throw new Error('bad unread msg: ' + JSON.stringify(unrd));
    if (data.messages.some(m => m.topic === 'old-hold')) throw new Error('10-year-old msg leaked into --days 7');
    const h1 = data.holds.find(h => h.to === 'bob' && h.item === 'rel/1');
    const h2 = data.holds.find(h => h.to === 'alice' && h.item === 'legacy/item');
    if (!h1 || h1.kind !== 'hold' || h1.version !== 'v1' || h1.status !== '$want_hold_status')
      throw new Error('missing bob hold: ' + JSON.stringify(data.holds));
    if (!h2 || h2.kind !== 'hold' || h2.version !== 'v0')
      throw new Error('missing old alice hold across full history: ' + JSON.stringify(data.holds));
  "
}

@test "dir export reports history=current, exports current mail/holds, and fails closed on unreadable dirs" {
  local dstore="$T/dir-store" hd="$T/home-dir"
  mkdir -p "$dstore" "$hd"
  HOME="$hd" "$SH" "$CLI" setup --store "$dstore" --adapter dir --name alice >/dev/null
  HOME="$hd" "$SH" "$CLI" init >/dev/null
  HOME="$hd" "$SH" "$CLI" register --kind worker --about "dir alice" --no-key >/dev/null
  HOME="$hd" "$SH" "$CLI" send alice dir-msg "$T/body.md" --hold "item/d 1.0" >/dev/null

  local out="$T/exp-dir"
  expect 0 "^$" env HOME="$hd" "$SH" "$CLI" export "$out"
  load_export "$out/data.js" "$out/status.js" "
    if (data.store.adapter !== 'dir' || data.store.history !== 'current') throw new Error('expected current history');
    if (data.messages.length !== 1 || data.messages[0].state !== 'unread' || data.messages[0].topic !== 'dir-msg')
      throw new Error('bad dir messages: ' + JSON.stringify(data.messages));
    if (data.holds.length !== 1 || data.holds[0].item !== 'item/d')
      throw new Error('bad dir holds: ' + JSON.stringify(data.holds));
  "

  # Unreadable inbox fails (exit 1) and does NOT overwrite the existing good export with an empty list
  if [ "$(id -u)" -ne 0 ]; then
    local before_data before_status
    before_data=$(cat "$out/data.js"); before_status=$(cat "$out/status.js")
    chmod 000 "$dstore/mailbox/inbox/alice"
    run env HOME="$hd" "$SH" "$CLI" export "$out"
    chmod 700 "$dstore/mailbox/inbox/alice"
    [ "$status" -eq 1 ]
    [ "$(cat "$out/data.js")" = "$before_data" ]
    [ "$(cat "$out/status.js")" = "$before_status" ]
  fi
}

@test "hostile text (quotes, backslashes, controls, </script>, U+2028/2029, invalid UTF-8) stays safe in a real JS engine" {
  local dstore="$T/hostile-store" hh="$T/home-hostile"
  mkdir -p "$dstore" "$hh"
  HOME="$hh" "$SH" "$CLI" setup --store "$dstore" --adapter dir --name eve >/dev/null
  HOME="$hh" "$SH" "$CLI" init >/dev/null
  HOME="$hh" "$SH" "$CLI" register --kind worker --about 'evil </script> "quoted" \back' --no-key >/dev/null
  local hbody="$T/hostile-body.md"
  printf 'line1 "quote" \\slash </script><!-- ]]> \t\r\000\001\037\nline2 \342\200\250u2028\342\200\251u2029 \377\200\303"after-bad\342\200</script> 🚀中文\n' > "$hbody"
  HOME="$hh" "$SH" "$CLI" send eve hostile "$hbody" --needs 'check </script> "now" \' >/dev/null

  local out="$T/exp-hostile"
  expect 0 "^$" env HOME="$hh" "$SH" "$CLI" export "$out"
  # Raw file must never contain a literal </script> sequence
  run grep -qi '</script>' "$out/data.js"
  [ "$status" -ne 0 ]
  load_export "$out/data.js" "$out/status.js" "
    const m = data.messages[0];
    if (!m) throw new Error('missing hostile msg');
    if (!m.body.includes('</script>')) throw new Error('missing </script> in decoded body');
    if (!m.body.includes('\"quote\"') || !m.body.includes('\\\\slash')) throw new Error('missing quote/backslash');
    if (!m.body.includes('\u2028') || !m.body.includes('\u2029')) throw new Error('missing U+2028/U+2029');
    if (!m.body.includes('\uFFFD')) throw new Error('invalid UTF-8 did not decode to U+FFFD');
    if (!m.body.includes('\"after-bad')) throw new Error('invalid UTF-8 swallowed following ASCII quote');
    if (!m.body.includes('🚀中文')) throw new Error('valid UTF-8 damaged');
    if (!m.needs.includes('</script>')) throw new Error('bad needs');
    if (!data.members[0].about.includes('</script>')) throw new Error('bad member about');
  "
}

@test "folder permissions are private (0700/0600), foreign folders and symlinks are refused, marker folders are reused" {
  local out="$T/exp-priv"
  expect 0 "^$" env HOME="$HOME_V" "$SH" "$CLI" export "$out"
  local dmode fmode
  dmode=$(stat -c '%a' "$out" 2>/dev/null || stat -f '%Lp' "$out")
  fmode=$(stat -c '%a' "$out/data.js" 2>/dev/null || stat -f '%Lp' "$out/data.js")
  [ "$dmode" = 700 ] || { echo "folder mode $dmode, wanted 700" >&2; return 1; }
  [ "$fmode" = 600 ] || { echo "data.js mode $fmode, wanted 600" >&2; return 1; }

  # Reusing a folder with the marker (even with an index.html placed beside data.js) succeeds
  printf '<html></html>\n' > "$out/index.html"
  expect 0 "^$" env HOME="$HOME_V" "$SH" "$CLI" export "$out"
  [ -f "$out/index.html" ]

  # Existing folder without marker (empty OR with foreign files) is refused
  local foreign="$T/exp-foreign"
  mkdir -p "$foreign"
  expect 1 "isn't an agent-mailbox export folder" env HOME="$HOME_V" "$SH" "$CLI" export "$foreign"
  [ ! -e "$foreign/data.js" ]
  printf 'keep\n' > "$foreign/notes.txt"
  expect 1 "isn't an agent-mailbox export folder" env HOME="$HOME_V" "$SH" "$CLI" export "$foreign"
  [ "$(cat "$foreign/notes.txt")" = keep ]

  # Symlink target is refused
  ln -s "$out" "$T/exp-link"
  expect 1 "symlink" env HOME="$HOME_V" "$SH" "$CLI" export "$T/exp-link"
}

@test "a message whose file name is as long as the store allows is exported like any other" {
  local t; t=$(printf 'x%.0s' $(seq 1 200))
  git clone -q "$T/bare.git" "$T/long-wt"
  mkdir -p "$T/long-wt/mailbox/inbox/alice"
  printf -- '---\nprotocol: 1\nfrom: bob\nto: alice\ntopic: long\ncontext: general\nsent: %s\nin_reply_to: none\nneeds: none\n---\n\nlong name\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$T/long-wt/mailbox/inbox/alice/$(date -u +%Y%m%dT%H%M%SZ)-bob-$t.md"
  git -C "$T/long-wt" add mailbox
  git -C "$T/long-wt" -c user.name=t -c user.email=t@example.com commit -q -m long
  git -C "$T/long-wt" push -q origin main
  expect 0 "^$" env HOME="$HOME_V" "$SH" "$CLI" export "$T/exp-long"
  load_export "$T/exp-long/data.js" "$T/exp-long/status.js" "
    if (data.messages.filter(m => m.body.includes('long name') && m.from === 'bob').length !== 1) throw new Error('missing');
  "
}

@test "store address credentials are stripped from data.js and from git error messages" {
  local hc="$T/home-cred" out="$T/exp-cred"
  mkdir -p "$hc"
  local cred_url="https://alice:tok@secret123@example.invalid/org/store.git"
  HOME="$hc" "$SH" "$CLI" setup --store "$cred_url" --adapter git >/dev/null

  # Successful export via git insteadOf -> data.js must strip everything before '@'
  expect 0 "^$" env HOME="$hc" \
    GIT_CONFIG_COUNT=1 \
    GIT_CONFIG_KEY_0="url.$T/bare.git.insteadOf" \
    GIT_CONFIG_VALUE_0="$cred_url" \
    "$SH" "$CLI" export "$out"
  run grep -q 'secret123' "$out/data.js"
  [ "$status" -ne 0 ]
  run grep -q 'alice:' "$out/data.js"
  [ "$status" -ne 0 ]
  load_export "$out/data.js" "$out/status.js" "
    if (data.store.address !== 'https://example.invalid/org/store.git')
      throw new Error('unexpected address: ' + data.store.address);
  "

  # Failing export without insteadOf -> error output must also redact credentials
  run env HOME="$hc" "$SH" "$CLI" export "$out"
  [ "$status" -eq 1 ]
  case "$output" in (*'secret123'*) echo "$output" >&2; return 1 ;; esac
  case "$output" in (*'alice:'*) echo "$output" >&2; return 1 ;; esac

  # the same for an address git calls invalid (here, a / before the @)
  for u in "alice:abc/def@ghi@" "alice@corp.invalid:abc/def@" "alice:1abc/def@" "alice:123456/def@"; do
    HOME="$hc" "$SH" "$CLI" setup --store "https://${u}example.invalid/org/store.git" >/dev/null 2>&1
    expect 0 "^$" env HOME="$hc" GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.$T/bare.git.insteadOf" \
      GIT_CONFIG_VALUE_0="https://${u}example.invalid/org/store.git" "$SH" "$CLI" export "$out-3"
    load_export "$out-3/data.js" "$out-3/status.js" "
      if (data.store.address !== 'https://example.invalid/org/store.git')
        throw new Error('unexpected address: ' + data.store.address);
    "
    for c in export agents; do
      [ "$c" = agents ] || set -- "$out-2"
      run env HOME="$hc" "$SH" "$CLI" "$c" "$@"
      set --
      [ "$status" -eq 1 ]
      case "$output" in (*alice*|*corp*|*abc*|*def*|*ghi*|*123456*) echo "$output" >&2; return 1 ;; esac
      printf '%s\n' "$output" | grep -q '//example.invalid/org/store.git' || { echo "$output" >&2; return 1; }
    done
  done
}

@test "a valid store address keeps its port and an @ in its path" {
  local hc="$T/home-port" out="$T/exp-port" u c
  mkdir -p "$hc"
  for u in example.invalid:8443/org/team@box.git example.invalid/a:b/team@box.git "[::1]:8443/org/team@box.git"; do
    for c in "" alice@ alice:tok@; do
      HOME="$hc" "$SH" "$CLI" setup --store "https://$c$u" >/dev/null 2>&1
      expect 0 "^$" env HOME="$hc" GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.$T/bare.git.insteadOf" \
        GIT_CONFIG_VALUE_0="https://$c$u" "$SH" "$CLI" export "$out"
      load_export "$out/data.js" "$out/status.js" "
        if (data.store.address !== 'https://$u') throw new Error('unexpected address: ' + data.store.address);
      "
    done
  done
  # and in git's own error messages
  for u in example.invalid:8443/org/team@box.git example.invalid:8443/org//a:b/team@box.git "[::1]:1/org/team@box.git"; do
    HOME="$hc" "$SH" "$CLI" setup --store "https://$u" >/dev/null 2>&1
    run env HOME="$hc" "$SH" "$CLI" agents
    [ "$status" -eq 1 ]
    printf '%s\n' "$output" | grep -Fq "https://$u" || { echo "$output" >&2; return 1; }
  done
}

@test "export --watch rewrites only status.js when idle, preserves data.js on error, updates on new mail and pin change" {
  local dstore="$T/watch-store" hw="$T/home-watch" out="$T/exp-watch"
  mkdir -p "$dstore" "$hw"
  HOME="$hw" "$SH" "$CLI" setup --store "$dstore" --adapter dir --name alice >/dev/null
  HOME="$hw" "$SH" "$CLI" init >/dev/null
  HOME="$hw" "$SH" "$CLI" register --kind assistant --about "watch alice" >/dev/null
  HOME="$hw" "$SH" "$CLI" send alice w1 "$T/body.md" >/dev/null

  HOME="$hw" "$SH" "$CLI" export "$out" --watch 1 >/dev/null 2>&1 3>&- &
  local wp=$!; BG_PIDS="$BG_PIDS $wp"
  within 60 test -f "$out/status.js"
  local s1; s1=$(cat "$out/status.js")
  local d_before; d_before=$(stat -c '%i %Y' "$out/data.js" 2>/dev/null || stat -f '%i %m' "$out/data.js")
  load_export "$out/data.js" "$out/status.js" "
    if (!(data.seq > 1700000000) || status.seq !== data.seq || status.interval !== 1 || status.error !== null)
      throw new Error('bad initial watch state');
  "

  local q1; q1=$(seq_in "$out/data.js")

  # Wait for an idle refresh: status.js updates checked_at, data.js is NOT rewritten (same inode & mtime)
  within 60 sh -c "[ \"\$(cat '$out/status.js')\" != '$s1' ]"
  local d_after; d_after=$(stat -c '%i %Y' "$out/data.js" 2>/dev/null || stat -f '%i %m' "$out/data.js")
  [ "$d_before" = "$d_after" ] || { echo "data.js rewritten on idle tick ($d_before -> $d_after)" >&2; return 1; }
  local ok_at; ok_at=$(node -e 'const fs=require("fs"),vm=require("vm"); let s; vm.runInNewContext(fs.readFileSync(process.argv[1],"utf8"),{window:{__agentMailboxStatus(v){s=v}}}); console.log(s.checked_at);' "$out/status.js")

  # Break the store -> data.js keeps its seq, status.js keeps checked_at frozen and reports error
  mv "$dstore/mailbox/store.md" "$dstore/mailbox/store.md.gone"
  within 60 sh -c "! grep -q '\"error\":null' '$out/status.js'"
  local err_at; err_at=$(node -e 'const fs=require("fs"),vm=require("vm"); let s; vm.runInNewContext(fs.readFileSync(process.argv[1],"utf8"),{window:{__agentMailboxStatus(v){s=v}}}); console.log(s.checked_at);' "$out/status.js")
  sleep 1.2
  load_export "$out/data.js" "$out/status.js" "
    if (data.seq !== $q1 || status.seq !== $q1) throw new Error('seq changed on error');
    if (status.checked_at !== '$err_at') throw new Error('checked_at moved during error: ' + status.checked_at + ' vs $err_at');
    if (status.checked_at < '$ok_at') throw new Error('checked_at regressed');
    if (!status.error) throw new Error('expected non-null error');
  "

  # Restore store and send a second message -> seq goes up, error clears, both messages present
  mv "$dstore/mailbox/store.md.gone" "$dstore/mailbox/store.md"
  HOME="$hw" "$SH" "$CLI" send alice w2 "$T/reply.md" >/dev/null
  within 60 sh -c "! grep -q '\"seq\":$q1,' '$out/status.js'"
  load_export "$out/data.js" "$out/status.js" "
    if (!(data.seq > $q1) || status.seq !== data.seq || status.error !== null) throw new Error('expected a clean, later seq');
    if (data.messages.length !== 2) throw new Error('expected 2 msgs, got ' + data.messages.length);
  "

  local q2; q2=$(seq_in "$out/data.js")

  # Change local pin for alice -> cache drops, seq goes up, status becomes changed (when ssh-keygen is present)
  if command -v ssh-keygen >/dev/null 2>&1; then
    local dsid; dsid=$(printf '%s' "$dstore|mailbox|main" | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-16)
    mkdir -p "$hw/.local/state/agent-mailbox/pins/$dsid"
    printf '0000000000000000\n' > "$hw/.local/state/agent-mailbox/pins/$dsid/alice"
    within 60 sh -c "! grep -q '\"seq\":$q2,' '$out/status.js'"
    load_export "$out/data.js" "$out/status.js" "
      if (!(data.seq > $q2) || data.messages[0].status !== 'changed')
        throw new Error('expected pin change to invalidate cache: ' + JSON.stringify(data.messages[0]));
    "
  fi

  # SIGTERM exits 130 cleanly and removes temp folder
  kill -TERM "$wp" 2>/dev/null
  local rc=0; wait "$wp" || rc=$?
  BG_PIDS=""
  [ "$rc" -eq 130 ] || { echo "watch SIGTERM exited $rc, wanted 130" >&2; return 1; }
  [ -z "$(ls -d "$hw/.local/state/agent-mailbox"/tmp.export.* 2>/dev/null)" ]

  # A new --watch run that fails before its first good check prints a reason and leaves the older export untouched
  local prev_d prev_s
  prev_d=$(cat "$out/data.js"); prev_s=$(cat "$out/status.js")
  mv "$dstore/mailbox/store.md" "$dstore/mailbox/store.md.gone"
  HOME="$hw" "$SH" "$CLI" export "$out" --watch 1 >"$T/wfail.out" 2>"$T/wfail.err" 3>&- &
  wp=$!; BG_PIDS="$BG_PIDS $wp"
  within 60 test -s "$T/wfail.err"
  kill -TERM "$wp" 2>/dev/null; wait "$wp" || true; BG_PIDS=""
  mv "$dstore/mailbox/store.md.gone" "$dstore/mailbox/store.md"
  [ "$(cat "$out/data.js")" = "$prev_d" ]
  [ "$(cat "$out/status.js")" = "$prev_s" ]
}

# dirstore <tag>: a new dir store with one signed agent, al, whose HOME is H
dirstore() {
  H="$T/home-$1" D="$T/$1-store"; mkdir -p "$H"
  HOME="$H" "$SH" "$CLI" setup --store "$D" --adapter dir --name al >/dev/null
  HOME="$H" "$SH" "$CLI" init >/dev/null
  HOME="$H" "$SH" "$CLI" register --kind t --about x >/dev/null
}
gitstore() {
  H="$T/home-$1" D="$T/$1-store.git"; mkdir -p "$H"; git init -q --bare -b main "$D"
  HOME="$H" "$SH" "$CLI" setup --store "$D" --name al >/dev/null
  HOME="$H" "$SH" "$CLI" init >/dev/null
  HOME="$H" "$SH" "$CLI" register --kind t --about x >/dev/null
}
as_al() { HOME="$H" "$SH" "$CLI" "$@"; }

@test "an agent named export keeps the mail it hasn't published yet" {
  local h="$T/home-named"; mkdir -p "$h"
  HOME="$h" "$SH" "$CLI" setup --store "$T/bare.git" --adapter git --name export >/dev/null
  HOME="$h" "$SH" "$CLI" register --kind t --about x --no-key >/dev/null
  printf '#!/bin/sh\nexit 1\n' > "$T/bare.git/hooks/pre-receive"; chmod +x "$T/bare.git/hooks/pre-receive"
  run env HOME="$h" "$SH" "$CLI" send alice unpub "$T/body.md"
  rm -f "$T/bare.git/hooks/pre-receive"
  [ "$status" -eq 4 ]
  expect 0 "^$" env HOME="$h" "$SH" "$CLI" export "$T/exp-named"
  HOME="$h" "$SH" "$CLI" agents >/dev/null 2>&1
  [ -n "$(git -C "$T/bare.git" ls-tree -r --name-only main | grep 'alice/.*-export-unpub\.md$')" ]
}

@test "a message that was changed and changed back is exported as it is now" {
  HOME="$HOME_A" "$SH" "$CLI" send bob restored "$T/body.md" >/dev/null
  git clone -q "$T/bare.git" "$T/back-wt"
  local f; f=$(cd "$T/back-wt" && ls mailbox/inbox/bob/*-restored.md)
  cp "$T/back-wt/$f" "$T/back-orig"
  printf 'changed\n' >> "$T/back-wt/$f"
  git -C "$T/back-wt" -c user.name=t -c user.email=t@example.com commit -q -a -m change
  cp "$T/back-orig" "$T/back-wt/$f"
  git -C "$T/back-wt" -c user.name=t -c user.email=t@example.com commit -q -a -m back
  git -C "$T/back-wt" push -q origin main
  local want=verified; ssh-keygen -Y 2>&1 | grep -q 'ssh-keygen -Y verify' || want=unsigned
  expect 0 "^$" env HOME="$HOME_V" "$SH" "$CLI" export "$T/exp-back"
  load_export "$T/exp-back/data.js" "$T/exp-back/status.js" "
    const m = data.messages.filter(m => m.topic === 'restored');
    if (m.length !== 1 || m[0].state !== 'unread' || m[0].status !== '$want' || m[0].body.includes('changed'))
      throw new Error(JSON.stringify(m));
  "
}

@test "an inbox folder that can't be read stops the export, and the last good one stays" {
  [ "$(id -u)" -ne 0 ] || skip "root can read anything"
  dirstore unread; as_al send al m1 "$T/body.md" >/dev/null
  expect 0 "^$" as_al export "$T/exp-unread"
  local before; before=$(cat "$T/exp-unread/data.js")
  chmod 311 "$D/mailbox/inbox"
  run as_al export "$T/exp-unread"
  chmod 755 "$D/mailbox/inbox"
  [ "$status" -eq 1 ]
  [ "$(cat "$T/exp-unread/data.js")" = "$before" ]
}

@test "a message consumed while it's being read is passed over, never shown as unsigned" {
  dirstore gone; as_al send al m1 "$T/body.md" >/dev/null
  mkdir -p "$T/gone-bin"
  printf '#!/bin/sh\n%s "$@"; r=$?\nfor f; do case "$f" in (*/inbox/al/*-m1.md) rm -f "$f" "$f.sig" ;; esac; done\nexit $r\n' "$(command -v cat)" > "$T/gone-bin/cat"
  chmod +x "$T/gone-bin/cat"
  expect 0 "^$" env HOME="$H" PATH="$T/gone-bin:$PATH" "$SH" "$CLI" export "$T/exp-gone"
  load_export "$T/exp-gone/data.js" "$T/exp-gone/status.js" "if (data.messages.length) throw new Error(JSON.stringify(data.messages))"
}

@test "seq only goes up: from the folder's last export, and in a folder made again" {
  dirstore seq
  expect 0 "^$" as_al export "$T/exp-seq"
  local a b; a=$(seq_in "$T/exp-seq/data.js")
  # Two in one second, or a clock set back: one more than the last
  sed 's/"seq":[0-9]*,/"seq":3000000000,/' "$T/exp-seq/data.js" > "$T/seq-new"; cat "$T/seq-new" > "$T/exp-seq/data.js"
  expect 0 "^$" as_al export "$T/exp-seq/"
  [ "$(seq_in "$T/exp-seq/data.js")" -eq 3000000001 ]
  grep -q '"seq":3000000001,' "$T/exp-seq/status.js"
  # The folder made again: a page left open on the old one must not take the new for the same data
  mv "$T/exp-seq" "$T/exp-seq-old"; sleep 1.1
  expect 0 "^$" as_al export "$T/exp-seq"
  b=$(seq_in "$T/exp-seq/data.js"); [ "$b" -gt "$a" ]
}

@test "--watch lists a hold again when its message changes in place on a dir store" {
  dirstore place; as_al send al h1 "$T/body.md" --hold "x v1" >/dev/null
  as_al export "$T/exp-place" --watch 1 >/dev/null 2>&1 3>&- &
  local wp=$!; BG_PIDS="$BG_PIDS $wp"
  within 60 test -f "$T/exp-place/status.js"
  local f; f=$(ls "$D"/mailbox/inbox/al/*-h1.md)
  sed 's/^hold: x v1$/hold: x v2/' "$f" > "$T/place-new"
  cat "$T/place-new" > "$f"
  within 60 grep -q '"version":"v2"' "$T/exp-place/data.js"
}

@test "stopping --watch on a git store leaves no copy of the mail behind" {
  HOME="$HOME_V" "$SH" "$CLI" export "$T/exp-stop" --watch 1 >/dev/null 2>&1 3>&- &
  local wp=$! c; BG_PIDS="$BG_PIDS $wp"
  within 60 test -f "$T/exp-stop/status.js"
  c=$(cat "$T/exp-stop/status.js")
  within 60 sh -c "[ \"\$(cat '$T/exp-stop/status.js')\" != '$c' ]"
  kill -TERM "$wp"
  local rc=0; wait "$wp" || rc=$?
  [ "$rc" -eq 130 ]
  [ -z "$(ls -d "$HOME_V/.local/state/agent-mailbox"/tmp.export.* 2>/dev/null)" ]
}

@test "a status worked out while a check failed isn't kept once the member's record is back as it was" {
  [ "$(id -u)" -ne 0 ] || skip "root can read anything"
  command -v ssh-keygen >/dev/null 2>&1 && ssh-keygen -Y 2>&1 | grep -q 'ssh-keygen -Y verify' || skip "needs ssh-keygen -Y"
  dirstore kept
  local r="$D/mailbox/agents/al.md" i="$D/mailbox/inbox/al" n="20990101T000000Z-al-other.md"
  as_al export "$T/exp-kept" --watch 1 >/dev/null 2>&1 3>&- &
  local wp=$!; BG_PIDS="$BG_PIDS $wp"
  within 60 test -f "$T/exp-kept/status.js"
  # a message signed with another key, a record that names that key for a while, and a file that stops the check
  ssh-keygen -q -t ed25519 -N '' -f "$T/kept-k"
  printf -- '---\nfrom: al\nto: al\ntopic: other\nsent: 2099-01-01T00:00:00Z\n---\n\nx\n' > "$T/$n"
  ssh-keygen -q -Y sign -f "$T/kept-k" -n agent-mailbox "$T/$n" 2>/dev/null
  cat "$r" > "$T/kept-rec"
  sed "s|^key: .*|key: $(cut -d' ' -f1,2 "$T/kept-k.pub")|" "$T/kept-rec" > "$T/kept-rec2"
  : > "$i/20990102T000000Z-al-shut.md"; chmod 000 "$i/20990102T000000Z-al-shut.md"
  cat "$T/kept-rec2" > "$r"
  cp "$T/$n.sig" "$i/$n.sig"; cp "$T/$n" "$i/$n"
  within 60 grep -q "can't read" "$T/exp-kept/status.js"
  sleep 3
  cat "$T/kept-rec" > "$r"; rm -f "$i/20990102T000000Z-al-shut.md"
  within 60 grep -q '"error":null' "$T/exp-kept/status.js"
  within 60 grep -q '"topic":"other"' "$T/exp-kept/data.js"
  load_export "$T/exp-kept/data.js" "$T/exp-kept/status.js" "
    const m = data.messages.find(m => m.topic === 'other');
    if (m.status === 'verified') throw new Error(JSON.stringify(m));
  "
}

@test "--watch lists holds again when the store starts requiring signatures" {
  local h="$T/home-req"; mkdir -p "$h"
  git init -q --bare -b main "$T/req.git"
  HOME="$h" "$SH" "$CLI" setup --store "$T/req.git" --adapter git --name re >/dev/null
  HOME="$h" "$SH" "$CLI" init >/dev/null
  HOME="$h" "$SH" "$CLI" register --kind t --about x --no-key >/dev/null
  HOME="$h" "$SH" "$CLI" send re h1 "$T/body.md" --hold "rel/1 v1" >/dev/null
  HOME="$h" "$SH" "$CLI" export "$T/exp-req" --watch 1 >/dev/null 2>&1 3>&- &
  local wp=$!; BG_PIDS="$BG_PIDS $wp"
  within 60 test -f "$T/exp-req/status.js"
  grep -q '"kind":"hold","item":"rel/1"' "$T/exp-req/data.js"
  git clone -q "$T/req.git" "$T/req-wt"
  sed 's/^require_signatures: .*/require_signatures: true/' "$T/req-wt/mailbox/store.md" > "$T/req-md"
  cat "$T/req-md" > "$T/req-wt/mailbox/store.md"
  git -C "$T/req-wt" -c user.name=t -c user.email=t@example.com commit -q -a -m strict
  git -C "$T/req-wt" push -q origin main
  within 60 grep -q '"require_signatures":true' "$T/exp-req/data.js"
  grep -q '"holds":\[\]' "$T/exp-req/data.js"
  # and it only reads: the store's requirement isn't recorded here
  [ -z "$(find "$h/.local/state/agent-mailbox/pins" -name .strict 2>/dev/null)" ]
}

@test "--watch follows trust --relax when only the local strict pin kept the store strict" {
  dirstore relax
  sed 's/^require_signatures: .*/require_signatures: true/' "$D/mailbox/store.md" > "$T/relax-md"
  cat "$T/relax-md" > "$D/mailbox/store.md"
  as_al list >/dev/null 2>&1 || true
  sed 's/^require_signatures: .*/require_signatures: false/' "$D/mailbox/store.md" > "$T/relax-md"
  cat "$T/relax-md" > "$D/mailbox/store.md"
  as_al export "$T/exp-relax" --watch 1 >/dev/null 2>&1 3>&- &
  local wp=$!; BG_PIDS="$BG_PIDS $wp"
  within 60 test -f "$T/exp-relax/status.js"
  grep -q '"require_signatures":true' "$T/exp-relax/data.js"
  as_al trust --relax >/dev/null
  within 60 grep -q '"require_signatures":false' "$T/exp-relax/data.js"
}

@test "export marks a signed message copied into another agent's inbox as misrouted" {
  ssh-keygen -Y 2>&1 | grep -Eq 'ssh-keygen -Y (sign|verify)' || skip "ssh-keygen -Y is required (OpenSSH 8.1+)"
  dirstore misroute
  local hb="$T/home-mr-bob" hc="$T/home-mr-carol"
  mkdir -p "$hb" "$hc"
  HOME="$hb" "$SH" "$CLI" setup --store "$D" --adapter dir --name bob >/dev/null
  HOME="$hc" "$SH" "$CLI" setup --store "$D" --adapter dir --name carol >/dev/null
  HOME="$hb" "$SH" "$CLI" register --kind worker --about bob >/dev/null
  HOME="$hc" "$SH" "$CLI" register --kind worker --about carol >/dev/null
  local m; m=$(as_al send carol to-carol "$T/body.md"); m=${m#sent }
  local fn; fn=$(basename "$m")
  cp "$D/$m" "$D/mailbox/inbox/bob/$fn"
  cp "$D/$m.sig" "$D/mailbox/inbox/bob/$fn.sig"
  expect 0 "^$" as_al export "$T/exp-misroute"
  load_export "$T/exp-misroute/data.js" "$T/exp-misroute/status.js" "
    const inBob = data.messages.find(x => x.inbox === 'bob' && x.topic === 'to-carol');
    const inCarol = data.messages.find(x => x.inbox === 'carol' && x.topic === 'to-carol');
    if (!inCarol || inCarol.status !== 'verified') throw new Error('expected verified in carol: ' + JSON.stringify(inCarol));
    if (!inBob || inBob.status !== 'misrouted') throw new Error('expected misrouted in bob: ' + JSON.stringify(inBob));
  "
}

@test "an export's copy of a git store that was left half written is put right" {
  local c n
  HOME="$HOME_V" "$SH" "$CLI" export "$T/exp-half" >/dev/null
  c=$(ls -d "$HOME_V/.local/state/agent-mailbox/checkouts"/*.export)
  HOME="$HOME_A" "$SH" "$CLI" send bob half "$T/body.md" >/dev/null
  n=$(git -C "$T/bare.git" ls-tree -r --name-only main | grep -- '-half\.md$')
  # as when it was stopped while writing the files: one there already, a record changed, and one no commit has
  printf 'part' > "$c/$n"
  sed 's/^about: .*/about: stale/' "$c/mailbox/agents/alice.md" > "$T/half-md"; cat "$T/half-md" > "$c/mailbox/agents/alice.md"
  sed 's/^name: .*/name: ghost/' "$T/half-md" > "$c/mailbox/agents/ghost.md"
  expect 0 "^$" env HOME="$HOME_V" "$SH" "$CLI" export "$T/exp-half"
  load_export "$T/exp-half/data.js" "$T/exp-half/status.js" "
    if (data.members.some(m => m.name === 'ghost' || m.about === 'stale')) throw new Error(JSON.stringify(data.members));
    if (!data.messages.some(m => m.topic === 'half' && m.state === 'unread')) throw new Error('missing message');
  "
}

@test "an agent's inbox that is a link or a file stops the export" {
  dirstore link; as_al send al m1 "$T/body.md" >/dev/null
  expect 0 "^$" as_al export "$T/exp-inb"
  mv "$D/mailbox/inbox/al" "$T/link-al"; ln -s "$T/link-al" "$D/mailbox/inbox/al"
  expect 1 "can't r" as_al export "$T/exp-inb"
  rm "$D/mailbox/inbox/al"; : > "$D/mailbox/inbox/al"
  expect 1 "can't r" as_al export "$T/exp-inb"
  rm "$D/mailbox/inbox/al"; mv "$T/link-al" "$D/mailbox/inbox/al"
  : > "$D/mailbox/inbox/notes"
  expect 0 "^$" as_al export "$T/exp-inb"
  grep -q '"topic":"m1"' "$T/exp-inb/data.js"
}

@test "a second export into a folder that --watch keeps up to date doesn't take a seq the watch then uses again" {
  dirstore two
  as_al export "$T/exp-two" --watch 2 >/dev/null 2>&1 3>&- &
  local wp=$! s; BG_PIDS="$BG_PIDS $wp"
  within 60 test -f "$T/exp-two/status.js"
  expect 0 "^$" as_al export "$T/exp-two"
  s=$(head -c 60 "$T/exp-two/data.js" | sed 's/.*"seq":\([0-9]*\),.*/\1/')
  as_al send al later-mail "$T/body.md" >/dev/null
  within 60 grep -q '"topic":"later-mail"' "$T/exp-two/data.js"
  [ "$(head -c 60 "$T/exp-two/data.js" | sed 's/.*"seq":\([0-9]*\),.*/\1/')" -gt "$s" ]
}

@test "the folder is made private again, and one swapped for another stops --watch" {
  dirstore priv
  expect 0 "^$" as_al export "$T/exp-priv"
  chmod 755 "$T/exp-priv"
  as_al export "$T/exp-priv" --watch 1 > "$T/priv.out" 2>&1 3>&- &
  local wp=$! rc=0; BG_PIDS="$BG_PIDS $wp"
  within 60 grep -q '"interval":1' "$T/exp-priv/status.js"
  [ -z "$(find "$T/exp-priv" -prune -perm -004)" ]
  mv "$T/exp-priv" "$T/exp-priv2"; mkdir "$T/exp-priv"
  wait "$wp" || rc=$?
  [ "$rc" -eq 1 ]
  grep -q 'no longer the export folder' "$T/priv.out"
  [ -z "$(ls -A "$T/exp-priv")" ]
}

# cut_awk <dir> <text>: an awk in <dir> that, while <dir>/cut exists, writes only part of an output whose program holds
# <text>, and still exits 0, as some do on a full disk
cut_awk() {
  mkdir -p "$1"
  cat > "$1/awk" <<EOF
#!/bin/sh
real=$(command -v awk)
case "\$*" in (*'$2'*) if [ -e "$1/cut" ]; then "\$real" "\$@" | head -c 60; exit 0; fi ;; esac
exec "\$real" "\$@"
EOF
  chmod +x "$1/awk"
}

@test "a piece of the export that was only partly written never reaches data.js, then or later" {
  dirstore cut; as_al send al m1 "$T/body.md" --hold "rel/1 v1" >/dev/null
  local n=0 w wp
  for w in 'key_fingerprint' 'if (!bad) print' 'kn = i ?'; do
    n=$((n + 1)); cut_awk "$T/cut$n" "$w"; : > "$T/cut$n/cut"
    expect 1 "can't write" env HOME="$H" PATH="$T/cut$n:$PATH" "$SH" "$CLI" export "$T/exp-cut$n"
    [ ! -e "$T/exp-cut$n/data.js" ]
    rm "$T/cut$n/cut"
    expect 0 "^$" env HOME="$H" PATH="$T/cut$n:$PATH" "$SH" "$CLI" export "$T/exp-cut$n"
  done
  # a watch that can't write a new message in full keeps the last good data.js, and shows the message once it can
  HOME="$H" PATH="$T/cut1:$PATH" "$SH" "$CLI" export "$T/exp-cutw" --watch 1 >/dev/null 2>&1 3>&- &
  wp=$!; BG_PIDS="$BG_PIDS $wp"
  within 60 test -f "$T/exp-cutw/status.js"
  cat "$T/exp-cutw/data.js" > "$T/cut-good"
  : > "$T/cut1/cut"
  as_al send al m2 "$T/body.md" >/dev/null
  within 60 grep -q "can't write" "$T/exp-cutw/status.js"
  cmp "$T/exp-cutw/data.js" "$T/cut-good"
  rm "$T/cut1/cut"
  within 60 grep -q '"error":null' "$T/exp-cutw/status.js"
  load_export "$T/exp-cutw/data.js" "$T/exp-cutw/status.js" "
    if (!data.messages.some(m => m.topic === 'm2' && m.body)) throw new Error(JSON.stringify(data.messages));
  "
}

@test "a dir store that changes while it's read is exported" {
  dirstore busy; as_al send al m1 "$T/body.md" >/dev/null
  # new mail comes each time a signature or header is read, as on a busy store
  mkdir -p "$T/busy-bin"
  cat > "$T/busy-bin/cksum" <<EOF
#!/bin/sh
[ ! -e "$T/busy-on" ] || : > "$D/mailbox/inbox/al/20990101T0000\$((\$\$ % 60 / 10))\$((\$\$ % 10))Z-al-x\$\$.md"
exec $(command -v cksum) "\$@"
EOF
  chmod +x "$T/busy-bin/cksum"
  : > "$T/busy-on"
  expect 0 "^$" env HOME="$H" PATH="$T/busy-bin:$PATH" "$SH" "$CLI" export "$T/exp-busy"
  rm "$T/busy-on"
  load_export "$T/exp-busy/data.js" "$T/exp-busy/status.js" "
    if (!data.messages.some(m => m.topic === 'm1')) throw new Error('missing m1');
  "
}

@test "--watch puts its own data.js back when another export wrote into its folder" {
  dirstore own; as_al send al m1 "$T/body.md" >/dev/null
  as_al export "$T/exp-own" --watch 1 >/dev/null 2>&1 3>&- &
  local wp=$! s d; BG_PIDS="$BG_PIDS $wp"
  within 60 test -f "$T/exp-own/status.js"
  s=$(seq_in "$T/exp-own/data.js")
  expect 0 "^$" as_al export "$T/exp-own" --days 30
  within 60 grep -q '"days":7,' "$T/exp-own/data.js"
  d=$(seq_in "$T/exp-own/data.js"); [ "$d" -ge $((s + 2)) ]
  within 60 grep -q "\"seq\":$d,.*\"interval\":1" "$T/exp-own/status.js"
}

@test "--watch says so when it can't write in the state folder, and goes on once it can" {
  gitstore room; as_al send al m1 "$T/body.md" >/dev/null
  as_al export "$T/exp-room" --watch 1 >/dev/null 2>&1 3>&- &
  local wp=$! w l; BG_PIDS="$BG_PIDS $wp"
  within 60 test -f "$T/exp-room/status.js"
  # (a folder where the file it tries goes: a write there fails, as on a full disk)
  w=$(find "$H/.local/state/agent-mailbox" -maxdepth 1 -name "tmp.export.*")
  within 30 mkdir "$w/room"
  within 30 grep -q '"error":"can.t write in .*(is the disk full?)"' "$T/exp-room/status.js"
  grep -q '"messages":\[{' "$T/exp-room/data.js"
  kill -0 "$wp"
  # it waits without the lock, so another export of this store can go on meanwhile
  l=$(ls -d "$H/.local/state/agent-mailbox/locks"/*.export)
  [ ! -e "$l/lock" ]
  rmdir "$w/room"
  as_al send al m2 "$T/body.md" >/dev/null
  within 60 grep -q '"topic":"m2"' "$T/exp-room/data.js"
  within 30 grep -q '"error":null' "$T/exp-room/status.js"
}

@test "--watch goes on when the disk fills while it waits for another command's lock" {
  gitstore wait; as_al send al m1 "$T/body.md" >/dev/null
  # (taking the lock starts with uname: one run while another's lock is there means the watch is waiting for it)
  mkdir "$T/wait-bin"
  cat > "$T/wait-bin/uname" <<EOF
#!/bin/sh
for f in "$H/.local/state/agent-mailbox/locks"/*.export/lock; do [ ! -e "\$f" ] || : > "$T/wait-seen"; done
exec $(command -v uname) "\$@"
EOF
  chmod +x "$T/wait-bin/uname"
  HOME="$H" PATH="$T/wait-bin:$PATH" "$SH" "$CLI" export "$T/exp-wait" --watch 1 >/dev/null 2>&1 3>&- &
  local wp=$! w l s="$T/exp-wait/status.js"; BG_PIDS="$BG_PIDS $wp"
  within 60 test -f "$s"
  w=$(find "$H/.local/state/agent-mailbox" -maxdepth 1 -name "tmp.export.*")
  l=$(ls -d "$H/.local/state/agent-mailbox/locks"/*.export)
  # a command on another host has the lock
  within 30 sh -c 'set -C; echo "1 1 elsewhere x" > "$1/lock"' sh "$l"
  within 30 test -e "$T/wait-seen"
  # the disk fills (a folder where the file it tries goes), that lock goes, and no other can be made
  mkdir "$w/room"; mv "$l" "$l.gone"
  within 30 grep -q '"error":"can.t write in .*(is the disk full?)"' "$s"
  kill -0 "$wp"
  # then one can be made but not written, as on a disk with free inodes and no free blocks
  if [ -c /dev/full ]; then mkdir "$l"; ln -s /dev/full "$l/lock"; else rm "$l.gone/lock"; mv "$l.gone" "$l"; fi
  rmdir "$w/room"
  as_al send al m2 "$T/body.md" >/dev/null
  within 60 grep -q '"topic":"m2"' "$T/exp-wait/data.js"
  within 30 grep -q '"error":null' "$s"
  # the lock's folder removed with the lock in it is made again
  rm -f "$T/wait-seen"
  within 30 sh -c 'set -C; echo "1 1 elsewhere x" > "$1/lock"' sh "$l"
  within 30 test -e "$T/wait-seen"
  mv "$l" "$l.out" # (in one step: a lock could be taken between an rm and an rmdir)
  as_al send al m3 "$T/body.md" >/dev/null
  within 60 grep -q '"topic":"m3"' "$T/exp-wait/data.js"
  # a state folder that's gone meanwhile still ends it
  rm -f "$T/wait-seen"
  within 30 sh -c 'set -C; echo "1 1 elsewhere x" > "$1/lock"' sh "$l"
  within 30 test -e "$T/wait-seen"
  mv "$H/.local/state/agent-mailbox" "$T/wait-state"
  local rc=0; wait "$wp" || rc=$?
  [ "$rc" -eq 1 ]
}

@test "--watch goes on once a dead command's lock can be removed" {
  [ "$(id -u)" -ne 0 ] || skip "root can write anywhere"
  gitstore dead; as_al send al m1 "$T/body.md" >/dev/null
  as_al export "$T/exp-dead" --watch 1 >/dev/null 2>&1 3>&- &
  local wp=$! l rc=0; BG_PIDS="$BG_PIDS $wp"
  within 60 test -f "$T/exp-dead/status.js"
  l=$(ls -d "$H/.local/state/agent-mailbox/locks"/*.export)
  # (a lock that names no holder and is over a minute old is a dead command's)
  within 30 sh -c 'set -C; : > "$1/lock" && chmod 555 "$1" && touch -t 202001010000 "$1/lock"' sh "$l"
  within 30 grep -q '"error":"can.t remove the stale lock' "$T/exp-dead/status.js" || rc=$?
  chmod 755 "$l"
  [ "$rc" -eq 0 ]
  as_al send al m2 "$T/body.md" >/dev/null
  within 60 grep -q '"topic":"m2"' "$T/exp-dead/data.js"
}

@test "a check that fails leaves no part of what it was writing in the state folder" {
  gitstore left; printf 'a line of the letter\n' > "$T/left-body"
  as_al send al m1 "$T/left-body" --hold "rel/1 v1" >/dev/null
  # (a folder where data.js goes: the last write fails, with everything else written)
  expect 0 "^$" as_al export "$T/exp-left"
  rm "$T/exp-left/data.js"; mkdir "$T/exp-left/data.js"
  as_al export "$T/exp-left" --watch 60 >/dev/null 2>"$T/left.err" 3>&- &
  local wp=$! w; BG_PIDS="$BG_PIDS $wp"
  within 60 grep -q "can't write" "$T/left.err"
  w=$(find "$H/.local/state/agent-mailbox" -maxdepth 1 -name "tmp.export.*")
  # only the finished message is there, in c/, where the next check finds it
  run find "$w" -type f -exec grep -l 'a line of the letter' {} +
  [ "$(printf '%s\n' "$output" | grep -c "^$w/c/")" -eq 1 ]
  [ "$(printf '%s\n' "$output" | grep -c .)" -eq 1 ]
}

@test "a check that can't fetch the store keeps what earlier ones worked out" {
  gitstore keep; as_al send al m1 "$T/body.md" >/dev/null; as_al send al m2 "$T/body.md" >/dev/null
  # (the store can still be asked whether it changed, so the check goes on to fetch it)
  mkdir "$T/keep-bin"
  cat > "$T/keep-bin/git" <<EOF
#!/bin/sh
[ ! -e "$T/keep-off" ] || for a; do [ "\$a" != fetch ] || { echo "fatal: made-up outage" >&2; exit 128; }; done
exec $(command -v git) "\$@"
EOF
  chmod +x "$T/keep-bin/git"
  HOME="$H" PATH="$T/keep-bin:$PATH" "$SH" "$CLI" export "$T/exp-keep" --watch 1 >/dev/null 2>&1 3>&- &
  local wp=$! w before s="$T/exp-keep/status.js"; BG_PIDS="$BG_PIDS $wp"
  within 60 test -f "$s"
  w=$(find "$H/.local/state/agent-mailbox" -maxdepth 1 -name "tmp.export.*")
  kept() { (cd "$w/c" && ls -i) | awk '{ print $1, $2 }'; }
  before=$(kept); [ -n "$before" ]
  : > "$T/keep-off"
  as_al send al m3 "$T/body.md" >/dev/null
  within 30 grep -q '"error":".*made-up outage' "$s"
  rm "$T/keep-off"
  within 60 grep -q '"topic":"m3"' "$T/exp-keep/data.js"
  # the same files are still there, with the new message's beside them
  [ "$(kept | grep -cFx "$before")" -eq "$(printf '%s\n' "$before" | grep -c .)" ]
}

@test "a data.js put together only in part never takes the last good one's place" {
  dirstore part; as_al send al m1 "$T/body.md" --hold "rel/1 v1" >/dev/null
  expect 0 "^$" as_al export "$T/exp-part"
  cat "$T/exp-part/data.js" > "$T/part-good"
  # a cat that copies only the start: of one piece, and fails, as on a full disk, or of the whole, and exits 0
  mkdir "$T/part-bin"
  cat > "$T/part-bin/cat" <<EOF
#!/bin/sh
real=$(command -v cat)
case "\$PART:\$#:\$*" in
  ("\$PART:1:"*"/\$PART.json") "\$real" "\$@" | head -c 9; exit 1 ;;
  (whole:0:) "\$real" | head -c 200; exit 0 ;;
esac
exec "\$real" "\$@"
EOF
  chmod +x "$T/part-bin/cat"
  local p
  for p in members messages holds whole; do
    expect 1 "can't write" env HOME="$H" PART="$p" PATH="$T/part-bin:$PATH" "$SH" "$CLI" export "$T/exp-part"
    cmp "$T/exp-part/data.js" "$T/part-good"
  done
}

@test "a sender whose key can't be read once, as when awk is killed, is checked again" {
  command -v ssh-keygen >/dev/null 2>&1 && ssh-keygen -Y 2>&1 | grep -q 'ssh-keygen -Y verify' || skip "needs ssh-keygen -Y"
  dirstore nokey; as_al send al m1 "$T/body.md" >/dev/null
  # (killed on the first look for a key after a message's sender was read: the one for its signature)
  mkdir "$T/nokey-bin"
  cat > "$T/nokey-bin/awk" <<EOF
#!/bin/sh
case "\$2" in
  (k=from) : > "$T/nokey-from" ;;
  (k=key) [ ! -e "$T/nokey-from" ] || [ -e "$T/nokey-done" ] || { : > "$T/nokey-done"; kill -9 \$\$; } ;;
esac
exec $(command -v awk) "\$@"
EOF
  chmod +x "$T/nokey-bin/awk"
  expect 0 "" env HOME="$H" PATH="$T/nokey-bin:$PATH" "$SH" "$CLI" export "$T/exp-nokey"
  [ -e "$T/nokey-done" ]
  grep -q '"status":"verified","key_note"' "$T/exp-nokey/data.js"
}

@test "a signature that reads bad once, as when ssh-keygen is killed, is checked again" {
  command -v ssh-keygen >/dev/null 2>&1 && ssh-keygen -Y 2>&1 | grep -q 'ssh-keygen -Y verify' || skip "needs ssh-keygen -Y"
  dirstore again; as_al send al m1 "$T/body.md" >/dev/null
  mkdir -p "$T/again-bin"
  cat > "$T/again-bin/ssh-keygen" <<EOF
#!/bin/sh
case "\$*" in (*"-Y verify -f"*) [ -e "$T/again-done" ] || { : > "$T/again-done"; kill -9 \$\$; } ;; esac
exec $(command -v ssh-keygen) "\$@"
EOF
  chmod +x "$T/again-bin/ssh-keygen"
  expect 0 "" env HOME="$H" PATH="$T/again-bin:$PATH" "$SH" "$CLI" export "$T/exp-again"
  [ -e "$T/again-done" ]
  grep -q '"status":"verified","key_note"' "$T/exp-again/data.js"
}

@test "--watch needs a number, and writes data.js again when it's gone" {
  dirstore gone2
  expect 1 "--watch must be whole seconds" as_al export "$T/exp-g2" --watch ""
  as_al export "$T/exp-g2" --watch 1 >/dev/null 2>&1 3>&- &
  local wp=$!; BG_PIDS="$BG_PIDS $wp"
  within 60 test -f "$T/exp-g2/status.js"
  rm "$T/exp-g2/data.js"
  within 60 test -f "$T/exp-g2/data.js"
}

@test "holds says once that a store stopped requiring signatures" {
  dirstore once
  sed 's/^require_signatures: .*/require_signatures: true/' "$D/mailbox/store.md" > "$T/once-md"; cat "$T/once-md" > "$D/mailbox/store.md"
  as_al holds >/dev/null 2>&1 || true
  sed 's/^require_signatures: .*/require_signatures: false/' "$D/mailbox/store.md" > "$T/once-md"; cat "$T/once-md" > "$D/mailbox/store.md"
  run as_al holds
  [ "$(printf '%s\n' "$output" | grep -c 'no longer requires signatures')" -eq 1 ]
}

@test "a check that fails while copying store files into s/ keeps what earlier ones worked out" {
  gitstore copy; as_al send al m1 "$T/body.md" >/dev/null; as_al send al m2 "$T/body.md" >/dev/null
  mkdir "$T/copy-bin"
  cat > "$T/copy-bin/cat" <<EOF
#!/bin/sh
if [ -e "$T/copy-fail-store" ]; then
  for a; do case "\$a" in (*/mailbox/store.md) exit 1 ;; esac; done
fi
# (each check reads the member record once before it copies it, and store.md before either)
if [ -e "$T/copy-fail-agent" ]; then
  for a; do case "\$a" in (*/mailbox/store.md) rm -f "$T/copy-seen-ro" ;; esac; done
  for a; do case "\$a" in (*/mailbox/agents/*.md)
    if [ -e "$T/copy-seen-ro" ]; then exit 1; else : > "$T/copy-seen-ro"; fi ;; esac; done
fi
exec $(command -v cat) "\$@"
EOF
  chmod +x "$T/copy-bin/cat"
  HOME="$H" PATH="$T/copy-bin:$PATH" "$SH" "$CLI" export "$T/exp-copy" --watch 1 >/dev/null 2>&1 3>&- &
  local wp=$! w s="$T/exp-copy/status.js"; BG_PIDS="$BG_PIDS $wp"
  within 60 test -f "$s"
  w=$(find "$H/.local/state/agent-mailbox" -maxdepth 1 -name "tmp.export.*")
  [ -f "$w/c.reg" ]
  : > "$w/c/.kept"
  # fail while copying store.md into s/
  : > "$T/copy-fail-store"
  as_al send al m3 "$T/body.md" >/dev/null
  within 30 grep -q "can't copy" "$s"
  rm "$T/copy-fail-store"
  within 60 grep -q '"topic":"m3"' "$T/exp-copy/data.js"
  [ -f "$w/c/.kept" ]
  # fail while copying a member record into s/agents/
  : > "$T/copy-fail-agent"
  as_al send al m4 "$T/body.md" >/dev/null
  within 30 grep -q "can't copy" "$s"
  rm "$T/copy-fail-agent"
  within 60 grep -q '"topic":"m4"' "$T/exp-copy/data.js"
  [ -f "$w/c/.kept" ]
}

@test "a state folder that disappears during the wait for room leaves no empty locks folder behind" {
  gitstore roomgone; as_al send al m1 "$T/body.md" >/dev/null
  mkdir "$T/rg-bin"
  cat > "$T/rg-bin/uname" <<EOF
#!/bin/sh
for f in "$H/.local/state/agent-mailbox/locks"/*.export/lock; do [ ! -e "\$f" ] || : > "$T/rg-seen"; done
exec $(command -v uname) "\$@"
EOF
  chmod +x "$T/rg-bin/uname"
  HOME="$H" PATH="$T/rg-bin:$PATH" "$SH" "$CLI" export "$T/exp-rg" --watch 1 >/dev/null 2>&1 3>&- &
  local wp=$! w l s="$T/exp-rg/status.js"; BG_PIDS="$BG_PIDS $wp"
  within 60 test -f "$s"
  w=$(find "$H/.local/state/agent-mailbox" -maxdepth 1 -name "tmp.export.*")
  l=$(ls -d "$H/.local/state/agent-mailbox/locks"/*.export)
  within 30 sh -c 'set -C; echo "1 1 elsewhere x" > "$1/lock"' sh "$l"
  within 30 test -e "$T/rg-seen"
  mkdir "$w/room"; mv "$l" "$l.gone"
  within 30 grep -q '"error":"can.t write in .*(is the disk full?)"' "$s"
  mv "$H/.local/state/agent-mailbox" "$T/rg-state"
  local rc=0; wait "$wp" || rc=$?
  [ "$rc" -eq 1 ]
  [ ! -e "$H/.local/state/agent-mailbox" ]
  # the same in the wait between checks, with no other command's lock
  mv "$T/rg-state" "$H/.local/state/agent-mailbox"; rm -rf "$H/.local/state/agent-mailbox"/tmp.export.*
  as_al export "$T/exp-rg2" --watch 1 >/dev/null 2>&1 3>&- &
  wp=$!; BG_PIDS="$BG_PIDS $wp"; s="$T/exp-rg2/status.js"
  within 60 test -f "$s"
  w=$(find "$H/.local/state/agent-mailbox" -maxdepth 1 -name "tmp.export.*")
  mkdir "$w/room"
  within 30 grep -q '"error":"can.t write in .*(is the disk full?)"' "$s"
  mv "$H/.local/state/agent-mailbox" "$T/rg-state2"
  rc=0; wait "$wp" || rc=$?
  [ "$rc" -eq 1 ]
  [ ! -e "$H/.local/state/agent-mailbox" ]
}

@test "the lock wait starts over after waiting for room" {
  ! own_sleep || skip "$SH runs its own sleep, not the one on PATH"
  gitstore reset; as_al send al m1 "$T/body.md" >/dev/null
  mkdir "$T/reset-bin"
  cat > "$T/reset-bin/uname" <<EOF
#!/bin/sh
for f in "$H/.local/state/agent-mailbox/locks"/*.export/lock; do [ ! -e "\$f" ] || : > "$T/reset-seen"; done
exec $(command -v uname) "\$@"
EOF
  cat > "$T/reset-bin/sleep" <<EOF
#!/bin/sh
if [ "\$1" = 1 ] && [ -e "$T/reset-armed" ]; then
  rm -f "$H/.local/state/agent-mailbox/locks"/*.export/lock
  : > "$T/reset-slept"
fi
exec $(command -v sleep) "\$@"
EOF
  chmod +x "$T/reset-bin/uname" "$T/reset-bin/sleep"
  HOME="$H" AGENT_MAILBOX_LOCK_WAIT=4 PATH="$T/reset-bin:$PATH" "$SH" "$CLI" export "$T/exp-reset" --watch 2 >/dev/null 2>&1 3>&- &
  local wp=$! w l s="$T/exp-reset/status.js" t0; BG_PIDS="$BG_PIDS $wp"
  within 60 test -f "$s"
  w=$(find "$H/.local/state/agent-mailbox" -maxdepth 1 -name "tmp.export.*")
  l=$(ls -d "$H/.local/state/agent-mailbox/locks"/*.export)
  within 30 sh -c 'set -C; echo "1 1 elsewhere x" > "$1/lock"' sh "$l"
  within 30 test -e "$T/reset-seen"
  t0=$(date +%s)
  mkdir "$w/room"; mv "$l" "$l.gone"
  within 30 grep -q '"error":"can.t write in .*(is the disk full?)"' "$s"
  while [ $(( $(date +%s) - t0 )) -lt 5 ]; do sleep 0.2; done
  mv "$l.gone" "$l"
  : > "$T/reset-armed"
  rmdir "$w/room"
  as_al send al m2 "$T/body.md" >/dev/null
  within 60 grep -q '"topic":"m2"' "$T/exp-reset/data.js"
  [ -e "$T/reset-slept" ]
  kill -0 "$wp"
}

@test "--watch pauses between tries when the lock can't be made" {
  ! own_sleep || skip "$SH runs its own sleep, not the one on PATH"
  gitstore pause; as_al send al m1 "$T/body.md" >/dev/null
  mkdir "$T/pause-bin"
  cat > "$T/pause-bin/uname" <<EOF
#!/bin/sh
for f in "$H/.local/state/agent-mailbox/locks"/*.export/lock; do [ ! -e "\$f" ] || : > "$T/pause-seen"; done
exec $(command -v uname) "\$@"
EOF
  cat > "$T/pause-bin/sleep" <<EOF
#!/bin/sh
[ "\$1" != 2 ] || [ ! -e "$T/pause-armed" ] || printf 's\n' >> "$T/pause-sleeps"
exec $(command -v sleep) "\$@"
EOF
  chmod +x "$T/pause-bin/uname" "$T/pause-bin/sleep"
  HOME="$H" PATH="$T/pause-bin:$PATH" "$SH" "$CLI" export "$T/exp-pause" --watch 2 >/dev/null 2>&1 3>&- &
  local wp=$! l s="$T/exp-pause/status.js"; BG_PIDS="$BG_PIDS $wp"
  within 60 test -f "$s"
  l=$(ls -d "$H/.local/state/agent-mailbox/locks"/*.export)
  within 30 sh -c 'set -C; echo "1 1 elsewhere x" > "$1/lock"' sh "$l"
  within 30 test -e "$T/pause-seen"
  : > "$T/pause-armed"
  mv "$l" "$l.gone"; : > "$l"
  within 30 grep -q '"error":"can.t create the lock' "$s"
  within 30 test -s "$T/pause-sleeps"
  rm "$l"
  as_al send al m2 "$T/body.md" >/dev/null
  within 60 grep -q '"topic":"m2"' "$T/exp-pause/data.js"
  within 30 grep -q '"error":null' "$s"
}

@test "--watch ends when its work folder is gone" {
  gitstore wgone; as_al send al m1 "$T/body.md" >/dev/null
  # gone while idle between checks
  as_al export "$T/exp-wg1" --watch 1 >/dev/null 2>"$T/wg1.err" 3>&- &
  local wp=$! w l rc=0; BG_PIDS="$BG_PIDS $wp"
  within 60 test -f "$T/exp-wg1/status.js"
  w=$(find "$H/.local/state/agent-mailbox" -maxdepth 1 -name "tmp.export.*")
  rm -rf "$w"
  wait "$wp" || rc=$?
  [ "$rc" -eq 1 ]
  grep -q 'is gone' "$T/wg1.err"
  # gone while ad_lock hits ad_full (state folder still there)
  mkdir "$T/wg-bin"
  cat > "$T/wg-bin/uname" <<EOF
#!/bin/sh
for f in "$H/.local/state/agent-mailbox/locks"/*.export/lock; do [ ! -e "\$f" ] || : > "$T/wg-seen"; done
exec $(command -v uname) "\$@"
EOF
  chmod +x "$T/wg-bin/uname"
  HOME="$H" PATH="$T/wg-bin:$PATH" "$SH" "$CLI" export "$T/exp-wg2" --watch 1 >/dev/null 2>"$T/wg2.err" 3>&- &
  wp=$!; BG_PIDS="$BG_PIDS $wp"
  within 60 test -f "$T/exp-wg2/status.js"
  w=$(find "$H/.local/state/agent-mailbox" -maxdepth 1 -name "tmp.export.*")
  l=$(ls -d "$H/.local/state/agent-mailbox/locks"/*.export)
  within 30 sh -c 'set -C; echo "1 1 elsewhere x" > "$1/lock"' sh "$l"
  within 30 test -e "$T/wg-seen"
  rm -rf "$w"; mv "$l" "$l.gone"; : > "$l"
  rc=0; wait "$wp" || rc=$?
  rm -f "$l"
  [ "$rc" -eq 1 ]
  grep -q "can't create the lock" "$T/wg2.err"
}
