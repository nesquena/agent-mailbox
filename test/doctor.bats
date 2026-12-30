#!/usr/bin/env bats
# doctor and the Claude Code plugin: it says whether jq, which the plugin's Stop guard needs, is there (inside Claude
# Code only), and whether a watcher for the name runs on this store, warning when this session's has stopped. None of
# these lines changes doctor's exit status.

load helpers

setup_file() {
  # the tests share one store and one state folder, and start watchers: never run them side by side
  export BATS_NO_PARALLELIZE_WITHIN_FILE=true
  export T; T=$(workdir)
  export HOME="$T/home"; mkdir -p "$HOME"
  "$SH" "$CLI" setup --store "$T/store" --adapter dir --name alice >/dev/null
  "$SH" "$CLI" init >/dev/null
  "$SH" "$CLI" register --kind assistant --about "test agent" --no-key >/dev/null
  export STATE="$HOME/.local/state/agent-mailbox"
  export SID; SID=$(printf '%s' "$T/store|mailbox|main" | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-16)
  # a PATH without jq: a link to every other command on PATH (the first of each name)
  mkdir -p "$T/nojq"
  local d f IFS=:
  for d in $PATH; do
    [ -d "$d" ] || continue
    for f in "$d"/*; do
      [ -x "$f" ] && [ ! -d "$f" ] || continue
      case "${f##*/}" in (jq) continue ;; esac
      [ -e "$T/nojq/${f##*/}" ] || ln -s "$f" "$T/nojq/${f##*/}" 2>/dev/null || true
    done
  done
}

# doctor <env...>: run doctor with these variables set
doctor() { run env "$@" "$(command -v "$SH")" "$CLI" doctor; }
# has <grep -E pattern>, lacks <pattern>: a line of doctor's output does, or none does
has() { printf '%s\n' "$output" | grep -Eq -- "$1" || { printf "no line matches /%s/\n%s\n" "$1" "$output" >&2; return 1; }; }
lacks() { ! printf '%s\n' "$output" | grep -Eq -- "$1" || { printf "a line matches /%s/\n%s\n" "$1" "$output" >&2; return 1; }; }
# passes: doctor passed. Its watcher and jq lines never fail it; without ssh-keygen -Y (OpenSSH 8.1+), its signing
# check does, so then the one FAIL line must be that one
passes() {
  [ "$status" -eq 0 ] && return 0
  if [ "$status" -eq 1 ] && ! have_ssh; then
    [ "$(printf '%s\n' "$output" | grep -c '^FAIL ')" = 1 ] && has '^FAIL ssh-keygen -Y is available' && return 0
  fi
  printf 'exit %s\n%s\n' "$status" "$output" >&2; return 1
}
have_ssh() { command -v ssh-keygen >/dev/null 2>&1 && ssh-keygen -Y 2>&1 | grep -Eq 'ssh-keygen -Y (sign|verify)'; }
# watched <session> [cli args...]: that session has run watch for alice on the test store (once per file), so a test
# that reads its records runs alone as well as after the others
watched() { local sid=$1; shift
  [ -s "$STATE/session-stores/$sid" ] || AGENT_MAILBOX_SESSION=$sid "$SH" "$CLI" "$@" watch 1 1 >/dev/null 2>&1 || true
  [ -s "$STATE/session-stores/$sid" ] || { echo "watch didn't record session $sid" >&2; return 1; }; }

