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

@test "with a watcher running, doctor names its pid" {
  "$SH" "$CLI" watch 1 30 >/dev/null 2>&1 3>&- &
  wpid=$!
  n=0; until [ -f "$STATE/run/alice@$SID.pid" ] || [ $n -ge 50 ]; do sleep 0.1; n=$((n+1)); done
  doctor
  kill "$wpid" 2>/dev/null; wait "$wpid" 2>/dev/null || true
  passes
  has "^info a watcher for alice is running on this store \(pid $wpid\)$"
}

@test "a watcher for the name on another store doesn't count" {
  "$SH" "$CLI" watch 1 30 >/dev/null 2>&1 3>&- &
  wpid=$!
  n=0; until [ -f "$STATE/run/alice@$SID.pid" ] || [ $n -ge 50 ]; do sleep 0.1; n=$((n+1)); done
  # (the pid files now name another store, as the files of a watcher on it would)
  for f in "$STATE/run/alice@$SID.pid" "$STATE/run/alice.pid"; do echo "$wpid alice 0123456789abcdef" > "$f"; done
  doctor
  kill "$wpid" 2>/dev/null; wait "$wpid" 2>/dev/null || true
  has '^info no watcher for alice is running on this store$'
}

@test "a reused pid whose recorded start time doesn't match doesn't count as a watcher" {
  "$SH" "$CLI" --config "$T/dave.cfg" setup --store "$T/store" --adapter dir --name dave >/dev/null
  "$SH" "$CLI" --config "$T/dave.cfg" register --kind assistant --about "other" --no-key >/dev/null
  rm -f "$STATE/run/dave@$SID.pid" "$STATE/run/dave.pid"
  "$SH" "$CLI" --config "$T/dave.cfg" watch 1 30 >/dev/null 2>&1 3>&- &
  bpid=$!
  n=0; until [ -s "$STATE/run/dave@$SID.pid" ] || [ $n -ge 50 ]; do sleep 0.1; n=$((n+1)); done
  for f in "$STATE/run/alice@$SID.pid" "$STATE/run/alice.pid"; do echo "$bpid alice $SID Mon Jan 1 00:00:00 2024" > "$f"; done
  doctor
  kill "$bpid" 2>/dev/null; wait "$bpid" 2>/dev/null || true
  rm -f "$STATE/run/alice@$SID.pid" "$STATE/run/alice.pid"
  passes
  has '^info no watcher for alice is running on this store$'
}

@test "a legacy pid file without a start time still counts as running" {
  rm -f "$STATE/run/alice@$SID.pid" "$STATE/run/alice.pid"
  "$SH" "$CLI" watch 1 30 >/dev/null 2>&1 3>&- &
  wpid=$!
  n=0; until [ -s "$STATE/run/alice@$SID.pid" ] || [ $n -ge 50 ]; do sleep 0.1; n=$((n+1)); done
  for f in "$STATE/run/alice@$SID.pid" "$STATE/run/alice.pid"; do echo "$wpid alice $SID" > "$f"; done
  doctor
  kill "$wpid" 2>/dev/null; wait "$wpid" 2>/dev/null || true
  rm -f "$STATE/run/alice@$SID.pid" "$STATE/run/alice.pid"
  passes
  has "^info a watcher for alice is running on this store \(pid $wpid\)$"
}

