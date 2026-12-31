#!/usr/bin/env bats
# StopFailure re-arm, delayed backoff retry, cap, reset on Stop, multi-store, guard/takeover, and 2.1.78 floor.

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

setup_file() {
  export BATS_NO_PARALLELIZE_WITHIN_FILE=true
  export T; T=$(workdir)
  export HOME="$T/home"; mkdir -p "$HOME" "$T/home-sender"
  # Primary store (alice) and sender (bob)
  "$SH" "$CLI" setup --store "$T/store1" --adapter dir --name alice >/dev/null
  "$SH" "$CLI" init >/dev/null
  "$SH" "$CLI" register --kind assistant --about "alice" --no-key >/dev/null
  HOME="$T/home-sender" "$SH" "$CLI" setup --store "$T/store1" --adapter dir --name bob >/dev/null
  HOME="$T/home-sender" "$SH" "$CLI" register --kind worker --about "bob" --no-key >/dev/null

  # Second store (alice on store2, separate config)
  export CFG1="$HOME/.config/agent-mailbox/config"
  export CFG2="$HOME/.config/agent-mailbox/store2.config"
  "$SH" "$CLI" --config "$CFG2" setup --store "$T/store2" --adapter dir --name alice >/dev/null
  "$SH" "$CLI" --config "$CFG2" init >/dev/null
  "$SH" "$CLI" --config "$CFG2" register --kind assistant --about "alice s2" --no-key >/dev/null
  HOME="$T/home-sender" "$SH" "$CLI" --config "$T/home-sender/s2.config" setup --store "$T/store2" --adapter dir --name bob >/dev/null
  HOME="$T/home-sender" "$SH" "$CLI" --config "$T/home-sender/s2.config" register --kind worker --about "bob s2" --no-key >/dev/null

  export STATE="$HOME/.local/state/agent-mailbox"
  mkdir -p "$STATE/sessions" "$STATE/session-configs" "$STATE/session-stores" "$STATE/run"
  export SID1; SID1=$(printf '%s' "$T/store1|mailbox|main" | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-16)
  export SID2; SID2=$(printf '%s' "$T/store2|mailbox|main" | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-16)
  printf 'body\n' > "$T/body.md"

  # Stand-in interactive Claude Code on a PTY (same pattern as test/state-files.bats)
  printf '%s\n' 'j=$1; shift; [ -z "${CCERR:-}" ] || exec 2>|"$CCERR"' \
    'printf "%s" "$j" | env CLAUDE_PID="$$" "$RSH" "$RHOOK"; exit $?' > "$T/cc.sh"
  printf '%s\n' 'e=$(mktemp "${TMPDIR:-/tmp}/amterm.XXXXXX") || exit 1' \
    'CCERR=$e python3 -c "import os, pty, sys' \
    'sys.exit(os.waitstatus_to_exitcode(pty.spawn(sys.argv[1:])))" "$@" < /dev/null > /dev/null 2>&1 && r=0 || r=$?' \
    'cat "$e"; rm -f "$e"; exit $r' > "$T/onterm.sh"
}

teardown() {
  local p
  for p in ${BG_PIDS:-}; do stop_tree "$p"; done
  BG_PIDS=""
  rm -f "$T/store1/mailbox/inbox/alice"/*.md "$T/store2/mailbox/inbox/alice"/*.md
  rm -rf "$STATE/later"
}

# a run that ended at its limit without waking for mail (the hook leaves out "with no new mail" when the limit runs out
# between two looks at the clock)
QUIET='daily limit( with no new mail)?; nothing to do'

# no_jq <folder>: a new folder with a link to every command on PATH but jq
no_jq() {
  local d f old_ifs=$IFS
  mkdir -p "$1"
  IFS=:
  for d in $PATH; do
    [ -d "$d" ] || continue
    for f in "$d"/*; do
      [ -x "$f" ] && [ ! -d "$f" ] || continue
      case "${f##*/}" in (jq) continue ;; esac
      [ -e "$1/${f##*/}" ] || ln -s "$f" "$1/${f##*/}" 2>/dev/null || true
    done
  done
  IFS=$old_ifs
}

need_pty() {
  command -v python3 >/dev/null 2>&1 && python3 -c 'import os, pty; os.waitstatus_to_exitcode' 2>/dev/null ||
    skip "python3 with pty and os.waitstatus_to_exitcode is required"
}

send1() { HOME="$T/home-sender" "$SH" "$CLI" send alice "$1" "$T/body.md" >/dev/null 2>&1; }
send2() { HOME="$T/home-sender" "$SH" "$CLI" --config "$T/home-sender/s2.config" send alice "$1" "$T/body.md" >/dev/null 2>&1; }