@test "outside Claude Code, doctor says nothing about jq, and passes" {
  doctor
  passes
  local tp; tp=$(CDPATH= cd -P -- "$T" && pwd -P)
  output=${output//"$T"/}; output=${output//"$tp"/}
  lacks 'jq'
}

@test "outside Claude Code, without jq, doctor still says nothing about it" {
  doctor PATH="$T/nojq"
  passes
  local tp; tp=$(CDPATH= cd -P -- "$T" && pwd -P)
  output=${output//"$T"/}; output=${output//"$tp"/}
  lacks 'jq'
}

@test "inside Claude Code, doctor says jq is there" {
  command -v jq >/dev/null 2>&1 || skip "jq isn't installed"
  doctor CLAUDE_CODE_SESSION_ID=s1
  passes
  has "^ok   jq is on this shell's PATH \(the Claude Code plugin's Stop guard needs it\)$"
}

@test "inside Claude Code, without jq, doctor warns that the Stop guard is off, and still passes" {
  doctor CLAUDE_CODE_SESSION_ID=s1 PATH="$T/nojq"
  passes
  has "^warn jq isn't on this shell's PATH: the Claude Code plugin's Stop guard needs it"
  lacks '^ok   jq'
}

@test "with no watcher, doctor says so, as information" {
  doctor
  passes
  has '^info no watcher for alice is running on this store$'
  lacks '^warn (no watcher|the Claude Code)'
}

@test "a stale pid file (a dead pid) isn't a watcher" {
  mkdir -p "$STATE/run"; echo "999999 alice $SID" > "$STATE/run/alice@$SID.pid"; cp "$STATE/run/alice@$SID.pid" "$STATE/run/alice.pid"
  doctor
  rm -f "$STATE/run/alice@$SID.pid" "$STATE/run/alice.pid"
  passes
  has '^info no watcher for alice is running on this store$'
}

# Track background watch pids started by a test so teardown stops only the processes this file started,
# even when an assertion fails or the test aborts early.
bg_pids=""
track_pid() { bg_pids="${bg_pids:+$bg_pids }$1"; }
stop_pid() { kill "$1" 2>/dev/null || true; wait "$1" 2>/dev/null || true; }

teardown() {
  local had="$bg_pids" p
  for p in $bg_pids; do
    stop_pid "$p"
  done
  bg_pids=""
  # Remove any watch pid files (including synthetic ones overwritten by a test) so a failure cannot leak state.
  if [ -n "$had" ]; then
    rm -f "$STATE/run/alice@$SID.pid" "$STATE/run/alice.pid" "$STATE/run/dave@$SID.pid" "$STATE/run/dave.pid"
  fi
}

@test "with a watcher running, doctor names its pid" {
  "$SH" "$CLI" watch 1 30 >/dev/null 2>&1 3>&- &
  wpid=$!; track_pid "$wpid"
  n=0; until [ -f "$STATE/run/alice@$SID.pid" ] || [ $n -ge 50 ]; do sleep 0.1; n=$((n+1)); done
  doctor
  passes
  has "^info a watcher for alice is running on this store \(pid $wpid\)$"
}

@test "a watcher for the name on another store doesn't count" {
  "$SH" "$CLI" watch 1 30 >/dev/null 2>&1 3>&- &
  wpid=$!; track_pid "$wpid"
  n=0; until [ -f "$STATE/run/alice@$SID.pid" ] || [ $n -ge 50 ]; do sleep 0.1; n=$((n+1)); done
  # (the pid files now name another store, as the files of a watcher on it would)
  for f in "$STATE/run/alice@$SID.pid" "$STATE/run/alice.pid"; do echo "$wpid alice 0123456789abcdef" > "$f"; done
  doctor
  has '^info no watcher for alice is running on this store$'
}

@test "a reused pid whose recorded start time doesn't match doesn't count as a watcher" {
  "$SH" "$CLI" --config "$T/dave.cfg" setup --store "$T/store" --adapter dir --name dave >/dev/null
  "$SH" "$CLI" --config "$T/dave.cfg" register --kind assistant --about "other" --no-key >/dev/null
  rm -f "$STATE/run/dave@$SID.pid" "$STATE/run/dave.pid"
  "$SH" "$CLI" --config "$T/dave.cfg" watch 1 30 >/dev/null 2>&1 3>&- &
  bpid=$!; track_pid "$bpid"
  n=0; until [ -s "$STATE/run/dave@$SID.pid" ] || [ $n -ge 50 ]; do sleep 0.1; n=$((n+1)); done
  for f in "$STATE/run/alice@$SID.pid" "$STATE/run/alice.pid"; do echo "$bpid alice $SID Mon Jan 1 00:00:00 2024" > "$f"; done
  doctor
  passes
  has '^info no watcher for alice is running on this store$'
}

@test "a legacy pid file without a start time still counts as running" {
  rm -f "$STATE/run/alice@$SID.pid" "$STATE/run/alice.pid"
  "$SH" "$CLI" watch 1 30 >/dev/null 2>&1 3>&- &
  wpid=$!; track_pid "$wpid"
  n=0; until [ -s "$STATE/run/alice@$SID.pid" ] || [ $n -ge 50 ]; do sleep 0.1; n=$((n+1)); done
  for f in "$STATE/run/alice@$SID.pid" "$STATE/run/alice.pid"; do echo "$wpid alice $SID" > "$f"; done
  doctor
  passes
  has "^info a watcher for alice is running on this store \(pid $wpid\)$"
}

@test "a watcher started without --as (from AGENT_MAILBOX_NAME) still counts as its own" {
  grep -v '^name' "$HOME/.config/agent-mailbox/config" > "$T/noname.cfg"
  rm -f "$STATE/run/alice@$SID.pid" "$STATE/run/alice.pid"
  AGENT_MAILBOX_NAME=alice "$SH" "$CLI" --config "$T/noname.cfg" watch 1 30 >/dev/null 2>&1 3>&- &
  wpid=$!; track_pid "$wpid"
  n=0; until [ -s "$STATE/run/alice@$SID.pid" ] || [ $n -ge 50 ]; do sleep 0.1; n=$((n+1)); done
  run env AGENT_MAILBOX_NAME=alice "$(command -v "$SH")" "$CLI" --config "$T/noname.cfg" doctor
  passes
  has "^info a watcher for alice is running on this store \(pid $wpid\)$"
}

@test "when this session ran watch and no watcher runs now, doctor warns, and still passes" {
  watched s2
  doctor AGENT_MAILBOX_SESSION=s2
  passes
  has "^warn no watcher for alice is running on this store, though this session ran watch for it"
  lacks "hook didn't start a watcher"
}

@test "the warning gives the whole re-arm command: this session's config, and no --also for one store" {
  watched s2
  doctor AGENT_MAILBOX_SESSION=s2
  has "run watch again, as a background command: ([^ ]*agent-mailbox|'[^']*agent-mailbox') --config '[^']*/config' --as alice watch 120 0$"
}

@test "a session that watches several stores is told to re-arm with --also, so the others stay watched" {
  watched s2
  cp "$STATE/session-stores/s2" "$T/s2.stores"
  echo "0123456789abcdef alice $HOME/other.config" >> "$STATE/session-stores/s2"
  doctor AGENT_MAILBOX_SESSION=s2
  cp "$T/s2.stores" "$STATE/session-stores/s2"
  has "^warn no watcher for alice .* --as alice watch 120 0 --also$"
}

@test "a store the session dropped (its latest line is -) isn't counted for --also" {
  watched s2
  cp "$STATE/session-stores/s2" "$T/s2.stores"
  printf '%s\n' "0123456789abcdef alice $HOME/other.config" "0123456789abcdef alice -" >> "$STATE/session-stores/s2"
  doctor AGENT_MAILBOX_SESSION=s2
  cp "$T/s2.stores" "$STATE/session-stores/s2"
  has "--as alice watch 120 0$"
}

@test "on a turn the plugin's hook woke, doctor says the hook starts a watcher at the turn's end, and doesn't warn" {
  watched s2
  mkdir -p "$STATE/rewake/alice/s2@$SID"; echo k1 > "$STATE/rewake/alice/s2@$SID/last"
  doctor AGENT_MAILBOX_SESSION=s2
  rm -rf "$STATE/rewake/alice/s2@$SID"
  passes
  has "^info no watcher for alice is running right now; the Claude Code plugin's hook starts one at this turn's end$"
  lacks '^warn (no watcher|the Claude Code)'
}

@test "so it does with the hook's older folder, named for the session alone, for a record from before store lines" {
  mkdir -p "$STATE/sessions" "$STATE/rewake/alice/s6"; echo alice > "$STATE/sessions/s6"; echo k1 > "$STATE/rewake/alice/s6/last"
  doctor AGENT_MAILBOX_SESSION=s6
  rm -rf "$STATE/rewake/alice/s6" "$STATE/sessions/s6"
  passes
  has "^info no watcher for alice is running right now; the Claude Code plugin's hook starts one"
  lacks '^warn (no watcher|the Claude Code)'
}

@test "with another store's line, the hook's older folder isn't read: it can hold that store's note" {
  watched s2
  cp "$STATE/session-stores/s2" "$T/s2.stores"
  echo "0123456789abcdef alice $HOME/other.config" >> "$STATE/session-stores/s2"
  mkdir -p "$STATE/rewake/alice/s2"; echo k1 > "$STATE/rewake/alice/s2/last"
  doctor AGENT_MAILBOX_SESSION=s2
  rm -rf "$STATE/rewake/alice/s2"; cp "$T/s2.stores" "$STATE/session-stores/s2"
  has "^warn no watcher for alice is running on this store, though this session ran watch for it"
  lacks "hook starts one at this turn's end"
}

@test "on the first turn the hook woke an old-style record, its watch --also has added this store's line: the older folder still counts" {
  mkdir -p "$STATE/sessions" "$STATE/session-stores" "$STATE/rewake/alice/s8"; echo alice > "$STATE/sessions/s8"
  echo "$SID alice $HOME/.config/agent-mailbox/config" > "$STATE/session-stores/s8"; echo k1 > "$STATE/rewake/alice/s8/last"
  doctor AGENT_MAILBOX_SESSION=s8
  rm -rf "$STATE/rewake/alice/s8" "$STATE/sessions/s8" "$STATE/session-stores/s8"
  passes
  has "^info no watcher for alice is running right now; the Claude Code plugin's hook starts one"
  lacks '^warn (no watcher|the Claude Code)'
}

@test "another session's watch doesn't make doctor warn" {
  doctor AGENT_MAILBOX_SESSION=s3
  passes
  has '^info no watcher for alice is running on this store$'
  lacks '^warn (no watcher|the Claude Code)'
}

@test "when the plugin's hook declined at the last turn end, doctor says why no watcher started" {
  watched s2
  mkdir -p "$STATE/rewake/alice/s2@$SID"; echo k1 > "$STATE/rewake/alice/s2@$SID/declined"
  doctor AGENT_MAILBOX_SESSION=s2
  rm -rf "$STATE/rewake/alice/s2@$SID"
  passes
  has "^warn no watcher for alice is running on this store"
  has "^warn the Claude Code plugin's hook didn't start a watcher at the last turn end: it runs only where Claude Code 2\.1\.78"
  lacks "hook starts one at this turn's end"
}

@test "so it does when the declined note is in the hook's older folder, for a record from before store lines" {
  mkdir -p "$STATE/sessions" "$STATE/rewake/alice/s6"; echo alice > "$STATE/sessions/s6"; echo k1 > "$STATE/rewake/alice/s6/declined"
  doctor AGENT_MAILBOX_SESSION=s6
  rm -rf "$STATE/rewake/alice/s6" "$STATE/sessions/s6"
  has "^warn no watcher for alice is running on this store"
  has "^warn the Claude Code plugin's hook didn't start a watcher at the last turn end"
}

@test "with two stores and two configs in one session, the re-arm takes this store's config, as the Stop guard does" {
  "$SH" "$CLI" --config "$T/b.config" setup --store "$T/storeb" --adapter dir --name bee >/dev/null
  "$SH" "$CLI" --config "$T/b.config" init >/dev/null
  "$SH" "$CLI" --config "$T/b.config" register --kind x --about y --no-key >/dev/null
  a="$HOME/.config/agent-mailbox/config"; [ -f "$a" ] || { echo "no config at $a" >&2; return 1; }
  AGENT_MAILBOX_SESSION=s7 "$SH" "$CLI" --config "$a" watch 1 1 >/dev/null 2>&1 || true
  AGENT_MAILBOX_SESSION=s7 "$SH" "$CLI" --config "$T/b.config" --as bee watch 1 1 --also >/dev/null 2>&1 || true
  run env AGENT_MAILBOX_SESSION=s7 "$(command -v "$SH")" "$CLI" --config "$a" --as alice doctor
  passes
  has "^warn no watcher for alice .* --config '$(CDPATH= cd -P -- "${a%/*}" && pwd -P)/config' --as alice watch 120 0 --also$"
  lacks 'b\.config'
}

@test "the re-arm command names the CLI by an absolute path, so it runs from any folder" {
  ! command -v agent-mailbox >/dev/null 2>&1 || skip "agent-mailbox is on PATH, so the command names it"
  watched s2
  cd "$ROOTDIR/test"
  run env AGENT_MAILBOX_SESSION=s2 "$(command -v "$SH")" ../bin/agent-mailbox doctor
  printf '%s\n' "$output" | grep -qF "run watch again, as a background command: $ROOTDIR/bin/agent-mailbox --config" ||
    printf '%s\n' "$output" | grep -qF "run watch again, as a background command: '$ROOTDIR/bin/agent-mailbox' --config" ||
    { printf 'missing re-arm path %s in:\n%s\n' "$ROOTDIR/bin/agent-mailbox" "$output" >&2; return 1; }
}

@test "another name in a session that watched only alice isn't warned about" {
  watched s2
  "$SH" "$CLI" --as carol register --kind x --about y --no-key >/dev/null
  run env AGENT_MAILBOX_SESSION=s2 "$(command -v "$SH")" "$CLI" --as carol doctor
  has '^info no watcher for carol is running on this store$'
  lacks '^warn no watcher'
}

@test "a session from before store lines (only its name recorded) still gets the warning" {
  mkdir -p "$STATE/sessions"; echo alice > "$STATE/sessions/s5"
  doctor AGENT_MAILBOX_SESSION=s5
  rm -f "$STATE/sessions/s5"
  has "^warn no watcher for alice is running on this store, though this session ran watch for it"
}

@test "once the name is retired, its session's stopped watcher isn't a warning" {
  "$SH" "$CLI" --as bob register --kind x --about y --no-key >/dev/null
  AGENT_MAILBOX_SESSION=s4 "$SH" "$CLI" --as bob watch 1 1 >/dev/null 2>&1 || true
  AGENT_MAILBOX_SESSION=s4 "$SH" "$CLI" --as bob update --status retired >/dev/null
  run env AGENT_MAILBOX_SESSION=s4 "$(command -v "$SH")" "$CLI" --as bob doctor
  lacks '^warn no watcher'
  has '^info no watcher for bob is running on this store$'
}

@test "wake hook pointing at this same CLI reports info once, with no warning" {
  local cc="$T/cc-same"
  mkdir -p "$cc"
  cat > "$cc/settings.json" <<EOF
{
  "hooks": {
    "Stop": [{"hooks": [{"type": "command", "command": "sh \"$ROOTDIR/hooks/claude-rewake.sh\""}]}],
    "SessionStart": [{"hooks": [{"type": "command", "command": "[ ! -f '$ROOTDIR/hooks/claude-rewake.sh' ] || sh '$ROOTDIR/hooks/claude-rewake.sh'"}]}]
  }
}
EOF
  doctor CLAUDE_CONFIG_DIR="$cc"
  passes
  has '^info wake hook runs this CLI '
  [ "$(printf '%s\n' "$output" | grep -c 'wake hook')" -eq 1 ]
  lacks '^warn wake hook'
}

@test "wake hook pointing at another copy with the same version reports info, no warning" {
  local cc="$T/cc-samever" cpdir="$T/copy-samever"
  mkdir -p "$cc" "$cpdir/hooks" "$cpdir/bin"
  : > "$cpdir/hooks/claude-rewake.sh"
  curver=$(sed -n 's/^VERSION=//p' "$CLI" | head -n 1)
  printf '#!/bin/sh\nVERSION=%s\n' "$curver" > "$cpdir/bin/agent-mailbox"
  cat > "$cc/settings.json" <<EOF
{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"sh '$cpdir/hooks/claude-rewake.sh'"}]}]}}
EOF
  doctor CLAUDE_CONFIG_DIR="$cc"
  passes
  has "^info wake hook runs CLI $curver at .*copy-samever/bin/agent-mailbox$"
  lacks '^warn wake hook'
}

@test "wake hook pointing at an older CLI version warns, naming path, both versions, and how to update" {
  local cc="$T/cc-oldver" cpdir="$T/copy-oldver"
  mkdir -p "$cc" "$cpdir/hooks" "$cpdir/bin"
  git init -q "$cpdir"
  : > "$cpdir/hooks/claude-rewake.sh"
  curver=$(sed -n 's/^VERSION=//p' "$CLI" | head -n 1)
  printf '#!/bin/sh\nVERSION=0.1.4\n' > "$cpdir/bin/agent-mailbox"
  cat > "$cc/settings.json" <<EOF
{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"[ ! -f '$cpdir/hooks/claude-rewake.sh' ] || sh '$cpdir/hooks/claude-rewake.sh'"}]}]}}
EOF
  doctor CLAUDE_CONFIG_DIR="$cc"
  passes
  has "^warn wake hook runs an older CLI at .*copy-oldver/bin/agent-mailbox \(0\.1\.4; this CLI is $curver\): fast-forward that clone \(git --git-dir=.*copy-oldver/\.git'? --work-tree=.*copy-oldver'? pull --ff-only\)$"
}

@test "wake hook pointing at an older claude.ai upload (cli/) says to upload the new zip, not to pull" {
  local cc="$T/cc-oldzip" cpdir="$T/oldzip"
  mkdir -p "$cc" "$cpdir/hooks" "$cpdir/cli"
  : > "$cpdir/hooks/claude-rewake.sh"
  curver=$(sed -n 's/^VERSION=//p' "$CLI" | head -n 1)
  printf '#!/bin/sh\nVERSION=0.1.0\n' > "$cpdir/cli/agent-mailbox"
  cat > "$cc/settings.json" <<EOF
{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"sh '$cpdir/hooks/claude-rewake.sh'"}]}]}}
EOF
  doctor CLAUDE_CONFIG_DIR="$cc"
  passes
  has "^warn wake hook runs an older CLI at .*oldzip/cli/agent-mailbox \(0\.1\.0; this CLI is $curver\): upload the latest release's claude-ai zip in its place$"
  lacks 'pull --ff-only'
}

@test "wake hook at a newer CLI is info; an older clone's update command is pasteable or left out" {
  local cc="$T/cc-paths" ndir="$T/copy-newer" sdir="$T/my copy" edir="$T/esc$(printf '\033')copy"
  mkdir -p "$cc"
  for d in "$ndir" "$sdir" "$edir"; do mkdir -p "$d/hooks" "$d/bin"; : > "$d/hooks/claude-rewake.sh"; done
  git init -q "$sdir"; git init -q "$edir"
  # pick a version numerically greater than curver that sorts before curver as text (e.g. 0.1.10 vs 0.1.5)
  curver=$(sed -n 's/^VERSION=//p' "$CLI" | head -n 1)
  nver=$(awk -v v="$curver" 'BEGIN { split(v, a, "."); if (a[3] ~ /^[2-9]$/) print a[1] "." a[2] ".10"; else if (a[2] ~ /^[2-9]$/) print a[1] ".10.0"; else print "99.0.10" }')
  printf '#!/bin/sh\nVERSION=%s\n' "$nver" > "$ndir/bin/agent-mailbox"
  printf '#!/bin/sh\nVERSION=0.0.9\n' > "$sdir/bin/agent-mailbox"
  printf '#!/bin/sh\nVERSION=0.0.8\n' > "$edir/bin/agent-mailbox"
  cat > "$cc/settings.json" <<EOF
{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"sh '$ndir/hooks/claude-rewake.sh'"},
  {"type":"command","command":"sh '$sdir/hooks/claude-rewake.sh'"},
  {"type":"command","command":"sh '$edir/hooks/claude-rewake.sh'"}]}]}}
EOF
  doctor CLAUDE_CONFIG_DIR="$cc"
  passes
  has "^info wake hook runs CLI ${nver//./\\.} at .*copy-newer/bin/agent-mailbox$"
  has "\(0\.0\.9; this CLI is .*\): fast-forward that clone \(git --git-dir='.*/my copy/\.git' --work-tree='.*/my copy' pull --ff-only\)$"
  has "\(0\.0\.8; this CLI is .*\): fast-forward that clone \(git pull --ff-only in that clone\)$"
  case "$output" in (*"$(printf '\033')"*) false ;; esac
}

@test "wake hook invoked through an absolute interpreter is found" {
  local cc="$T/cc-absinterp" ad="$BATS_FILE_TMPDIR/absinterp" d1 d2 d3="$T/abs-quoted"
  case "$BATS_FILE_TMPDIR" in (*[[:space:]]*) skip "BATS_FILE_TMPDIR holds whitespace, so an unquoted path can't be tested here" ;; esac
  d1="$ad/abs-sh" d2="$ad/abs-env"
  mkdir -p "$cc" "$d1/hooks" "$d1/bin" "$d2/hooks" "$d2/bin" "$d3/hooks" "$d3/bin"
  git init -q "$d1"; git init -q "$d2"; git init -q "$d3"
  : > "$d1/hooks/claude-rewake.sh"; : > "$d2/hooks/claude-rewake.sh"; : > "$d3/hooks/claude-rewake.sh"
  printf '#!/bin/sh\nVERSION=0.1.4\n' > "$d1/bin/agent-mailbox"
  printf '#!/bin/sh\nVERSION=0.1.4\n' > "$d2/bin/agent-mailbox"
  printf '#!/bin/sh\nVERSION=0.1.4\n' > "$d3/bin/agent-mailbox"
  cat > "$cc/settings.json" <<EOF
{"hooks":{"Stop":[{"hooks":[
  {"type":"command","command":"/bin/sh $d1/hooks/claude-rewake.sh"},
  {"type":"command","command":"/usr/bin/env sh $d2/hooks/claude-rewake.sh"},
  {"type":"command","command":"/bin/sh '$d3/hooks/claude-rewake.sh'"}
]}]}}
EOF
  doctor CLAUDE_CONFIG_DIR="$cc"
  passes
  has "^warn wake hook runs an older CLI at .*abs-sh/bin/agent-mailbox \(0\.1\.4; this CLI is .*\): fast-forward that clone \(git --git-dir=.*abs-sh/\.git'? --work-tree=.*abs-sh'? pull --ff-only\)$"
  has "^warn wake hook runs an older CLI at .*abs-env/bin/agent-mailbox \(0\.1\.4; this CLI is .*\): fast-forward that clone \(git --git-dir=.*abs-env/\.git'? --work-tree=.*abs-env'? pull --ff-only\)$"
  has "^warn wake hook runs an older CLI at .*abs-quoted/bin/agent-mailbox \(0\.1\.4; this CLI is .*\): fast-forward that clone \(git --git-dir=.*abs-quoted/\.git'? --work-tree=.*abs-quoted'? pull --ff-only\)$"
}

@test "a wake hook path after =, ; or ( is found" {
  local cc="$T/cc-pre" ad="$BATS_FILE_TMPDIR/pre" d1 d2 d3
  case "$BATS_FILE_TMPDIR" in (*[[:space:]]*) skip "BATS_FILE_TMPDIR holds whitespace, so an unquoted path can't be tested here" ;; esac
  d1="$ad/pre-eq" d2="$ad/pre-semi" d3="$ad/pre-paren"
  mkdir -p "$cc" "$d1/hooks" "$d1/bin" "$d2/hooks" "$d2/bin" "$d3/hooks" "$d3/bin"
  for d in "$d1" "$d2" "$d3"; do : > "$d/hooks/claude-rewake.sh"; printf '#!/bin/sh\nVERSION=0.1.4\n' > "$d/bin/agent-mailbox"; done
  cat > "$cc/settings.json" <<EOF
{"hooks":{"Stop":[{"hooks":[
  {"type":"command","command":"HOOK=$d1/hooks/claude-rewake.sh sh \\"\$HOOK\\""},
  {"type":"command","command":"cd /;$d2/hooks/claude-rewake.sh"},
  {"type":"command","command":"(sh $d3/hooks/claude-rewake.sh)"}
]}]}}
EOF
  doctor CLAUDE_CONFIG_DIR="$cc"
  passes
  has '^warn wake hook runs an older CLI at .*pre-eq/bin/agent-mailbox \(0\.1\.4;'
  has '^warn wake hook runs an older CLI at .*pre-semi/bin/agent-mailbox \(0\.1\.4;'
  has '^warn wake hook runs an older CLI at .*pre-paren/bin/agent-mailbox \(0\.1\.4;'
}

@test "quoted wake hook with a space does not falsely match an existing tail path" {
  local cc="$T/cc-tail" tail="$BATS_FILE_TMPDIR/real-tail"
  case "$BATS_FILE_TMPDIR" in (*[[:space:]]*) skip "BATS_FILE_TMPDIR holds whitespace" ;; esac
  local realhook="$T/Jo Smith$tail"
  mkdir -p "$cc" "$tail/hooks" "$tail/bin" "$realhook/hooks" "$realhook/bin"
  git init -q "$tail"; git init -q "$realhook"
  : > "$tail/hooks/claude-rewake.sh"; : > "$realhook/hooks/claude-rewake.sh"
  printf '#!/bin/sh\nVERSION=0.1.2\n' > "$tail/bin/agent-mailbox"
  printf '#!/bin/sh\nVERSION=0.1.4\n' > "$realhook/bin/agent-mailbox"
  cat > "$cc/settings.json" <<EOF
{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"sh '$realhook/hooks/claude-rewake.sh'"}]}]}}
EOF
  doctor CLAUDE_CONFIG_DIR="$cc"
  passes
  has '^warn wake hook runs an older CLI at .* \(0\.1\.4;'
  lacks '\(0\.1\.2;'
  [ "$(printf '%s\n' "$output" | grep -c 'wake hook')" -eq 1 ]
}

