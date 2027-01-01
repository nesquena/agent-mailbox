#!/usr/bin/env bats
# test/watch-limit.bats: watch against a store that takes the connection and never answers.
# Run with bats-core: `bats test/watch-limit.bats` (also picked up by `test/run.sh`'s bats section).

load helpers
BATS_NO_PARALLELIZE_WITHIN_FILE=true

setup_file() {
  T=$(workdir) BIN="$T/bin" REAL_GIT=$(command -v git) REAL_DATE=$(command -v date)
  export T BIN REAL_GIT REAL_DATE
  mkdir -p "$BIN"
  git init -q --bare -b main "$T/store.git"
  local a
  for a in alice bob; do
    mkdir -p "$T/$a"
    run_as "$a" setup --store "$T/store.git" --name "$a"
    [ "$a" = bob ] || run_as alice init
    run_as "$a" register --kind test --about "$a" --no-key
  done
  printf 'hello\n' > "$T/msg.md"
  # git, with a helper under it, hangs at the command named in hang (or takes 7 s at the one in slow); once it hangs,
  # the clock goes 400 s ahead at each look at it
  cat > "$BIN/git" <<'EOF'
#!/bin/sh
h=$(cat "$T/hang" 2>/dev/null)
case " $* " in
  (*" ${h:-none} "*) sh -c 'echo "$$" >> "$T/helpers"; echo "$PPID" >> "$T/hung"; exec sleep 300'; exit 1 ;;
  (*" $(cat "$T/slow" 2>/dev/null || echo none) "*) sleep 7 ;;
esac
exec "$REAL_GIT" "$@"
EOF
  cat > "$T/date" <<'EOF'
#!/bin/sh
[ "$*" = +%s ] || exec "$REAL_DATE" "$@"
[ ! -e "$T/hang" ] && [ ! -e "$T/ahead" ] || echo >> "$T/ahead"
echo $(( $("$REAL_DATE" +%s) + 400 * $(cat "$T/ahead" 2>/dev/null | wc -l) ))
EOF
  chmod +x "$BIN/git" "$T/date"
}

setup() { WATCH_PID=""; cp "$T/date" "$BIN/date"; rm -f "$T/hang" "$T/slow" "$T/ahead" "$T/helpers" "$T/hung" "$T/out"
  local m; for m in $(run_as alice list 2>/dev/null | sed -n 's#^mailbox/.*/##p'); do run_as alice consume "$m"; done; }

teardown() {
  local p
  rm -f "$T/hang"
  for p in $(cat "$T/helpers" "$T/hung" 2>/dev/null) $WATCH_PID; do kill "$p" 2>/dev/null || true; done
  [ -z "$WATCH_PID" ] || wait "$WATCH_PID" 2>/dev/null || true
}

run_as() { local a=$1; shift; HOME="$T/$a" "$SH" "$CLI" "$@"; }

# until_ok <seconds> <command...>: wait for it to succeed
until_ok() { local n=$(( $1 * 5 )); shift; while ! "$@"; do n=$((n - 1)); [ "$n" -gt 0 ] || return 1; sleep 0.2; done; }
started() { ls "$T"/alice/.local/state/agent-mailbox/run/alice@*.health >/dev/null 2>&1; }
polled() { grep -Eq '^last_ok [1-9]' "$T"/alice/.local/state/agent-mailbox/run/alice@*.health 2>/dev/null; }
# (a zombie is gone: where the container's first process doesn't reap, one stays)
gone() { case $(ps -o stat= -p "$1" 2>/dev/null) in (''|*Z*) ;; (*) return 1 ;; esac; }

# watch <interval> <max>: start alice's, and wait until it's up (its first sync, which has no limit, is done)
watch() {
  rm -f "$T"/alice/.local/state/agent-mailbox/run/alice@*.health
  PATH="$BIN:$PATH" HOME="$T/alice" "$SH" "$CLI" watch "$1" "$2" > "$T/out" 2>&1 3>&- &
  WATCH_PID=$!
  until_ok 30 started
}

# hangs_at <git command>: alice's watch reports mail sent while that command of its own hung, and leaves no helper
hangs_at() {
  watch 1 0
  until_ok 30 polled
  echo "$1" > "$T/hang"
  run_as bob send alice "late-$1" "$T/msg.md"
  until_ok 30 test -s "$T/hung"
  rm -f "$T/hang"; echo >> "$T/ahead"
  until_ok 40 gone "$WATCH_PID" || { echo "the watch is still waiting"; return 1; }
  local rc=0; wait "$WATCH_PID" || rc=$?; WATCH_PID=""
  cat "$T/out"
  [ "$rc" -eq 0 ]
  grep -q -- "-bob-late-$1\.md$" "$T/out"
  # (the watch says nothing of a poll it stopped, nor of processes as it starts; what a check says shows, its end too)
  if [ "$1" = ls-remote ] && grep -i terminated "$T/out"; then return 1; fi
  none_left
}
# none_left: every helper has ended
none_left() {
  local p
  for p in $(cat "$T/helpers"); do until_ok 2 gone "$p" || { echo "helper $p was left"; return 1; }; done
}