@test "a watcher started without --as (from AGENT_MAILBOX_NAME) still counts as its own" {
  grep -v '^name' "$HOME/.config/agent-mailbox/config" > "$T/noname.cfg"
  rm -f "$STATE/run/alice@$SID.pid" "$STATE/run/alice.pid"
  AGENT_MAILBOX_NAME=alice "$SH" "$CLI" --config "$T/noname.cfg" watch 1 30 >/dev/null 2>&1 3>&- &
  wpid=$!
  n=0; until [ -s "$STATE/run/alice@$SID.pid" ] || [ $n -ge 50 ]; do sleep 0.1; n=$((n+1)); done
  run env AGENT_MAILBOX_NAME=alice "$(command -v "$SH")" "$CLI" --config "$T/noname.cfg" doctor
  kill "$wpid" 2>/dev/null; wait "$wpid" 2>/dev/null || true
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
  has "^warn the Claude Code plugin's hook didn't start a watcher at the last turn end: it runs only where Claude Code 2\.1\.69"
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
  has "run watch again, as a background command: '?$ROOTDIR/bin/agent-mailbox'? --config"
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

@test "in Claude Code with a wake hook in settings and no rewake folder, doctor prints the warning and the wake-hook info note" {
  local cc="$T/cc-rearm-settings"
  local note="^info a Claude Code wake hook was found for this name: where Claude Code 2\.1\.69 or later runs it in the background for this session, it starts a watcher at this turn's end, so the watch above is needed only where it doesn't$"
  mkdir -p "$cc"
  rm -f "$STATE/rewake/alice/cli"
  cat > "$cc/settings.json" <<EOF
{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"sh '$ROOTDIR/hooks/claude-rewake.sh'"}]}]}}
EOF
  watched s-rh1
  rm -rf "$STATE/rewake/alice/s-rh1@$SID" "$STATE/rewake/alice/s-rh1"
  doctor CLAUDE_CODE_SESSION_ID=s-rh1 CLAUDE_CONFIG_DIR="$cc"
  passes
  has "^warn no watcher for alice is running on this store, though this session ran watch for it: .* --config '[^']*/config' --as alice watch 120 0$"
  has "$note"
  # multi-store appends --also to the warning and still prints the info note
  cp "$STATE/session-stores/s-rh1" "$T/s-rh1.stores"
  echo "0123456789abcdef alice $HOME/other.config" >> "$STATE/session-stores/s-rh1"
  doctor CLAUDE_CODE_SESSION_ID=s-rh1 CLAUDE_CONFIG_DIR="$cc"
  cp "$T/s-rh1.stores" "$STATE/session-stores/s-rh1"
  passes
  has "^warn no watcher for alice is running on this store, though this session ran watch for it: .* --as alice watch 120 0 --also$"
  has "$note"
  # legacy session record (only sessions/<id>) gets the warning and the info note
  mkdir -p "$STATE/sessions"; echo alice > "$STATE/sessions/s-rh-leg"
  doctor CLAUDE_CODE_SESSION_ID=s-rh-leg CLAUDE_CONFIG_DIR="$cc"
  rm -f "$STATE/sessions/s-rh-leg"
  passes
  has "^warn no watcher for alice is running on this store, though this session ran watch for it: .* --as alice watch 120 0$"
  has "$note"
}

@test "in Claude Code with only rewake/<name>/cli (plugin install) and no rewake folder, doctor prints the warning and the wake-hook info note" {
  local cc="$T/cc-rearm-plug"
  local note="^info a Claude Code wake hook was found for this name: where Claude Code 2\.1\.69 or later runs it in the background for this session, it starts a watcher at this turn's end, so the watch above is needed only where it doesn't$"
  mkdir -p "$cc" "$STATE/rewake/alice"
  watched s-rh-plug
  rm -rf "$STATE/rewake/alice/s-rh-plug@$SID" "$STATE/rewake/alice/s-rh-plug"
  printf '%s\n' "$CLI" > "$STATE/rewake/alice/cli"
  doctor CLAUDE_CODE_SESSION_ID=s-rh-plug CLAUDE_CONFIG_DIR="$cc"
  rm -f "$STATE/rewake/alice/cli"
  passes
  has "^warn no watcher for alice is running on this store, though this session ran watch for it: .* --config '[^']*/config' --as alice watch 120 0$"
  has "$note"
}