rewake_pty() {
  local j=$1; shift
  env HOME="$HOME" XDG_CONFIG_HOME= XDG_STATE_HOME= AGENT_MAILBOX_CONFIG= AGENT_MAILBOX_STATE= \
    AGENT_MAILBOX_SESSION= CLAUDE_CODE_SESSION_ID= AGENT_MAILBOX_NAME= \
    AI_AGENT=claude-code_2-1-318_harness CLAUDE_PID= CLAUDE_CODE_ENTRYPOINT= \
    AGENT_MAILBOX_REWAKE_INTERVAL=1 AGENT_MAILBOX_REWAKE_MAX=20 AGENT_MAILBOX_REWAKE_CHECK=1 \
    RSH="$SH" RHOOK="$ROOTDIR/hooks/claude-rewake.sh" "$@" \
    "$SH" "$T/onterm.sh" "$SH" "$T/cc.sh" "$j"
}

@test "hooks/hooks.json registers claude-rewake.sh on StopFailure (and not the guard)" {
  command -v jq >/dev/null 2>&1 || skip "jq required"
  local stop_cmd sf_cmd sf_count guard_count
  stop_cmd=$(jq -r '.hooks.Stop[]?.hooks[]? | select(.command | contains("claude-rewake.sh")) | "\(.command)|\(.asyncRewake)|\(.timeout)"' "$ROOTDIR/hooks/hooks.json")
  sf_cmd=$(jq -r '.hooks.StopFailure[]?.hooks[]? | select(.command | contains("claude-rewake.sh")) | "\(.command)|\(.asyncRewake)|\(.timeout)"' "$ROOTDIR/hooks/hooks.json")
  sf_count=$(jq '[.hooks.StopFailure[]?.hooks[]?] | length' "$ROOTDIR/hooks/hooks.json")
  guard_count=$(jq '[.hooks.StopFailure[]?.hooks[]? | select(.command | contains("claude-watch-guard.sh"))] | length' "$ROOTDIR/hooks/hooks.json")
  [ -n "$stop_cmd" ]
  [ "$sf_cmd" = "$stop_cmd" ] || { printf 'StopFailure entry mismatch:\n  Stop: %s\n  StopFailure: %s\n' "$stop_cmd" "$sf_cmd" >&2; return 1; }
  [ "$sf_count" -eq 1 ]
  [ "$guard_count" -eq 0 ]
}

@test "claude-rewake.sh requires Claude Code 2.1.78 or later" {
  need_pty
  local s="sf-ver"
  printf '%s alice %s\n' "$SID1" "$CFG1" > "$STATE/session-stores/$s"
  send1 ver-msg
  # 2.1.77 declines silently and leaves declined note
  expect 0 "^$" rewake_pty "{\"session_id\":\"$s\",\"prompt_id\":\"pv1\"}" AI_AGENT=claude-code_2-1-77_harness
  [ -f "$STATE/rewake/alice/$s@$SID1/declined" ]
  # 2.1.78 wakes on mail
  expect 2 "new mail for alice \(1 new message\)" rewake_pty "{\"session_id\":\"$s\",\"prompt_id\":\"pv2\"}" AI_AGENT=claude-code_2-1-78_harness
}

@test "StopFailure re-arms after a failed turn that no mail started and wakes when new mail arrives" {
  need_pty
  local s="sf-rearm" out="$T/sf-rearm.out"
  local run_d="$STATE/rewake/alice/$s@$SID1"
  printf '%s alice %s\n' "$SID1" "$CFG1" > "$STATE/session-stores/$s"
  rm -rf "$run_d" "$out"

  # Start StopFailure hook in background (no prompt_id, no stop_hook_active, only error)
  rewake_pty "{\"session_id\":\"$s\",\"hook_event_name\":\"StopFailure\",\"error\":\"api_error\",\"error_details\":\"HTTP 400\"}" \
    AGENT_MAILBOX_REWAKE_MAX=20 > "$out" 2>&1 3>&- &
  local hp=$!; BG_PIDS="$BG_PIDS $hp"
  within 10 test -s "$run_d/child"
  # Still running (didn't wake spuriously)
  kill -0 "$hp" 2>/dev/null
  # New mail arrives -> wakes promptly
  send1 after-fail
  local rc=0
  wait "$hp" || rc=$?
  [ "$rc" -eq 2 ] || { printf 'expected exit 2, got %s:\n%s\n' "$rc" "$(cat "$out")" >&2; return 1; }
  grep -Eq "new mail for alice \(1 new message\)" "$out"
}

