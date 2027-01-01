#!/usr/bin/env bats
# Delivery and consume edge cases: watch noticing mail arriving right after its first inbox listing,
# multi-argument consume failing atomically when a later argument is missing, and git consume removing .sig.

load helpers

as() { local ad=$1 a=$2; shift 2; HOME="$T/home-$ad-$a" "$SH" "$CLI" "$@"; }

setup_file() {
  export BATS_NO_PARALLELIZE_WITHIN_FILE=true
  export T; T=$(workdir)
  export SG="$T/store.git" SD="$T/store-dir"
  git init -q --bare "$SG"
  git --git-dir="$SG" symbolic-ref HEAD refs/heads/main
  mkdir -p "$SD"
  printf 'hello\n' > "$T/body.md"
  local ad store a
  for ad in dir git; do
    [ "$ad" = git ] && store="$SG" || store="$SD"
    for a in alice bob; do
      as "$ad" "$a" setup --store "$store" --adapter "$ad" --name "$a" >/dev/null
    done
    as "$ad" alice init >/dev/null
    for a in alice bob; do
      as "$ad" "$a" register --kind tester --about "$a" --no-key >/dev/null
    done
  done
}

@test "watch notices mail that arrives right after its first inbox listing" {
  local gbin="$T/git-race-bin"
  mkdir -p "$gbin"
  cat > "$gbin/git" <<EOF
#!/bin/sh
real='$(command -v git)'
"\$real" "\$@"
rc=\$?
if [ "\$rc" -eq 0 ] && [ ! -e "$T/race-sent" ]; then
  case "\$*" in
    (*ls-tree*mailbox/inbox/bob/)
      : > "$T/race-sent"
      HOME="$T/home-git-alice" PATH="$PATH" "$SH" "$CLI" send bob race-arrival "$T/body.md" >/dev/null 2>&1
      ;;
  esac
fi
exit "\$rc"
EOF
  chmod +x "$gbin/git"
  run env HOME="$T/home-git-bob" PATH="$gbin:$PATH" "$SH" "$CLI" watch 1 5
  [ -e "$T/race-sent" ]
  [ "$status" -eq 0 ] || { printf 'watch exit %s:\n%s\n' "$status" "$output" >&2; return 1; }
  printf '%s\n' "$output" | grep -q -- '-alice-race-arrival\.md$'
  local m; m=$(as git bob list | grep -- '-alice-race-arrival\.md$')
  as git bob consume "$(basename "$m")" >/dev/null
}

@test "watch lists what its own look fetched, though another watch for the name puts an older state in between" {
  local bin="$T/peek-bin" m
  mkdir -p "$bin"; rm -f "$T/peek-moved"
  # (the other watch's late fetch, as the ref it leaves: the store's state before the message)
  cat > "$bin/git" <<EOF
#!/bin/sh
case "\$*" in
  (*ls-tree*mailbox/inbox/bob/)
    "$(command -v git)" -C "\$CLONE" update-ref refs/agent-mailbox/peek "\$OLD" && : > "$T/peek-moved" ;;
esac
exec "$(command -v git)" "\$@"
EOF
  chmod +x "$bin/git"
  export OLD CLONE
  OLD=$(git --git-dir="$SG" rev-parse main)
  as git alice send bob late-peek "$T/body.md" >/dev/null
  CLONE=$(find "$T/home-git-bob" -type d -path '*/checkouts/*-bob' | head -n 1)
  run env HOME="$T/home-git-bob" PATH="$bin:$PATH" "$SH" "$CLI" watch 1 2
  [ -e "$T/peek-moved" ]
  [ "$status" -eq 0 ] || { printf 'watch exit %s:\n%s\n' "$status" "$output" >&2; return 1; }
  m=$(printf '%s\n' "$output" | grep -- '-alice-late-peek\.md$')
  as git bob consume "$(basename "$m")" >/dev/null
}

@test "consume with a valid message followed by a missing one removes nothing (dir and git)" {
  local ad m fn
  for ad in dir git; do
    m=$(as "$ad" alice send bob keep-me "$T/body.md")
    m=${m#sent }
    fn=$(basename "$m")
    expect 1 "not in your inbox" as "$ad" bob consume "$fn" "20200101T000000Z-alice-missing.md"
    if [ "$ad" = dir ]; then
      [ -f "$SD/mailbox/inbox/bob/$fn" ]
    else
      git --git-dir="$SG" ls-tree -r --name-only main "mailbox/inbox/bob" | grep -qxF "mailbox/inbox/bob/$fn"
      local co; co=$(ls -d "$T/home-git-bob/.local/state/agent-mailbox/checkouts"/*-bob)
      [ -f "$co/mailbox/inbox/bob/$fn" ]
    fi
    run as "$ad" bob list
    [ "$status" -eq 0 ]
    printf '%s\n' "$output" | grep -qxF "mailbox/inbox/bob/$fn"
    as "$ad" bob consume "$fn" >/dev/null
  done
}

@test "consume in a git store removes the message's .sig file from the store too" {
  ssh-keygen -Y 2>&1 | grep -Eq 'ssh-keygen -Y (sign|verify)' || skip "ssh-keygen -Y is required (OpenSSH 8.1+)"
  local s="$T/sig-consume.git" a
  git init -q --bare "$s"
  git --git-dir="$s" symbolic-ref HEAD refs/heads/main
  for a in sa sb; do
    HOME="$T/home-$a" "$SH" "$CLI" setup --store "$s" --adapter git --name "$a" >/dev/null
  done
  HOME="$T/home-sa" "$SH" "$CLI" init >/dev/null
  for a in sa sb; do
    HOME="$T/home-$a" "$SH" "$CLI" register --kind tester --about "$a" >/dev/null
  done
  local m; m=$(HOME="$T/home-sa" "$SH" "$CLI" send sb signed-gone "$T/body.md")
  m=${m#sent }
  git --git-dir="$s" ls-tree -r --name-only main "mailbox/inbox/sb" | grep -qxF "$m"
  git --git-dir="$s" ls-tree -r --name-only main "mailbox/inbox/sb" | grep -qxF "$m.sig"
  HOME="$T/home-sb" "$SH" "$CLI" consume "$(basename "$m")" >/dev/null
  local left; left=$(git --git-dir="$s" ls-tree -r --name-only main "mailbox/inbox/sb")
  if printf '%s\n' "$left" | grep -qxF "$m"; then
    printf 'message still in git store:\n%s\n' "$left" >&2
    return 1
  fi
  if printf '%s\n' "$left" | grep -qxF "$m.sig"; then
    printf '.sig still in git store:\n%s\n' "$left" >&2
    return 1
  fi
}
