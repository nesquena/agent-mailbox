#!/usr/bin/env bats
# A git store that goes silent: the limits the git adapter gives git and ssh, and a user's own settings, which it keeps.

load helpers

setup_file() {
  export T; T=$(workdir)
  git init -q --bare "$T/store.git"
  git --git-dir="$T/store.git" symbolic-ref HEAD refs/heads/main
  mkdir "$T/bin" "$T/home"
  # ssh, standing in for a server on this machine: notes how it was called, and runs what git asks for
  cat > "$T/bin/ssh" <<'EOF'
#!/bin/sh
printf '%s|%s|%s\n' "${0##*/}" "$*" "${GIT_HTTP_LOW_SPEED_LIMIT:-}/${GIT_HTTP_LOW_SPEED_TIME:-}" >> "$T/calls"
for c in "$@"; do :; done
exec sh -c "$c"
EOF
  chmod +x "$T/bin/ssh"
  cp "$T/bin/ssh" "$T/bin/own-ssh"
  PATH="$T/bin:$PATH" mail setup --store "ssh://host$T/store.git" --name alice >/dev/null
  PATH="$T/bin:$PATH" mail init >/dev/null
  cp "$T/calls" "$T/first"
  PATH="$T/bin:$PATH" mail register --kind tester --about alice --no-key >/dev/null
}
setup() { rm -f "$T/calls" "$T/home/.gitconfig"; PATH="$T/bin:$PATH"; }

mail() { HOME="$T/home" GIT_SSH_VARIANT=ssh "$SH" "$CLI" "$@"; }
# calls <command...>: run it, and print each call of ssh it made
calls() { "$@" >/dev/null 2>&1 || :; cat "$T/calls"; }

LIMIT='-o ConnectTimeout=60 -o ServerAliveInterval=15 -o ServerAliveCountMax=4'

@test "a git store gets a time limit, over ssh and over http" {
  calls mail list > "$T/got"
  cat "$T/got"
  [ -s "$T/got" ]
  [ "$(grep -c "^ssh|$LIMIT .*|1/60\$" "$T/got")" -eq "$(wc -l < "$T/got")" ]
}

@test "a first clone has no limit over ssh yet, and has http's" {
  # (the clone's own config, which may name an ssh command, isn't there to read before it)
  head -n 1 "$T/first"
  head -n 1 "$T/first" | grep -q '^ssh|.*|1/60$'
  ! head -n 1 "$T/first" | grep -q ConnectTimeout || return 1
}

@test "a user's own ssh command is used as it is" {
  git config --file "$T/home/.gitconfig" core.sshCommand own-ssh
  calls mail list > "$T/got"
  cat "$T/got"
  [ -s "$T/got" ]
  ! grep -v '^own-ssh|' "$T/got" || return 1
  ! grep ConnectTimeout "$T/got" || return 1
  rm "$T/home/.gitconfig" "$T/calls"
  export GIT_SSH=own-ssh
  calls mail list > "$T/got"
  ! grep -v '^own-ssh|' "$T/got" || return 1
  rm "$T/calls"
  unset GIT_SSH
  export GIT_SSH_COMMAND='own-ssh -4'
  calls mail list > "$T/got"
  ! grep -v '^own-ssh|-4 ' "$T/got" || return 1
}

@test "an ssh command set for the clone's folder alone is used as it is" {
  git config --file "$T/home/work" core.sshCommand own-ssh
  git config --file "$T/home/.gitconfig" "includeIf.gitdir:$(cd "$T/home" && pwd -P)/.path" "$T/home/work"
  calls mail list > "$T/got"
  cat "$T/got"
  [ -s "$T/got" ]
  ! grep -v '^own-ssh|' "$T/got" || return 1
}

@test "an ssh failure shows ssh's own reason" {
  export GIT_SSH_COMMAND='sh -c "echo Connection to host timed out >&2; exit 255"'
  run mail list
  echo "$output"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Connection to host timed out"* ]] || return 1
  [[ "$output" != *"access rights"* ]] || return 1
}

@test "a user's own http limits are left alone" {
  git config --file "$T/home/.gitconfig" http.https://example.com/.lowSpeedTime 300
  calls mail list | grep -q '|/$'
  rm "$T/home/.gitconfig" "$T/calls"
  export GIT_HTTP_LOW_SPEED_TIME=300
  calls mail list | grep -q '|/300$'
}
