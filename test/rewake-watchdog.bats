#!/usr/bin/env bats
# test/rewake-watchdog.bats: the claude-rewake.sh watchdog loop stops the hook when its parent shell or Claude Code
# exits (with the PTY still open and no mail arriving), and exits itself if the hook is killed outright.
# Run with bats-core: `bats test/rewake-watchdog.bats` (also picked up by `test/run.sh`'s bats section).

load helpers

stop_tree() {
  local c
  for c in $(ps -eo pid=,ppid= | awk -v p="$1" '$2 == p { print $1 }'); do stop_tree "$c"; done
  kill -TERM "$1" 2>/dev/null || true
  kill -KILL "$1" 2>/dev/null || true
}

need_pty() {
  command -v python3 >/dev/null 2>&1 && python3 -c 'import os, pty; os.waitstatus_to_exitcode' 2>/dev/null ||
    skip "python3 with pty and os.waitstatus_to_exitcode is required"
}

# up_pid <file>: wait up to 15 s for <file>'s first field to name a live pid
up_pid() {
  local n=0 p=""
  while [ "$n" -lt 150 ]; do
    p=$(cut -d' ' -f1 "$1" 2>/dev/null || true)
    case "$p" in ([0-9]*) if kill -0 "$p" 2>/dev/null; then return 0; fi ;; esac
    sleep 0.1
    n=$((n + 1))
  done
  return 1
}