@test "outside Claude Code, or when doctor's session isn't Claude Code's, doctor prints the warning and no wake-hook info note" {
  local cc="$T/cc-rearm-outside" cc_empty="$T/cc-rearm-outside-empty"
  mkdir -p "$cc" "$cc_empty" "$STATE/rewake/alice"
  cat > "$cc/settings.json" <<EOF
{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"sh '$ROOTDIR/hooks/claude-rewake.sh'"}]}]}}
EOF
  watched s-rh-out
  rm -rf "$STATE/rewake/alice/s-rh-out@$SID" "$STATE/rewake/alice/s-rh-out"
  # settings hook present, CLAUDE_CODE_SESSION_ID unset
  rm -f "$STATE/rewake/alice/cli"
  doctor -u CLAUDE_CODE_SESSION_ID AGENT_MAILBOX_SESSION=s-rh-out CLAUDE_CONFIG_DIR="$cc"
  passes
  has "^warn no watcher for alice is running on this store, though this session ran watch for it: .* --as alice watch 120 0$"
  lacks '^info a Claude Code wake hook was found'
  # inside Claude Code, but the session doctor reads (AGENT_MAILBOX_SESSION) isn't Claude Code's: the hook keys its
  # folders by Claude Code's session and never watches this one, so no note
  doctor CLAUDE_CODE_SESSION_ID=s-rh-other AGENT_MAILBOX_SESSION=s-rh-out CLAUDE_CONFIG_DIR="$cc"
  passes
  has "^warn no watcher for alice is running on this store, though this session ran watch for it: .* --as alice watch 120 0$"
  lacks '^info a Claude Code wake hook was found'
  # recorded CLI only, CLAUDE_CODE_SESSION_ID unset
  printf '%s\n' "$CLI" > "$STATE/rewake/alice/cli"
  doctor -u CLAUDE_CODE_SESSION_ID AGENT_MAILBOX_SESSION=s-rh-out CLAUDE_CONFIG_DIR="$cc_empty"
  rm -f "$STATE/rewake/alice/cli"
  passes
  has "^warn no watcher for alice is running on this store, though this session ran watch for it: .* --as alice watch 120 0$"
  lacks '^info a Claude Code wake hook was found'
}

@test "with declined in another store's folder for this session, doctor warns with --also and prints no wake-hook info note" {
  local cc="$T/cc-rearm-other-declined"
  mkdir -p "$cc" "$STATE/rewake/alice"
  cat > "$cc/settings.json" <<EOF
{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"sh '$ROOTDIR/hooks/claude-rewake.sh'"}]}]}}
EOF
  watched s-rh-multi
  cp "$STATE/session-stores/s-rh-multi" "$T/s-rh-multi.stores"
  echo "0123456789abcdef alice $HOME/other.config" >> "$STATE/session-stores/s-rh-multi"
  # store A declined, doctor runs on this store (B) which has no folder yet
  rm -rf "$STATE/rewake/alice/s-rh-multi@$SID" "$STATE/rewake/alice/s-rh-multi"
  mkdir -p "$STATE/rewake/alice/s-rh-multi@0123456789abcdef"
  echo k1 > "$STATE/rewake/alice/s-rh-multi@0123456789abcdef/declined"
  doctor CLAUDE_CODE_SESSION_ID=s-rh-multi CLAUDE_CONFIG_DIR="$cc"
  rm -rf "$STATE/rewake/alice/s-rh-multi@0123456789abcdef"
  passes
  has "^warn no watcher for alice is running on this store, though this session ran watch for it: .* --as alice watch 120 0 --also$"
  lacks '^info a Claude Code wake hook was found'
  # declined in legacy session folder also suppresses the info note when watching two stores
  mkdir -p "$STATE/rewake/alice/s-rh-multi"
  echo k1 > "$STATE/rewake/alice/s-rh-multi/declined"
  doctor CLAUDE_CODE_SESSION_ID=s-rh-multi CLAUDE_CONFIG_DIR="$cc"
  rm -rf "$STATE/rewake/alice/s-rh-multi"
  cp "$T/s-rh-multi.stores" "$STATE/session-stores/s-rh-multi"
  passes
  has "^warn no watcher for alice is running on this store, though this session ran watch for it: .* --as alice watch 120 0 --also$"
  lacks '^info a Claude Code wake hook was found'
}

