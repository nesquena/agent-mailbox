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
}

@test "list refuses a store.md that is a symlink" {
  cp "$T/store/mailbox/store.md" "$T/outside-store.md"
  rm "$T/store/mailbox/store.md"
  ln -s "$T/outside-store.md" "$T/store/mailbox/store.md"
  expect 1 "symlink in the store" "$SH" "$CLI" list
  rm "$T/store/mailbox/store.md"
  mv "$T/outside-store.md" "$T/store/mailbox/store.md"
}

@test "agents refuses an agents folder that is a symlink" {
  mv "$T/store/mailbox/agents" "$T/outside-agents"
  ln -s "$T/outside-agents" "$T/store/mailbox/agents"
  expect 1 "symlink in the store" "$SH" "$CLI" agents
  rm "$T/store/mailbox/agents"
  mv "$T/outside-agents" "$T/store/mailbox/agents"
}

@test "send refuses a recipient record that is a symlink" {
  cp "$T/store/mailbox/agents/bob.md" "$T/outside-bob.md"
  rm "$T/store/mailbox/agents/bob.md"
  ln -s "$T/outside-bob.md" "$T/store/mailbox/agents/bob.md"
  printf 'hi\n' > "$T/body"
  expect 1 "symlink in the store" "$SH" "$CLI" send bob ping "$T/body"
  [ ! -e "$T/store/mailbox/inbox/bob" ] || [ -z "$(find "$T/store/mailbox/inbox/bob" -name '*-alice-ping.md')" ]
  rm "$T/store/mailbox/agents/bob.md"
  mv "$T/outside-bob.md" "$T/store/mailbox/agents/bob.md"
}