@test "wake hook whose real path holds a line break escapes the break and uses the generic update instruction" {
  local cc="$T/cc-nl" nl=$'\n'
  local rdir="$T/nl-real${nl}ok   forged-doctor-line" ldir="$T/nl-link"
  mkdir -p "$cc" "$rdir/hooks" "$rdir/bin" "$ldir"
  git init -q "$rdir"
  : > "$rdir/hooks/claude-rewake.sh"
  printf '#!/bin/sh\nVERSION=0.1.4\n' > "$rdir/bin/agent-mailbox"
  ln -s "$rdir/hooks" "$ldir/hooks"
  cat > "$cc/settings.json" <<EOF
{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"sh '$ldir/hooks/claude-rewake.sh'"}]}]}}
EOF
  doctor CLAUDE_CONFIG_DIR="$cc"
  passes
  lacks '^ok   forged-doctor-line'
  has '^warn wake hook runs an older CLI at .*nl-real\\x0aok   forged-doctor-line/bin/agent-mailbox \(0\.1\.4; this CLI is .*\): fast-forward that clone \(git pull --ff-only in that clone\)$'
  [ "$(printf '%s\n' "$output" | grep -c 'forged-doctor-line')" -eq 1 ]
}

@test "wake hook in a plain copy inside another git repo uses the generic update instruction; a damaged .git cannot pull the outer repo" {
  local cc="$T/cc-nested" up="$T/outer-up" outer="$T/outer-repo" sub="$T/outer-repo/sub-copy" badgit="$T/outer-repo/sub-badgit" plain="$T/plain-copy"
  mkdir -p "$cc" "$up" "$plain/hooks" "$plain/bin"
  git init -q "$up"
  git -C "$up" -c user.name=t -c user.email=t@t.invalid commit -q --allow-empty -m one
  git clone -q "$up" "$outer"
  git -C "$up" -c user.name=t -c user.email=t@t.invalid commit -q --allow-empty -m two
  local before; before=$(git -C "$outer" rev-parse HEAD)
  mkdir -p "$sub/hooks" "$sub/bin" "$badgit/hooks" "$badgit/bin" "$badgit/.git/objects" "$badgit/.git/refs"
  echo garbage > "$badgit/.git/HEAD"
  : > "$sub/hooks/claude-rewake.sh"; : > "$badgit/hooks/claude-rewake.sh"; : > "$plain/hooks/claude-rewake.sh"
  printf '#!/bin/sh\nVERSION=0.1.4\n' > "$sub/bin/agent-mailbox"
  printf '#!/bin/sh\nVERSION=0.1.4\n' > "$badgit/bin/agent-mailbox"
  printf '#!/bin/sh\nVERSION=0.1.4\n' > "$plain/bin/agent-mailbox"
  cat > "$cc/settings.json" <<EOF
{"hooks":{"Stop":[{"hooks":[
  {"type":"command","command":"sh '$sub/hooks/claude-rewake.sh'"},
  {"type":"command","command":"sh '$badgit/hooks/claude-rewake.sh'"},
  {"type":"command","command":"sh '$plain/hooks/claude-rewake.sh'"}
]}]}}
EOF
  doctor CLAUDE_CONFIG_DIR="$cc"
  passes
  has '^warn wake hook runs an older CLI at .*outer-repo/sub-copy/bin/agent-mailbox \(0\.1\.4; this CLI is .*\): fast-forward that clone \(git pull --ff-only in that clone\)$'
  has '^warn wake hook runs an older CLI at .*plain-copy/bin/agent-mailbox \(0\.1\.4; this CLI is .*\): fast-forward that clone \(git pull --ff-only in that clone\)$'
  has '^warn wake hook runs an older CLI at .*outer-repo/sub-badgit/bin/agent-mailbox \(0\.1\.4; this CLI is .*\): fast-forward that clone \(git --git-dir=.*sub-badgit/\.git'"'"'? --work-tree=.*sub-badgit'"'"'? pull --ff-only\)$'
  local cmd; cmd=$(printf '%s\n' "$output" | sed -n 's/^warn wake hook runs an older CLI at .*sub-badgit\/bin\/agent-mailbox.*fast-forward that clone (\(.*\))$/\1/p')
  [ -n "$cmd" ]
  local rc=0; sh -c "$cmd" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ]
  [ "$(git -C "$outer" rev-parse HEAD)" = "$before" ]
}