@test "StopFailure retries failed-turn mail with doubling backoff, caps it, and resets on normal Stop" {
  need_pty
  local s="sf-backoff" t0 t1 dt
  local run_d="$STATE/rewake/alice/$s@$SID1"
  printf '%s alice %s\n' "$SID1" "$CFG1" > "$STATE/session-stores/$s"
  rm -rf "$run_d"

  # Initial wake for m1
  send1 m1
  expect 2 "new mail for alice \(1 new message\)" \
    rewake_pty "{\"session_id\":\"$s\",\"hook_event_name\":\"Stop\",\"prompt_id\":\"p0\"}"

  # 1st StopFailure: waits 2s (rmin=2, rmax=6), then wakes for m1
  t0=$(date +%s)
  expect 2 "mail still waiting for alice \(1 message\)" \
    rewake_pty "{\"session_id\":\"$s\",\"hook_event_name\":\"StopFailure\",\"error\":\"rate_limit\"}" \
    AGENT_MAILBOX_REWAKE_RETRY=2 AGENT_MAILBOX_REWAKE_RETRY_MAX=6 AGENT_MAILBOX_REWAKE_MAX=25
  t1=$(date +%s); dt=$((t1 - t0))
  [ "$dt" -ge 2 ] || { echo "1st failure woke too fast (${dt}s, wanted >= 2s)" >&2; return 1; }
  [ "$(cat "$run_d/backoff")" = 2 ]

  # 2nd StopFailure: doubles to 4s
  t0=$(date +%s)
  expect 2 "mail still waiting for alice \(1 message\)" \
    rewake_pty "{\"session_id\":\"$s\",\"hook_event_name\":\"StopFailure\",\"error\":\"rate_limit\"}" \
    AGENT_MAILBOX_REWAKE_RETRY=2 AGENT_MAILBOX_REWAKE_RETRY_MAX=6 AGENT_MAILBOX_REWAKE_MAX=25
  t1=$(date +%s); dt=$((t1 - t0))
  [ "$dt" -ge 4 ] || { echo "2nd failure woke too fast (${dt}s, wanted >= 4s)" >&2; return 1; }
  [ "$(cat "$run_d/backoff")" = 4 ]

  # 3rd StopFailure: capped at 6s (not 8s)
  t0=$(date +%s)
  expect 2 "mail still waiting for alice \(1 message\)" \
    rewake_pty "{\"session_id\":\"$s\",\"hook_event_name\":\"StopFailure\",\"error\":\"rate_limit\"}" \
    AGENT_MAILBOX_REWAKE_RETRY=2 AGENT_MAILBOX_REWAKE_RETRY_MAX=6 AGENT_MAILBOX_REWAKE_MAX=25
  t1=$(date +%s); dt=$((t1 - t0))
  [ "$dt" -ge 6 ] || { echo "3rd failure woke too fast (${dt}s, wanted >= 6s)" >&2; return 1; }
  [ "$(cat "$run_d/backoff")" = 6 ]

  # Normal Stop resets retry and backoff, and leaves m1 quiet
  expect 2 "$QUIET" \
    rewake_pty "{\"session_id\":\"$s\",\"hook_event_name\":\"Stop\",\"prompt_id\":\"p1\"}" \
    AGENT_MAILBOX_REWAKE_MAX=4
  [ ! -e "$run_d/backoff" ]

  # Next failed wake starts back at rmin (2s), not 6s
  send1 m2
  expect 2 "new mail for alice \(1 new message\)" \
    rewake_pty "{\"session_id\":\"$s\",\"hook_event_name\":\"Stop\",\"prompt_id\":\"p2\"}"
  t0=$(date +%s)
  expect 2 "mail still waiting for alice \(2 messages\)" \
    rewake_pty "{\"session_id\":\"$s\",\"hook_event_name\":\"StopFailure\",\"error\":\"server_error\"}" \
    AGENT_MAILBOX_REWAKE_RETRY=2 AGENT_MAILBOX_REWAKE_RETRY_MAX=6 AGENT_MAILBOX_REWAKE_MAX=25
  t1=$(date +%s); dt=$((t1 - t0))
  [ "$dt" -ge 2 ] || { echo "post-reset failure woke too fast (${dt}s)" >&2; return 1; }
  [ "$(cat "$run_d/backoff")" = 2 ]
}

