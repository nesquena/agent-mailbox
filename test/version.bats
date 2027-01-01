#!/usr/bin/env bats
# The CLI's version, and updating it: --version names the commit of a clone of the CLI, and only of one.

load helpers

setup_file() {
  # the tests share one clone, and the last two change it: never run them side by side
  export BATS_NO_PARALLELIZE_WITHIN_FILE=true
  export T; T=$(workdir)
  mkdir -p "$T/seed" "$T/copy/bin" "$T/nogit" "$T/dotseed/tools" "$T/lone/bin"
  # a clone of the CLI with an upstream, made from this checkout's files so the tests run the code as it is now; its
  # folder's name has a space and a quote
  export C="$T/O'Neil clone"
  cp -R "$ROOTDIR/bin" "$ROOTDIR/adapters" "$T/seed/"; cp "$ROOTDIR/bin/agent-mailbox" "$T/copy/bin/"
  # repositories that track a copy but aren't clones of the CLI: one vendors it below its top, one has no adapters
  cp -R "$ROOTDIR/bin" "$ROOTDIR/adapters" "$T/dotseed/tools/"; cp "$ROOTDIR/bin/agent-mailbox" "$T/lone/bin/"
  for r in seed dotseed lone; do
    (cd "$T/$r" && git init -q && git config user.email s@s && git config user.name s && git add -A && git commit -qm v1)
  done
  git clone -q --bare "$T/seed" "$T/up.git"; git clone -q "$T/up.git" "$C"
  git clone -q --bare "$T/dotseed" "$T/dots.git"; git clone -q "$T/dots.git" "$T/dots"
  ln -s "$C/bin/agent-mailbox" "$T/link"
  for c in dirname basename readlink; do ln -s "$(command -v $c)" "$T/nogit/$c"; done
  export U="$C/bin/agent-mailbox"
  export sha; sha=$(git -C "$C" rev-parse --short HEAD)
  export plain='^agent-mailbox [0-9][0-9.]*(-[a-z0-9.]+)? \(protocol [0-9]+\)$'
}

@test "--version from a clone names its commit" {
  expect 0 "^agent-mailbox [0-9][0-9.]*(-[a-z0-9.]+)? \(protocol [0-9]+, $sha\)$" "$SH" "$U" --version
}

@test "and through a link to it" {
  expect 0 "\(protocol [0-9]+, $sha\)$" "$SH" "$T/link" --version
}

@test "--version marks local changes" {
  echo "# a local change" >> "$C/adapters/dir.sh"
  run "$SH" "$U" --version
  git -C "$C" checkout -q -- adapters/dir.sh
  [ "$status" -eq 0 ] || { printf 'exit %s, wanted 0\n%s\n' "$status" "$output" >&2; return 1; }
  expect 0 "\(protocol [0-9]+, $sha\+changes\)$" printf '%s\n' "$output"
}

@test "a copy outside any clone prints the plain version" {
  expect 0 "$plain" "$SH" "$T/copy/bin/agent-mailbox" --version
}

@test "even run from inside a clone" {
  expect 0 "$plain" sh -c 'cd "$1" && shift && exec "$@"' sh "$C/bin" "$SH" "$T/copy/bin/agent-mailbox" --version
}

@test "or with GIT_DIR naming one" {
  expect 0 "$plain" env GIT_DIR="$C/.git" GIT_WORK_TREE="$T/copy" "$SH" "$T/copy/bin/agent-mailbox" --version
}

@test "a copy inside a clone that doesn't track it prints the plain version" {
  mkdir -p "$C/extra"; cp "$U" "$C/extra/"
  run "$SH" "$C/extra/agent-mailbox" --version
  rm -rf "$C/extra"
  [ "$status" -eq 0 ] || { printf 'exit %s, wanted 0\n%s\n' "$status" "$output" >&2; return 1; }
  expect 0 "$plain" printf '%s\n' "$output"
}

@test "a copy another repository tracks below its top prints the plain version" {
  expect 0 "$plain" "$SH" "$T/dots/tools/bin/agent-mailbox" --version
}

@test "and so does a tracked bin/agent-mailbox without adapters/git.sh" {
  expect 0 "$plain" "$SH" "$T/lone/bin/agent-mailbox" --version
}

@test "without git, --version prints the plain version and nothing else" {
  want=$("$SH" "$T/copy/bin/agent-mailbox" --version)
  run env PATH="$T/nogit" "$(command -v "$SH")" "$U" --version
  [ "$status" -eq 0 ]
  [ "$output" = "$want" ] || { printf 'got:\n%s\nwanted:\n%s\n' "$output" "$want" >&2; return 1; }
}