@test "wake hook clone check never runs git in hook folders and supports worktree .git files" {
  local cc="$T/cc-nogit" hdir="$T/copy-fsmon" wt="$T/copy-wt" mark="$T/fsmon-ran"
  mkdir -p "$cc" "$hdir/hooks" "$hdir/bin" "$wt/hooks" "$wt/bin" "$T/gitlog-bin"
  git init -q "$hdir"
  git -C "$hdir" config core.fsmonitor "touch '$mark'"
  printf 'gitdir: %s/.git/worktrees/copy-wt\n' "$hdir" > "$wt/.git"
  : > "$hdir/hooks/claude-rewake.sh"; : > "$wt/hooks/claude-rewake.sh"
  printf '#!/bin/sh\nVERSION=0.1.4\n' > "$hdir/bin/agent-mailbox"
  printf '#!/bin/sh\nVERSION=0.1.4\n' > "$wt/bin/agent-mailbox"
  rm -f "$mark"; : > "$T/git.log"
  printf '#!/bin/sh\nprintf "%%s|%%s|%%s|%%s\\n" "$PWD" "${GIT_DIR:-}" "${GIT_WORK_TREE:-}" "$*" >> "$GITLOG"\nexec "%s" "$@"\n' "$(command -v git)" > "$T/gitlog-bin/git"
  chmod +x "$T/gitlog-bin/git"
  cat > "$cc/settings.json" <<EOF
{"hooks":{"Stop":[{"hooks":[
  {"type":"command","command":"sh '$hdir/hooks/claude-rewake.sh'"},
  {"type":"command","command":"sh '$wt/hooks/claude-rewake.sh'"}
]}]}}
EOF
  doctor CLAUDE_CONFIG_DIR="$cc" GITLOG="$T/git.log" PATH="$T/gitlog-bin:$PATH"
  passes
  [ "$(grep -c -e copy-fsmon -e copy-wt "$T/git.log")" -eq 0 ]
  [ ! -e "$mark" ]
  has "^warn wake hook runs an older CLI at .*copy-fsmon/bin/agent-mailbox \(0\.1\.4; this CLI is .*\): fast-forward that clone \(git --git-dir=.*copy-fsmon/\.git'? --work-tree=.*copy-fsmon'? pull --ff-only\)$"
  has "^warn wake hook runs an older CLI at .*copy-wt/bin/agent-mailbox \(0\.1\.4; this CLI is .*\): fast-forward that clone \(git --git-dir=.*copy-wt/\.git'? --work-tree=.*copy-wt'? pull --ff-only\)$"
}

@test "wake hook whose CLI is missing or unreadable reports can't tell as info, no warning" {
  local cc="$T/cc-unread" udir="$T/copy-unread" mdir="$T/copy-missing"
  mkdir -p "$cc" "$udir/hooks" "$udir/bin" "$mdir/hooks"
  : > "$udir/hooks/claude-rewake.sh"
  : > "$mdir/hooks/claude-rewake.sh"
  printf '#!/bin/sh\nVERSION=0.1.4\n' > "$udir/bin/agent-mailbox"
  chmod 000 "$udir/bin/agent-mailbox"
  cat > "$cc/settings.local.json" <<EOF
{
  "hooks": {
    "Stop": [
      {"hooks": [{"type": "command", "command": "sh '$udir/hooks/claude-rewake.sh'"}]},
      {"hooks": [{"type": "command", "command": "sh '$mdir/hooks/claude-rewake.sh'"}]}
    ]
  }
}
EOF
  if cat "$udir/bin/agent-mailbox" >/dev/null 2>&1; then
    chmod 644 "$udir/bin/agent-mailbox"
    skip "this user reads mode-000 files"
  fi
  doctor CLAUDE_CONFIG_DIR="$cc"
  chmod 644 "$udir/bin/agent-mailbox"
  passes
  has "^info wake hook at .*copy-unread/bin/agent-mailbox: can't tell which CLI version it runs$"
  has "^info wake hook at .*copy-missing/bin/agent-mailbox: can't tell which CLI version it runs$"
  lacks '^warn wake hook'
}

@test "recorded older CLI warns with plugin update advice (non-clone) and git advice (clone), never executing it" {
  local cc="$T/cc-rec-old" pplug="$T/rec-old-plug" pclone="$T/rec-old-clone" mark="$T/rec-exec-mark"
  mkdir -p "$cc" "$pplug/bin" "$pclone/bin" "$STATE/rewake/alice"
  git init -q "$pclone"
  curver=$(sed -n 's/^VERSION=//p' "$CLI" | head -n 1)
  printf '#!/bin/sh\nVERSION=0.1.4\ntouch "%s"\nexit 99\n' "$mark" > "$pplug/bin/agent-mailbox"
  chmod +x "$pplug/bin/agent-mailbox"
  printf '#!/bin/sh\nVERSION=0.1.4\n' > "$pclone/bin/agent-mailbox"
  rm -f "$mark"
  printf '%s\n' "$pplug/bin/agent-mailbox" > "$STATE/rewake/alice/cli"
  doctor CLAUDE_CONFIG_DIR="$cc"
  rm -f "$STATE/rewake/alice/cli"
  passes
  [ ! -e "$mark" ]
  has "^warn the wake hook last ran an older CLI at .*rec-old-plug/bin/agent-mailbox \(0\.1\.4; this CLI is $curver\): update the plugin \(/plugin in Claude Code, or claude plugin update agent-mailbox@<marketplace>; on claude\.ai, upload the latest release's zip\)$"
  lacks 'pull --ff-only'
  printf '%s\n' "$pclone/bin/agent-mailbox" > "$STATE/rewake/alice/cli"
  doctor CLAUDE_CONFIG_DIR="$cc"
  rm -f "$STATE/rewake/alice/cli"
  passes
  has "^warn the wake hook last ran an older CLI at .*rec-old-clone/bin/agent-mailbox \(0\.1\.4; this CLI is $curver\): fast-forward that clone \(git --git-dir=.*rec-old-clone/\.git'? --work-tree=.*rec-old-clone'? pull --ff-only\)$"
}

@test "recorded same CLI reports info 'this CLI', and another copy with same version reports info CLI <ver>, no warning" {
  local cc="$T/cc-rec-same" psame="$T/rec-samever"
  mkdir -p "$cc" "$psame/bin" "$STATE/rewake/alice"
  curver=$(sed -n 's/^VERSION=//p' "$CLI" | head -n 1)
  printf '%s\n' "$CLI" > "$STATE/rewake/alice/cli"
  doctor CLAUDE_CONFIG_DIR="$cc"
  rm -f "$STATE/rewake/alice/cli"
  passes
  has "^info the wake hook last ran this CLI \($curver\) at "
  lacks '^warn .*wake hook'
  printf '#!/bin/sh\nVERSION=%s\n' "$curver" > "$psame/bin/agent-mailbox"
  printf '%s\n' "$psame/bin/agent-mailbox" > "$STATE/rewake/alice/cli"
  doctor CLAUDE_CONFIG_DIR="$cc"
  rm -f "$STATE/rewake/alice/cli"
  passes
  has "^info the wake hook last ran CLI $curver at .*rec-samever/bin/agent-mailbox$"
  lacks '^warn .*wake hook'
}

@test "recorded older cli/ path warns with claude.ai zip advice" {
  local cc="$T/cc-rec-cli" pcli="$T/rec-old-cli"
  mkdir -p "$cc" "$pcli/cli" "$STATE/rewake/alice"
  curver=$(sed -n 's/^VERSION=//p' "$CLI" | head -n 1)
  printf '#!/bin/sh\nVERSION=0.1.0\n' > "$pcli/cli/agent-mailbox"
  printf '%s\n' "$pcli/cli/agent-mailbox" > "$STATE/rewake/alice/cli"
  doctor CLAUDE_CONFIG_DIR="$cc"
  rm -f "$STATE/rewake/alice/cli"
  passes
  has "^warn the wake hook last ran an older CLI at .*rec-old-cli/cli/agent-mailbox \(0\.1\.0; this CLI is $curver\): upload the latest release's claude-ai zip in its place$"
  lacks 'pull --ff-only'
  lacks 'update the plugin'
}

