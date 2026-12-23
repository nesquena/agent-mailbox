#!/usr/bin/env bats
# test/install.bats: argument handling, unset HOME, symlink-to-directory refusal, executable checks, and atomic link replacement in install.sh.
# Run with bats-core: `bats test/install.bats` (also picked up by `test/run.sh`'s bats section).

load helpers

setup_file() {
  export BATS_NO_PARALLELIZE_WITHIN_FILE=true
  T=$(workdir)
  INST="$ROOTDIR/install.sh"
  # (for checks that must refuse before writing: if install.sh ever got that far, these fail instead of writing, so a
  # regression can't reach a path outside the test folder such as /.local/bin or /bin)
  NOWRITE="$T/no-write-shims"
  mkdir -p "$NOWRITE"
  for c in mkdir ln mv chmod rm; do printf '#!/bin/sh\necho "install.sh ran %s" >&2\nexit 97\n' "$c" > "$NOWRITE/$c"; done
  chmod +x "$NOWRITE"/*
  export T INST NOWRITE
}

# (a HOME of the tests' own, so none can touch the real ~/.local/bin)
setup() {
  export HOME="$T/safe-home"
  mkdir -p "$HOME"
}

@test "default install links ~/.local/bin/agent-mailbox and re-running replaces it cleanly" {
  local h="$T/default-home"
  mkdir -p "$h"
  expect 0 "^linked " env HOME="$h" "$SH" "$INST"
  [ "$(readlink "$h/.local/bin/agent-mailbox")" = "$ROOTDIR/bin/agent-mailbox" ]
  expect 0 "^linked " env HOME="$h" "$SH" "$INST"
  [ "$(readlink "$h/.local/bin/agent-mailbox")" = "$ROOTDIR/bin/agent-mailbox" ]
}

@test "unset HOME works with --prefix and fails cleanly without --prefix" {
  local p="$T/nohome-prefix"
  expect 0 "^linked " env -u HOME "$SH" "$INST" --prefix "$p"
  [ "$(readlink "$p/bin/agent-mailbox")" = "$ROOTDIR/bin/agent-mailbox" ]
  expect 1 "HOME is not set, or is empty" env -u HOME PATH="$NOWRITE:$PATH" "$SH" "$INST"
  expect 1 "HOME is not set, or is empty" env HOME="" PATH="$NOWRITE:$PATH" "$SH" "$INST"
  local nl='
'
  expect 1 "HOME cannot contain a newline" env HOME="bad${nl}home" PATH="$NOWRITE:$PATH" "$SH" "$INST"
}

@test "-h and --help print usage, exit 0, and write nothing" {
  local h="$T/help-home"
  mkdir -p "$h"
  expect 0 "^usage: install\\.sh \\[--prefix <dir>\\]$" env HOME="$h" "$SH" "$INST" -h
  [ ! -e "$h/.local" ]
  expect 0 "^usage: install\\.sh \\[--prefix <dir>\\]$" env HOME="$h" "$SH" "$INST" --help
  [ ! -e "$h/.local" ]
}

@test "unknown flags, missing or empty or multi-line --prefix, and extra args exit 2 without installing" {
  local h="$T/bad-home"
  mkdir -p "$h"
  local nl='
'
  expect 2 "^usage:" env HOME="$h" PATH="$NOWRITE:$PATH" "$SH" "$INST" --bogus
  expect 2 "^usage:" env HOME="$h" PATH="$NOWRITE:$PATH" "$SH" "$INST" --prefix="$T/ignored"
  expect 2 "^usage:" env HOME="$h" PATH="$NOWRITE:$PATH" "$SH" "$INST" --prefix
  expect 2 "^usage:" env HOME="$h" PATH="$NOWRITE:$PATH" "$SH" "$INST" --prefix "$T/a" extra
  expect 2 "non-empty directory" env HOME="$h" PATH="$NOWRITE:$PATH" "$SH" "$INST" --prefix ""
  expect 2 "newline" env HOME="$h" PATH="$NOWRITE:$PATH" "$SH" "$INST" --prefix "bad${nl}dir"
  [ ! -e "$h/.local" ]
  [ ! -e "$T/a" ]
  [ ! -e "$T/ignored" ]
}

@test "leading-dash relative --prefix works without option parsing errors" {
  local d="$T/dash-cwd"
  mkdir -p "$d"
  run env CDPATH= "$SH" -c 'cd "$1" && "$2" "$3" --prefix -my-prefix' x "$d" "$SH" "$INST"
  if [ "$status" -ne 0 ]; then
    printf 'exit %s\n%s\n' "$status" "$output" >&2
    return 1
  fi
  [ "$(readlink "$d/-my-prefix/bin/agent-mailbox")" = "$ROOTDIR/bin/agent-mailbox" ]
}

@test "trailing slashes on --prefix normalize bindir for PATH matching" {
  local p="$T/slash-prefix"
  expect 0 "^linked " env PATH="$p/bin:$PATH" "$SH" "$INST" --prefix "$p///"
  if printf '%s\n' "$output" | grep -q "isn't on your PATH"; then
    printf 'unexpected PATH warning:\n%s\n' "$output" >&2
    return 1
  fi
  [ "$(readlink "$p/bin/agent-mailbox")" = "$ROOTDIR/bin/agent-mailbox" ]
}

@test "trailing slashes on HOME normalize bindir for PATH matching" {
  local h="$T/slash-home"
  mkdir -p "$h"
  expect 0 "^linked " env HOME="$h//" PATH="$h/.local/bin:$PATH" "$SH" "$INST"
  if printf '%s\n' "$output" | grep -q "isn't on your PATH"; then
    printf 'unexpected PATH warning:\n%s\n' "$output" >&2
    return 1
  fi
  [ "$(readlink "$h/.local/bin/agent-mailbox")" = "$ROOTDIR/bin/agent-mailbox" ]
}

@test "existing regular file or directory at dest is refused and untouched" {
  local p="$T/reg-prefix" pd="$T/dir-prefix"
  mkdir -p "$p/bin" "$pd/bin/agent-mailbox"
  printf 'KEEP-ME\n' > "$p/bin/agent-mailbox"
  expect 1 "exists and isn't a link" env "$SH" "$INST" --prefix "$p"
  [ ! -L "$p/bin/agent-mailbox" ]
  [ "$(cat "$p/bin/agent-mailbox")" = "KEEP-ME" ]
  expect 1 "exists and isn't a link" env "$SH" "$INST" --prefix "$pd"
  [ -d "$pd/bin/agent-mailbox" ] && [ ! -L "$pd/bin/agent-mailbox" ]
}

@test "existing symlink to directory at dest is refused without creating files inside it" {
  local p="$T/symdir-prefix" target="$T/symdir-target"
  mkdir -p "$p/bin" "$target"
  ln -s "$target" "$p/bin/agent-mailbox"
  expect 1 "symlink to a directory" env "$SH" "$INST" --prefix "$p"
  [ "$(readlink "$p/bin/agent-mailbox")" = "$target" ]
  [ ! -e "$target/agent-mailbox" ]
}

@test "dangling symlink at dest is replaced cleanly" {
  local p="$T/dangle-prefix"
  mkdir -p "$p/bin"
  ln -s "$T/does-not-exist" "$p/bin/agent-mailbox"
  expect 0 "^linked " env "$SH" "$INST" --prefix "$p"
  [ "$(readlink "$p/bin/agent-mailbox")" = "$ROOTDIR/bin/agent-mailbox" ]
}

@test "a leftover link at the temporary name is cleared and the install completes" {
  local p="$T/stale-tmp-prefix"
  mkdir -p "$p/bin"
  # (exec keeps the pid, so install.sh's temporary name is the one planted here)
  run "$SH" -c 'ln -s "$1/elsewhere" "$1/bin/.agent-mailbox.tmp.$$" && exec "$2" "$3" --prefix "$1"' x "$p" "$SH" "$INST"
  [ "$status" -eq 0 ]
  [ "$(readlink "$p/bin/agent-mailbox")" = "$ROOTDIR/bin/agent-mailbox" ]
  [ -z "$(find "$p/bin" -name '.agent-mailbox.tmp.*')" ]
}

@test "an existing link stays in place, pointing where it did, when the replacement can't be moved in" {
  local p="$T/keep-link-prefix" shims="$T/mv-fail"
  mkdir -p "$p/bin" "$shims"
  ln -s "$T/earlier-target" "$p/bin/agent-mailbox"
  printf '#!/bin/sh\nexit 1\n' > "$shims/mv"
  chmod +x "$shims/mv"
  run env PATH="$shims:$PATH" "$SH" "$INST" --prefix "$p"
  [ "$status" -ne 0 ]
  [ "$(readlink "$p/bin/agent-mailbox")" = "$T/earlier-target" ]
  [ -z "$(find "$p/bin" -name '.agent-mailbox.tmp.*')" ]
}

@test "missing bin/agent-mailbox fails without creating a broken link" {
  local copy="$T/lonely" p="$T/lonely-prefix"
  mkdir -p "$copy"
  cp "$INST" "$copy/install.sh"
  expect 1 "not found" env "$SH" "$copy/install.sh" --prefix "$p"
  [ ! -e "$p/bin/agent-mailbox" ]
  [ ! -L "$p/bin/agent-mailbox" ]
}

@test "executable src in read-only copy succeeds; failing chmod on non-executable src aborts before linking" {
  local ro_ok="$T/ro-ok" ro_fail="$T/ro-fail" p_ok="$T/p-ok" p_fail="$T/p-fail" shims="$T/chmod-fail"
  mkdir -p "$ro_ok/bin" "$ro_fail/bin" "$shims"
  # (a chmod that always fails: the first half passes only if install.sh leaves an executable source alone)
  printf '#!/bin/sh\nexit 1\n' > "$shims/chmod"
  chmod +x "$shims/chmod"
  cp "$INST" "$ro_ok/install.sh"
  cp "$ROOTDIR/bin/agent-mailbox" "$ro_ok/bin/agent-mailbox"
  chmod 555 "$ro_ok/bin/agent-mailbox"
  chmod 555 "$ro_ok/bin"
  run env PATH="$shims:$PATH" "$SH" "$ro_ok/install.sh" --prefix "$p_ok"
  chmod 755 "$ro_ok/bin" "$ro_ok/bin/agent-mailbox"
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -Eq '^linked '

  cp "$INST" "$ro_fail/install.sh"
  cp "$ROOTDIR/bin/agent-mailbox" "$ro_fail/bin/agent-mailbox"
  chmod 644 "$ro_fail/bin/agent-mailbox"
  expect 1 "can't make .* executable" env PATH="$shims:$PATH" "$SH" "$ro_fail/install.sh" --prefix "$p_fail"
  [ ! -e "$p_fail/bin/agent-mailbox" ]
  [ ! -L "$p_fail/bin/agent-mailbox" ]
}

@test "a non-executable bin/agent-mailbox is made executable with the real chmod, POSIX argument parsing included" {
  local copy="$T/posix-chmod" p="$T/posix-chmod-prefix"
  mkdir -p "$copy/bin"
  cp "$INST" "$copy/install.sh"
  cp "$ROOTDIR/bin/agent-mailbox" "$copy/bin/agent-mailbox"
  chmod 644 "$copy/bin/agent-mailbox"
  # (POSIXLY_CORRECT makes GNU and busybox chmod parse arguments as a POSIX getopt does, as macOS's always does)
  expect 0 "^linked " env POSIXLY_CORRECT=1 "$SH" "$copy/install.sh" --prefix "$p"
  [ -x "$copy/bin/agent-mailbox" ]
  # (install.sh links the physical path, so compare against it: macOS's temporary folder is reached through a link)
  [ "$(readlink "$p/bin/agent-mailbox")" = "$(cd -P "$copy/bin" && pwd -P)/agent-mailbox" ]
}

@test "a stop during install leaves no temporary link behind and keeps the link that was there" {
  local p="$T/stop-prefix" shims="$T/mv-stop" pids="$T/mv-stop-pids" sig w mp sp n tried=""
  mkdir -p "$p/bin" "$shims"
  ln -s "$T/earlier-stop-target" "$p/bin/agent-mailbox"
  # (an mv that waits, so the stop lands once the temporary link is there; the shell runs its trap when mv has ended)
  printf '#!/bin/sh\necho "$$ $PPID" > '"'%s'"'\nexec sleep 30\n' "$pids" > "$shims/mv"
  chmod +x "$shims/mv"
  # (an rm that is stopped again, as by a second stop of the whole group: first install.sh, then rm itself)
  printf '#!/bin/sh\ncase "$*" in (*.agent-mailbox.tmp.*) [ ! -s "%s" ] || { kill -"$STOP_SIG" "$PPID"; kill -"$STOP_SIG" $$; } ;; esac\nexec "%s" "$@"\n' "$pids" "$(command -v rm)" > "$shims/rm"
  chmod +x "$shims/rm"
  for sig in TERM HUP; do
    # (a signal ignored when the suite began can't be trapped by any shell it starts)
    "$SH" -c "trap 'exit 0' $sig; kill -$sig \$\$; sleep 1; exit 1" 2>/dev/null || continue
    tried=1; rm -f "$pids"; n=0
    STOP_SIG=$sig PATH="$shims:$PATH" "$SH" "$INST" --prefix "$p" >/dev/null 2>&1 3>&- &
    w=$!
    while [ ! -s "$pids" ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
    read -r mp sp < "$pids"
    [ -L "$p/bin/.agent-mailbox.tmp.$sp" ]
    kill -"$sig" "$sp"; kill -KILL "$mp"
    n=0; wait "$w" || n=$?
    [ -z "$(find "$p/bin" -name '.agent-mailbox.tmp.*')" ] || { echo "$sig: left $(ls -A "$p/bin")"; return 1; }
    [ "$(readlink "$p/bin/agent-mailbox")" = "$T/earlier-stop-target" ]
    [ "$n" -eq 130 ] || { echo "$sig: exit $n"; return 1; }
  done
  [ -n "$tried" ] || skip "TERM and HUP are ignored here, so no shell can trap them"
}