@test "with no settings, the hook looks for mail every 2 minutes and retries 5 minutes after a failed turn" {
  need_pty
  local s="sf-defaults" h="$STATE/run/alice@$SID1.health"
  local run_d="$STATE/rewake/alice/$s@$SID1"
  printf '%s alice %s\n' "$SID1" "$CFG1" > "$STATE/session-stores/$s"
  rm -rf "$run_d"
  send1 defaults
  expect 2 "new mail for alice \(1 new message\)" \
    rewake_pty "{\"session_id\":\"$s\",\"hook_event_name\":\"Stop\",\"prompt_id\":\"pd0\"}"
  rm -f "$h"
  rewake_pty "{\"session_id\":\"$s\",\"hook_event_name\":\"StopFailure\",\"error\":\"rate_limit\"}" \
    AGENT_MAILBOX_REWAKE_INTERVAL= AGENT_MAILBOX_REWAKE_RETRY= AGENT_MAILBOX_REWAKE_RETRY_MAX= \
    AGENT_MAILBOX_REWAKE_MAX= > /dev/null 2>&1 3>&- &
  BG_PIDS="$BG_PIDS $!"
  within 10 grep -qs '^interval ' "$h"
  expect 0 "^interval 120$" cat "$h"
  expect 0 "^300$" cat "$run_d/backoff"
}

@test "new mail wakes at once during StopFailure backoff" {
  need_pty
  local s="sf-newmail" out="$T/sf-newmail.out" t0 t1 dt
  local run_d="$STATE/rewake/alice/$s@$SID1"
  printf '%s alice %s\n' "$SID1" "$CFG1" > "$STATE/session-stores/$s"
  rm -rf "$run_d" "$out"

  send1 failed-m1
  expect 2 "new mail for alice \(1 new message\)" \
    rewake_pty "{\"session_id\":\"$s\",\"hook_event_name\":\"Stop\",\"prompt_id\":\"pn1\"}"

  # Start StopFailure with a 30s retry delay
  rm -f "$run_d/child" "$run_d/pid"
  t0=$(date +%s)
  rewake_pty "{\"session_id\":\"$s\",\"hook_event_name\":\"StopFailure\",\"error\":\"api_error\"}" \
    AGENT_MAILBOX_REWAKE_RETRY=30 AGENT_MAILBOX_REWAKE_RETRY_MAX=60 AGENT_MAILBOX_REWAKE_MAX=60 > "$out" 2>&1 3>&- &
  local hp=$!; BG_PIDS="$BG_PIDS $hp"
  within 10 test -s "$run_d/pid"
  within 10 test -s "$run_d/child"
  # Send a new message immediately -> must wake right away, not after 30s
  send1 urgent-m2
  local rc=0
  wait "$hp" || rc=$?
  t1=$(date +%s); dt=$((t1 - t0))
  [ "$rc" -eq 2 ] || { printf 'expected exit 2, got %s:\n%s\n' "$rc" "$(cat "$out")" >&2; return 1; }
  grep -Eq "new mail for alice \(1 new message\)" "$out"
  [ "$dt" -lt 15 ] || { echo "new mail waited ${dt}s during 30s backoff" >&2; return 1; }
}