@test "recorded path that is relative, contains a control char, doesn't exist, or has no version produces no line" {
  local cc="$T/cc-rec-bad" wd="$T/rec-rel-cwd" edir="$T/rec-esc$(printf '\033')x" nover="$T/rec-nover"
  mkdir -p "$cc" "$wd/rel/bin" "$edir/bin" "$nover/bin" "$STATE/rewake/alice"
  printf '#!/bin/sh\nVERSION=0.1.0\n' > "$wd/rel/bin/agent-mailbox"
  printf '#!/bin/sh\nVERSION=0.1.0\n' > "$edir/bin/agent-mailbox"
  printf '#!/bin/sh\necho hi\n' > "$nover/bin/agent-mailbox"
  # relative path (even when it resolves from cwd)
  printf '%s\n' "rel/bin/agent-mailbox" > "$STATE/rewake/alice/cli"
  cd "$wd"
  doctor CLAUDE_CONFIG_DIR="$cc"
  rm -f "$STATE/rewake/alice/cli"
  passes
  lacks 'wake hook'
  # path with a control character (ESC)
  printf '%s\n' "$edir/bin/agent-mailbox" > "$STATE/rewake/alice/cli"
  doctor CLAUDE_CONFIG_DIR="$cc"
  rm -f "$STATE/rewake/alice/cli"
  passes
  lacks 'wake hook'
  # path that doesn't exist
  printf '%s\n' "$T/rec-missing/bin/agent-mailbox" > "$STATE/rewake/alice/cli"
  doctor CLAUDE_CONFIG_DIR="$cc"
  rm -f "$STATE/rewake/alice/cli"
  passes
  lacks 'wake hook'
  # file with no VERSION= line
  printf '%s\n' "$nover/bin/agent-mailbox" > "$STATE/rewake/alice/cli"
  doctor CLAUDE_CONFIG_DIR="$cc"
  rm -f "$STATE/rewake/alice/cli"
  passes
  lacks 'wake hook'
}

@test "recorded CLI pointing at the same file as a settings-found hook prints once" {
  local cc="$T/cc-rec-dedup" pdir="$T/rec-dedup" plink="$T/rec-dedup-link"
  mkdir -p "$cc" "$pdir/hooks" "$pdir/bin" "$STATE/rewake/alice"
  : > "$pdir/hooks/claude-rewake.sh"
  curver=$(sed -n 's/^VERSION=//p' "$CLI" | head -n 1)
  printf '#!/bin/sh\nVERSION=0.1.4\n' > "$pdir/bin/agent-mailbox"
  ln -s "$pdir" "$plink"
  cat > "$cc/settings.json" <<EOF
{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"sh '$plink/hooks/claude-rewake.sh'"}]}]}}
EOF
  printf '%s\n' "$pdir/bin/agent-mailbox" > "$STATE/rewake/alice/cli"
  doctor CLAUDE_CONFIG_DIR="$cc"
  rm -f "$STATE/rewake/alice/cli"
  passes
  [ "$(printf '%s\n' "$output" | grep -c 'wake hook')" -eq 1 ]
  has "^warn wake hook runs an older CLI at .*rec-dedup/bin/agent-mailbox \(0\.1\.4; this CLI is $curver\): "
}

@test "no recorded CLI file produces no wake hook line and leaves exit status unchanged" {
  local cc="$T/cc-rec-none"
  mkdir -p "$cc"
  rm -f "$STATE/rewake/alice/cli"
  doctor CLAUDE_CONFIG_DIR="$cc"
  passes
  lacks 'wake hook'
}

@test "with HOME unset and XDG_* set, doctor passes, skips the settings scan, and still reads rewake/<name>/cli" {
  local cc="$T/cc-home-unset"
  mkdir -p "$cc" "$STATE/rewake/alice"
  printf '%s\n' "$CLI" > "$STATE/rewake/alice/cli"
  doctor -u HOME -u CLAUDE_CONFIG_DIR \
    XDG_CONFIG_HOME="$HOME/.config" XDG_STATE_HOME="$HOME/.local/state" \
    AGENT_MAILBOX_CONFIG="$HOME/.config/agent-mailbox/config"
  rm -f "$STATE/rewake/alice/cli"
  passes
  has '^info no watcher for alice is running on this store$'
  has '^info the wake hook last ran this CLI '
  # with HOME unset and CLAUDE_CONFIG_DIR set, the settings scan still runs
  cat > "$cc/settings.json" <<EOF
{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"sh '$ROOTDIR/hooks/claude-rewake.sh'"}]}]}}
EOF
  doctor -u HOME CLAUDE_CONFIG_DIR="$cc" \
    XDG_CONFIG_HOME="$HOME/.config" XDG_STATE_HOME="$HOME/.local/state" \
    AGENT_MAILBOX_CONFIG="$HOME/.config/agent-mailbox/config"
  passes
  has '^info wake hook runs this CLI '
}

@test "with HOME and XDG_* unset, doctor still runs with AGENT_MAILBOX_CONFIG and AGENT_MAILBOX_STATE" {
  rm -f "$STATE/rewake/alice/cli"
  doctor -u HOME -u CLAUDE_CONFIG_DIR -u XDG_CONFIG_HOME -u XDG_STATE_HOME \
    AGENT_MAILBOX_CONFIG="$HOME/.config/agent-mailbox/config" AGENT_MAILBOX_STATE="$STATE"
  passes
  has '^ok   alice is registered and active$'
  has '^info no watcher for alice is running on this store$'
  lacks '/keys/alice'
  has '^warn no signing key path: '
  # with no HOME, XDG_STATE_HOME, or AGENT_MAILBOX_STATE, doctor fails cleanly instead of dying on set -u
  doctor -u HOME -u CLAUDE_CONFIG_DIR -u XDG_CONFIG_HOME -u XDG_STATE_HOME -u AGENT_MAILBOX_STATE \
    AGENT_MAILBOX_CONFIG="$HOME/.config/agent-mailbox/config"
  [ "$status" -eq 1 ]
  has 'no state folder'
}

@test "an empty HOME resolves the config and state folders as before, under /" {
  run env HOME= XDG_CONFIG_HOME= XDG_STATE_HOME= AGENT_MAILBOX_CONFIG= AGENT_MAILBOX_STATE= AGENT_MAILBOX_KEY= \
    AGENT_MAILBOX_SESSION= CLAUDE_CODE_SESSION_ID= AGENT_MAILBOX_NAME=alice "$(command -v "$SH")" "$CLI" whoami
  [ "$status" -eq 0 ]
  has '^config:  /\.config/agent-mailbox/config$'
  has '^key:     /\.config/agent-mailbox/keys/alice'
  has '^state:   /\.local/state/agent-mailbox$'
}

@test "watch --also with no config path, in a session already watching another store, fails without changing its files" {
  local sb="$T/store-nocfg-b"
  "$SH" "$CLI" --config "$T/nocfg-b.cfg" setup --store "$sb" --adapter dir --name alice >/dev/null
  "$SH" "$CLI" --config "$T/nocfg-b.cfg" init >/dev/null
  "$SH" "$CLI" --config "$T/nocfg-b.cfg" register --kind assistant --about "test b" --no-key >/dev/null
  watched s-nocfg
  cp "$STATE/session-stores/s-nocfg" "$T/s-nocfg.stores"
  cp "$STATE/session-configs/s-nocfg" "$T/s-nocfg.configs"
  cp "$STATE/sessions/s-nocfg" "$T/s-nocfg.sessions"
  # HOME and XDG_CONFIG_HOME unset, no AGENT_MAILBOX_CONFIG or --config: store B would be recorded nowhere
  run env -u HOME -u XDG_CONFIG_HOME -u AGENT_MAILBOX_CONFIG -u CLAUDE_CODE_SESSION_ID \
    AGENT_MAILBOX_STATE="$STATE" AGENT_MAILBOX_SESSION=s-nocfg \
    AGENT_MAILBOX_STORE="$sb" AGENT_MAILBOX_ADAPTER=dir AGENT_MAILBOX_NAME=alice \
    "$(command -v "$SH")" "$CLI" watch 1 1 --also
  [ "$status" -eq 1 ]
  has 'watch --also in a session needs this store.s config path'
  cmp -s "$T/s-nocfg.stores" "$STATE/session-stores/s-nocfg"
  cmp -s "$T/s-nocfg.configs" "$STATE/session-configs/s-nocfg"
  cmp -s "$T/s-nocfg.sessions" "$STATE/sessions/s-nocfg"
  # --config "" likewise
  run env -u CLAUDE_CODE_SESSION_ID AGENT_MAILBOX_SESSION=s-nocfg \
    AGENT_MAILBOX_STORE="$sb" AGENT_MAILBOX_ADAPTER=dir AGENT_MAILBOX_NAME=alice \
    "$(command -v "$SH")" "$CLI" --config "" watch 1 1 --also
  [ "$status" -eq 1 ]
  has 'watch --also in a session needs this store.s config path'
  cmp -s "$T/s-nocfg.stores" "$STATE/session-stores/s-nocfg"
  cmp -s "$T/s-nocfg.configs" "$STATE/session-configs/s-nocfg"
}

