#!/usr/bin/env bats
# The watchdog in hooks/claude-rewake.sh: it stops the hook when the shell that started it, or Claude Code, ends without
# stopping it, and ends itself when the hook is killed. Each runs on a terminal that stays open, with no mail arriving,
# so nothing else can stop the hook.

load helpers

setup_file() {
  export T; T=$(workdir)
  export HOME="$T/home"; mkdir -p "$HOME"
  "$SH" "$CLI" setup --store "$T/store" --adapter dir --name alice >/dev/null
  "$SH" "$CLI" init >/dev/null
  "$SH" "$CLI" register --kind test --about "watchdog test" --no-key >/dev/null
  sid=$(printf '%s' "$T/store|mailbox|main" | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-16)
  export SS="$HOME/.local/state/agent-mailbox/session-stores" RUNS="$HOME/.local/state/agent-mailbox/rewake/alice" SID="$sid"
  mkdir -p "$SS"
  # term.sh (holds the terminal) starts cc.sh (stands in for Claude Code), which starts top.sh, the shell that starts
  # the hook; each stays for a while when the one it started ends
  printf '%s\n' '"$RSH" "$T/cc.sh" & wait; sleep 60' > "$T/term.sh"
  printf '%s\n' 'echo $$ > "$D/cc"; "$RSH" "$T/top.sh" $$ & wait; sleep 60' > "$T/cc.sh"
  printf '%s\n' 'echo $$ > "$D/top"' \
    'printf "{\"session_id\":\"%s\"}" "$S" | env CLAUDE_PID="$1" "$RSH" "$RHOOK" > /dev/null 2>&1; sleep 60' > "$T/top.sh"
}

# kids <pid>: the pids of the processes it started
kids() { ps -eo pid=,ppid= | awk -v p="$1" '$2 == p { print $1 }'; }
stop_tree() { local c; for c in $(kids "$1"); do stop_tree "$c"; done; kill -KILL "$1" 2>/dev/null || true; }
# gone <pid>: it has ended (or is a zombie no parent has reaped yet)
gone() { case "$(ps -o stat= -p "$1" 2>/dev/null | tr -d ' ')" in (''|Z*) return 0 ;; esac; return 1; }
# within <seconds> <command...>: wait until the command succeeds
within() { local n=$(($1 * 10)); shift; while ! "$@"; do [ "$n" -gt 0 ] || return 1; n=$((n - 1)); sleep 0.1; done; }

# one_dog: set DOG to the hook's only child besides its watcher (it also starts short-lived ones as it settles)
one_dog() { DOG=$(kids "$HOOK" | grep -vx "$CHILD"); case "$DOG" in (''|*[!0-9]*) return 1 ;; esac; }

# start_hook: start it for a session of this test's own; sets CC, TOP, HOOK, CHILD (its watcher) and DOG (its watchdog)
start_hook() {
  python3 -c 'import pty' 2>/dev/null || skip "python3 with pty is required for the terminal"
  export S="wd$BATS_TEST_NUMBER" D="$T/$BATS_TEST_NUMBER"; mkdir "$D"; RUN="$RUNS/$S@$SID"
  printf '%s alice %s\n' "$SID" "$HOME/.config/agent-mailbox/config" > "$SS/$S"
  env AI_AGENT=claude-code_2-1-318_harness AGENT_MAILBOX_REWAKE_INTERVAL=1 AGENT_MAILBOX_REWAKE_MAX=60 \
    AGENT_MAILBOX_REWAKE_CHECK=1 RSH="$SH" RHOOK="$ROOTDIR/hooks/claude-rewake.sh" \
    python3 -c 'import pty, sys; pty.spawn(sys.argv[1:])' "$SH" "$T/term.sh" < /dev/null > /dev/null 2>&1 3>&- &
  BG=$!
  within 15 test -s "$RUN/child" || { ls -lR "$RUNS" "$D" >&2; return 1; }
  CC=$(cat "$D/cc") TOP=$(cat "$D/top") HOOK=$(cut -d' ' -f1 "$RUN/pid") CHILD=$(cat "$RUN/child")
  within 10 one_dog || { echo "the hook's children: $(kids "$HOOK")" >&2; return 1; }
  local p; for p in "$CC" "$TOP" "$HOOK" "$CHILD" "$DOG"; do ! gone "$p" || { echo "not running: $CC $TOP $HOOK $CHILD $DOG" >&2; return 1; }; done
}

teardown() { local p; for p in ${HOOK:-} ${CHILD:-} ${DOG:-} ${TOP:-} ${CC:-} ${BG:-}; do stop_tree "$p"; done; }

@test "the hook stops when the shell that started it is gone, with Claude Code still running" {
  start_hook
  kill -KILL "$TOP"
  within 10 gone "$HOOK"
  within 5 gone "$CHILD"
  ! gone "$CC"
}

@test "the hook stops when Claude Code is gone, with the shell that started it still running" {
  start_hook
  kill -KILL "$CC"
  within 10 gone "$HOOK"
  within 5 gone "$CHILD"
  ! gone "$TOP"
}

@test "the watchdog ends when the hook is killed" {
  start_hook
  kill -KILL "$HOOK"
  within 10 gone "$DOG"
  ! gone "$TOP" || return 1
  ! gone "$CC"
}
