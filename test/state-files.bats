#!/usr/bin/env bats
# Session and watcher state files are read only when they are regular files, and writes replace a link
# instead of following it.
# Run with bats-core: `bats test/state-files.bats` (also picked up by `test/run.sh`'s bats section).

load helpers

# stop_tree <pid>: stop a process and the children it started (a blocked FIFO read can sit in a subshell)
stop_tree() {
  local c
  for c in $(ps -eo pid=,ppid= | awk -v p="$1" '$2 == p { print $1 }'); do stop_tree "$c"; done
  kill "$1" 2>/dev/null || true
}

# bounded <seconds> <command...>: run the command and fail if it is still running after the bound
bounded() {
  local limit=$1; shift
  "$@" 3>&- &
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
  mkdir -p "$STATE/sessions" "$STATE/session-configs" "$STATE/run"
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
    bounded 5 env CLAUDE_CODE_SESSION_ID=s-guard "$SH" "$ROOTDIR/hooks/claude-watch-guard.sh"
  status=$?
  rm -f "$STATE/sessions/s-guard"
  [ "$status" -eq 0 ]
}

@test "the Stop guard returns when the session-stores log is a FIFO" {
  command -v jq >/dev/null || skip "jq is required"
  mkdir -p "$STATE/session-stores"
  mkfifo "$STATE/session-stores/s-gstores"
  printf '%s\n' '{"session_id":"s-gstores","stop_hook_active":false}' |
    bounded 5 env CLAUDE_CODE_SESSION_ID=s-gstores "$SH" "$ROOTDIR/hooks/claude-watch-guard.sh"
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
    bounded 5 env CLAUDE_CODE_SESSION_ID=s-gpid "$SH" "$ROOTDIR/hooks/claude-watch-guard.sh"
  status=$?
  rm -f "$STATE/run/alice@abc.pid" "$STATE/session-stores/s-gpid"
  [ "$status" -eq 0 ]
}

@test "the rewake hook returns when the session-stores log or the session name is a FIFO" {
  mkdir -p "$STATE/session-stores"
  mkfifo "$STATE/session-stores/s-rw1" "$STATE/sessions/s-rw2"
  printf '%s\n' '{"session_id":"s-rw1"}' | bounded 5 env CLAUDE_PID=$$ "$SH" "$ROOTDIR/hooks/claude-rewake.sh"
  s1=$?
  printf '%s\n' '{"session_id":"s-rw2"}' | bounded 5 env CLAUDE_PID=$$ "$SH" "$ROOTDIR/hooks/claude-rewake.sh"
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
