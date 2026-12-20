#!/usr/bin/env bats
# A dir store refuses to read store.md, the agents folder, or a registry record through a symlink.
# Run with bats-core: `bats test/store-links.bats` (also picked up by `test/run.sh`'s bats section).

load helpers

setup_file() {
  export BATS_NO_PARALLELIZE_WITHIN_FILE=true
  export T; T=$(workdir)
  export HOME="$T/home"; mkdir -p "$HOME"
  "$SH" "$CLI" setup --store "$T/store" --adapter dir --name alice >/dev/null
  "$SH" "$CLI" init >/dev/null
  "$SH" "$CLI" register --kind assistant --about "test agent" --no-key >/dev/null
  HOME="$T/home-bob" "$SH" "$CLI" setup --store "$T/store" --adapter dir --name bob >/dev/null
  HOME="$T/home-bob" "$SH" "$CLI" register --kind assistant --about "other agent" --no-key >/dev/null
  mkdir -p "$T/store/mailbox/inbox/alice"
}

# each test links one path to a copy outside the store; put the store back even when a test fails part way
teardown() {
  s="$T/store/mailbox"
  if [ -L "$s/store.md" ]; then rm "$s/store.md"; mv "$T/outside-store.md" "$s/store.md"; fi
  if [ -L "$s/agents" ]; then rm "$s/agents"; mv "$T/outside-agents" "$s/agents"; fi
  [ ! -d "$T/empty-agents" ] || rmdir "$T/empty-agents"
  if [ -L "$s/agents/bob.md" ]; then rm "$s/agents/bob.md"; mv "$T/outside-bob.md" "$s/agents/bob.md"; fi
  if [ -L "$s/agents/carol.md" ]; then rm "$s/agents/carol.md"; mv "$T/outside-carol.md" "$s/agents/carol.md"; fi
  return 0
}

link_store_md() {
  mv "$T/store/mailbox/store.md" "$T/outside-store.md"
  ln -s "$T/outside-store.md" "$T/store/mailbox/store.md"
}

# adapter <function> <args>...: run one dir adapter function on the store, as the CLI loads it
adapter() {
  AD_DIR="$T/store" ROOT=mailbox "$SH" -c 'die() { exit 1; }; warn() { :; }; . "$1"; shift; "$@"' sh "$ROOTDIR/adapters/dir.sh" "$@"
}

@test "list refuses a store.md that is a symlink" {
  link_store_md
  expect 1 "symlink in the store: mailbox/store\.md$" "$SH" "$CLI" list
}

@test "the dir adapter's peek and poll refuse a store.md that is a symlink" {
  link_store_md
  run adapter ad_peek mailbox/inbox/alice
  [ "$status" -ne 0 ]
  run adapter ad_poll mailbox/inbox/alice
  [ "$status" -ne 0 ]
}

@test "the dir adapter's peek fails when store.md becomes a symlink while it lists" {
  # a find that swaps store.md for a link once the check before the listing has passed
  mkdir -p "$T/stub"
  printf '#!/bin/sh\ns='"'%s'"'/store/mailbox o='"'%s'"'/outside-store.md\nif [ ! -L "$s/store.md" ]; then mv "$s/store.md" "$o" && ln -s "$o" "$s/store.md"; fi\nexec '"'%s'"' "$@"\n' \
    "$T" "$T" "$(command -v find)" > "$T/stub/find"
  chmod +x "$T/stub/find"
  PATH="$T/stub:$PATH" run adapter ad_peek mailbox/inbox/alice
  rm -r "$T/stub"
  [ -L "$T/store/mailbox/store.md" ]
  [ "$status" -ne 0 ]
}

@test "agents refuses an agents folder that is a symlink" {
  mv "$T/store/mailbox/agents" "$T/outside-agents"
  ln -s "$T/outside-agents" "$T/store/mailbox/agents"
  expect 1 "symlink in the store: mailbox/agents$" "$SH" "$CLI" agents
}

@test "agents and agents --names refuse an agents folder that links to an empty folder" {
  mv "$T/store/mailbox/agents" "$T/outside-agents"
  mkdir "$T/empty-agents"
  ln -s "$T/empty-agents" "$T/store/mailbox/agents"
  expect 1 "symlink in the store: mailbox/agents$" "$SH" "$CLI" agents
  expect 1 "symlink in the store: mailbox/agents$" "$SH" "$CLI" agents --names
}