@test "after a failed turn, mail left in the inbox is announced again unless marked later, and a normal Stop cancels it" {
  need_pty
  local s="sf-quiet"
  local run_d="$STATE/rewake/alice/$s@$SID1"
  printf '%s alice %s\n' "$SID1" "$CFG1" > "$STATE/session-stores/$s"
  rm -rf "$run_d"

  # 1. m0 is woken, then a normal Stop leaves it unconsumed: quiet
  send1 quiet-m0
  expect 2 "new mail for alice \(1 new message\)" \
    rewake_pty "{\"session_id\":\"$s\",\"hook_event_name\":\"Stop\",\"prompt_id\":\"pq0\"}"
  expect 2 "$QUIET" \
    rewake_pty "{\"session_id\":\"$s\",\"hook_event_name\":\"Stop\",\"prompt_id\":\"pq1\",\"stop_hook_active\":true}" \
    AGENT_MAILBOX_REWAKE_MAX=4

  # 2. New m1 wakes and its turn fails: both are still in the inbox, so both are announced again
  send1 fail-m1
  expect 2 "new mail for alice \(1 new message\)" \
    rewake_pty "{\"session_id\":\"$s\",\"hook_event_name\":\"Stop\",\"prompt_id\":\"pq2\"}"
  expect 2 "mail still waiting for alice \(2 messages\)" \
    rewake_pty "{\"session_id\":\"$s\",\"hook_event_name\":\"StopFailure\",\"error\":\"api_error\"}" \
    AGENT_MAILBOX_REWAKE_RETRY=2 AGENT_MAILBOX_REWAKE_MAX=15

  # 3. Marked `later`, neither is
  local f
  for f in $("$SH" "$CLI" list | grep -E 'quiet-m0|fail-m1' | sed 's#.*/##'); do "$SH" "$CLI" later "$f" >/dev/null; done
  expect 2 "$QUIET" \
    rewake_pty "{\"session_id\":\"$s\",\"hook_event_name\":\"StopFailure\",\"error\":\"api_error\"}" \
    AGENT_MAILBOX_REWAKE_RETRY=1 AGENT_MAILBOX_REWAKE_RETRY_MAX=2 AGENT_MAILBOX_REWAKE_MAX=6

  # 4. A normal Stop arriving while a StopFailure hook is waiting in backoff cancels its retry
  expect 2 "$QUIET" \
    rewake_pty "{\"session_id\":\"$s\",\"hook_event_name\":\"Stop\",\"prompt_id\":\"pq3\"}" \
    AGENT_MAILBOX_REWAKE_MAX=4
  send1 cancel-m2
  expect 2 "new mail for alice \(1 new message\)" \
    rewake_pty "{\"session_id\":\"$s\",\"hook_event_name\":\"Stop\",\"prompt_id\":\"pq4\"}"
  local out="$T/sf-cancel.out"
  rm -f "$out" "$run_d/child" "$run_d/pid"
  rewake_pty "{\"session_id\":\"$s\",\"hook_event_name\":\"StopFailure\",\"error\":\"api_error\"}" \
    AGENT_MAILBOX_REWAKE_RETRY=5 AGENT_MAILBOX_REWAKE_MAX=12 > "$out" 2>&1 3>&- &
  local hp=$!; BG_PIDS="$BG_PIDS $hp"
  within 10 test -s "$run_d/pid"
  within 10 test -s "$run_d/child"
  # Normal Stop arrives while StopFailure hook is still alive -> clears retry and exits 0 (keeps watcher running)
  expect 0 "^$" rewake_pty "{\"session_id\":\"$s\",\"hook_event_name\":\"Stop\",\"prompt_id\":\"pq5\"}"
  local rc=0
  wait "$hp" || rc=$?
  [ "$rc" -eq 2 ]
  grep -Eq "$QUIET" "$out" || { printf 'expected quiet daily limit after Stop cancelled retry:\n%s\n' "$(cat "$out")" >&2; return 1; }
}

@test "multi-store StopFailure retries only the store with mail waiting, and wakes at once for new mail on the other" {
  need_pty
  local s="sf-multi"
  local d1="$STATE/rewake/alice/$s@$SID1" d2="$STATE/rewake/alice/$s@$SID2"
  printf '%s alice %s\n%s alice %s\n' "$SID1" "$CFG1" "$SID2" "$CFG2" > "$STATE/session-stores/$s"
  rm -rf "$d1" "$d2"

  # Store 1 wakes the session; Store 2 has no mail
  send1 multi-s1
  expect 2 "new mail for alice \(1 new message\)" \
    rewake_pty "{\"session_id\":\"$s\",\"hook_event_name\":\"Stop\",\"prompt_id\":\"pm0\"}"

  # StopFailure retries Store 1 after backoff
  local t0 t1 dt
  t0=$(date +%s)
  expect 2 "mail still waiting for alice \(1 message\)" \
    rewake_pty "{\"session_id\":\"$s\",\"hook_event_name\":\"StopFailure\",\"error\":\"api_error\"}" \
    AGENT_MAILBOX_REWAKE_RETRY=2 AGENT_MAILBOX_REWAKE_RETRY_MAX=6 AGENT_MAILBOX_REWAKE_MAX=25
  t1=$(date +%s); dt=$((t1 - t0))
  [ "$dt" -ge 2 ] || { echo "multi-store retry woke too fast (${dt}s)" >&2; return 1; }
  [ "$(cat "$d1/backoff")" = 2 ]
  [ ! -e "$d2/backoff" ]

  # New mail on Store 2 during Store 1's long backoff wakes immediately naming Store 2's config
  local out="$T/sf-multi.out"
  rm -f "$out" "$d1/child" "$d1/pid" "$d2/child" "$d2/pid"
  t0=$(date +%s)
  rewake_pty "{\"session_id\":\"$s\",\"hook_event_name\":\"StopFailure\",\"error\":\"api_error\"}" \
    AGENT_MAILBOX_REWAKE_RETRY=30 AGENT_MAILBOX_REWAKE_RETRY_MAX=60 AGENT_MAILBOX_REWAKE_MAX=60 > "$out" 2>&1 3>&- &
  local hp=$!; BG_PIDS="$BG_PIDS $hp"
  within 10 test -s "$d2/pid"
  within 10 test -s "$d2/child"
  send2 multi-s2
  local rc=0
  wait "$hp" || rc=$?
  t1=$(date +%s); dt=$((t1 - t0))
  [ "$rc" -eq 2 ] || { printf 'expected exit 2, got %s:\n%s\n' "$rc" "$(cat "$out")" >&2; return 1; }
  grep -Fq "store2.config" "$out" || { printf 'expected store2 notice:\n%s\n' "$(cat "$out")" >&2; return 1; }
  [ "$dt" -lt 15 ] || { echo "store2 new mail waited ${dt}s during store1 backoff" >&2; return 1; }

  # Normal Stop clears retry and backoff on both stores
  expect 2 "$QUIET" \
    rewake_pty "{\"session_id\":\"$s\",\"hook_event_name\":\"Stop\",\"prompt_id\":\"pm1\",\"stop_hook_active\":true}" \
    AGENT_MAILBOX_REWAKE_MAX=4
  [ ! -e "$d1/backoff" ]
  [ ! -e "$d2/backoff" ]
}