@test "a poll that never answers is given up, and the next one finds the mail" { hangs_at ls-remote; }

@test "a check that never answers is given up, and the next one finds the mail" { hangs_at fetch; }

@test "Ctrl-C ends a watch at once while a poll gets no answer, pressed twice too" {
  # (a job of its own, as at a terminal: the signal goes to the whole group, and the clock stays as it is)
  rm "$BIN/date"
  set -m; watch 1 0; set +m
  echo ls-remote > "$T/hang"
  until_ok 30 test -s "$T/hung"
  kill -INT -- "-$WATCH_PID"; kill -INT -- "-$WATCH_PID" 2>/dev/null || true
  until_ok 10 gone "$WATCH_PID" || { echo "the watch is still waiting"; return 1; }
  local rc=0; wait "$WATCH_PID" || rc=$?; WATCH_PID=""
  [ "$rc" -eq 130 ]
  none_left
}

@test "a store that stops answering ends watch soon after its limit, saying so" {
  rm "$BIN/date"
  watch 1 5
  until_ok 30 polled
  echo ls-remote > "$T/hang"
  # (a poll has 15 s past the limit, never its usual 120)
  until_ok 45 gone "$WATCH_PID" || { echo "the watch is still waiting"; return 1; }
  local rc=0; wait "$WATCH_PID" || rc=$?; WATCH_PID=""
  cat "$T/out"
  [ "$rc" -eq 2 ]
  grep -q "last poll failed (can't reach the store)" "$T/out"
  none_left
}

@test "stopping a poll leaves other processes of the watch's own alone" {
  # (started before the watch took over its shell, so they're its children too: its output goes through one of them)
  rm "$BIN/date"
  cat > "$T/wrap" <<'EOF'
sleep 300 & echo "$!" > "$T/other"
exec "$SH" "$CLI" watch 1 5
EOF
  PATH="$BIN:$PATH" HOME="$T/alice" SH="$SH" CLI="$CLI" sh "$T/wrap" > "$T/out" 2>&1 3>&- &
  WATCH_PID=$!
  rm -f "$T"/alice/.local/state/agent-mailbox/run/alice@*.health
  until_ok 30 polled
  echo ls-remote > "$T/hang"
  until_ok 45 gone "$WATCH_PID" || { echo "the watch is still waiting"; return 1; }
  cat "$T/out"
  grep -q "last poll failed" "$T/out"
  none_left
  ! gone "$(cat "$T/other")" || { echo "the other process was stopped"; return 1; }
  kill "$(cat "$T/other")"
}

@test "a watch limit written with leading zeros is the same number" {
  # (shell arithmetic takes 09 for octal, and fails)
  rm "$BIN/date"
  run_as bob send alice zeros "$T/msg.md"
  echo ls-remote > "$T/slow"
  watch 1 09
  until_ok 60 gone "$WATCH_PID" || { echo "the watch is still waiting"; return 1; }
  cat "$T/out"
  [ "$(wc -l < "$T/out")" -eq 2 ]
  grep -q -- '-bob-zeros\.md$' "$T/out"
}

@test "a watch started with no stderr reports waiting mail" {
  # (with /bin/sh as dash, busybox or bash 3.2, a redirection that copies a closed stderr fails what it's on)
  rm "$BIN/date"
  run_as bob send alice closed "$T/msg.md"
  HOME="$T/alice" "$SH" "$CLI" watch 1 1 > "$T/out" 2>&-
  grep -q -- '-bob-closed\.md$' "$T/out"
}

@test "a watch started with TERM ignored reports waiting mail at once" {
  rm "$BIN/date"
  run_as bob send alice ignored "$T/msg.md"
  ( trap '' TERM; HOME="$T/alice" exec "$SH" "$CLI" watch 1 30 ) > "$T/out" 2>&1 3>&- &
  WATCH_PID=$!
  until_ok 10 gone "$WATCH_PID" || { kill -9 "$WATCH_PID"; echo "the watch is still waiting"; return 1; }
  WATCH_PID=""
  grep -q -- '-bob-ignored\.md$' "$T/out"
}

@test "a poll slower than the watch's own limit isn't cut off" {
  rm "$BIN/date"
  run_as bob send alice slow "$T/msg.md"
  echo ls-remote > "$T/slow"
  PATH="$BIN:$PATH" run run_as alice watch 1 1
  echo "$output"
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -q -- '-bob-slow\.md$'
}