@test "watch with no config path still runs in a session it'd be the only store for, and in the hook's legacy re-arm" {
  # a fresh session, no --also: runs, and records the name with an empty config path, as before
  rm -f "$STATE/session-stores/s-nocfg-cc" "$STATE/session-configs/s-nocfg-cc" "$STATE/sessions/s-nocfg-cc"
  run env -u HOME -u XDG_CONFIG_HOME -u AGENT_MAILBOX_CONFIG -u AGENT_MAILBOX_SESSION \
    AGENT_MAILBOX_STATE="$STATE" CLAUDE_CODE_SESSION_ID=s-nocfg-cc \
    AGENT_MAILBOX_STORE="$T/store" AGENT_MAILBOX_ADAPTER=dir AGENT_MAILBOX_NAME=alice \
    "$(command -v "$SH")" "$CLI" watch 1 1
  [ "$status" -eq 2 ]
  has '^no mail for alice after 1s$'
  [ "$(cat "$STATE/sessions/s-nocfg-cc")" = alice ]
  [ -z "$(cat "$STATE/session-configs/s-nocfg-cc")" ]
  # --config "" in a session, no --also: runs
  run env -u CLAUDE_CODE_SESSION_ID AGENT_MAILBOX_SESSION=s-emptycfg \
    AGENT_MAILBOX_STORE="$T/store" AGENT_MAILBOX_ADAPTER=dir AGENT_MAILBOX_NAME=alice \
    "$(command -v "$SH")" "$CLI" --config "" watch 1 1
  [ "$status" -eq 2 ]
  has '^no mail for alice after 1s$'
  # the hook's re-arm for a session recorded before store lines (a name, an empty config path, no session-stores)
  # runs watch --also with no --config: still runs
  rm -f "$STATE/session-stores/s-legacy"; echo alice > "$STATE/sessions/s-legacy"; : > "$STATE/session-configs/s-legacy"
  run env -u HOME -u XDG_CONFIG_HOME -u AGENT_MAILBOX_CONFIG -u CLAUDE_CODE_SESSION_ID \
    AGENT_MAILBOX_STATE="$STATE" AGENT_MAILBOX_SESSION=s-legacy \
    AGENT_MAILBOX_STORE="$T/store" AGENT_MAILBOX_ADAPTER=dir \
    "$(command -v "$SH")" "$CLI" watch 1 1 --also
  [ "$status" -eq 2 ]
  has '^no mail for alice after 1s$'
  # a session already watching store C (its config recorded): a plain watch on another store, --also on store C under the
  # same name, and --also in a session whose only store lines are retired or ones the hook skips, all with no config
  # path, still run
  local sc="$T/store-nocfg-c"
  "$SH" "$CLI" --config "$T/nocfg-c.cfg" setup --store "$sc" --adapter dir --name alice >/dev/null
  "$SH" "$CLI" --config "$T/nocfg-c.cfg" init >/dev/null
  "$SH" "$CLI" --config "$T/nocfg-c.cfg" register --kind assistant --about "test c" --no-key >/dev/null
  watched s-onc --config "$T/nocfg-c.cfg"
  run env -u HOME -u XDG_CONFIG_HOME -u AGENT_MAILBOX_CONFIG -u CLAUDE_CODE_SESSION_ID \
    AGENT_MAILBOX_STATE="$STATE" AGENT_MAILBOX_SESSION=s-onc \
    AGENT_MAILBOX_STORE="$sc" AGENT_MAILBOX_ADAPTER=dir AGENT_MAILBOX_NAME=alice \
    "$(command -v "$SH")" "$CLI" watch 1 1 --also
  [ "$status" -eq 2 ]
  has '^no mail for alice after 1s$'
  run env -u HOME -u XDG_CONFIG_HOME -u AGENT_MAILBOX_CONFIG -u CLAUDE_CODE_SESSION_ID \
    AGENT_MAILBOX_STATE="$STATE" AGENT_MAILBOX_SESSION=s-onc \
    AGENT_MAILBOX_STORE="$T/store" AGENT_MAILBOX_ADAPTER=dir AGENT_MAILBOX_NAME=alice \
    "$(command -v "$SH")" "$CLI" watch 1 1
  [ "$status" -eq 2 ]
  has '^no mail for alice after 1s$'
  printf 'abc123 alice /x/config\nabc123 alice -\nbad/id alice /x/config\nabc124 Bad /x/config\nabc125 alice\n' > "$STATE/session-stores/s-retired"
  run env -u HOME -u XDG_CONFIG_HOME -u AGENT_MAILBOX_CONFIG -u CLAUDE_CODE_SESSION_ID \
    AGENT_MAILBOX_STATE="$STATE" AGENT_MAILBOX_SESSION=s-retired \
    AGENT_MAILBOX_STORE="$T/store" AGENT_MAILBOX_ADAPTER=dir AGENT_MAILBOX_NAME=alice \
    "$(command -v "$SH")" "$CLI" watch 1 1 --also
  [ "$status" -eq 2 ]
  has '^no mail for alice after 1s$'
  # outside a session with no config path, or --config "": unchanged
  run env -u HOME -u XDG_CONFIG_HOME -u AGENT_MAILBOX_CONFIG -u AGENT_MAILBOX_SESSION -u CLAUDE_CODE_SESSION_ID \
    AGENT_MAILBOX_STATE="$STATE" AGENT_MAILBOX_STORE="$T/store" AGENT_MAILBOX_ADAPTER=dir AGENT_MAILBOX_NAME=alice \
    "$(command -v "$SH")" "$CLI" watch 1 1 --also
  [ "$status" -eq 2 ]
  has '^no mail for alice after 1s$'
}

@test "watch --also in a session refuses a config that names another store, root, or branch, without changing session files" {
  local sa="$T/store-sc-a" sb="$T/store-sc-b" ca="$T/sc-a.cfg" cb="$T/sc-b.cfg"
  "$SH" "$CLI" --config "$ca" setup --store "$sa" --adapter dir --name alice >/dev/null
  "$SH" "$CLI" --config "$ca" init >/dev/null
  "$SH" "$CLI" --config "$ca" register --kind assistant --about "store a" --no-key >/dev/null
  env AGENT_MAILBOX_ROOT=alt "$SH" "$CLI" --config "$ca" init >/dev/null
  env AGENT_MAILBOX_ROOT=alt "$SH" "$CLI" --config "$ca" register --kind assistant --about "store a alt" --no-key >/dev/null
  "$SH" "$CLI" --config "$cb" setup --store "$sb" --adapter dir --name alice >/dev/null
  "$SH" "$CLI" --config "$cb" init >/dev/null
  "$SH" "$CLI" --config "$cb" register --kind assistant --about "store b" --no-key >/dev/null

  watched s-sc --config "$ca"
  cp "$STATE/session-stores/s-sc" "$T/s-sc.stores"
  cp "$STATE/session-configs/s-sc" "$T/s-sc.configs"
  cp "$STATE/sessions/s-sc" "$T/s-sc.sessions"

  # AGENT_MAILBOX_STORE overrides the store named by --config: refuses, leaving session files byte-identical
  run env -u CLAUDE_CODE_SESSION_ID AGENT_MAILBOX_SESSION=s-sc AGENT_MAILBOX_STORE="$sb" \
    "$(command -v "$SH")" "$CLI" --config "$ca" watch 1 1 --also
  [ "$status" -eq 1 ]
  has 'pass --config'
  has 'setup --store'
  cmp -s "$T/s-sc.stores" "$STATE/session-stores/s-sc"
  cmp -s "$T/s-sc.configs" "$STATE/session-configs/s-sc"
  cmp -s "$T/s-sc.sessions" "$STATE/sessions/s-sc"

  # AGENT_MAILBOX_ROOT override alone also refuses
  run env -u CLAUDE_CODE_SESSION_ID AGENT_MAILBOX_SESSION=s-sc AGENT_MAILBOX_ROOT=alt \
    "$(command -v "$SH")" "$CLI" --config "$ca" watch 1 1 --also
  [ "$status" -eq 1 ]
  has 'pass --config'
  cmp -s "$T/s-sc.stores" "$STATE/session-stores/s-sc"
  cmp -s "$T/s-sc.configs" "$STATE/session-configs/s-sc"
  cmp -s "$T/s-sc.sessions" "$STATE/sessions/s-sc"

  # AGENT_MAILBOX_BRANCH override alone also refuses
  run env -u CLAUDE_CODE_SESSION_ID AGENT_MAILBOX_SESSION=s-sc AGENT_MAILBOX_BRANCH=other \
    "$(command -v "$SH")" "$CLI" --config "$ca" watch 1 1 --also
  [ "$status" -eq 1 ]
  has 'pass --config'
  cmp -s "$T/s-sc.stores" "$STATE/session-stores/s-sc"
  cmp -s "$T/s-sc.configs" "$STATE/session-configs/s-sc"
  cmp -s "$T/s-sc.sessions" "$STATE/sessions/s-sc"

  # default config (no --config flag) naming $T/store with AGENT_MAILBOX_STORE pointing to store B also refuses
  run env -u CLAUDE_CODE_SESSION_ID -u AGENT_MAILBOX_CONFIG AGENT_MAILBOX_SESSION=s-sc AGENT_MAILBOX_STORE="$sb" \
    "$(command -v "$SH")" "$CLI" watch 1 1 --also
  [ "$status" -eq 1 ]
  has 'pass --config'
  cmp -s "$T/s-sc.stores" "$STATE/session-stores/s-sc"
}

@test "watch --also in a session accepts a matching config and equal env overrides, and outside a session is unchanged" {
  local sa="$T/store-sc2-a" sb="$T/store-sc2-b" ca="$T/sc2-a.cfg" cb="$T/sc2-b.cfg"
  "$SH" "$CLI" --config "$ca" setup --store "$sa" --adapter dir --name alice >/dev/null
  "$SH" "$CLI" --config "$ca" init >/dev/null
  "$SH" "$CLI" --config "$ca" register --kind assistant --about "store a2" --no-key >/dev/null
  "$SH" "$CLI" --config "$cb" setup --store "$sb" --adapter dir --name alice >/dev/null
  "$SH" "$CLI" --config "$cb" init >/dev/null
  "$SH" "$CLI" --config "$cb" register --kind assistant --about "store b2" --no-key >/dev/null
  local sid_b; sid_b=$(printf '%s' "$sb|mailbox|main" | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-16)

  watched s-sc2 --config "$ca"

  # config naming B passed with --config works with --also and records B's id with B's config
  run env -u CLAUDE_CODE_SESSION_ID AGENT_MAILBOX_SESSION=s-sc2 \
    "$(command -v "$SH")" "$CLI" --config "$cb" watch 1 1 --also
  [ "$status" -eq 2 ]
  has '^no mail for alice after 1s$'
  grep -Eq "^$sid_b alice .*/sc2-b\.cfg$" "$STATE/session-stores/s-sc2"

  # env overrides equal to what the config says still work
  run env -u CLAUDE_CODE_SESSION_ID AGENT_MAILBOX_SESSION=s-sc2 \
    AGENT_MAILBOX_STORE="$sb" AGENT_MAILBOX_ROOT=mailbox AGENT_MAILBOX_BRANCH=main \
    "$(command -v "$SH")" "$CLI" --config "$cb" watch 1 1 --also
  [ "$status" -eq 2 ]
  has '^no mail for alice after 1s$'

  # watch --also outside a session is unchanged
  run env -u CLAUDE_CODE_SESSION_ID -u AGENT_MAILBOX_SESSION \
    AGENT_MAILBOX_STORE="$sb" \
    "$(command -v "$SH")" "$CLI" --config "$ca" watch 1 1 --also
  [ "$status" -eq 2 ]
  has '^no mail for alice after 1s$'
}