# wait_dead <pid> [tenths]: wait up to <tenths>/10 s (default 80 = 8 s) for <pid> to exit (or become a zombie)
wait_dead() {
  local p=$1 lim=${2:-80} n=0 st
  while [ "$n" -lt "$lim" ]; do
    if ! kill -0 "$p" 2>/dev/null; then return 0; fi
    if [ -r "/proc/$p/stat" ]; then
      st=$(cat "/proc/$p/stat" 2>/dev/null || true)
      st=${st##*') '}
      case "$st" in (Z*) return 0 ;; esac
    else
      case "$(ps -o stat= -p "$p" 2>/dev/null | tr -d ' ')" in (Z*) return 0 ;; esac
    fi
    sleep 0.1
    n=$((n + 1))
  done
  return 1
}

setup_file() {
  export BATS_NO_PARALLELIZE_WITHIN_FILE=true
  export T; T=$(workdir)
  export HOME="$T/home"; mkdir -p "$HOME"
  "$SH" "$CLI" setup --store "$T/store" --adapter dir --name alice >/dev/null
  "$SH" "$CLI" init >/dev/null
  "$SH" "$CLI" register --kind test --about "watchdog test" --no-key >/dev/null
  export STATE="$HOME/.local/state/agent-mailbox"
  export SID; SID=$(printf '%s' "$T/store|mailbox|main" | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-16)
  export CFG="$HOME/.config/agent-mailbox/config"
  mkdir -p "$STATE/session-stores"
  printf '%s alice %s\n' "$SID" "$CFG" > "$STATE/session-stores/wd1"
  export RUN_DIR="$STATE/rewake/alice/wd1@$SID"
}

setup() {
  BG_PID=""
  EXTRA_PIDS=""
  rm -rf "$RUN_DIR"
  rm -f "$STATE/run/alice.pid" "$STATE/run/alice@$SID.pid"
}

teardown() {
  local p
  if [ -f "$RUN_DIR/pid" ]; then
    p=$(cut -d' ' -f1 "$RUN_DIR/pid" 2>/dev/null || true)
    [ -z "$p" ] || stop_tree "$p"
  fi
  for p in $EXTRA_PIDS; do stop_tree "$p"; done
  if [ -n "${BG_PID:-}" ]; then
    stop_tree "$BG_PID"
    wait "$BG_PID" 2>/dev/null || true
  fi
  rm -rf "$RUN_DIR"
  rm -f "$STATE/run/alice.pid" "$STATE/run/alice@$SID.pid"
  return 0
}

@test "rewake watchdog stops the hook when its parent shell dies while Claude Code and PTY stay alive" {
  need_pty
  local topf="$T/top.pid" hp tp
  rm -f "$topf"
  # cc.sh stays alive on the PTY (holding both CLAUDE_PID and the PTY open); its child shell `top` starts the hook.
  # Killing `top` delivers no SIGHUP to the hook and no mail arrives, so only the watchdog's `live "$top"` check stops it.
  cat > "$T/wd-top-cc.sh" <<'EOF'
CC=$$
"$RSH" -c 'echo $$ > "$TOPF"; printf "{\"session_id\":\"wd1\"}" | env HOME="$RH" XDG_CONFIG_HOME= XDG_STATE_HOME= AGENT_MAILBOX_CONFIG= AGENT_MAILBOX_STATE= AGENT_MAILBOX_SESSION= CLAUDE_CODE_SESSION_ID= AGENT_MAILBOX_NAME= AI_AGENT=claude-code_2-1-318_harness CLAUDE_PID="$1" CLAUDE_CODE_ENTRYPOINT= AGENT_MAILBOX_REWAKE_INTERVAL=1 AGENT_MAILBOX_REWAKE_MAX=60 AGENT_MAILBOX_REWAKE_CHECK=1 "$RSH" "$RHOOK" >/dev/null 2>&1; sleep 30' sh "$CC" &
wait
sleep 30
EOF
  env RH="$HOME" RSH="$SH" RHOOK="$ROOTDIR/hooks/claude-rewake.sh" TOPF="$topf" \
    python3 -c 'import os, pty, sys; sys.exit(os.waitstatus_to_exitcode(pty.spawn(sys.argv[1:])))' \
    "$SH" "$T/wd-top-cc.sh" < /dev/null > /dev/null 2>&1 3>&- &
  BG_PID=$!

  up_pid "$RUN_DIR/pid"
  up_pid "$topf"
  hp=$(cut -d' ' -f1 "$RUN_DIR/pid")
  tp=$(cat "$topf")
  EXTRA_PIDS="$hp"

  # wait for the hook's watcher to be running so we know the watchdog loop is active
  up_pid "$RUN_DIR/child"
  kill -KILL "$tp" 2>/dev/null || true

  wait_dead "$hp" 80
  [ ! -e "$RUN_DIR/pid" ]
}

@test "rewake watchdog stops the hook when Claude Code dies while the parent shell and PTY stay alive" {
  need_pty
  local ccf="$T/cc.pid" hp cp
  rm -f "$ccf"
  # outer holder keeps the PTY open and reaps cc.sh; cc.sh starts a child shell `top` that stays alive while running the
  # hook. Killing cc.sh removes CLAUDE_PID while `top` and the PTY stay alive and no mail arrives, so only the watchdog's
  # `live "$ccpid"` check stops the hook.
  cat > "$T/wd-cc-child.sh" <<'EOF'
echo $$ > "$CCF"
"$RSH" -c 'printf "{\"session_id\":\"wd1\"}" | env HOME="$RH" XDG_CONFIG_HOME= XDG_STATE_HOME= AGENT_MAILBOX_CONFIG= AGENT_MAILBOX_STATE= AGENT_MAILBOX_SESSION= CLAUDE_CODE_SESSION_ID= AGENT_MAILBOX_NAME= AI_AGENT=claude-code_2-1-318_harness CLAUDE_PID="$1" CLAUDE_CODE_ENTRYPOINT= AGENT_MAILBOX_REWAKE_INTERVAL=1 AGENT_MAILBOX_REWAKE_MAX=60 AGENT_MAILBOX_REWAKE_CHECK=1 "$RSH" "$RHOOK" >/dev/null 2>&1; sleep 30' sh "$$" &
sleep 30
EOF
  env RH="$HOME" RSH="$SH" RHOOK="$ROOTDIR/hooks/claude-rewake.sh" CCF="$ccf" \
    python3 -c 'import os, pty, sys; sys.exit(os.waitstatus_to_exitcode(pty.spawn(sys.argv[1:])))' \
    "$SH" -c '"$RSH" "$1" & wait; sleep 30' sh "$T/wd-cc-child.sh" < /dev/null > /dev/null 2>&1 3>&- &
  BG_PID=$!

  up_pid "$RUN_DIR/pid"
  up_pid "$ccf"
  hp=$(cut -d' ' -f1 "$RUN_DIR/pid")
  cp=$(cat "$ccf")
  EXTRA_PIDS="$hp"

  up_pid "$RUN_DIR/child"
  kill -KILL "$cp" 2>/dev/null || true

  wait_dead "$hp" 80
  [ ! -e "$RUN_DIR/pid" ]
}

@test "rewake watchdog exits on its own when the hook is killed outright with SIGKILL" {
  need_pty
  local hp ch dog="" c
  cat > "$T/wd-hook-kill.sh" <<'EOF'
printf '{"session_id":"wd1"}' | env HOME="$RH" XDG_CONFIG_HOME= XDG_STATE_HOME= AGENT_MAILBOX_CONFIG= AGENT_MAILBOX_STATE= AGENT_MAILBOX_SESSION= CLAUDE_CODE_SESSION_ID= AGENT_MAILBOX_NAME= AI_AGENT=claude-code_2-1-318_harness CLAUDE_PID="$$" CLAUDE_CODE_ENTRYPOINT= AGENT_MAILBOX_REWAKE_INTERVAL=1 AGENT_MAILBOX_REWAKE_MAX=60 AGENT_MAILBOX_REWAKE_CHECK=1 "$RSH" "$RHOOK" >/dev/null 2>&1
sleep 30
EOF
  env RH="$HOME" RSH="$SH" RHOOK="$ROOTDIR/hooks/claude-rewake.sh" \
    python3 -c 'import os, pty, sys; sys.exit(os.waitstatus_to_exitcode(pty.spawn(sys.argv[1:])))' \
    "$SH" "$T/wd-hook-kill.sh" < /dev/null > /dev/null 2>&1 3>&- &
  BG_PID=$!

  up_pid "$RUN_DIR/pid"
  up_pid "$RUN_DIR/child"
  hp=$(cut -d' ' -f1 "$RUN_DIR/pid")
  ch=$(cat "$RUN_DIR/child")
  for c in $(ps -eo pid=,ppid= | awk -v p="$hp" '$2 == p { print $1 }'); do
    [ "$c" = "$ch" ] || { dog=$c; break; }
  done
  [ -n "$dog" ]
  EXTRA_PIDS="$dog $ch"

  kill -KILL "$hp" 2>/dev/null || true
  stop_tree "$ch"

  wait_dead "$dog" 80
}