@test "help, -h, --help, and no arguments print usage with no state folder; other commands still fail" {
  local arg want
  # the usage as printed with a state folder
  run env HOME="$T" "$(command -v "$SH")" "$CLI" help
  [ "$status" -eq 0 ]
  want=$output
  printf '%s\n' "$want" | grep -q '^Usage: agent-mailbox '
  for arg in help -h --help; do
    run env -u HOME -u XDG_STATE_HOME -u AGENT_MAILBOX_STATE "$(command -v "$SH")" "$CLI" "$arg"
    [ "$status" -eq 0 ] || { printf '%s: exit %s\n%s\n' "$arg" "$status" "$output" >&2; return 1; }
    [ "$output" = "$want" ] || { printf '%s: not the usage:\n%s\n' "$arg" "$output" >&2; return 1; }
  done
  # no arguments defaults to help
  run env -u HOME -u XDG_STATE_HOME -u AGENT_MAILBOX_STATE "$(command -v "$SH")" "$CLI"
  [ "$status" -eq 0 ] || { printf 'no-args: exit %s\n%s\n' "$status" "$output" >&2; return 1; }
  [ "$output" = "$want" ] || { printf 'no-args: not the usage:\n%s\n' "$output" >&2; return 1; }
  # help after flags and with extra arguments also prints usage
  run env -u HOME -u XDG_STATE_HOME -u AGENT_MAILBOX_STATE "$(command -v "$SH")" "$CLI" --as alice help extra
  [ "$status" -eq 0 ] || { printf 'flags+help: exit %s\n%s\n' "$status" "$output" >&2; return 1; }
  [ "$output" = "$want" ] || { printf 'flags+help: not the usage:\n%s\n' "$output" >&2; return 1; }
  # non-help commands still stop with the state-folder error
  for arg in doctor whoami list unknown-cmd; do
    run env -u HOME -u XDG_STATE_HOME -u AGENT_MAILBOX_STATE "$(command -v "$SH")" "$CLI" "$arg"
    [ "$status" -eq 1 ] || { printf '%s: exit %s, wanted 1\n%s\n' "$arg" "$status" "$output" >&2; return 1; }
    printf '%s\n' "$output" | grep -q 'no state folder'
  done
}

@test "<command> --help and -h print that command's part of the usage and do nothing else" {
  local c arg all want code; all=$("$SH" "$CLI" help)
  for c in setup init register update agents trust send reply list sent read consume later verify holds watch export \
    whoami doctor; do
    # its lines of the whole usage, without the indent
    want=$(printf '%s\n' "$all" | awk -v c="$c" '/^  [^ ]/ { on = $1 == c || ($2 == "|" && $3 == c) }
      on { print substr($0, 3) }')
    [ -n "$want" ]
    # (verify's exit 0 means verified)
    code=0; [ "$c" != verify ] || code=1
    for arg in --help -h; do
      # no state folder, store or name is needed
      run env -u HOME -u XDG_STATE_HOME -u AGENT_MAILBOX_STATE "$(command -v "$SH")" "$CLI" --as alice "$c" "$arg"
      [ "$status" = "$code" ] || { printf '%s %s: exit %s\n%s\n' "$c" "$arg" "$status" "$output" >&2; return 1; }
      [ "$output" = "$want" ] || { printf '%s %s:\n%s\n' "$c" "$arg" "$output" >&2; return 1; }
    done
  done
  # a command with two entries gets both, and one that shares an entry gets it
  run "$SH" "$CLI" trust --help
  printf '%s\n' "$output" | grep -q '^trust <name> '; printf '%s\n' "$output" | grep -q '^trust --relax '
  run "$SH" "$CLI" doctor --help
  printf '%s\n' "$output" | grep -q '^whoami | doctor '
}

@test "--help never stands in for an answer: beside other arguments, or as a file verify is given" {
  local arg d="$T/named"; mkdir "$d"
  for arg in -h --help; do
    expect 1 "unknown option $arg" env HOME="$T" "$SH" "$CLI" --as alice holds "$arg" --version v1
    echo unsigned > "$d/$arg"
    run sh -c 'cd "$1" && shift && "$@"' - "$d" env HOME="$T" "$(command -v "$SH")" "$CLI" --as alice verify "$arg"
    [ "$status" -ne 0 ] || { printf 'verify %s: exit 0\n%s\n' "$arg" "$output" >&2; return 1; }
  done
}

@test "an unknown command with --help is still refused" {
  expect 1 "unknown command 'nope'" env HOME="$T" "$SH" "$CLI" nope --help
  expect 1 "unknown command '[|]'" env HOME="$T" "$SH" "$CLI" '|' --help
}

# the update steps in README.md: fast-forward the clone, then --version names the new commit. These two change the
# clone, so they come last.
@test "the documented update fast-forwards the clone" {
  echo news > "$T/seed/NEWS"; (cd "$T/seed" && git add NEWS && git commit -qm v2 && git push -q "$T/up.git" HEAD)
  expect 0 - git -C "$C" pull -q --ff-only
}

@test "after the update, --version names the new commit" {
  expect 0 "\(protocol [0-9]+, $(git -C "$T/seed" rev-parse --short HEAD)\)$" "$SH" "$U" --version
}