@test "Stop guard and refresh takeover work when Stop and StopFailure hooks meet (and without jq)" {
  need_pty
  local s="sf-meet" out1="$T/sf-m1.out" out2="$T/sf-m2.out"
  local run_d="$STATE/rewake/alice/$s@$SID1"
  printf '%s alice %s\n' "$SID1" "$CFG1" > "$STATE/session-stores/$s"
  rm -rf "$run_d" "$out1" "$out2"

  # 1. StopFailure (no prompt_id, no stop_hook_active) starts a live hook; Stop guard lets a subsequent Stop through
  rewake_pty "{\"session_id\":\"$s\",\"hook_event_name\":\"StopFailure\",\"error\":\"api_error\"}" \
    AGENT_MAILBOX_REWAKE_MAX=60 > "$out1" 2>&1 3>&- &
  local hp1=$!; BG_PIDS="$BG_PIDS $hp1"
  within 10 test -s "$run_d/child"
  local pid1; pid1=$(cut -d' ' -f1 "$run_d/pid")

  if command -v jq >/dev/null 2>&1; then
    run env HOME="$HOME" XDG_STATE_HOME= AGENT_MAILBOX_STATE= \
      "$SH" "$ROOTDIR/hooks/claude-watch-guard.sh" <<EOF
{"session_id":"$s","prompt_id":"pm-guard"}
EOF
    [ "$status" -eq 0 ] && [ -z "$output" ] || { printf 'guard blocked live StopFailure hook (%s):\n%s\n' "$status" "$output" >&2; return 1; }
  fi

  # 2. An older StopFailure hook is cleanly taken over by a Stop hook past REFRESH
  sleep 2
  rewake_pty "{\"session_id\":\"$s\",\"hook_event_name\":\"Stop\",\"prompt_id\":\"pm-take\"}" \
    AGENT_MAILBOX_REWAKE_REFRESH=1 AGENT_MAILBOX_REWAKE_MAX=60 > "$out2" 2>&1 3>&- &
  local hp2=$!; BG_PIDS="$BG_PIDS $hp2"
  within 10 sh -c "p=\$(cut -d' ' -f1 '$run_d/pid' 2>/dev/null); [ -n \"\$p\" ] && [ \"\$p\" != '$pid1' ]"
  local rc1=0; wait "$hp1" || rc1=$?
  [ "$rc1" -eq 0 ] || { echo "old StopFailure hook exited $rc1 on Stop takeover, wanted 0" >&2; return 1; }
  local pid2; pid2=$(cut -d' ' -f1 "$run_d/pid")

  # 3. And an older Stop hook is cleanly taken over by a StopFailure hook past REFRESH
  sleep 2
  local out3="$T/sf-m3.out"
  rewake_pty "{\"session_id\":\"$s\",\"hook_event_name\":\"StopFailure\",\"error\":\"api_error\"}" \
    AGENT_MAILBOX_REWAKE_REFRESH=1 AGENT_MAILBOX_REWAKE_MAX=60 > "$out3" 2>&1 3>&- &
  local hp3=$!; BG_PIDS="$BG_PIDS $hp3"
  within 10 sh -c "p=\$(cut -d' ' -f1 '$run_d/pid' 2>/dev/null); [ -n \"\$p\" ] && [ \"\$p\" != '$pid2' ]"
  local rc2=0; wait "$hp2" || rc2=$?
  [ "$rc2" -eq 0 ] || { echo "old Stop hook exited $rc2 on StopFailure takeover, wanted 0" >&2; return 1; }
  stop_tree "$hp3"; wait "$hp3" 2>/dev/null || true

  # 4. StopFailure detection works without jq on PATH (error field alone, no hook_event_name)
  local nojq="$T/nojq-bin"; no_jq "$nojq"
  run env PATH="$nojq" "$SH" -c "command -v jq || exit 1"
  [ "$status" -ne 0 ]
  local s2="sf-nojq"
  local d_nojq="$STATE/rewake/alice/$s2@$SID1"
  printf '%s alice %s\n' "$SID1" "$CFG1" > "$STATE/session-stores/$s2"
  send1 nojq-m1
  expect 2 "new mail for alice \(1 new message\)" \
    rewake_pty "{\"session_id\":\"$s2\",\"prompt_id\":\"pnj1\"}" PATH="$nojq"
  expect 2 "mail still waiting for alice \(1 message\)" \
    rewake_pty "{\"session_id\":\"$s2\",\"error\":\"api_error\"}" PATH="$nojq" \
    AGENT_MAILBOX_REWAKE_RETRY=2 AGENT_MAILBOX_REWAKE_MAX=15
  [ "$(cat "$d_nojq/backoff")" = 2 ]
}