@test "watch --also in a session checks the adapter too, accepts a config that leaves root and branch to their defaults, and leaves the hook's legacy re-arm alone" {
  local sa="$T/store-sc3-a" sb="$T/store-sc3-b" ca="$T/sc3-a.cfg" cm="$T/sc3-min.cfg"
  "$SH" "$CLI" --config "$ca" setup --store "$sa" --adapter dir --name alice >/dev/null
  "$SH" "$CLI" --config "$ca" init >/dev/null
  "$SH" "$CLI" --config "$ca" register --kind assistant --about "store a3" --no-key >/dev/null
  printf 'store = %s\nadapter = dir\nname = alice\n' "$sb" > "$cm"
  "$SH" "$CLI" --config "$cm" init >/dev/null
  "$SH" "$CLI" --config "$cm" register --kind assistant --about "store b3" --no-key >/dev/null
  watched s-sc3 --config "$ca"
  cp "$STATE/session-stores/s-sc3" "$T/s-sc3.stores"
  # an adapter override that the config doesn't name refuses (the hook would use the config's adapter, git here)
  printf 'store = %s\nadapter = git\nname = alice\n' "$sb" > "$T/sc3-git.cfg"
  run env -u CLAUDE_CODE_SESSION_ID AGENT_MAILBOX_SESSION=s-sc3 AGENT_MAILBOX_ADAPTER=dir \
    "$(command -v "$SH")" "$CLI" --config "$T/sc3-git.cfg" watch 1 1 --also
  [ "$status" -eq 1 ]
  has 'pass --config'
  cmp -s "$T/s-sc3.stores" "$STATE/session-stores/s-sc3"
  # a hand-written config with no root or branch lines names this store (their defaults are mailbox and main)
  run env -u CLAUDE_CODE_SESSION_ID AGENT_MAILBOX_SESSION=s-sc3 \
    "$(command -v "$SH")" "$CLI" --config "$cm" watch 1 1 --also
  [ "$status" -eq 2 ]
  has '^no mail for alice after 1s$'
  # the hook's re-arm for a session recorded before store lines (a name and a config path, no session-stores), with
  # HOME set and a store override inherited from Claude Code, still runs, as before
  rm -f "$STATE/session-stores/s-legacy3"; echo alice > "$STATE/sessions/s-legacy3"; printf '%s' "$ca" > "$STATE/session-configs/s-legacy3"
  run env -u CLAUDE_CODE_SESSION_ID AGENT_MAILBOX_SESSION=s-legacy3 AGENT_MAILBOX_STORE="$sb" \
    "$(command -v "$SH")" "$CLI" --config "$ca" --as alice watch 1 1 --also
  [ "$status" -eq 2 ]
  has '^no mail for alice after 1s$'
  rm -f "$STATE/session-stores/s-legacy4"; echo alice > "$STATE/sessions/s-legacy4"; : > "$STATE/session-configs/s-legacy4"
  run env -u CLAUDE_CODE_SESSION_ID -u AGENT_MAILBOX_CONFIG AGENT_MAILBOX_SESSION=s-legacy4 HOME="$T/home-none" \
    AGENT_MAILBOX_STATE="$STATE" AGENT_MAILBOX_STORE="$T/store" AGENT_MAILBOX_ADAPTER=dir \
    "$(command -v "$SH")" "$CLI" --as alice watch 1 1 --also
  [ "$status" -eq 2 ]
  has '^no mail for alice after 1s$'
}

@test "plain watch in a session warns when the recorded config names another store, root, branch, or adapter (or doesn't exist), and still watches" {
  local sa="$T/store-pw-a" sb="$T/store-pw-b" ca="$T/pw-a.cfg" cb="$T/pw-b.cfg" cg="$T/pw-git.cfg"
  "$SH" "$CLI" --config "$ca" setup --store "$sa" --adapter dir --name alice >/dev/null
  "$SH" "$CLI" --config "$ca" init >/dev/null
  "$SH" "$CLI" --config "$ca" register --kind assistant --about "pw a" --no-key >/dev/null
  env AGENT_MAILBOX_ROOT=alt "$SH" "$CLI" --config "$ca" init >/dev/null
  env AGENT_MAILBOX_ROOT=alt "$SH" "$CLI" --config "$ca" register --kind assistant --about "pw a alt" --no-key >/dev/null
  "$SH" "$CLI" --config "$cb" setup --store "$sb" --adapter dir --name alice >/dev/null
  "$SH" "$CLI" --config "$cb" init >/dev/null
  "$SH" "$CLI" --config "$cb" register --kind assistant --about "pw b" --no-key >/dev/null
  printf 'store = %s\nadapter = git\nname = alice\n' "$sb" > "$cg"
  mkdir -p "$T/pw-home-empty"
  local sid_b; sid_b=$(printf '%s' "$sb|mailbox|main" | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-16)

  # store override: warns, proceeds, and records session files as on main
  rm -f "$STATE/session-stores/s-pw-store" "$STATE/session-configs/s-pw-store" "$STATE/sessions/s-pw-store"
  run env -u CLAUDE_CODE_SESSION_ID AGENT_MAILBOX_SESSION=s-pw-store AGENT_MAILBOX_STORE="$sb" \
    "$(command -v "$SH")" "$CLI" --config "$ca" watch 1 1
  [ "$status" -eq 2 ]
  has 'watch: the wake hook will re-arm this watch with --config .*AGENT_MAILBOX_\*.*pass --config'
  has '^no mail for alice after 1s$'
  grep -Eq "^$sid_b alice .*/pw-a\.cfg$" "$STATE/session-stores/s-pw-store"
  grep -Eq '/pw-a\.cfg$' "$STATE/session-configs/s-pw-store"
  [ "$(cat "$STATE/sessions/s-pw-store")" = alice ]

  # root override: warns and proceeds
  rm -f "$STATE/session-stores/s-pw-root" "$STATE/session-configs/s-pw-root" "$STATE/sessions/s-pw-root"
  run env -u CLAUDE_CODE_SESSION_ID AGENT_MAILBOX_SESSION=s-pw-root AGENT_MAILBOX_ROOT=alt \
    "$(command -v "$SH")" "$CLI" --config "$ca" watch 1 1
  [ "$status" -eq 2 ]
  has 'watch: the wake hook will re-arm this watch with --config '
  has '^no mail for alice after 1s$'

  # branch override: warns and proceeds
  rm -f "$STATE/session-stores/s-pw-branch" "$STATE/session-configs/s-pw-branch" "$STATE/sessions/s-pw-branch"
  run env -u CLAUDE_CODE_SESSION_ID AGENT_MAILBOX_SESSION=s-pw-branch AGENT_MAILBOX_BRANCH=other \
    "$(command -v "$SH")" "$CLI" --config "$ca" watch 1 1
  [ "$status" -eq 2 ]
  has 'watch: the wake hook will re-arm this watch with --config '
  has '^no mail for alice after 1s$'

  # adapter override: warns and proceeds
  rm -f "$STATE/session-stores/s-pw-adapter" "$STATE/session-configs/s-pw-adapter" "$STATE/sessions/s-pw-adapter"
  run env -u CLAUDE_CODE_SESSION_ID AGENT_MAILBOX_SESSION=s-pw-adapter AGENT_MAILBOX_ADAPTER=dir \
    "$(command -v "$SH")" "$CLI" --config "$cg" watch 1 1
  [ "$status" -eq 2 ]
  has 'watch: the wake hook will re-arm this watch with --config '
  has '^no mail for alice after 1s$'

  # env-only / no config file (HOME set, default config doesn't exist): warns, proceeds, and records as on main
  rm -f "$STATE/session-stores/s-pw-envonly" "$STATE/session-configs/s-pw-envonly" "$STATE/sessions/s-pw-envonly"
  run env -u CLAUDE_CODE_SESSION_ID -u AGENT_MAILBOX_CONFIG -u XDG_CONFIG_HOME HOME="$T/pw-home-empty" \
    AGENT_MAILBOX_STATE="$STATE" AGENT_MAILBOX_SESSION=s-pw-envonly \
    AGENT_MAILBOX_STORE="$sb" AGENT_MAILBOX_ADAPTER=dir AGENT_MAILBOX_NAME=alice \
    "$(command -v "$SH")" "$CLI" watch 1 1
  [ "$status" -eq 2 ]
  has 'watch: the wake hook will re-arm this watch with --config '
  has '^no mail for alice after 1s$'
  grep -Eq "^$sid_b alice .*/pw-home-empty/\.config/agent-mailbox/config$" "$STATE/session-stores/s-pw-envonly"
  [ "$(cat "$STATE/sessions/s-pw-envonly")" = alice ]

  # no config path in a session (unset HOME/XDG/CONFIG and --config ""): warns and proceeds
  rm -f "$STATE/session-stores/s-pw-nocfg" "$STATE/session-configs/s-pw-nocfg" "$STATE/sessions/s-pw-nocfg"
  run env -u HOME -u XDG_CONFIG_HOME -u AGENT_MAILBOX_CONFIG -u CLAUDE_CODE_SESSION_ID \
    AGENT_MAILBOX_STATE="$STATE" AGENT_MAILBOX_SESSION=s-pw-nocfg \
    AGENT_MAILBOX_STORE="$sb" AGENT_MAILBOX_ADAPTER=dir AGENT_MAILBOX_NAME=alice \
    "$(command -v "$SH")" "$CLI" watch 1 1
  [ "$status" -eq 2 ]
  has 'watch: no config path is set, so the wake hook will re-arm this watch without --config .*AGENT_MAILBOX_\*.*pass --config'
  has '^no mail for alice after 1s$'

  rm -f "$STATE/session-stores/s-pw-emptycfg" "$STATE/session-configs/s-pw-emptycfg" "$STATE/sessions/s-pw-emptycfg"
  run env -u CLAUDE_CODE_SESSION_ID AGENT_MAILBOX_SESSION=s-pw-emptycfg \
    AGENT_MAILBOX_STORE="$sb" AGENT_MAILBOX_ADAPTER=dir AGENT_MAILBOX_NAME=alice \
    "$(command -v "$SH")" "$CLI" --config "" watch 1 1
  [ "$status" -eq 2 ]
  has 'watch: no config path is set, so the wake hook will re-arm this watch without --config .*AGENT_MAILBOX_\*.*pass --config'
  has '^no mail for alice after 1s$'
}

