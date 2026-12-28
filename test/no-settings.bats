#!/usr/bin/env bats
# A mailbox whose store.md is missing while agents already use it (its folder is still syncing, or the file was
# removed): init doesn't start another over it, and no command suggests that. And watch, when its last polls failed.

load helpers

# as <agent> <args...>: run the CLI as that agent, in its own home
as() { local a=$1; shift; HOME="$T/home-$a" "$SH" "$CLI" "$@"; }
missing="^agent-mailbox: mailbox/store\.md is missing, but agents already use this mailbox: if the folder is"

setup() { T="$BATS_TEST_TMPDIR/agent mailbox test"; mkdir "$T"; }

# (what the folder holds stays as it was: no new settings, no .keep files)
@test "init refuses a folder store with agents' records and no store.md" {
  as alice setup --store "$T/store" --adapter dir --name alice >/dev/null
  mkdir -p "$T/store/mailbox/agents"
  printf -- '---\nname: bob\nkind: t\nstatus: active\n---\n' > "$T/store/mailbox/agents/bob.md"
  expect 1 "$missing" as alice init
  [ "$(cd "$T/store" && find . -type f)" = ./mailbox/agents/bob.md ]
  [ ! -e "$T/store/mailbox/inbox" ]
}

@test "and one whose only agent has retired" {
  as alice setup --store "$T/store" --adapter dir --name alice >/dev/null
  mkdir -p "$T/store/mailbox/agents"
  printf -- '---\nname: bob\nstatus: retired\n---\n' > "$T/store/mailbox/agents/bob.md"
  expect 1 "$missing" as alice init
}

# hidden <mode> <path> <pattern>: init stops with that error while the path has that mode, and starts nothing (skipped
# where permissions don't stop this user, as for root)
hidden() {
  local rc=0 p="$T/store/mailbox/$2"
  chmod "$1" "$p"
  if { [ -d "$p" ] && ls "$p" || cat "$p"; } >/dev/null 2>&1; then
    chmod 755 "$p"; skip "permissions don't stop this user"; fi
  expect 1 "$3" as alice init || rc=1
  chmod 755 "$p"
  [ ! -e "$T/store/mailbox/store.md" ] || rc=1
  return $rc
}

@test "init stops at what it can't look into, rather than taking it as unused" {
  as alice setup --store "$T/store" --adapter dir --name alice >/dev/null
  mkdir -p "$T/store/mailbox/agents" "$T/store/mailbox/inbox/bob"; echo x > "$T/store/mailbox/agents/bob.md"
  hidden 311 agents "^agent-mailbox: can't list mailbox/agents$"
  hidden 311 inbox "^agent-mailbox: can't list mailbox/inbox$"
  hidden 311 inbox/bob "^agent-mailbox: can't list mailbox/inbox/bob$"
  hidden 000 agents/bob.md "^agent-mailbox: can't read mailbox/agents/bob\.md, bob's record$"
  hidden 000 "" "^agent-mailbox: can't list mailbox$"
}

@test "a store.md that's a folder is named as that, not as missing" {
  as alice setup --store "$T/store" --adapter dir --name alice >/dev/null
  mkdir -p "$T/store/mailbox/store.md"
  expect 1 "^agent-mailbox: mailbox/store\.md isn't a file$" as alice init
  expect 1 "^agent-mailbox: mailbox/store\.md isn't a file$" as alice agents
}

@test "and one with only a message" {
  as alice setup --store "$T/store" --adapter dir --name alice >/dev/null
  mkdir -p "$T/store/mailbox/inbox/bob"; echo x > "$T/store/mailbox/inbox/bob/20260101T000000Z-al-hi.md"
  expect 1 "$missing" as alice init
  [ ! -e "$T/store/mailbox/store.md" ]
}

@test "other commands say so too, and don't suggest init" {
  as alice setup --store "$T/store" --adapter dir --name alice >/dev/null
  as alice init >/dev/null
  as alice register --kind test --about t --no-key >/dev/null
  rm "$T/store/mailbox/store.md"
  run as alice agents
  [ "$status" -eq 1 ]
  printf '%s\n' "$output" | grep -Eq "$missing" || { printf '%s\n' "$output" >&2; return 1; }
  if printf '%s\n' "$output" | grep -q 'agent-mailbox init'; then return 1; fi
}