# ev <event> [<more fields>]: that event's input for session $s
ev() { printf '{"session_id":"%s","hook_event_name":"%s"%s}' "$s" "$1" "${2:-}"; }
# session <name>: a new session on the first store, with no hook state, and the settings a retry test uses
session() {
  s=$1; run_d="$STATE/rewake/alice/$s@$SID1"; rm -rf "$run_d"
  printf '%s alice %s\n' "$SID1" "$CFG1" > "$STATE/session-stores/$s"
}

@test "a subagent's API error starts no watcher and changes nothing" {
  need_pty
  session sf-agent
  local nojq="$T/nojq-agent"
  send1 agent-m1
  expect 2 "new mail for alice" rewake_pty "$(ev Stop ',"prompt_id":"pa0"')"
  cp "$run_d/woke" "$T/retry-before"
  expect 0 "^$" rewake_pty "$(ev StopFailure ',"prompt_id":"pa1","agent_id":"a1","error":"unknown"')" AGENT_MAILBOX_REWAKE_MAX=4
  [ ! -e "$run_d/due" ]
  cmp "$run_d/woke" "$T/retry-before"
  no_jq "$nojq"
  expect 0 "^$" rewake_pty "$(ev StopFailure ',"prompt_id":"pa1","agent_id":"a1","error":"unknown"')" \
    AGENT_MAILBOX_REWAKE_MAX=4 PATH="$nojq"
  [ ! -e "$run_d/due" ]
}

@test "mail that came during a user's turn is retried when the turn it then gets fails, however many turns came first" {
  need_pty
  session sf-queued
  send1 queued-m1
  expect 2 "new mail for alice" rewake_pty "$(ev Stop ',"prompt_id":"pu0"')"
  # the user's turn, already running at the wake, ends (stop_hook_active false); then the mail's own turn fails
  expect 2 "$QUIET" rewake_pty "$(ev Stop ',"prompt_id":"pu1","stop_hook_active":false')" AGENT_MAILBOX_REWAKE_MAX=4
  expect 2 "mail still waiting for alice \(1 message\)" \
    rewake_pty "$(ev StopFailure ',"prompt_id":"pu2","error":"unknown"')" AGENT_MAILBOX_REWAKE_RETRY=2
  expect 2 "$QUIET" rewake_pty "$(ev Stop ',"prompt_id":"pu3","stop_hook_active":true')" AGENT_MAILBOX_REWAKE_MAX=4
  expect 2 "$QUIET" rewake_pty "$(ev Stop ',"prompt_id":"pu4","stop_hook_active":false')" AGENT_MAILBOX_REWAKE_MAX=4
  expect 2 "mail still waiting for alice \(1 message\)" \
    rewake_pty "$(ev StopFailure ',"prompt_id":"pu5","error":"unknown"')" AGENT_MAILBOX_REWAKE_RETRY=2
}

@test "a failed turn takes over from a hook a compaction started in it, and the mail is retried" {
  need_pty
  session sf-compact
  local out="$T/sf-compact.out" hp rc=0
  send1 compact-m1
  expect 2 "new mail for alice" rewake_pty "$(ev Stop ',"prompt_id":"pc0"')"
  rm -f "$run_d/child"
  rewake_pty "$(ev SessionStart ',"prompt_id":"pc1","source":"compact"')" AGENT_MAILBOX_REWAKE_MAX=60 > "$out" 2>&1 3>&- &
  hp=$!; BG_PIDS="$BG_PIDS $hp"
  within 20 test -s "$run_d/child"
  expect 2 "mail still waiting for alice \(1 message\)" \
    rewake_pty "$(ev StopFailure ',"prompt_id":"pc1","error":"unknown"')" AGENT_MAILBOX_REWAKE_RETRY=2
  wait "$hp" || rc=$?
  [ "$rc" -eq 0 ]
}

