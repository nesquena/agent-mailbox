#!/usr/bin/env bats
# Session and watcher state files are read only when they are regular files, and writes replace a link
# instead of following it.
# Run with bats-core: `bats test/state-files.bats` (also picked up by `test/run.sh`'s bats section).

load helpers

# stop_tree <pid>: stop a process and the children it started (a blocked FIFO read can sit in a subshell)
stop_tree() {
  local c
  for c in $(ps -eo pid=,ppid= | awk -v p="$1" '$2 == p { print $1 }'); do stop_tree "$c"; done
  # (KILL: a reader stuck on a FIFO inside an exit trap can be ignoring TERM)
  kill -KILL "$1" 2>/dev/null || true
}

# bounded <seconds> <command...>: run the command and fail if it is still running after the bound
bounded() {
  local limit=$1; shift
  # (<&0: without it, bash 3.2, as on macOS, gives a command started with & an empty stdin, not the one piped in here)
  "$@" <&0 3>&- &
  local pid=$! n=0
  while kill -0 "$pid" 2>/dev/null; do
    n=$((n + 1))
    if [ "$n" -gt $((limit * 10)) ]; then
      stop_tree "$pid"
      wait "$pid" 2>/dev/null || true
      return 124
    fi
    sleep 0.1
  done
  wait "$pid"
}

setup_file() {
  export BATS_NO_PARALLELIZE_WITHIN_FILE=true
  export T; T=$(workdir)
  export HOME="$T/home"; mkdir -p "$HOME"
  "$SH" "$CLI" setup --store "$T/store" --adapter dir --name alice >/dev/null
  "$SH" "$CLI" init >/dev/null
  "$SH" "$CLI" register --kind assistant --about "test agent" --no-key >/dev/null
  export STATE="$HOME/.local/state/agent-mailbox"
  mkdir -p "$STATE/sessions" "$STATE/session-configs" "$STATE/session-stores" "$STATE/run"
  export SID; SID=$(printf '%s' "$T/store|mailbox|main" | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-16)
  export CFG="$HOME/.config/agent-mailbox/config"
  # stand-in Claude Code on a PTY for claude-rewake.sh tests that pass its version and terminal checks
  printf '%s\n' 'j=$1; shift; [ -z "${CCERR:-}" ] || exec 2>|"$CCERR"' \
    'printf "%s" "$j" | env CLAUDE_PID="$$" "$RSH" "$RHOOK"; exit $?' > "$T/cc.sh"
  printf '%s\n' 'e=$(mktemp "${TMPDIR:-/tmp}/amterm.XXXXXX") || exit 1' \
    'CCERR=$e python3 -c "import os, pty, sys' \
    'sys.exit(os.waitstatus_to_exitcode(pty.spawn(sys.argv[1:])))" "$@" < /dev/null > /dev/null 2>&1 && r=0 || r=$?' \
    'cat "$e"; rm -f "$e"; exit $r' > "$T/onterm.sh"
}

teardown() {
  [ ! -d "$STATE/session-stores" ] || chmod 700 "$STATE/session-stores" 2>/dev/null || true
  return 0
}

need_pty() {
  command -v python3 >/dev/null 2>&1 && python3 -c 'import os, pty; os.waitstatus_to_exitcode' 2>/dev/null ||
    skip "python3 with pty and os.waitstatus_to_exitcode is required"
}

# rewake_pty <json> [VAR=val...]: run claude-rewake.sh under a stand-in interactive Claude Code 2.1.318
rewake_pty() {
  local j=$1; shift
  env HOME="$HOME" XDG_CONFIG_HOME= XDG_STATE_HOME= AGENT_MAILBOX_CONFIG= AGENT_MAILBOX_STATE= \
    AGENT_MAILBOX_SESSION= CLAUDE_CODE_SESSION_ID= AGENT_MAILBOX_NAME= \
    AI_AGENT=claude-code_2-1-318_harness CLAUDE_PID= CLAUDE_CODE_ENTRYPOINT= \
    AGENT_MAILBOX_REWAKE_INTERVAL=1 AGENT_MAILBOX_REWAKE_MAX=1 AGENT_MAILBOX_REWAKE_CHECK=1 \
    RSH="$SH" RHOOK="$ROOTDIR/hooks/claude-rewake.sh" "$@" \
    "$SH" "$T/onterm.sh" "$SH" "$T/cc.sh" "$j"
}

@test "whoami ignores a session name that is a symlink and keeps the configured name" {
  printf 'bob\n' > "$T/outside-name"
  ln -s "$T/outside-name" "$STATE/sessions/s-link"
  expect 0 "^name:    alice$" env AGENT_MAILBOX_SESSION=s-link "$SH" "$CLI" whoami
  [ "$(cat "$T/outside-name")" = bob ]
}

@test "whoami returns when the session name file is a FIFO" {
  mkfifo "$STATE/sessions/s-fifo"
  run bounded 5 env AGENT_MAILBOX_SESSION=s-fifo "$SH" "$CLI" whoami
  rm -f "$STATE/sessions/s-fifo"
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -Eq '^name:    alice$'
}

@test "doctor returns when a watcher pid file is a FIFO" {
  sid=$(printf '%s' "$T/store|mailbox|main" | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-16)
  mkfifo "$STATE/run/alice@$sid.pid"
  run bounded 8 env "$SH" "$CLI" doctor
  rm -f "$STATE/run/alice@$sid.pid"
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -Eq '^info no watcher for alice'
}

@test "watch replaces a session-name symlink without changing the link target" {
  printf 'keep-me\n' > "$T/victim"
  ln -s "$T/victim" "$STATE/sessions/s-write"
  run bounded 8 env AGENT_MAILBOX_SESSION=s-write "$SH" "$CLI" watch 1 1
  [ "$status" -eq 2 ]
  [ "$(cat "$T/victim")" = keep-me ]
  [ ! -L "$STATE/sessions/s-write" ]
  [ "$(cat "$STATE/sessions/s-write")" = alice ]
}

@test "watch does not write a session name through a symlink at its temporary path" {
  printf 'keep-tmp\n' > "$T/victim-tmp"
  # the temporary name includes the watcher's pid, so the watcher is started with exec
  run bounded 8 "$SH" -c 'ln -s "$1" "$2/sessions/.s-tmp.tmp.$$" && AGENT_MAILBOX_SESSION=s-tmp exec "$3" "$4" watch 1 1' \
    x "$T/victim-tmp" "$STATE" "$SH" "$CLI"
  [ "$(cat "$T/victim-tmp")" = keep-tmp ]
  [ "$status" -eq 2 ]
  [ "$(cat "$STATE/sessions/s-tmp")" = alice ]
}

@test "the Stop guard returns when the session name file is a FIFO" {
  command -v jq >/dev/null || skip "jq is required"
  mkfifo "$STATE/sessions/s-guard"
  printf '%s\n' '{"session_id":"s-guard","stop_hook_active":false}' |
    bounded 10 env CLAUDE_CODE_SESSION_ID=s-guard "$SH" "$ROOTDIR/hooks/claude-watch-guard.sh"
  status=$?
  rm -f "$STATE/sessions/s-guard"
  [ "$status" -eq 0 ]
}

@test "the Stop guard returns when the session-stores log is a FIFO" {
  command -v jq >/dev/null || skip "jq is required"
  mkdir -p "$STATE/session-stores"
  mkfifo "$STATE/session-stores/s-gstores"
  printf '%s\n' '{"session_id":"s-gstores","stop_hook_active":false}' |
    bounded 10 env CLAUDE_CODE_SESSION_ID=s-gstores "$SH" "$ROOTDIR/hooks/claude-watch-guard.sh"
  status=$?
  rm -f "$STATE/session-stores/s-gstores"
  [ "$status" -eq 0 ]
}

@test "the Stop guard returns when a store's watcher pid file is a FIFO" {
  command -v jq >/dev/null || skip "jq is required"
  mkdir -p "$STATE/session-stores"
  printf 'abc alice /nowhere/config\n' > "$STATE/session-stores/s-gpid"
  mkfifo "$STATE/run/alice@abc.pid"
  printf '%s\n' '{"session_id":"s-gpid","stop_hook_active":false}' |
    bounded 10 env CLAUDE_CODE_SESSION_ID=s-gpid "$SH" "$ROOTDIR/hooks/claude-watch-guard.sh"
  status=$?
  rm -f "$STATE/run/alice@abc.pid" "$STATE/session-stores/s-gpid"
  [ "$status" -eq 0 ]
}

