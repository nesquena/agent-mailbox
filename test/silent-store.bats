#!/usr/bin/env bats
# A git store that goes silent: the limits the git adapter gives git and ssh, and a user's own settings, which it keeps.

load helpers

# own_git: git and ssh as they come, without the settings of whoever runs the tests
own_git() { unset GIT_SSH_COMMAND GIT_SSH GIT_SSH_VARIANT GIT_CONFIG_GLOBAL; export GIT_CONFIG_NOSYSTEM=1; }

setup_file() {
  own_git
  export BATS_NO_PARALLELIZE_WITHIN_FILE=true
  export T RG; T=$(workdir) RG=$(command -v git)
  git init -q --bare "$T/store.git"
  git --git-dir="$T/store.git" symbolic-ref HEAD refs/heads/main
  mkdir "$T/bin" "$T/home"
  # ssh, standing in for a server on this machine: notes how it was called, and runs what git asks for
  cat > "$T/bin/ssh" <<'EOF'
#!/bin/sh
[ "$1" != -G ] || exit 0  # (git asking a command it doesn't know whether it's OpenSSH)
printf '%s|%s\n' "${0##*/}" "$*" >> "$T/calls"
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
setup() { own_git; rm -f "$T/calls" "$T/home/.gitconfig"; PATH="$T/bin:$PATH"; }

mail() { HOME="$T/home" "$SH" "$CLI" "$@"; }
# calls <command...>: run it, and print each call of ssh it made
calls() { "$@" >/dev/null 2>&1 || :; cat "$T/calls"; }

LIMIT='-o ConnectTimeout=60 -o ServerAliveInterval=15 -o ServerAliveCountMax=20'

@test "over ssh, every call to a git store has a time limit" {
  calls mail list > "$T/got"
  cat "$T/got"
  [ -s "$T/got" ]
  [ "$(grep -c "^ssh|$LIMIT " "$T/got")" -eq "$(wc -l < "$T/got")" ]
}

@test "a first clone has no limit over ssh yet, and the command has one once it's made" {
  # (the clone's own config, which may name an ssh command, isn't there to read before it)
  cat "$T/first"
  ! head -n 1 "$T/first" | grep ConnectTimeout || return 1
  tail -n 1 "$T/first" | grep -q -- "|$LIMIT "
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

@test "a kind of ssh the user names gets no options added" {
  git config --file "$T/home/.gitconfig" ssh.variant simple
  calls mail list > "$T/got"
  cat "$T/got"
  [ "$(grep -c '^ssh|host ' "$T/got")" -eq "$(wc -l < "$T/got")" ]
  rm "$T/home/.gitconfig" "$T/calls"
  export GIT_SSH_VARIANT=simple
  calls mail list > "$T/got"
  [ "$(grep -c '^ssh|host ' "$T/got")" -eq "$(wc -l < "$T/got")" ]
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
  printf '#!/bin/sh\nprintf "Connection to host timed out\\r\\n\\nsecond line\\n" >&2\nexit 255\n' > "$T/bin/no-ssh"
  chmod +x "$T/bin/no-ssh"
  export GIT_SSH=no-ssh
  run mail list
  echo "$output"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Connection to host timed out"* ]] || return 1
  [[ "$output" != *"access rights"* && "$output" != *x0d* ]] || return 1
}

# limits <url>: list, then send, and print the http limits git then has for that address, as <bytes a second>/<seconds>
limits() {
  cat > "$T/bin/git" <<'EOF'
#!/bin/sh
c= i=0 k=0
for a in "$@"; do [ "$c" ] || case $a in (ls-remote|fetch|push) c=$a ;; (*) i=$((i + 1)) ;; esac; done
[ -z "$c" ] || (
  for a in "$@"; do k=$((k + 1)); [ "$k" -gt 1 ] || set --; [ "$k" -gt "$i" ] || set -- "$@" "$a"; done
  g() { "$RG" "$@" config --get-urlmatch "http.lowSpeed$w" "$U"; }
  echo "$c $(w=Limit; g "$@")/$(w=Time; g "$@")" >> "$T/http" )
exec "$RG" "$@"
EOF
  chmod +x "$T/bin/git"; rm -f "$T/http"; echo hi > "$T/m"
  U=$1 mail list >/dev/null 2>&1 || :
  U=$1 mail send alice note "$T/m" >/dev/null 2>&1
  rm "$T/bin/git"
  sort -u "$T/http" | tr '\n' ' '
}

@test "over http, git gives up after five minutes without data, and after one when it asks what the store has" {
  [ "$(limits https://store.example/x)" = "fetch 1/300 ls-remote 1/60 push 1/300 " ]
}

@test "a user's own http limits win: general ones, each on its own, and one site's for that site alone" {
  git config --file "$T/home/.gitconfig" http.lowSpeedTime 500
  [ "$(limits https://store.example/x)" = "fetch 1/500 ls-remote 1/500 push 1/500 " ]
  git config --file "$T/home/.gitconfig" --unset http.lowSpeedTime
  git config --file "$T/home/.gitconfig" http.lowSpeedLimit 10
  git config --file "$T/home/.gitconfig" http.https://slow.example/.lowSpeedTime 900
  [ "$(limits https://store.example/x)" = "fetch 10/300 ls-remote 10/60 push 10/300 " ]
  [ "$(limits https://slow.example/x)" = "fetch 10/900 ls-remote 10/900 push 10/900 " ]
}