@test "send refuses a recipient record that is a symlink" {
  cp "$T/store/mailbox/agents/bob.md" "$T/outside-bob.md"
  rm "$T/store/mailbox/agents/bob.md"
  ln -s "$T/outside-bob.md" "$T/store/mailbox/agents/bob.md"
  printf 'hi\n' > "$T/body"
  expect 1 "symlink in the store: mailbox/agents/bob\.md$" "$SH" "$CLI" send bob ping "$T/body"
  [ ! -e "$T/store/mailbox/inbox/bob" ] || [ -z "$(find "$T/store/mailbox/inbox/bob" -name '*-alice-ping.md')" ]
}

@test "doctor names a symlinked record of your own as a link" {
  cp "$T/store/mailbox/agents/bob.md" "$T/outside-bob.md"
  rm "$T/store/mailbox/agents/bob.md"
  ln -s "$T/outside-bob.md" "$T/store/mailbox/agents/bob.md"
  HOME="$T/home-bob" run "$SH" "$CLI" doctor
  [ "$status" -ne 0 ]
  printf '%s\n' "$output" | grep -q "^FAIL bob is registered and active: mailbox/agents/bob\.md is a symlink in the store; replace it with the file or folder it points to, or remove it$"
}

@test "doctor names a dangling symlink at your own record and suggests removing it" {
  mv "$T/store/mailbox/agents/bob.md" "$T/outside-bob.md"
  ln -s "$T/no-such-bob.md" "$T/store/mailbox/agents/bob.md"
  HOME="$T/home-bob" run "$SH" "$CLI" doctor
  [ "$status" -ne 0 ]
  printf '%s\n' "$output" | grep -q "^FAIL bob is registered and active: mailbox/agents/bob\.md is a symlink in the store; replace it with the file or folder it points to, or remove it$"
}

@test "read keeps its hint to read the rest when a sender's record is a symlink" {
  ssh-keygen -Y 2>&1 | grep -Eq 'ssh-keygen -Y (sign|verify)' || skip "ssh-keygen -Y is required (OpenSSH 8.1+)"
  # a signed message, so read checks its sender's record
  hc="$T/home-carol"; k="$hc/.config/agent-mailbox/keys/carol"
  HOME="$hc" "$SH" "$CLI" setup --store "$T/store" --adapter dir --name carol >/dev/null
  mkdir -p "${k%/*}"; ssh-keygen -q -t ed25519 -N '' -C carol -f "$k"
  HOME="$hc" "$SH" "$CLI" register --kind assistant --about "signing agent" --key "$k.pub" >/dev/null
  printf 'hello\n' > "$T/hello"
  HOME="$hc" "$SH" "$CLI" send alice hi "$T/hello" >/dev/null 2>&1
  f=$(find "$T/store/mailbox/inbox/alice" -name '*-carol-hi.md')
  [ -n "$f" ]
  cp "$T/store/mailbox/agents/carol.md" "$T/outside-carol.md"
  rm "$T/store/mailbox/agents/carol.md"
  ln -s "$T/outside-carol.md" "$T/store/mailbox/agents/carol.md"
  expect 1 "symlink in the store: mailbox/agents/carol\.md \(consume its message, or pass --except, to read the rest\)$" "$SH" "$CLI" read
  expect 3 - "$SH" "$CLI" read --except "$(basename "$f")"
}

@test "read omits the consume hint when the agents folder itself is a symlink" {
  ssh-keygen -Y 2>&1 | grep -Eq 'ssh-keygen -Y (sign|verify)' || skip "ssh-keygen -Y is required (OpenSSH 8.1+)"
  hd="$T/home-dave"; k="$hd/.config/agent-mailbox/keys/dave"
  HOME="$hd" "$SH" "$CLI" setup --store "$T/store" --adapter dir --name dave >/dev/null
  mkdir -p "${k%/*}"; ssh-keygen -q -t ed25519 -N '' -C dave -f "$k"
  HOME="$hd" "$SH" "$CLI" register --kind assistant --about "signing agent" --key "$k.pub" >/dev/null
  printf 'hello\n' > "$T/hello-dave"
  HOME="$hd" "$SH" "$CLI" send alice hi-dave "$T/hello-dave" >/dev/null 2>&1
  f=$(find "$T/store/mailbox/inbox/alice" -name '*-dave-hi-dave.md')
  [ -n "$f" ]
  mv "$T/store/mailbox/agents" "$T/outside-agents"
  ln -s "$T/outside-agents" "$T/store/mailbox/agents"
  expect 1 "symlink in the store: mailbox/agents$" "$SH" "$CLI" read
  rm "$T/store/mailbox/agents"; mv "$T/outside-agents" "$T/store/mailbox/agents"
  rm -f "$f"
}