@test "the rewake hook returns when the session-stores log or the session name is a FIFO" {
  mkdir -p "$STATE/session-stores"
  mkfifo "$STATE/session-stores/s-rw1" "$STATE/sessions/s-rw2"
  printf '%s\n' '{"session_id":"s-rw1"}' | bounded 10 env CLAUDE_PID=$$ "$SH" "$ROOTDIR/hooks/claude-rewake.sh"
  s1=$?
  printf '%s\n' '{"session_id":"s-rw2"}' | bounded 10 env CLAUDE_PID=$$ "$SH" "$ROOTDIR/hooks/claude-rewake.sh"
  s2=$?
  rm -f "$STATE/session-stores/s-rw1" "$STATE/sessions/s-rw2"
  [ "$s1" -eq 0 ]
  [ "$s2" -eq 0 ]
}

@test "watch warns and keeps watching when it can't record the session's name or stores" {
  mkdir -p "$STATE/session-stores" "$STATE/sessions/s-dir" "$STATE/session-stores/s-dir"
  run bounded 8 env AGENT_MAILBOX_SESSION=s-dir "$SH" "$CLI" watch 1 1
  rmdir "$STATE/sessions/s-dir" "$STATE/session-stores/s-dir"
  [ "$status" -eq 2 ]
  printf '%s\n' "$output" | grep -q "can't record this session's name at .*/sessions/s-dir"
  printf '%s\n' "$output" | grep -q "can't record this session's stores in .*/session-stores/s-dir, which isn't a file"
}

@test "doctor returns when the session's store list is a FIFO" {
  printf 'alice\n' > "$STATE/sessions/s-d1"
  mkfifo "$STATE/session-stores/s-d1"
  run bounded 8 env AGENT_MAILBOX_SESSION=s-d1 "$SH" "$CLI" doctor
  rm -f "$STATE/session-stores/s-d1" "$STATE/sessions/s-d1"
  [ "$status" -ne 124 ]
  printf '%s\n' "$output" | grep -Eq '^(info|warn) no watcher for alice'
}

@test "doctor returns when the session's config record is a FIFO" {
  printf 'alice\n' > "$STATE/sessions/s-d2"
  mkfifo "$STATE/session-configs/s-d2"
  run bounded 8 env AGENT_MAILBOX_SESSION=s-d2 "$SH" "$CLI" doctor
  rm -f "$STATE/session-configs/s-d2" "$STATE/sessions/s-d2"
  [ "$status" -ne 124 ]
  printf '%s\n' "$output" | grep -Eq '^(info|warn) no watcher for alice'
}

@test "doctor ignores a link at the session's store list and suggests the session's last config" {
  printf 'alice\n' > "$STATE/sessions/s-d3"
  printf '/my/config\n' > "$STATE/session-configs/s-d3"
  printf 'x alice /linked/config\n' > "$T/linked-stores"
  ln -s "$T/linked-stores" "$STATE/session-stores/s-d3"
  run bounded 8 env AGENT_MAILBOX_SESSION=s-d3 "$SH" "$CLI" doctor
  rm -f "$STATE/session-stores/s-d3" "$STATE/session-configs/s-d3" "$STATE/sessions/s-d3" "$T/linked-stores"
  [ "$status" -ne 124 ]
  printf '%s\n' "$output" | grep -Fq -- '--config /my/config --as alice watch 120 0'
}

@test "watch --also returns when the session's store list is a FIFO" {
  mkfifo "$STATE/session-stores/s-w3"
  run bounded 8 env AGENT_MAILBOX_SESSION=s-w3 "$SH" "$CLI" watch 1 1 --also
  rm -f "$STATE/session-stores/s-w3"
  [ "$status" -eq 2 ]
}

@test "watch warns and still exits when a watcher pid file is a FIFO" {
  mkfifo "$STATE/run/alice.pid"
  run bounded 8 "$SH" "$CLI" watch 1 1
  rm -f "$STATE/run/alice.pid"
  [ "$status" -eq 2 ]
  printf '%s\n' "$output" | grep -q "can't record this watcher's pid at .*/run/alice\.pid"
}

@test "watch replaces a dangling link at the session's store list without creating its target" {
  ln -s "$T/nowhere-stores" "$STATE/session-stores/s-w5"
  run bounded 8 env AGENT_MAILBOX_SESSION=s-w5 "$SH" "$CLI" watch 1 1
  [ "$status" -eq 2 ]
  [ ! -e "$T/nowhere-stores" ]
  [ ! -L "$STATE/session-stores/s-w5" ]
  grep -q ' alice ' "$STATE/session-stores/s-w5"
}

@test "both hooks return when the session's config record is a FIFO" {
  printf 'alice\n' > "$STATE/sessions/s-h6"
  mkfifo "$STATE/session-configs/s-h6"
  printf '%s\n' '{"session_id":"s-h6","stop_hook_active":false}' |
    bounded 10 env CLAUDE_CODE_SESSION_ID=s-h6 "$SH" "$ROOTDIR/hooks/claude-watch-guard.sh" >/dev/null
  s1=$?
  printf '%s\n' '{"session_id":"s-h6"}' | bounded 10 env CLAUDE_PID=$$ "$SH" "$ROOTDIR/hooks/claude-rewake.sh" >/dev/null
  s2=$?
  rm -f "$STATE/session-configs/s-h6" "$STATE/sessions/s-h6"
  [ "$s1" -eq 0 ]
  [ "$s2" -eq 0 ]
}

@test "the Stop guard returns when the name's own pid file is a FIFO" {
  command -v jq >/dev/null || skip "jq is required"
  printf 'abd alice /nowhere/config\n' > "$STATE/session-stores/s-g7"
  mkfifo "$STATE/run/alice.pid"
  printf '%s\n' '{"session_id":"s-g7","stop_hook_active":false}' |
    bounded 10 env CLAUDE_CODE_SESSION_ID=s-g7 "$SH" "$ROOTDIR/hooks/claude-watch-guard.sh" >/dev/null
  status=$?
  rm -f "$STATE/run/alice.pid" "$STATE/session-stores/s-g7"
  [ "$status" -eq 0 ]
}