@test "watch prints no config warning for a matching config, minimal defaults, outside a session, or the hook's re-arm; a legacy session and a first --also warn as plain watch does" {
  local sa="$T/store-pw2-a" sb="$T/store-pw2-b" ca="$T/pw2-a.cfg" cb="$T/pw2-b.cfg" cm="$T/pw2-min.cfg"
  "$SH" "$CLI" --config "$ca" setup --store "$sa" --adapter dir --name alice >/dev/null
  "$SH" "$CLI" --config "$ca" init >/dev/null
  "$SH" "$CLI" --config "$ca" register --kind assistant --about "pw2 a" --no-key >/dev/null
  "$SH" "$CLI" --config "$cb" setup --store "$sb" --adapter dir --name alice >/dev/null
  "$SH" "$CLI" --config "$cb" init >/dev/null
  "$SH" "$CLI" --config "$cb" register --kind assistant --about "pw2 b" --no-key >/dev/null
  printf 'store = %s\nadapter = dir\nname = alice\n' "$sb" > "$cm"

  # matching config (with and without equal env overrides)
  run env -u CLAUDE_CODE_SESSION_ID AGENT_MAILBOX_SESSION=s-pw2-ok \
    "$(command -v "$SH")" "$CLI" --config "$cb" watch 1 1
  [ "$status" -eq 2 ]
  has '^no mail for alice after 1s$'
  lacks 'the wake hook will re-arm'

  run env -u CLAUDE_CODE_SESSION_ID AGENT_MAILBOX_SESSION=s-pw2-ok \
    AGENT_MAILBOX_STORE="$sb" AGENT_MAILBOX_ROOT=mailbox AGENT_MAILBOX_BRANCH=main AGENT_MAILBOX_ADAPTER=dir \
    "$(command -v "$SH")" "$CLI" --config "$cb" watch 1 1
  [ "$status" -eq 2 ]
  has '^no mail for alice after 1s$'
  lacks 'the wake hook will re-arm'

  # config without root or branch lines (defaults mailbox/main)
  run env -u CLAUDE_CODE_SESSION_ID AGENT_MAILBOX_SESSION=s-pw2-min \
    "$(command -v "$SH")" "$CLI" --config "$cm" watch 1 1
  [ "$status" -eq 2 ]
  has '^no mail for alice after 1s$'
  lacks 'the wake hook will re-arm'

  # outside a session
  run env -u CLAUDE_CODE_SESSION_ID -u AGENT_MAILBOX_SESSION AGENT_MAILBOX_STORE="$sb" \
    "$(command -v "$SH")" "$CLI" --config "$ca" watch 1 1
  [ "$status" -eq 2 ]
  has '^no mail for alice after 1s$'
  lacks 'the wake hook will re-arm'

  # hook's own re-arm command (AGENT_MAILBOX_SESSION and CLAUDE_CODE_SESSION_ID cleared)
  run env AGENT_MAILBOX_SESSION= CLAUDE_CODE_SESSION_ID= AGENT_MAILBOX_STORE="$sb" \
    "$(command -v "$SH")" "$CLI" --config "$ca" --as alice watch 1 1
  [ "$status" -eq 2 ]
  has '^no mail for alice after 1s$'
  lacks 'the wake hook will re-arm'

  # legacy session (sessions/<id> present, no session-stores/<id>): a plain watch there records a store line, and the
  # hook's --also legacy re-arm records one too, so both warn
  rm -f "$STATE/session-stores/s-pw2-leg"; echo alice > "$STATE/sessions/s-pw2-leg"; printf '%s' "$ca" > "$STATE/session-configs/s-pw2-leg"
  run env -u CLAUDE_CODE_SESSION_ID AGENT_MAILBOX_SESSION=s-pw2-leg AGENT_MAILBOX_STORE="$sb" \
    "$(command -v "$SH")" "$CLI" --config "$ca" --as alice watch 1 1
  [ "$status" -eq 2 ]
  has '^no mail for alice after 1s$'
  has 'watch: the wake hook will re-arm this watch with --config '

  rm -f "$STATE/session-stores/s-pw2-leg2"; echo alice > "$STATE/sessions/s-pw2-leg2"; printf '%s' "$ca" > "$STATE/session-configs/s-pw2-leg2"
  run env -u CLAUDE_CODE_SESSION_ID AGENT_MAILBOX_SESSION=s-pw2-leg2 AGENT_MAILBOX_STORE="$sb" \
    "$(command -v "$SH")" "$CLI" --config "$ca" --as alice watch 1 1 --also
  [ "$status" -eq 2 ]
  has '^no mail for alice after 1s$'
  has 'watch: the wake hook will re-arm this watch with --config '

  # no config path outside a session (unset HOME/XDG/CONFIG and --config ""): no warning
  run env -u HOME -u XDG_CONFIG_HOME -u AGENT_MAILBOX_CONFIG -u CLAUDE_CODE_SESSION_ID -u AGENT_MAILBOX_SESSION \
    AGENT_MAILBOX_STATE="$STATE" \
    AGENT_MAILBOX_STORE="$sb" AGENT_MAILBOX_ADAPTER=dir AGENT_MAILBOX_NAME=alice \
    "$(command -v "$SH")" "$CLI" watch 1 1
  [ "$status" -eq 2 ]
  has '^no mail for alice after 1s$'
  lacks 'the wake hook will re-arm'

  run env -u CLAUDE_CODE_SESSION_ID -u AGENT_MAILBOX_SESSION \
    AGENT_MAILBOX_STORE="$sb" AGENT_MAILBOX_ADAPTER=dir AGENT_MAILBOX_NAME=alice \
    "$(command -v "$SH")" "$CLI" --config "" watch 1 1
  [ "$status" -eq 2 ]
  has '^no mail for alice after 1s$'
  lacks 'the wake hook will re-arm'

  # a first watch --also in a session (no other store lines) records as plain watch does, and warns the same way
  rm -f "$STATE/session-stores/s-pw2-also" "$STATE/session-configs/s-pw2-also" "$STATE/sessions/s-pw2-also"
  run env -u CLAUDE_CODE_SESSION_ID AGENT_MAILBOX_SESSION=s-pw2-also AGENT_MAILBOX_STORE="$sb" \
    "$(command -v "$SH")" "$CLI" --config "$ca" watch 1 1 --also
  [ "$status" -eq 2 ]
  has '^no mail for alice after 1s$'
  has 'watch: the wake hook will re-arm this watch with --config '
}

@test "doctor fails when a strict store's .strict pin can't be written, and still records nothing itself" {
  have_ssh || skip "this ssh-keygen has no -Y"
  local st="$T/strict-doc" shome="$T/strict-doc-home"
  mkdir -p "$st" "$shome"
  HOME="$shome" "$SH" "$CLI" setup --store "$st" --adapter dir --name alice >/dev/null
  HOME="$shome" "$SH" "$CLI" init --require-signatures >/dev/null
  HOME="$shome" "$SH" "$CLI" register --kind t --about a >/dev/null
  local pins="$shome/.local/state/agent-mailbox/pins"
  rm -rf "$pins"
  # writable state folder: doctor does not fail on recording .strict, and creates no .strict itself
  run env HOME="$shome" "$SH" "$CLI" doctor
  [ "$status" -eq 0 ] || { printf 'exit %s\n%s\n' "$status" "$output" >&2; return 1; }
  lacks "can't record that this store requires signatures"
  [ ! -e "$pins" ]
  # pins path occupied by a regular file (works as root too): doctor reports the failure
  mkdir -p "$shome/.local/state/agent-mailbox"
  : > "$pins"
  run env HOME="$shome" "$SH" "$CLI" doctor
  [ "$status" -eq 1 ]
  has "^FAIL can't record that this store requires signatures \(.*/pins/[^/]+/\.strict\): check that the state folder can be written and searched$"
  rm -f "$pins"
  # unwritable pins/ folder (non-root): doctor reports the same failure as list
  if [ "$(id -u)" -ne 0 ]; then
    mkdir -p "$pins"
    chmod 500 "$pins"
    run env HOME="$shome" "$SH" "$CLI" doctor
    chmod 700 "$pins"
    [ "$status" -eq 1 ]
    has "^FAIL can't record that this store requires signatures \(.*/pins/[^/]+/\.strict\): check that the state folder can be written and searched$"
    # and a relative state folder, from a folder that can't be searched, doesn't keep doctor looking for ever
    # (a limit on processor time ends it if it does)
    mkdir "$T/strict-doc-cwd"
    run env HOME="$shome" AGENT_MAILBOX_STATE=rel sh -c 'cd "$1" && chmod 000 . && ulimit -t 20 && exec "$2" "$3" doctor' - "$T/strict-doc-cwd" "$(command -v "$SH")" "$CLI"
    chmod 700 "$T/strict-doc-cwd"
    [ "$status" -eq 1 ]
    has "^FAIL can't record that this store requires signatures \(rel/pins/[^/]+/\.strict\): check that"
  fi
}

@test "with no signing key, doctor says what that stops and points at the way out" {
  have_ssh || skip "this ssh-keygen has no -Y"
  local st="$T/no-key" shome="$T/no-key-home"
  mkdir -p "$st" "$shome"
  HOME="$shome" "$SH" "$CLI" setup --store "$st" --adapter dir --name alice >/dev/null
  HOME="$shome" "$SH" "$CLI" init --require-signatures >/dev/null
  HOME="$shome" "$SH" "$CLI" register --kind t --about a >/dev/null
  rm "$shome/.config/agent-mailbox/keys/alice" "$shome/.config/agent-mailbox/keys/alice.pub"
  run env -u AGENT_MAILBOX_KEY -u XDG_CONFIG_HOME -u XDG_STATE_HOME HOME="$shome" "$SH" "$CLI" doctor
  [ "$status" -eq 0 ] || { printf 'exit %s\n%s\n' "$status" "$output" >&2; return 1; }
  has "^warn no signing key at .*/keys/alice: without it you can't send in a store that requires signatures"
  has 'register makes one for a new name; if yours is lost or you registered without one, see JOIN.md, "Replacing your key"'
  # and the store does refuse the mail
  echo hi > "$T/no-key.md"
  run env -u AGENT_MAILBOX_KEY -u XDG_CONFIG_HOME -u XDG_STATE_HOME HOME="$shome" "$SH" "$CLI" send alice hi "$T/no-key.md"
  [ "$status" -eq 1 ]
  has 'this store requires signatures, and no usable key is at '
}
