#!/usr/bin/env bats
# Git-history hold cases: unparseable holds and non-plain headers with earlier-sent later-delivered releases,
# and a hold replacing a non-file entry (typechange) before being removed.

load helpers

as() { local a=$1; shift; HOME="$T/home-$a" "$SH" "$CLI" "$@"; }

sign_file() {
  local key=$1 file=$2
  ssh-keygen -q -Y sign -n agent-mailbox -f "$key" < "$file" > "$file.sig"
}

git_push_file() {
  local msg=$1
  git -C "$W" add -A
  git -C "$W" -c user.name=tester -c user.email=tester@example.invalid -c commit.gpgsign=false -c core.hooksPath=/dev/null \
    commit -q -m "$msg"
  git -C "$W" push -q origin HEAD:main
}

setup_file() {
  export BATS_NO_PARALLELIZE_WITHIN_FILE=true
  if ! ssh-keygen -Y 2>&1 | grep -Eq 'ssh-keygen -Y (sign|verify)'; then
    export NO_SSH_Y=1
    return 0
  fi
  export NO_SSH_Y=""
  export T; T=$(workdir)
  export S="$T/store.git" W="$T/work"
  git init -q --bare "$S"
  git --git-dir="$S" symbolic-ref HEAD refs/heads/main
  for a in alice bob; do
    as "$a" setup --store "$S" --adapter git --name "$a" >/dev/null
  done
  as alice init --require-signatures >/dev/null
  for a in alice bob; do
    as "$a" register --kind tester --about "$a" >/dev/null
  done
  git clone -q -c core.autocrlf=false "$S" "$W"
  export BOB_KEY="$T/home-bob/.config/agent-mailbox/keys/bob"
}

@test "a hold that does not parse or has a non-plain header is not cleared by an earlier-sent release committed later" {
  [ -z "$NO_SSH_Y" ] || skip "ssh-keygen -Y is required (OpenSSH 8.1+)"
  local inb="$W/mailbox/inbox/alice"
  mkdir -p "$inb"

  # Case 1: unparseable hold line (extra token), then earlier-sent release in a later commit
  local f1="$inb/20260301T000000Z-bob-badhold.md"
  cat > "$f1" <<'EOF'
---
protocol: 1
from: bob
to: alice
topic: badhold
context: general
sent: 2026-03-01T00:00:00Z
in_reply_to: none
needs: none
hold: o/r#1 v1 extra
---

unparseable hold
EOF
  sign_file "$BOB_KEY" "$f1"
  git_push_file "add unparseable hold"

  local r1="$inb/20260201T000000Z-bob-earlyrel1.md"
  cat > "$r1" <<'EOF'
---
protocol: 1
from: bob
to: alice
topic: earlyrel1
context: general
sent: 2026-02-01T00:00:00Z
in_reply_to: none
needs: none
release: o/r#1 v1
---

earlier release
EOF
  sign_file "$BOB_KEY" "$r1"
  git_push_file "add earlier-sent release for o/r#1"

  expect 5 "o/r#1 has a record from bob whose hold: or release: line doesn't parse" as alice holds "o/r#1" --version v1

  # Case 2: record whose header is not plain (duplicate key), then earlier-sent release in a later commit
  local f2="$inb/20260301T000000Z-bob-dupkey.md"
  cat > "$f2" <<'EOF'
---
protocol: 1
from: bob
to: alice
topic: dupkey
topic: dupkey
context: general
sent: 2026-03-01T00:00:00Z
in_reply_to: none
needs: none
hold: o/r#2 v1
---

non-plain header hold
EOF
  sign_file "$BOB_KEY" "$f2"
  git_push_file "add non-plain header hold"

  local r2="$inb/20260201T000000Z-bob-earlyrel2.md"
  cat > "$r2" <<'EOF'
---
protocol: 1
from: bob
to: alice
topic: earlyrel2
context: general
sent: 2026-02-01T00:00:00Z
in_reply_to: none
needs: none
release: o/r#2 v1
---

earlier release
EOF
  sign_file "$BOB_KEY" "$r2"
  git_push_file "add earlier-sent release for o/r#2"

  expect 5 "o/r#2 has a record from bob whose header isn't plain" as alice holds "o/r#2" --version v1
}

@test "a hold that replaced a symlink at the same path and was then removed is still seen by holds" {
  [ -z "$NO_SSH_Y" ] || skip "ssh-keygen -Y is required (OpenSSH 8.1+)"
  local inb="$W/mailbox/inbox/alice"
  mkdir -p "$inb"

  # Older release present
  local r3="$inb/20260101T000000Z-bob-oldrel3.md"
  cat > "$r3" <<'EOF'
---
protocol: 1
from: bob
to: alice
topic: oldrel3
context: general
sent: 2026-01-01T00:00:00Z
in_reply_to: none
needs: none
release: o/r#3 v1
---

older release
EOF
  sign_file "$BOB_KEY" "$r3"
  git_push_file "add older release for o/r#3"

  # Prepare the real hold and its signature first, then commit a symlink at the hold's path alongside the .sig
  local h3="$inb/20260401T000000Z-bob-typehold.md"
  cat > "$T/real-h3.md" <<'EOF'
---
protocol: 1
from: bob
to: alice
topic: typehold
context: general
sent: 2026-04-01T00:00:00Z
in_reply_to: none
needs: none
hold: o/r#3 v1
---

real hold
EOF
  sign_file "$BOB_KEY" "$T/real-h3.md"
  ln -s placeholder "$h3"
  cp "$T/real-h3.md.sig" "$h3.sig"
  git_push_file "add symlink at hold path"

  # Replace only the symlink with the real signed hold (pure git typechange T, no A/M changes)
  rm "$h3"
  cp "$T/real-h3.md" "$h3"
  git_push_file "replace symlink with real hold"

  # Remove the hold and its signature
  rm "$h3" "$h3.sig"
  git_push_file "remove hold"

  expect 5 "o/r#3 is held by bob" as alice holds "o/r#3" --version v1
}