@test "a stop while watch writes a session record leaves no temporary file" {
  # an mv that holds the session config's rename open, so the stop lands mid-write
  mkdir -p "$T/stub-mv"; rm -f "$T/mv-pids"
  printf '#!/bin/sh\ncase "$3" in (*/session-configs/.s-stop.tmp.*) echo "$$ $PPID" > '"'%s'"'; exec sleep 30 ;; esac\nexec '"'%s'"' "$@"\n' \
    "$T/mv-pids" "$(command -v mv)" > "$T/stub-mv/mv"
  chmod +x "$T/stub-mv/mv"
  PATH="$T/stub-mv:$PATH" AGENT_MAILBOX_SESSION=s-stop "$SH" "$CLI" watch 1 5 >/dev/null 2>&1 3>&- &
  w=$!
  n=0; while [ ! -s "$T/mv-pids" ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
  read -r mp sp < "$T/mv-pids"
  # (a stop reaches the whole process group: the watch, the writing subshell and its mv)
  kill -TERM "$mp" "$sp" "$w" 2>/dev/null || true
  wait "$w" 2>/dev/null || true
  n=0; while kill -0 "$sp" 2>/dev/null && [ "$n" -lt 50 ]; do sleep 0.1; n=$((n + 1)); done
  rm -r "$T/stub-mv"
  [ -z "$(find "$STATE/session-configs" -name '.s-stop.tmp.*')" ]
}

@test "watch replaces a session-name link to a folder with its own file" {
  mkdir "$T/a-folder"
  ln -s "$T/a-folder" "$STATE/sessions/s-lf"
  run bounded 8 env AGENT_MAILBOX_SESSION=s-lf "$SH" "$CLI" watch 1 1
  [ "$status" -eq 2 ]
  [ ! -L "$STATE/sessions/s-lf" ]
  [ "$(cat "$STATE/sessions/s-lf")" = alice ]
  [ -z "$(ls -A "$T/a-folder")" ]
}

@test "watch warns cleanly when session-stores/ is read-only" {
  [ "$(id -u)" -ne 0 ] || skip "root ignores folder permissions"
  chmod 500 "$STATE/session-stores"
  run bounded 8 env AGENT_MAILBOX_SESSION=s-rodir "$SH" "$CLI" watch 1 1
  chmod 700 "$STATE/session-stores"
  [ "$status" -eq 2 ]
  printf '%s\n' "$output" | grep -q "watch: can't record this session's stores in .*/session-stores/s-rodir"
  ! printf '%s\n' "$output" | grep -Eqi "cannot create|Permission denied"
}

@test "watch warns cleanly when it can't remove a session-stores symlink" {
  [ "$(id -u)" -ne 0 ] || skip "root ignores folder permissions"
  printf 'keep-ro\n' > "$T/victim-rolink"
  ln -s "$T/victim-rolink" "$STATE/session-stores/s-rolink"
  chmod 500 "$STATE/session-stores"
  run bounded 8 env AGENT_MAILBOX_SESSION=s-rolink "$SH" "$CLI" watch 1 1
  chmod 700 "$STATE/session-stores"
  rm -f "$STATE/session-stores/s-rolink"
  [ "$status" -eq 2 ]
  [ "$(cat "$T/victim-rolink")" = keep-ro ]
  printf '%s\n' "$output" | grep -q "watch: can't record this session's stores in .*/session-stores/s-rolink (can't remove link)"
  ! printf '%s\n' "$output" | grep -Eqi "Permission denied"
}

@test "the rewake hook migrates a legacy session when session-stores is a symlink to a non-empty file" {
  need_pty
  printf 'alice\n' > "$STATE/sessions/s-leg"
  printf '%s\n' "$CFG" > "$STATE/session-configs/s-leg"
  printf 'not-empty\n' > "$T/victim-leg"
  ln -s "$T/victim-leg" "$STATE/session-stores/s-leg"
  run bounded 15 rewake_pty '{"session_id":"s-leg"}' AGENT_MAILBOX_REWAKE_MAX=3
  [ "$status" -eq 2 ]
  [ "$(cat "$T/victim-leg")" = not-empty ]
  [ ! -L "$STATE/session-stores/s-leg" ]
  [ -f "$STATE/session-stores/s-leg" ]
  grep -q "^$SID alice " "$STATE/session-stores/s-leg"
  rm -rf "$STATE/sessions/s-leg" "$STATE/session-configs/s-leg" "$STATE/session-stores/s-leg" "$STATE/rewake/alice/s-leg"
}

@test "the Stop guard returns when rewake last is a FIFO" {
  command -v jq >/dev/null || skip "jq is required"
  printf '%s alice %s\n' "$SID" "$CFG" > "$STATE/session-stores/s-glast"
  d="$STATE/rewake/alice/s-glast@$SID"; mkdir -p "$d"
  mkfifo "$d/last"
  printf 'p-glast\n' > "$d/declined"
  run bounded 10 "$SH" -c 'printf "%s\n" "{\"session_id\":\"s-glast\",\"prompt_id\":\"p-glast\",\"stop_hook_active\":false}" | CLAUDE_CODE_SESSION_ID=s-glast "$1" "$2"' sh "$SH" "$ROOTDIR/hooks/claude-watch-guard.sh"
  rm -rf "$d" "$STATE/session-stores/s-glast"
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -q '"decision": "block"'
}

@test "the Stop guard returns when rewake declined is a FIFO" {
  command -v jq >/dev/null || skip "jq is required"
  printf '%s alice %s\n' "$SID" "$CFG" > "$STATE/session-stores/s-gdec"
  d="$STATE/rewake/alice/s-gdec@$SID"; mkdir -p "$d"
  printf 'p-gdec\n' > "$d/last"
  mkfifo "$d/declined"
  run bounded 10 "$SH" -c 'printf "%s\n" "{\"session_id\":\"s-gdec\",\"prompt_id\":\"p-gdec\",\"stop_hook_active\":false}" | CLAUDE_CODE_SESSION_ID=s-gdec "$1" "$2"' sh "$SH" "$ROOTDIR/hooks/claude-watch-guard.sh"
  rm -rf "$d" "$STATE/session-stores/s-gdec"
  [ "$status" -eq 0 ]
}

@test "the Stop guard returns when rewake pid is a FIFO" {
  command -v jq >/dev/null || skip "jq is required"
  printf '%s alice %s\n' "$SID" "$CFG" > "$STATE/session-stores/s-grpid"
  d="$STATE/rewake/alice/s-grpid@$SID"; mkdir -p "$d"
  mkfifo "$d/pid"
  run bounded 12 "$SH" -c 'printf "%s\n" "{\"session_id\":\"s-grpid\",\"prompt_id\":\"p-grpid\",\"stop_hook_active\":false}" | CLAUDE_CODE_SESSION_ID=s-grpid "$1" "$2"' sh "$SH" "$ROOTDIR/hooks/claude-watch-guard.sh"
  rm -rf "$d" "$STATE/session-stores/s-grpid"
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -q '"decision": "block"'
}

@test "the Stop guard returns when rewake start is a FIFO" {
  command -v jq >/dev/null || skip "jq is required"
  printf '%s alice %s\n' "$SID" "$CFG" > "$STATE/session-stores/s-gstart"
  d="$STATE/rewake/alice/s-gstart@$SID"; mkdir -p "$d"
  mkfifo "$d/start"
  run bounded 12 "$SH" -c 'printf "%s\n" "{\"session_id\":\"s-gstart\",\"prompt_id\":\"p-gstart\",\"stop_hook_active\":false}" | CLAUDE_CODE_SESSION_ID=s-gstart "$1" "$2"' sh "$SH" "$ROOTDIR/hooks/claude-watch-guard.sh"
  rm -rf "$d" "$STATE/session-stores/s-gstart"
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -q '"decision": "block"'
}

@test "the Stop guard replaces a symlink at rewake blocked without changing its target" {
  command -v jq >/dev/null || skip "jq is required"
  printf '%s alice %s\n' "$SID" "$CFG" > "$STATE/session-stores/s-gblk"
  d="$STATE/rewake/alice/s-gblk@$SID"; mkdir -p "$d"
  printf 'p-gblk\n' > "$d/declined"
  printf 'keep-blocked\n' > "$T/victim-blocked"
  ln -s "$T/victim-blocked" "$d/blocked"
  run bounded 10 "$SH" -c 'printf "%s\n" "{\"session_id\":\"s-gblk\",\"prompt_id\":\"p-gblk\",\"stop_hook_active\":false}" | CLAUDE_CODE_SESSION_ID=s-gblk "$1" "$2"' sh "$SH" "$ROOTDIR/hooks/claude-watch-guard.sh"
  [ "$status" -eq 0 ]
  [ "$(cat "$T/victim-blocked")" = keep-blocked ]
  [ ! -L "$d/blocked" ]
  [ "$(cat "$d/blocked")" = p-gblk ]
  rm -rf "$d" "$STATE/session-stores/s-gblk"
}

@test "the rewake hook returns when rewake pid or last is a FIFO" {
  printf '%s alice %s\n' "$SID" "$CFG" > "$STATE/session-stores/s-rpid"
  d1="$STATE/rewake/alice/s-rpid@$SID"; mkdir -p "$d1"
  mkfifo "$d1/pid"
  printf '%s\n' '{"session_id":"s-rpid"}' | bounded 10 env CLAUDE_PID=$$ "$SH" "$ROOTDIR/hooks/claude-rewake.sh"
  s1=$?
  printf '%s alice %s\n' "$SID" "$CFG" > "$STATE/session-stores/s-rlast"
  d2="$STATE/rewake/alice/s-rlast@$SID"; mkdir -p "$d2"
  mkfifo "$d2/last"
  printf '%s\n' '{"session_id":"s-rlast"}' | bounded 10 env CLAUDE_PID=$$ "$SH" "$ROOTDIR/hooks/claude-rewake.sh"
  s2=$?
  rm -rf "$d1" "$d2" "$STATE/session-stores/s-rpid" "$STATE/session-stores/s-rlast"
  [ "$s1" -eq 0 ]
  [ "$s2" -eq 0 ]
}

@test "the rewake hook returns when rewake started is a FIFO" {
  printf '%s alice %s\n' "$SID" "$CFG" > "$STATE/session-stores/s-rstarted"
  d="$STATE/rewake/alice/s-rstarted@$SID"; mkdir -p "$d"
  # a live process whose args name claude-rewake.sh so mine() passes and calls hook_old()
  "$SH" -c 'sleep 30; :' claude-rewake.sh 3>&- &
  fake=$!
  printf '%s s-rstarted -\n' "$fake" > "$d/pid"
  mkfifo "$d/started"
  printf '%s\n' '{"session_id":"s-rstarted"}' | bounded 10 env CLAUDE_PID=$$ "$SH" "$ROOTDIR/hooks/claude-rewake.sh"
  rc=$?
  stop_tree "$fake"; wait "$fake" 2>/dev/null || true
  rm -rf "$d" "$STATE/session-stores/s-rstarted"
  [ "$rc" -eq 0 ]
}

@test "the rewake hook returns when rewake blocked is a FIFO" {
  need_pty
  printf '%s alice %s\n' "$SID" "$CFG" > "$STATE/session-stores/s-rblk"
  d="$STATE/rewake/alice/s-rblk@$SID"; mkdir -p "$d"
  printf 'p-rblk\n' > "$d/last"
  mkfifo "$d/blocked"
  run bounded 12 rewake_pty '{"session_id":"s-rblk","prompt_id":"p-rblk","stop_hook_active":true}'
  rm -rf "$d" "$STATE/session-stores/s-rblk"
  [ "$status" -eq 0 ]
}

@test "the rewake hook returns when rewake child is a FIFO" {
  need_pty
  printf '%s alice %s\n' "$SID" "$CFG" > "$STATE/session-stores/s-rchild"
  d="$STATE/rewake/alice/s-rchild@$SID"; mkdir -p "$d"
  # a live process whose args look like agent-mailbox watch, so the hook reads $run/child to see if it is its own
  "$SH" -c 'sleep 30; :' agent-mailbox watch 3>&- &
  fw=$!
  printf '%s - %s\n' "$fw" "$SID" > "$STATE/run/alice@$SID.pid"
  mkfifo "$d/child"
  run bounded 12 rewake_pty '{"session_id":"s-rchild"}'
  stop_tree "$fw"; wait "$fw" 2>/dev/null || true
  rm -rf "$d" "$STATE/session-stores/s-rchild" "$STATE/run/alice@$SID.pid"
  [ "$status" -eq 0 ]
}

@test "the rewake hook still wakes on mail when rewake key, out, or woke is a FIFO" {
  need_pty
  printf 'hi\n' > "$T/fifo-body"
  "$SH" "$CLI" send alice fifo-msg "$T/fifo-body" >/dev/null 2>&1
  msg=$(find "$T/store/mailbox/inbox/alice" -name '*-alice-fifo-msg.md')
  for f in key out woke; do
    printf '%s alice %s\n' "$SID" "$CFG" > "$STATE/session-stores/s-r$f"
    d="$STATE/rewake/alice/s-r$f@$SID"; mkdir -p "$d"
    mkfifo "$d/$f"
    run bounded 25 rewake_pty "{\"session_id\":\"s-r$f\",\"prompt_id\":\"p-r$f\"}" AGENT_MAILBOX_REWAKE_MAX=20
    left=$(find "$d" -name '.*.tmp.*')
    rm -rf "$d" "$STATE/session-stores/s-r$f"
    [ "$status" -eq 2 ] && printf '%s\n' "$output" | grep -qF "new mail for alice (1 new message)" && [ -z "$left" ] ||
      { rm -f "$msg"; echo "$f: status $status, left [$left], output: $output"; return 1; }
  done
  rm -f "$msg"
}

@test "the rewake hook doesn't wake again for mail it announced when rewake list is a FIFO" {
  need_pty
  printf 'hi\n' > "$T/list-body"
  "$SH" "$CLI" send alice list-msg "$T/list-body" >/dev/null 2>&1
  msg=$(find "$T/store/mailbox/inbox/alice" -name '*-alice-list-msg.md')
  printf '%s alice %s\n' "$SID" "$CFG" > "$STATE/session-stores/s-rlist"
  d="$STATE/rewake/alice/s-rlist@$SID"; mkdir -p "$d"
  printf '%s\n' "${msg##*/}" > "$d/woke"
  mkfifo "$d/list"
  run bounded 15 rewake_pty '{"session_id":"s-rlist"}' AGENT_MAILBOX_REWAKE_MAX=3
  rm -f "$msg"
  woke=$(cat "$d/woke") left=$(find "$d" -name '.*.tmp.*') kind=other
  # (still a FIFO if the hook blocked on it until its own time limit)
  [ ! -f "$d/list" ] || kind=file
  rm -rf "$d" "$STATE/session-stores/s-rlist"
  [ "$kind" = file ]
  [ "$status" -eq 2 ]
  printf '%s\n' "$output" | grep -q "daily limit"
  ! printf '%s\n' "$output" | grep -q "new mail for" || return 1
  [ "$woke" = "${msg##*/}" ]
  [ -z "$left" ]
}

@test "the rewake hook says you may be told again when it can't record a wake or an error" {
  need_pty
  [ "$(id -u)" -ne 0 ] || skip "root ignores file permissions"
  printf 'hi\n' > "$T/unsaved-body"
  printf 'store = %s/no-such-store\nadapter = dir\nname = alice\n' "$T" > "$T/bad7.config"
  # (an mv that can't write the error's record, as on a full disk)
  mkdir "$T/fullbin"
  printf '#!/bin/sh\ncase "$*" in (*/error) exit 1 ;; esac\nexec "%s" "$@"\n' "$(command -v mv)" > "$T/fullbin/mv"
  chmod +x "$T/fullbin/mv"
  # (on one store, then on two, where the hook that started both records it)
  for n in 1 2; do
    printf 'badcafe7 alice %s/bad7.config\n' "$T" > "$STATE/session-stores/s-unsaved"
    [ "$n" = 1 ] || printf '%s alice %s\n' "$SID" "$CFG" >> "$STATE/session-stores/s-unsaved"
    run bounded 25 rewake_pty '{"session_id":"s-unsaved"}' AGENT_MAILBOX_REWAKE_MAX=20 PATH="$T/fullbin:$PATH"
    rm -rf "$STATE/rewake/alice/s-unsaved@"*
    [ "$status" -eq 2 ] && printf '%s\n' "$output" | grep -qF "couldn't record that in $STATE/rewake/alice/s-unsaved@badcafe7/error (is the disk full" ||
      { echo "error, $n store(s): status $status, output: $output"; return 1; }
  done
  "$SH" "$CLI" send alice unsaved-msg "$T/unsaved-body" >/dev/null 2>&1
  msg=$(find "$T/store/mailbox/inbox/alice" -name '*-alice-unsaved-msg.md')
  for n in 1 2; do
    printf '%s alice %s\n' "$SID" "$CFG" > "$STATE/session-stores/s-unsaved"
    # (the same store under a second id, so whichever run wakes first can't record it)
    [ "$n" = 1 ] || printf 'badcafe8 alice %s\n' "$CFG" >> "$STATE/session-stores/s-unsaved"
    for x in "$SID" badcafe8; do mkdir -p "$STATE/rewake/alice/s-unsaved@$x"; : > "$STATE/rewake/alice/s-unsaved@$x/woke"; chmod 444 "$STATE/rewake/alice/s-unsaved@$x/woke"; done
    run bounded 25 rewake_pty '{"session_id":"s-unsaved"}' AGENT_MAILBOX_REWAKE_MAX=20
    rm -rf "$STATE/rewake/alice/s-unsaved@"*
    [ "$status" -eq 2 ] && printf '%s\n' "$output" | grep -q "couldn't record that in .*/s-unsaved@[a-z0-9]*/woke (is the disk full" ||
      { rm -f "$msg"; echo "woke, $n store(s): status $status, output: $output"; return 1; }
  done
  rm -f "$msg" "$STATE/session-stores/s-unsaved"
}

@test "watch says in its own words that the state folder can't be written" {
  [ "$(id -u)" -ne 0 ] || skip "root ignores folder permissions"
  mkdir "$T/ro-state"; chmod 500 "$T/ro-state"
  run bounded 8 env AGENT_MAILBOX_STATE="$T/ro-state" AGENT_MAILBOX_SESSION=s-rostate "$SH" "$CLI" watch 1 1
  chmod 700 "$T/ro-state"; rm -rf "$T/ro-state"
  printf '%s\n' "$output" | grep -q "watch: can't record this watcher's pid at "
  ! printf '%s\n' "$output" | grep -Eqi "cannot create|Permission denied" || { printf '%s\n' "$output"; return 1; }
}

@test "a stop while the rewake hook records a wake doesn't lose the record" {
  need_pty
  printf 'hi\n' > "$T/term-body"
  "$SH" "$CLI" send alice term-msg "$T/term-body" >/dev/null 2>&1
  msg=$(find "$T/store/mailbox/inbox/alice" -name '*-alice-term-msg.md')
  printf '%s alice %s\n' "$SID" "$CFG" > "$STATE/session-stores/s-term"
  d="$STATE/rewake/alice/s-term@$SID"; mkdir -p "$d"
  # a cat that, once the watcher has reported the mail, sends TERM to the shell that is writing a file through it
  mkdir -p "$T/stub-cat"; rm -f "$T/cat-term"
  printf '#!/bin/sh\n[ $# -gt 0 ] || ! grep -q "^mail for alice" '"'%s'"' 2>/dev/null || { echo x >> '"'%s'"'; kill -TERM "$PPID"; }\nexec '"'%s'"' "$@"\n' \
    "$d/out" "$T/cat-term" "$(command -v cat)" > "$T/stub-cat/cat"
  chmod +x "$T/stub-cat/cat"
  run bounded 25 rewake_pty '{"session_id":"s-term","prompt_id":"p-term"}' AGENT_MAILBOX_REWAKE_MAX=20 PATH="$T/stub-cat:$PATH"
  rm -f "$msg"; rm -r "$T/stub-cat"
  last=$(cat "$d/last" 2>/dev/null) woke=$(cat "$d/woke" 2>/dev/null)
  rm -rf "$d" "$STATE/session-stores/s-term"
  [ -s "$T/cat-term" ]
  [ "$status" -eq 2 ]
  [ "$last" = p-term ]
  [ "$woke" = "${msg##*/}" ]
}

@test "the rewake hook returns when rewake error is a FIFO" {
  need_pty
  printf 'store = %s/no-such-store\nadapter = dir\nname = alice\n' "$T" > "$T/bad.config"
  printf 'deadbeef alice %s/bad.config\n' "$T" > "$STATE/session-stores/s-rerr"
  de="$STATE/rewake/alice/s-rerr@deadbeef"; mkdir -p "$de"
  mkfifo "$de/error"
  run bounded 25 rewake_pty '{"session_id":"s-rerr"}' AGENT_MAILBOX_REWAKE_MAX=20
  rm -rf "$de" "$STATE/session-stores/s-rerr"
  [ "$status" -eq 2 ]
  printf '%s\n' "$output" | grep -q "can't go on"
}

@test "the rewake hook returns when multi-store last or blocked is a FIFO" {
  printf '%s alice %s\nsecond11 alice %s\n' "$SID" "$CFG" "$CFG" > "$STATE/session-stores/s-msf"
  d1="$STATE/rewake/alice/s-msf@$SID" d2="$STATE/rewake/alice/s-msf@second11"
  mkdir -p "$d1" "$d2"
  mkfifo "$d1/last"
  printf '%s\n' '{"session_id":"s-msf","prompt_id":"p-msf","stop_hook_active":true}' |
    bounded 10 env CLAUDE_PID=$$ "$SH" "$ROOTDIR/hooks/claude-rewake.sh"
  s1=$?
  rm -f "$d1/last"; printf 'p-msf\n' > "$d1/last"; mkfifo "$d1/blocked"
  printf '%s\n' '{"session_id":"s-msf","prompt_id":"p-msf","stop_hook_active":true}' |
    bounded 10 env CLAUDE_PID=$$ "$SH" "$ROOTDIR/hooks/claude-rewake.sh"
  s2=$?
  rm -rf "$d1" "$d2" "$STATE/session-stores/s-msf"
  [ "$s1" -eq 0 ]
  [ "$s2" -eq 0 ]
}

@test "a declining rewake hook replaces symlinks at cli, key, start, and declined without writing their targets" {
  printf '%s alice %s\n' "$SID" "$CFG" > "$STATE/session-stores/s-wdec"
  d="$STATE/rewake/alice/s-wdec@$SID"; mkdir -p "$d"
  for f in cli key start declined; do printf 'keep-%s\n' "$f" > "$T/v-dec-$f"; done
  rm -f "$STATE/rewake/alice/cli"
  ln -s "$T/v-dec-cli" "$STATE/rewake/alice/cli"
  ln -s "$T/v-dec-key" "$d/key"
  ln -s "$T/v-dec-start" "$d/start"
  ln -s "$T/v-dec-declined" "$d/declined"
  printf '%s\n' '{"session_id":"s-wdec","prompt_id":"p-wdec"}' |
    bounded 10 env CLAUDE_PID=$$ "$SH" "$ROOTDIR/hooks/claude-rewake.sh"
  rc=$?
  [ "$rc" -eq 0 ]
  for f in cli key start declined; do [ "$(cat "$T/v-dec-$f")" = "keep-$f" ]; done
  [ ! -L "$STATE/rewake/alice/cli" ]
  [ -f "$STATE/rewake/alice/cli" ]
  for f in key start declined; do
    [ ! -L "$d/$f" ]
    [ -f "$d/$f" ]
  done
  [ "$(cat "$d/declined")" = p-wdec ]
  rm -rf "$d" "$STATE/session-stores/s-wdec"
}

@test "the rewake hook replaces symlinks at started, pid, child, out, last, woke, and error.cleared on wake" {
  need_pty
  printf '%s alice %s\n' "$SID" "$CFG" > "$STATE/session-stores/s-wwake"
  d="$STATE/rewake/alice/s-wwake@$SID"; mkdir -p "$d"
  for f in started started.new pid pid.new child out last woke; do
    printf 'keep-%s\n' "$f" > "$T/v-wake-$f"
    ln -s "$T/v-wake-$f" "$d/$f"
  done
  ln -s "$T/v-wake-cleared-missing" "$d/error.cleared"
  # deliver one message so watch exits 0 and triggers wake, note last, error.cleared, and woke append
  printf 'hi\n' > "$T/wake-body"
  "$SH" "$CLI" send alice wake-msg "$T/wake-body" >/dev/null 2>&1
  run bounded 25 rewake_pty '{"session_id":"s-wwake","prompt_id":"p-wwake"}' AGENT_MAILBOX_REWAKE_MAX=20
  # clean up alice's inbox so later tests see an empty inbox
  msg=$(find "$T/store/mailbox/inbox/alice" -name '*-alice-wake-msg.md')
  [ -z "$msg" ] || rm -f "$msg"
  [ "$status" -eq 2 ]
  printf '%s\n' "$output" | grep -q "new mail for alice"
  for f in started started.new pid pid.new child out last woke; do
    [ "$(cat "$T/v-wake-$f")" = "keep-$f" ]
  done
  [ ! -e "$T/v-wake-cleared-missing" ]
  for f in child out last woke error.cleared; do
    [ ! -L "$d/$f" ]
    [ -f "$d/$f" ]
  done
  [ "$(cat "$d/last")" = p-wwake ]
  grep -q 'wake-msg\.md$' "$d/woke"
  ! grep -q 'keep-woke' "$d/woke" || return 1
  rm -rf "$d" "$STATE/session-stores/s-wwake"
}

@test "the rewake hook replaces symlinks at list and woke.new when pruning woke" {
  need_pty
  printf '%s alice %s\n' "$SID" "$CFG" > "$STATE/session-stores/s-wprune"
  d="$STATE/rewake/alice/s-wprune@$SID"; mkdir -p "$d"
  printf 'stale-msg.md\n' > "$d/woke"
  printf 'keep-list\n' > "$T/v-prune-list"
  printf 'keep-wokenew\n' > "$T/v-prune-wokenew"
  ln -s "$T/v-prune-list" "$d/list"
  ln -s "$T/v-prune-wokenew" "$d/woke.new"
  run bounded 15 rewake_pty '{"session_id":"s-wprune"}'
  [ "$status" -eq 2 ]
  [ "$(cat "$T/v-prune-list")" = keep-list ]
  [ "$(cat "$T/v-prune-wokenew")" = keep-wokenew ]
  [ ! -L "$d/list" ]
  [ -f "$d/list" ]
  [ ! -s "$d/woke" ]
  rm -rf "$d" "$STATE/session-stores/s-wprune"
}

@test "the rewake hook replaces a symlink at rewake error without changing its target" {
  need_pty
  printf 'store = %s/no-such-store\nadapter = dir\nname = alice\n' "$T" > "$T/bad2.config"
  printf 'badcafe1 alice %s/bad2.config\n' "$T" > "$STATE/session-stores/s-werr"
  d="$STATE/rewake/alice/s-werr@badcafe1"; mkdir -p "$d"
  printf 'keep-err\n' > "$T/v-err"
  ln -s "$T/v-err" "$d/error"
  run bounded 25 rewake_pty '{"session_id":"s-werr"}' AGENT_MAILBOX_REWAKE_MAX=20
  [ "$status" -eq 2 ]
  [ "$(cat "$T/v-err")" = keep-err ]
  [ ! -L "$d/error" ]
  [ -f "$d/error" ]
  rm -rf "$d" "$STATE/session-stores/s-werr"
}

@test "the multi-store rewake hook replaces symlinks at declined without writing their targets" {
  printf '%s alice %s\nsecond22 alice %s\n' "$SID" "$CFG" "$CFG" > "$STATE/session-stores/s-msw"
  d1="$STATE/rewake/alice/s-msw@$SID" d2="$STATE/rewake/alice/s-msw@second22"
  mkdir -p "$d1" "$d2"
  printf 'p-msw\n' > "$d1/last"
  printf 'keep-msd1\n' > "$T/v-msd1"; printf 'keep-msd2\n' > "$T/v-msd2"
  ln -s "$T/v-msd1" "$d1/declined"; ln -s "$T/v-msd2" "$d2/declined"
  printf '%s\n' '{"session_id":"s-msw","prompt_id":"p-msw","stop_hook_active":true}' |
    bounded 10 env CLAUDE_PID=$$ "$SH" "$ROOTDIR/hooks/claude-rewake.sh"
  [ "$(cat "$T/v-msd1")" = keep-msd1 ]
  [ "$(cat "$T/v-msd2")" = keep-msd2 ]
  [ ! -L "$d1/declined" ]
  [ ! -L "$d2/declined" ]
  [ "$(cat "$d2/declined")" = p-msw ]
  rm -rf "$d1" "$d2" "$STATE/session-stores/s-msw"
}

@test "the multi-store rewake hook replaces a dangling symlink at woke without creating its target" {
  need_pty
  "$SH" "$CLI" --config "$T/store2.config" setup --store "$T/store2" --adapter dir --name alice >/dev/null
  "$SH" "$CLI" --config "$T/store2.config" init >/dev/null
  "$SH" "$CLI" --config "$T/store2.config" register --kind assistant --about "second store" --no-key >/dev/null
  sid2=$(printf '%s' "$T/store2|mailbox|main" | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-16)
  printf '%s alice %s\n%s alice %s/store2.config\n' "$SID" "$CFG" "$sid2" "$T" > "$STATE/session-stores/s-msw2"
  e1="$STATE/rewake/alice/s-msw2@$SID" e2="$STATE/rewake/alice/s-msw2@$sid2"
  mkdir -p "$e1" "$e2"
  # dangling symlink so the child's woke-prune step skips it and finish()'s append hits the link directly
  ln -s "$T/v-mswoke-missing" "$e1/woke"
  printf 'hi\n' > "$T/ms-body"
  "$SH" "$CLI" send alice ms-msg "$T/ms-body" >/dev/null 2>&1
  run bounded 20 rewake_pty '{"session_id":"s-msw2","prompt_id":"p-msw2"}' AGENT_MAILBOX_REWAKE_MAX=20
  msg=$(find "$T/store/mailbox/inbox/alice" -name '*-alice-ms-msg.md')
  [ -z "$msg" ] || rm -f "$msg"
  [ "$status" -eq 2 ]
  [ ! -e "$T/v-mswoke-missing" ]
  [ ! -L "$e1/woke" ]
  [ -f "$e1/woke" ]
  grep -q 'ms-msg\.md$' "$e1/woke"
  rm -rf "$e1" "$e2" "$STATE/session-stores/s-msw2"
}

@test "the multi-store rewake hook replaces symlinks at error and now without writing their targets" {
  need_pty
  printf 'store = %s/no-such-store\nadapter = dir\nname = alice\n' "$T" > "$T/bad3.config"
  printf '%s alice %s\nbadcafe2 alice %s/bad3.config\n' "$SID" "$CFG" "$T" > "$STATE/session-stores/s-msw3"
  f1="$STATE/rewake/alice/s-msw3@$SID" f2="$STATE/rewake/alice/s-msw3@badcafe2"
  mkdir -p "$f1" "$f2"
  printf 'keep-mserr\n' > "$T/v-mserr"
  touch -t 202001010000 "$T/v-mserr"
  ln -s "$T/v-mserr" "$f2/error"
  # pre-place a dangling symlink at $f2/now.$$ for the multi-store parent's pid via exec
  printf '#!/bin/sh\n[ "${1:-}" = --store ] || ln -s "$MS_NOW_V" "$MS_NOW_D/now.$$"\nexec "$RSH" "$REAL_HOOK" "$@"\n' > "$T/msnow-wrap.sh"
  chmod +x "$T/msnow-wrap.sh"
  run bounded 20 rewake_pty '{"session_id":"s-msw3","prompt_id":"p-msw3"}' \
    AGENT_MAILBOX_REWAKE_MAX=20 RHOOK="$T/msnow-wrap.sh" REAL_HOOK="$ROOTDIR/hooks/claude-rewake.sh" \
    MS_NOW_D="$f2" MS_NOW_V="$T/v-msnow-missing"
  [ "$status" -eq 2 ]
  [ ! -e "$T/v-msnow-missing" ]
  [ "$(cat "$T/v-mserr")" = keep-mserr ]
  [ ! -L "$f2/error" ]
  [ -f "$f2/error" ]
  [ -s "$f2/error" ]
  rm -rf "$f1" "$f2" "$STATE/session-stores/s-msw3" "$T/msnow-wrap.sh"
}

@test "the rewake hook clears an old FIFO at its mutex and takes over" {
  need_pty
  printf '%s alice %s\n' "$SID" "$CFG" > "$STATE/session-stores/s-claim"
  d="$STATE/rewake/alice/s-claim@$SID"; mkdir -p "$d"
  mkfifo "$d/claiming"
  # (a fresh one reads as another hook's claim: this hook steps aside)
  run bounded 15 rewake_pty '{"session_id":"s-claim","prompt_id":"p-claim"}'
  [ "$status" -eq 0 ]
  touch -t 202001010000 "$d/claiming"
  run bounded 15 rewake_pty '{"session_id":"s-claim","prompt_id":"p-claim"}'
  [ "$status" -eq 2 ]
  [ ! -e "$d/claiming" ]
  rm -rf "$d" "$STATE/session-stores/s-claim"
}

@test "hooks appending to one state file at once keep every line" {
  # the hook's own function, run by several shells at once
  sed -n '/^clear_way()/p;/^state_append()/,/)$/p' "$ROOTDIR/hooks/claude-rewake.sh" > "$T/append.sh"
  : > "$T/appended"
  pids=""
  for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    "$SH" -c '. "$1"; echo "m$2" | state_append "$3"' sh "$T/append.sh" "$i" "$T/appended" 3>&- & pids="$pids $!"
  done
  for p in $pids; do wait "$p"; done
  [ "$(sort -u "$T/appended" | grep -c '^m[0-9]*$')" -eq 20 ]
}

@test "one rewake hook watches, and wakes once, when a FIFO or a socket is at its pid file" {
  need_pty
  for k in fifo socket; do
    printf '%s alice %s\n' "$SID" "$CFG" > "$STATE/session-stores/s-one"
    d="$STATE/rewake/alice/s-one@$SID"; mkdir -p "$d"
    if [ "$k" = fifo ]; then mkfifo "$d/pid"
    else (cd "$d" && python3 -c 'import socket; socket.socket(socket.AF_UNIX).bind("pid")'); fi
    bounded 40 rewake_pty '{"session_id":"s-one","prompt_id":"p1"}' AGENT_MAILBOX_REWAKE_MAX=30 > "$T/one.out" 2>&1 3>&- &
    w=$! n=0
    until { [ -f "$d/pid" ] && [ -s "$d/child" ]; } || [ "$n" -ge 100 ]; do sleep 0.1; n=$((n + 1)); done
    [ -f "$d/pid" ] || { echo "$k: no pid file"; stop_tree "$w"; return 1; }
    # a later stop's hook steps aside at once
    run bounded 10 rewake_pty '{"session_id":"s-one","prompt_id":"p2"}' AGENT_MAILBOX_REWAKE_MAX=30
    [ "$status" -eq 0 ] || { echo "$k: status $status, $output"; stop_tree "$w"; return 1; }
    printf 'hi\n' > "$T/one-body"
    "$SH" "$CLI" send alice one-msg "$T/one-body" >/dev/null 2>&1
    rc=0; wait "$w" || rc=$?
    rm -f "$(find "$T/store/mailbox/inbox/alice" -name '*-alice-one-msg.md')"
    rm -rf "$d" "$STATE/session-stores/s-one"
    [ "$rc" -eq 2 ]
    grep -qF "new mail for alice (1 new message)" "$T/one.out"
  done
}

@test "the rewake hook steps aside, telling the guard, when a folder is at any of its files" {
  need_pty
  printf 'hi\n' > "$T/dir-body"
  "$SH" "$CLI" send alice dir-msg "$T/dir-body" >/dev/null 2>&1
  msg=$(find "$T/store/mailbox/inbox/alice" -name '*-alice-dir-msg.md')
  printf '%s alice %s\n' "$SID" "$CFG" > "$STATE/session-stores/s-dir"
  d="$STATE/rewake/alice/s-dir@$SID"
  # (none: the same session, with nothing in the way, wakes for that mail)
  for f in pid key start declined last started blocked child woke list out error error.cleared retry kept backoff due none; do
    mkdir -p "$d"; [ "$f" = none ] || mkdir "$d/$f"
    run bounded 25 rewake_pty '{"session_id":"s-dir","prompt_id":"p-dir"}' AGENT_MAILBOX_REWAKE_MAX=20
    declined=$(cat "$d/declined" 2>/dev/null) || declined=""
    want=0 say=p-dir; case "$f" in (none) want=2 say="" ;; (declined) say="" ;; esac
    [ "$status" -eq "$want" ] && [ "$declined" = "$say" ] && [ ! -e "$d/claiming" ] && { [ "$f" = none ] || { [ -z "$output" ] && [ -d "$d/$f" ]; }; } ||
      { rm -rf "$d"; rm -f "$msg"; echo "$f: status $status, declined [$declined], output: $output"; return 1; }
    run env AGENT_MAILBOX_SESSION=s-dir "$SH" "$CLI" doctor
    if [ "$f" = none ]; then ! printf '%s\n' "$output" | grep -q "while a folder is at" || return 1
    else printf '%s\n' "$output" | grep -qF "doesn't start a watcher while a folder is at $d/$f: move it aside" ||
      { rm -rf "$d"; rm -f "$msg"; echo "$f: doctor said: $output"; return 1; }; fi
    rm -rf "$d"
  done
  rm -f "$msg" "$STATE/session-stores/s-dir"
}

@test "with a folder at one store's file, the multi-store rewake hook still watches the other store" {
  need_pty
  printf 'hi\n' > "$T/two-body"
  "$SH" "$CLI" send alice two-msg "$T/two-body" >/dev/null 2>&1
  msg=$(find "$T/store/mailbox/inbox/alice" -name '*-alice-two-msg.md')
  printf 'store = %s/no-such-store\nadapter = dir\nname = alice\n' "$T" > "$T/bad6.config"
  printf 'badcafe6 alice %s/bad6.config\n%s alice %s\n' "$T" "$SID" "$CFG" > "$STATE/session-stores/s-two"
  d="$STATE/rewake/alice/s-two@badcafe6"; mkdir -p "$d/woke"
  run bounded 25 rewake_pty '{"session_id":"s-two","prompt_id":"p-two"}' AGENT_MAILBOX_REWAKE_MAX=20
  declined=$(cat "$d/declined" 2>/dev/null) woke=$(cat "$STATE/rewake/alice/s-two@$SID/woke" 2>/dev/null)
  rm -f "$msg" "$STATE/session-stores/s-two"; rm -rf "$d" "$STATE/rewake/alice/s-two@$SID"
  [ "$status" -eq 2 ]
  printf '%s\n' "$output" | grep -qF "new mail for alice (1 new message)"
  [ "$declined" = p-two ]
  [ "$woke" = "${msg##*/}" ]
}

@test "after the Stop guard blocks a stop, the rewake hook watches at the next one, whatever was at blocked" {
  need_pty
  command -v jq >/dev/null || skip "jq is required"
  printf '%s alice %s\n' "$SID" "$CFG" > "$STATE/session-stores/s-next"
  d="$STATE/rewake/alice/s-next@$SID"
  for k in fifo socket link; do
    mkdir -p "$d"; printf 'p-next\n' > "$d/declined"
    case "$k" in (fifo) mkfifo "$d/blocked" ;; (link) ln -s "$T/no-such-target" "$d/blocked" ;;
      (socket) (cd "$d" && python3 -c 'import socket; socket.socket(socket.AF_UNIX).bind("blocked")') ;; esac
    run bounded 25 "$SH" -c 'printf "%s\n" "{\"session_id\":\"s-next\",\"prompt_id\":\"p-next\"}" | "$1" "$2"' sh "$SH" "$ROOTDIR/hooks/claude-watch-guard.sh"
    [ "$status" -eq 0 ] && printf '%s\n' "$output" | grep -q '"decision": "block"' && [ -f "$d/blocked" ] && [ "$(cat "$d/blocked")" = p-next ] ||
      { rm -rf "$d"; echo "$k: guard: status $status, output: $output"; return 1; }
    # (a wake at this same prompt, which the hook would otherwise take as Claude Code having waited for it)
    printf 'p-next\n' > "$d/last"
    run bounded 15 rewake_pty '{"session_id":"s-next","prompt_id":"p-next","stop_hook_active":true}'
    [ "$status" -eq 2 ] && printf '%s\n' "$output" | grep -q "daily limit" && [ ! -e "$d/declined" ] ||
      { rm -rf "$d"; echo "$k: hook: status $status, output: $output"; return 1; }
    rm -rf "$d"
  done
  rm -f "$STATE/session-stores/s-next"
}

@test "the rewake hook records no blank name, and says so, when the watcher's output can't be kept" {
  need_pty
  printf 'hi\n' > "$T/out-body"
  "$SH" "$CLI" send alice out-msg "$T/out-body" >/dev/null 2>&1
  msg=$(find "$T/store/mailbox/inbox/alice" -name '*-alice-out-msg.md')
  # (an mv that can't put the output file in place, as on a full disk)
  mkdir "$T/outbin"
  printf '#!/bin/sh\ncase "$*" in (*/out) exit 1 ;; esac\nexec "%s" "$@"\n' "$(command -v mv)" > "$T/outbin/mv"
  chmod +x "$T/outbin/mv"
  # (on one store, then on two, where the hook that started both records it)
  for n in 1 2; do
    printf '%s alice %s\n' "$SID" "$CFG" > "$STATE/session-stores/s-out"
    [ "$n" = 1 ] || printf 'badcafe9 alice %s\n' "$CFG" >> "$STATE/session-stores/s-out"
    run bounded 25 rewake_pty '{"session_id":"s-out"}' AGENT_MAILBOX_REWAKE_MAX=20 PATH="$T/outbin:$PATH"
    woke=$(cat "$STATE/rewake/alice/s-out@"*/woke 2>/dev/null | wc -c)
    rm -rf "$STATE/rewake/alice/s-out@"*
    [ "$status" -eq 2 ] && [ "$woke" -eq 0 ] && printf '%s\n' "$output" | grep -q "new mail for alice" &&
      printf '%s\n' "$output" | grep -q "couldn't record that in .*/s-out@[a-z0-9]*/out (is the disk full" ||
      { rm -f "$msg"; echo "$n store(s): status $status, woke bytes $woke, output: $output"; return 1; }
  done
  rm -f "$msg" "$STATE/session-stores/s-out"
}

# tmpbin <name>: a folder for PATH whose mktemp also puts <name> in the way of both stores' files in the hook's
# temporary folder: a folder, or with $2, a link to it
tmpbin() {
  mkdir -p "$T/tmpbin"
  { printf '#!/bin/sh\nd=$("%s" "$@") || exit 1\n' "$(command -v mktemp)"
    printf 'case "$d" in (*agent-mailbox-rewake*) for i in 1 2; do f="$d/%s"; %s; done ;; esac\nprintf "%%s\\n" "$d"\n' \
      "$1" "${2:+ln -s \"$2\" \"\$f\" || }mkdir -p \"\$f\""; } > "$T/tmpbin/mktemp"
  chmod +x "$T/tmpbin/mktemp"
}

@test "the multi-store rewake hook says so when a store's mail or error can't be staged" {
  need_pty
  printf 'hi\n' > "$T/stage-body"
  printf 'store = %s/no-such-store\nadapter = dir\nname = alice\n' "$T" > "$T/bad9.config"
  "$SH" "$CLI" send alice stage-msg "$T/stage-body" >/dev/null 2>&1
  msg=$(find "$T/store/mailbox/inbox/alice" -name '*-alice-stage-msg.md')
  for k in pending:woke err:error; do
    # (both stores hold the mail, or neither can be reached)
    c=$CFG; [ "$k" = pending:woke ] || c="$T/bad9.config"
    printf 'badcafea alice %s\nbadcafeb alice %s\n' "$c" "$c" > "$STATE/session-stores/s-stage"
    tmpbin "wake.\$i.${k%:*}"
    run bounded 25 rewake_pty '{"session_id":"s-stage"}' AGENT_MAILBOX_REWAKE_MAX=20 PATH="$T/tmpbin:$PATH"
    left=$(find "$STATE/rewake/alice/s-stage@"* -name "${k#*:}" -size +0)
    rm -rf "$STATE/rewake/alice/s-stage@"*
    [ "$status" -eq 2 ] && [ -z "$left" ] &&
      printf '%s\n' "$output" | grep -q "couldn't record that in .*/agent-mailbox-rewake\.[A-Za-z0-9]* (is the disk full" ||
      { rm -f "$msg"; echo "$k: status $status, left [$left], output: $output"; return 1; }
  done
  rm -f "$msg" "$STATE/session-stores/s-stage"
}

@test "the multi-store rewake hook never wakes the session without a word" {
  need_pty
  [ -c /dev/full ] || skip "no /dev/full here"
  printf 'store = %s/no-such-store\nadapter = dir\nname = alice\n' "$T" > "$T/bad10.config"
  printf 'badcafec alice %s\nbadcafed alice %s\n' "$T/bad10.config" "$T/bad10.config" > "$STATE/session-stores/s-mute"
  tmpbin 'err.$i' /dev/full
  run bounded 25 rewake_pty '{"session_id":"s-mute"}' AGENT_MAILBOX_REWAKE_MAX=20 PATH="$T/tmpbin:$PATH"
  rm -rf "$STATE/rewake/alice/s-mute@"* "$STATE/session-stores/s-mute"
  [ "$status" -eq 2 ]
  printf '%s\n' "$output" | grep -q "a watcher woke this session, but what it said couldn't be kept"
}

@test "the rewake hook steps aside, telling the guard, when it can't write its pid file" {
  need_pty
  printf '%s alice %s\n' "$SID" "$CFG" > "$STATE/session-stores/s-nopid"
  d="$STATE/rewake/alice/s-nopid@$SID"
  mkdir "$T/pidbin"
  # (nor the note while the mutex is there, as when it holds the disk's last room)
  printf '#!/bin/sh\ncase "$*" in (*/pid) exit 1 ;; (*/declined) [ ! -e "%s/claiming" ] || exit 1 ;; esac\nexec "%s" "$@"\n' \
    "$d" "$(command -v mv)" > "$T/pidbin/mv"
  chmod +x "$T/pidbin/mv"
  run bounded 15 rewake_pty '{"session_id":"s-nopid","prompt_id":"p-nopid"}' AGENT_MAILBOX_REWAKE_MAX=12 PATH="$T/pidbin:$PATH"
  declined=$(cat "$d/declined" 2>/dev/null) || declined=""
  left=$(find "$d" -name claiming -o -name pid -o -name '.*.tmp.*')
  rm -rf "$d" "$STATE/session-stores/s-nopid"
  [ "$status" -eq 0 ]
  [ "$declined" = p-nopid ]
  [ -z "$left" ]
}

@test "a folder at one of its files doesn't make a later hook decline while one is watching" {
  need_pty
  printf '%s alice %s\n' "$SID" "$CFG" > "$STATE/session-stores/s-mine"
  d="$STATE/rewake/alice/s-mine@$SID"
  bounded 40 rewake_pty '{"session_id":"s-mine","prompt_id":"p1"}' AGENT_MAILBOX_REWAKE_MAX=30 > /dev/null 2>&1 3>&- &
  w=$! n=0
  until { [ -s "$d/pid" ] && [ -s "$d/child" ]; } || [ "$n" -ge 100 ]; do sleep 0.1; n=$((n + 1)); done
  mkdir "$d/blocked"
  run bounded 10 rewake_pty '{"session_id":"s-mine","prompt_id":"p2"}' AGENT_MAILBOX_REWAKE_MAX=30
  declined=""; [ ! -e "$d/declined" ] || declined=yes
  p=$(cut -d' ' -f1 "$d/pid") || p=""; [ -z "$p" ] || kill -TERM "$p"
  wait "$w" || true
  left=$(find "$d" -name claiming -o -name pid)
  rm -rf "$d" "$STATE/session-stores/s-mine"
  [ "$status" -eq 0 ]
  [ -z "$declined" ]
  [ -z "$left" ]
}

@test "the rewake hook's mutex names its owner, and can be taken with no room for the name" {
  # the hook's own functions; a file size limit of 0 stands in for a full disk, and the printf for a stop sent to the
  # whole process group as the name is written
  sed -n '/^plain()/p;/^claim() {/,/^unclaim()/p' "$ROOTDIR/hooks/claude-rewake.sh" > "$T/claim.sh"
  mkdir "$T/claimrun"
  run "$SH" -c '. "$1"; run=$2; claim && holding && ! claim && unclaim && ! holding && echo named
    printf() { sh -c "kill -TERM \$PPID"; command printf "$@"; }; claim && holding && unclaim && echo stopped
    unset -f printf; ulimit -f 0; claim && ! claim && ! holding && unclaim && [ ! -e "$run/claiming" ] && echo unnamed' sh "$T/claim.sh" "$T/claimrun"
  [ "$output" = "named
stopped
unnamed" ] || { printf 'output: %s\n' "$output"; return 1; }
}

@test "the multi-store rewake hook keeps a staged file whole or not at all" {
  sed -n '/^stage()/p' "$ROOTDIR/hooks/claude-rewake.sh" > "$T/stage.sh"
  run "$SH" -c '. "$1"; echo a | stage "$2" && [ -s "$2" ] && echo whole
    ulimit -f 1; head -c 5000 /dev/zero | stage "$2" || { [ ! -e "$2" ] && echo none; }' sh "$T/stage.sh" "$T/staged"
  [ "$output" = "whole
none" ] || { printf 'output: %s\n' "$output"; return 1; }
}

@test "the multi-store rewake hook records mail in its store's folder when its list of folders is lost" {
  need_pty
  printf 'hi\n' > "$T/dirs-body"
  "$SH" "$CLI" send alice dirs-msg "$T/dirs-body" >/dev/null 2>&1
  msg=$(find "$T/store/mailbox/inbox/alice" -name '*-alice-dirs-msg.md')
  printf 'badcaff1 alice %s\nbadcaff2 alice %s\n' "$CFG" "$CFG" > "$STATE/session-stores/s-dirs"
  tmpbin dirs
  run bounded 25 rewake_pty '{"session_id":"s-dirs"}' AGENT_MAILBOX_REWAKE_MAX=20 PATH="$T/tmpbin:$PATH"
  got=$(cat "$STATE/rewake/alice/s-dirs@"*/woke 2>/dev/null) || got=""
  rm -rf "$STATE/rewake/alice/s-dirs@"* "$STATE/session-stores/s-dirs"; rm -f "$msg"
  [ "$status" -eq 2 ]
  printf '%s\n' "$got" | grep -q 'alice-dirs-msg.md$' || { printf 'recorded [%s], output: %s\n' "$got" "$output"; return 1; }
}