@test "init refuses a git store whose store.md was removed, and works again once it's restored" {
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
  git init -q --bare "$T/store.git"; git --git-dir="$T/store.git" symbolic-ref HEAD refs/heads/main
  as alice setup --store "$T/store.git" --adapter git --name alice >/dev/null
  as alice init >/dev/null
  as alice register --kind test --about t --no-key >/dev/null
  git clone -q "$T/store.git" "$T/edit"
  git -C "$T/edit" rm -q mailbox/store.md
  git -C "$T/edit" -c user.name=x -c user.email=x@example.invalid -c commit.gpgsign=false commit -qm removed
  git -C "$T/edit" push -q origin HEAD:main
  expect 1 "$missing" as alice init
  git -C "$T/edit" -c user.name=x -c user.email=x@example.invalid -c commit.gpgsign=false revert --no-edit HEAD >/dev/null
  git -C "$T/edit" push -q origin HEAD:main
  expect 0 "alice" as alice agents
}

@test "init still starts a mailbox beside other files, and over one that was never used" {
  as alice setup --store "$T/store" --adapter dir --name alice >/dev/null
  mkdir -p "$T/store/mailbox/agents" "$T/store/mailbox/inbox"
  : > "$T/store/README.md"; : > "$T/store/mailbox/agents/.keep"; : > "$T/store/mailbox/inbox/.keep"
  # (a coding agent's own definition, a folder's notes, and a folder that isn't an inbox)
  printf -- '---\nname: reviewer\ndescription: reviews\n---\n' > "$T/store/mailbox/agents/reviewer.md"
  : > "$T/store/mailbox/agents/README.md"; mkdir "$T/store/mailbox/inbox/@eaDir"
  # (and a copy of a record under another file name)
  printf -- '---\nname: bob\nstatus: active\n---\n' > "$T/store/mailbox/agents/bob-copy.md"
  : > "$T/store/mailbox/inbox/@eaDir/20260101T000000Z-bob-hi.md"
  mkdir "$T/store/mailbox/inbox/work"; : > "$T/store/mailbox/inbox/work/todo.md"
  expect 0 "initialized a mailbox at 'mailbox/'" as alice init
}

@test "init leaves a mailbox that another init makes while it looks, and other commands go on in it" {
  local name shims="$T/shims" grep; grep=$(command -v grep)
  as alice setup --store "$T/store" --adapter dir --name alice >/dev/null
  mkdir -p "$shims"
  # (each name in agents/ is checked with grep: the other init finishes at that moment)
  cat > "$shims/grep" <<EOF
#!/bin/sh
[ "\$1" = -Eq ] && [ \$# = 3 ] || exec "$grep" "\$@"
in=\$(cat)
case "\$in" in (reviewer|bob) printf -- '---\nprotocol: 1\nrequire_signatures: true\n---\n' > "$T/store/mailbox/store.md" ;; esac
printf '%s\n' "\$in" | "$grep" "\$@"
EOF
  chmod +x "$shims/grep"
  # reviewer.md is no record, so init would go on; bob.md is one, so it would say that store.md is missing
  for name in reviewer bob; do
    rm -rf "$T/store/mailbox"; mkdir -p "$T/store/mailbox/agents"
    printf -- '---\nname: %s\n%s\n---\n' "$name" "$([ $name = bob ] && echo 'status: active' || echo 'tools: all')" \
      > "$T/store/mailbox/agents/$name.md"
    expect 1 "^agent-mailbox: a mailbox already exists at 'mailbox/' in this store$" \
      env PATH="$shims:$PATH" HOME="$T/home-alice" AGENT_MAILBOX_NAME= "$SH" "$CLI" init || return 1
    grep -qx 'require_signatures: true' "$T/store/mailbox/store.md" || return 1
    rm "$T/store/mailbox/store.md"
    expect 0 "" env PATH="$shims:$PATH" HOME="$T/home-alice" AGENT_MAILBOX_NAME= "$SH" "$CLI" agents || return 1
    [ -f "$T/store/mailbox/store.md" ] || return 1
  done
}

@test "watch says at its limit that its last polls failed" {
  as alice setup --store "$T/store" --adapter dir --name alice >/dev/null
  as alice init >/dev/null
  as alice register --kind test --about t --no-key >/dev/null
  as alice watch 1 8 > "$T/out" 2>&1 3>&- & w=$!
  # (moved away once a poll has reached it, so watch ends at its limit, not as one that never could)
  i=0; until grep -q '^last_ok [0-9]' "$T"/home-alice/.local/state/agent-mailbox/run/alice@*.health 2>/dev/null || [ $i -ge 300 ]; do
    sleep 0.1; i=$((i+1)); done
  mv "$T/store" "$T/gone"
  rc=0; wait "$w" || rc=$?
  [ "$rc" -eq 2 ] || { cat "$T/out" >&2; return 1; }
  expect 0 "^no mail for alice after 8s, but its last (poll|[2-9] polls) failed \(can't reach the store\)$" cat "$T/out"
}