@test "with neither hook source, a missing settings hook file, or declined in this store's folder, doctor warns and prints no wake-hook info note" {
  local cc_empty="$T/cc-rearm-none" cc_missing="$T/cc-rearm-missing" cc_hook="$T/cc-rearm-declined"
  mkdir -p "$cc_empty" "$cc_missing" "$cc_hook" "$STATE/rewake/alice"
  rm -f "$STATE/rewake/alice/cli"
  cat > "$cc_missing/settings.json" <<EOF
{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"sh '$T/does-not-exist/hooks/claude-rewake.sh'"}]}]}}
EOF
  cat > "$cc_hook/settings.json" <<EOF
{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"sh '$ROOTDIR/hooks/claude-rewake.sh'"}]}]}}
EOF
  watched s-rh2
  # neither settings hook nor rewake/<name>/cli
  doctor CLAUDE_CODE_SESSION_ID=s-rh2 CLAUDE_CONFIG_DIR="$cc_empty"
  passes
  has "^warn no watcher for alice is running on this store, though this session ran watch for it: .* --as alice watch 120 0$"
  lacks '^info a Claude Code wake hook was found'
  # settings hook pointing at a missing file
  doctor CLAUDE_CODE_SESSION_ID=s-rh2 CLAUDE_CONFIG_DIR="$cc_missing"
  passes
  has "^warn no watcher for alice is running on this store, though this session ran watch for it: .* --as alice watch 120 0$"
  lacks '^info a Claude Code wake hook was found'
  # declined hook in this store's folder still prints main's warnings and no info note
  mkdir -p "$STATE/rewake/alice/s-rh2@$SID"; echo k1 > "$STATE/rewake/alice/s-rh2@$SID/declined"
  printf '%s\n' "$CLI" > "$STATE/rewake/alice/cli"
  doctor CLAUDE_CODE_SESSION_ID=s-rh2 CLAUDE_CONFIG_DIR="$cc_hook"
  rm -rf "$STATE/rewake/alice/s-rh2@$SID" "$STATE/rewake/alice/cli"
  passes
  has "^warn no watcher for alice is running on this store, though this session ran watch for it: .* --as alice watch 120 0$"
  has "^warn the Claude Code plugin's hook didn't start a watcher at the last turn end: it runs only where Claude Code 2\.1\.69"
  lacks '^info a Claude Code wake hook was found'
}

@test "a symlinked rewake/<name>/cli is ignored by doctor" {
  local cc="$T/cc-rec-sym" pold="$T/rec-sym-old" target="$T/rec-sym-target"
  mkdir -p "$cc" "$pold/bin" "$STATE/rewake/alice"
  printf '#!/bin/sh\nVERSION=0.1.4\n' > "$pold/bin/agent-mailbox"
  printf '%s\n' "$pold/bin/agent-mailbox" > "$target"
  rm -f "$STATE/rewake/alice/cli"
  ln -s "$target" "$STATE/rewake/alice/cli"
  watched s-rh-sym
  rm -rf "$STATE/rewake/alice/s-rh-sym@$SID" "$STATE/rewake/alice/s-rh-sym"
  doctor CLAUDE_CODE_SESSION_ID=s-rh-sym CLAUDE_CONFIG_DIR="$cc"
  rm -f "$STATE/rewake/alice/cli"
  passes
  lacks 'wake hook'
  has "^warn no watcher for alice is running on this store, though this session ran watch for it: .* --as alice watch 120 0$"
}

@test "with HOME unset and XDG_* set, doctor still prints the watcher line and reads rewake/<name>/cli" {
  mkdir -p "$STATE/rewake/alice"
  printf '%s\n' "$CLI" > "$STATE/rewake/alice/cli"
  doctor -u HOME -u CLAUDE_CONFIG_DIR XDG_CONFIG_HOME="$HOME/.config" XDG_STATE_HOME="$HOME/.local/state"
  rm -f "$STATE/rewake/alice/cli"
  passes
  has '^info no watcher for alice is running on this store$'
  has '^info the wake hook last ran this CLI '
}
