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
  mkdir -p "$STATE/sessions" "$STATE/session-configs" "$STATE/session-stores" "$STATE/run"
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