@test "a retry still set when the session is resumed wakes it then" {
  need_pty
  session sf-resume
  local hp
  send1 resume-m1
  expect 2 "new mail for alice" rewake_pty "$(ev Stop ',"prompt_id":"pr0"')"
  rm -f "$run_d/child"
  rewake_pty "$(ev StopFailure ',"prompt_id":"pr1","error":"unknown"')" \
    AGENT_MAILBOX_REWAKE_RETRY=6 AGENT_MAILBOX_REWAKE_MAX=60 > /dev/null 2>&1 3>&- &
  hp=$!; BG_PIDS="$BG_PIDS $hp"
  within 20 test -s "$run_d/child"
  stop_tree "$hp"; wait "$hp" 2>/dev/null || true
  expect 2 "mail still waiting for alice \(1 message\)" rewake_pty "$(ev SessionStart ',"source":"resume"')"
  [ ! -e "$run_d/due" ]
}

@test "after a compaction and mail in one turn, that turn's end still starts a watcher" {
  need_pty
  session sf-midturn
  send1 mid-m1
  expect 2 "new mail for alice" rewake_pty "$(ev Stop ',"prompt_id":"pt0"')"
  send1 mid-m2
  expect 2 "new mail for alice \(1 new message\)" rewake_pty "$(ev SessionStart ',"prompt_id":"pt1","source":"compact"')"
  expect 2 "$QUIET" rewake_pty "$(ev Stop ',"prompt_id":"pt1","stop_hook_active":true')" AGENT_MAILBOX_REWAKE_MAX=4
}

@test "mail is retried when another Stop hook had continued the turn it came in" {
  need_pty
  session sf-cont
  send1 cont-m1
  expect 2 "new mail for alice" rewake_pty "$(ev Stop ',"prompt_id":"pe0","stop_hook_active":false')"
  # that turn's last Stop, with the same prompt; then the mail's own turn fails
  run rewake_pty "$(ev Stop ',"prompt_id":"pe0","stop_hook_active":true')" AGENT_MAILBOX_REWAKE_MAX=3
  expect 2 "mail still waiting for alice \(1 message\)" \
    rewake_pty "$(ev StopFailure ',"prompt_id":"pe1","error":"unknown"')" AGENT_MAILBOX_REWAKE_RETRY=2 AGENT_MAILBOX_REWAKE_MAX=8
}

@test "a retry whose wake waits behind a user's turn is retried again when its own turn fails" {
  need_pty
  session sf-behind
  send1 behind-m1
  expect 2 "new mail for alice" rewake_pty "$(ev Stop ',"prompt_id":"pf0"')"
  expect 2 "mail still waiting for alice \(1 message\)" rewake_pty "$(ev StopFailure ',"prompt_id":"pf1","error":"unknown"')" AGENT_MAILBOX_REWAKE_RETRY=2
  expect 2 "$QUIET" rewake_pty "$(ev Stop ',"prompt_id":"pf2","stop_hook_active":false')" AGENT_MAILBOX_REWAKE_MAX=3
  expect 2 "mail still waiting for alice \(1 message\)" \
    rewake_pty "$(ev StopFailure ',"prompt_id":"pf3","error":"unknown"')" AGENT_MAILBOX_REWAKE_RETRY=2 AGENT_MAILBOX_REWAKE_MAX=8
}

@test "new mail that comes after a retry found nothing waiting is announced as new" {
  need_pty
  session sf-after
  local out="$T/sf-after.out" f hp rc=0
  send1 after-m1
  expect 2 "new mail for alice" rewake_pty "$(ev Stop ',"prompt_id":"pg0"')"
  rm -f "$run_d/child"
  rewake_pty "$(ev StopFailure ',"prompt_id":"pg1","error":"unknown"')" AGENT_MAILBOX_REWAKE_RETRY=4 > "$out" 2>&1 3>&- &
  hp=$!; BG_PIDS="$BG_PIDS $hp"
  within 20 test -s "$run_d/child"
  f=$("$SH" "$CLI" list | sed -n 's#.*/\(.*after-m1\.md\)$#\1#p')
  "$SH" "$CLI" consume "$f" >/dev/null
  sleep 6
  send1 after-m2
  wait "$hp" || rc=$?
  [ "$rc" -eq 2 ]
  grep -Eq "new mail for alice \(1 new message\)" "$out"
}
