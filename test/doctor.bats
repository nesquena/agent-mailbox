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
  has "run watch again, as a background command: [^ ]*agent-mailbox --config '[^']*/config' --as alice watch 120 0$"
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

@test "wake hook pointing at an older CLI version warns, naming path and both versions" {
  local cc="$T/cc-oldver" cpdir="$T/copy-oldver"
  mkdir -p "$cc" "$cpdir/hooks" "$cpdir/bin"
  : > "$cpdir/hooks/claude-rewake.sh"
  curver=$(sed -n 's/^VERSION=//p' "$CLI" | head -n 1)
  printf '#!/bin/sh\nVERSION=0.1.4\n' > "$cpdir/bin/agent-mailbox"
  cat > "$cc/settings.json" <<EOF
{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"[ ! -f '$cpdir/hooks/claude-rewake.sh' ] || sh '$cpdir/hooks/claude-rewake.sh'"}]}]}}
EOF
  doctor CLAUDE_CONFIG_DIR="$cc"
  passes
  has "^warn wake hook runs an older CLI at .*copy-oldver/bin/agent-mailbox \(0\.1\.4; this CLI is $curver"
}

@test "wake hook pointing at an older git commit with the same semver warns, naming path and both commits" {
  local cc="$T/cc-oldgit" rnew="$T/repo-new" rold="$T/repo-old"
  mkdir -p "$cc" "$rnew/bin" "$rnew/adapters" "$rnew/hooks"
  cp "$CLI" "$rnew/bin/agent-mailbox"; chmod +x "$rnew/bin/agent-mailbox"
  cp "$ROOTDIR/adapters/dir.sh" "$ROOTDIR/adapters/git.sh" "$rnew/adapters/"
  cp "$ROOTDIR/hooks/claude-rewake.sh" "$rnew/hooks/"
  git -C "$rnew" init -q
  git -C "$rnew" -c user.name=t -c user.email=t@t add -A
  git -C "$rnew" -c user.name=t -c user.email=t@t commit -qm first
  old_short=$(git -C "$rnew" rev-parse --short HEAD)
  git clone -q "$rnew" "$rold"
  printf '# newer commit\n' >> "$rnew/hooks/claude-rewake.sh"
  git -C "$rnew" -c user.name=t -c user.email=t add hooks/claude-rewake.sh
  git -C "$rnew" -c user.name=t -c user.email=t commit -qm second
  new_short=$(git -C "$rnew" rev-parse --short HEAD)
  cat > "$cc/settings.json" <<EOF
{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"sh '$rold/hooks/claude-rewake.sh'"}]}]}}
EOF
  run env CLAUDE_CONFIG_DIR="$cc" "$(command -v "$SH")" "$rnew/bin/agent-mailbox" doctor
  passes
  has "^warn wake hook runs an older CLI at .*repo-old/bin/agent-mailbox \(.*$old_short.*; this CLI is .*$new_short"
}

@test "wake hook whose CLI is missing or unreadable reports can't tell as info, no warning" {
  local cc="$T/cc-unread" udir="$T/copy-unread" mdir="$T/copy-missing"
  mkdir -p "$cc" "$udir/hooks" "$udir/bin" "$mdir/hooks"
  : > "$udir/hooks/claude-rewake.sh"
  : > "$mdir/hooks/claude-rewake.sh"
  printf '#!/bin/sh\nVERSION=0.1.4\n' > "$udir/bin/agent-mailbox"
  chmod 000 "$udir/bin/agent-mailbox"
  cat > "$cc/settings.json" <<EOF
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

@test "installed plugin wake hooks are checked, disabled plugins skipped, and same CLI not flagged" {
  local cc="$T/cc-plug" pold="$T/plug-old" pdis="$T/plug-dis"
  mkdir -p "$cc/plugins" "$pold/hooks" "$pold/bin" "$pdis/hooks" "$pdis/bin"
  : > "$pold/hooks/claude-rewake.sh"
  : > "$pdis/hooks/claude-rewake.sh"
  printf '#!/bin/sh\nVERSION=0.1.3\n' > "$pold/bin/agent-mailbox"
  printf '#!/bin/sh\nVERSION=0.1.2\n' > "$pdis/bin/agent-mailbox"
  cat > "$cc/settings.json" <<'EOF'
{"enabledPlugins":{"agent-mailbox@disabled":false,"agent-mailbox@old":true}}
EOF
  cat > "$cc/plugins/installed_plugins.json" <<EOF
{
  "version": 2,
  "plugins": {
    "agent-mailbox@old": [{"installPath": "$pold"}],
    "agent-mailbox@disabled": [{"installPath": "$pdis"}],
    "agent-mailbox@same": [{"installPath": "$ROOTDIR"}]
  }
}
EOF
  doctor CLAUDE_CONFIG_DIR="$cc"
  passes
  has '^warn wake hook runs an older CLI at .*plug-old/bin/agent-mailbox \(0\.1\.3;'
  has '^info wake hook runs this CLI '
  lacks 'plug-dis'
}

@test "wake hook version check works without jq on PATH" {
  local cc="$T/cc-nojq" cpdir="$T/copy-nojq"
  mkdir -p "$cc" "$cpdir/hooks" "$cpdir/bin"
  : > "$cpdir/hooks/claude-rewake.sh"
  printf '#!/bin/sh\nVERSION=0.1.4\n' > "$cpdir/bin/agent-mailbox"
  cat > "$cc/settings.json" <<EOF
{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"sh '$cpdir/hooks/claude-rewake.sh'"}]}]}}
EOF
  doctor CLAUDE_CONFIG_DIR="$cc" PATH="$T/nojq"
  passes
  has '^warn wake hook runs an older CLI at .*copy-nojq/bin/agent-mailbox \(0\.1\.4;'
}

@test "wake hook version check works with neither jq nor python3 on PATH" {
  local cc="$T/cc-nopy" cpdir="$T/copy-nopy" nopy="$T/nopy"
  mkdir -p "$cc" "$cpdir/hooks" "$cpdir/bin" "$nopy"
  for f in "$T/nojq"/*; do
    case "${f##*/}" in (python3) continue ;; esac
    ln -s "$f" "$nopy/${f##*/}" 2>/dev/null || true
  done
  : > "$cpdir/hooks/claude-rewake.sh"
  printf '#!/bin/sh\nVERSION=0.1.4\n' > "$cpdir/bin/agent-mailbox"
  cat > "$cc/settings.json" <<EOF
{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"sh '$cpdir/hooks/claude-rewake.sh'"}]}]}}
EOF
  doctor CLAUDE_CONFIG_DIR="$cc" PATH="$nopy"
  passes
  has '^warn wake hook runs an older CLI at .*copy-nopy/bin/agent-mailbox \(0\.1\.4;'
}
