#!/usr/bin/env bats
# What a git store's failed push left saved, once the store has changed: whether the next command publishes it.

load helpers

setup() {
  T=$(workdir)/$BATS_TEST_NUMBER; mkdir -p "$T"; git init -q --bare "$T/s.git"
  git --git-dir="$T/s.git" symbolic-ref HEAD refs/heads/main
  for a in al bo; do as $a setup --store "$T/s.git" --adapter git --name $a >/dev/null; done
  as al init >/dev/null
  for a in al bo; do as $a register --kind t --about t --no-key >/dev/null; done
  # the store refuses one push, so al's message is saved but not published (stand-in sleep avoids ten retry waits)
  mkdir -p "$T/nosleep"; printf '#!/bin/sh\nexit 0\n' > "$T/nosleep/sleep"; chmod +x "$T/nosleep/sleep"
  printf '#!/bin/sh\nexit 1\n' > "$T/s.git/hooks/pre-receive"; chmod +x "$T/s.git/hooks/pre-receive"
  echo hi > "$T/m"
  PATH="$T/nosleep:$PATH" expect 4 "written locally, not published" as al send bo held "$T/m"
  rm "$T/s.git/hooks/pre-receive"
}
as() { mkdir -p "$T/h-$1"; HOME="$T/h-$1" "$SH" "$CLI" "${@:2}"; }
waiting() { git --git-dir="$T/s.git" ls-tree -r --name-only main mailbox/inbox/bo; }
# protocol <version>: rewrite store.md's protocol in the store, as another client would
protocol() {
  local e="$T/edit"
  [ -d "$e" ] || git clone -q "$T/s.git" "$e"
  git -C "$e" pull -q; sed "s/^protocol: .*/protocol: $1/" "$e/mailbox/store.md" > "$T/new.md"; cp "$T/new.md" "$e/mailbox/store.md"
  git -C "$e" -c user.name=x -c user.email=x@example.invalid -c commit.gpgsign=false commit -qam "protocol $1"
  git -C "$e" push -q origin HEAD:main
}

@test "nothing saved is published to a store that moved to a newer protocol" {
  protocol 2
  before=$(git --git-dir="$T/s.git" rev-parse main)
  for c in agents list send; do
    case $c in (send) run as al send bo another "$T/m" ;; (*) run as al "$c" ;; esac
    [ "$status" -eq 1 ] || { printf '%s: exit %s\n%s\n' "$c" "$status" "$output" >&2; return 1; }
    printf '%s\n' "$output" | grep -q "this mailbox uses protocol 2; this client speaks 1"
    if printf '%s\n' "$output" | grep -q "publishing"; then printf '%s published\n%s\n' "$c" "$output" >&2; return 1; fi
  done
  [ "$(git --git-dir="$T/s.git" rev-parse main)" = "$before" ]
}

@test "nothing saved is published when store.md's protocol line is damaged" {
  protocol bogus
  before=$(git --git-dir="$T/s.git" rev-parse main)
  for c in agents list send; do
    case $c in (send) run as al send bo another "$T/m" ;; (*) run as al "$c" ;; esac
    [ "$status" -eq 1 ] || { printf '%s: exit %s\n%s\n' "$c" "$status" "$output" >&2; return 1; }
    printf '%s\n' "$output" | grep -q "store.md has no valid protocol version"
    if printf '%s\n' "$output" | grep -q "publishing"; then printf '%s published\n%s\n' "$c" "$output" >&2; return 1; fi
  done
  [ "$(git --git-dir="$T/s.git" rev-parse main)" = "$before" ]
}

@test "a missing store.md passes the protocol check and need_store reports the missing mailbox" {
  local e="$T/edit"
  git clone -q "$T/s.git" "$e"
  git -C "$e" rm -q mailbox/store.md
  git -C "$e" -c user.name=x -c user.email=x@example.invalid -c commit.gpgsign=false commit -qm "remove store.md"
  git -C "$e" push -q origin HEAD:main
  run as al agents
  [ "$status" -eq 1 ] || { printf 'exit %s\n%s\n' "$status" "$output" >&2; return 1; }
  printf '%s\n' "$output" | grep -q "the store has no mailbox at 'mailbox/' yet"
  if printf '%s\n' "$output" | grep -Eq "can't read mailbox/store\.md|no valid protocol"; then
    printf 'unexpected protocol error:\n%s\n' "$output" >&2; return 1
  fi
}

@test "and it's still there to publish once the client speaks the store's protocol" {
  protocol 2
  expect 1 "this mailbox uses protocol 2" as al agents
  protocol 1
  expect 0 "publishing 1 commit\(s\) left from an earlier command" as al agents
  waiting | grep -q -- "-al-held\.md$"
}

@test "a saved message goes out though its recipient retired, and sent lists it" {
  as bo update --status retired >/dev/null
  expect 0 "publishing 1 commit\(s\) left from an earlier command" as al agents
  expect 0 "-al-held\.md to bo" as al sent
}

@test "send doesn't call a saved message it has just published unread mail, but the next send does" {
  # al's saved message says it was sent long ago: the commit is made again with that time, as if al had waited since
  local c f n; c=$(find "$T/h-al" -type d -path '*/mailbox/inbox/bo' | head -n 1); [ -n "$c" ]
  f=$(ls "$c" | grep -- '-al-held\.md$'); n=20260101T000000Z-al-held.md
  sed 's/^sent: .*/sent: 2026-01-01T00:00:00Z/' "$c/$f" > "$T/old.md"
  git -C "$c" mv "$f" "$n"; cat "$T/old.md" > "$c/$n"
  git -C "$c" -c user.name=x -c user.email=x@example.invalid -c commit.gpgsign=false commit -qa --amend --no-edit
  run as al send bo now "$T/m"
  [ "$status" -eq 0 ] || { printf 'exit %s\n%s\n' "$status" "$output" >&2; return 1; }
  printf '%s\n' "$output" | grep -q "publishing 1 commit(s) left from an earlier command"
  waiting | grep -q "/$n\$"
  if printf '%s\n' "$output" | grep -q "hasn't consumed"; then printf '%s\n' "$output" >&2; return 1; fi
  expect 0 "bo hasn't consumed mail you sent [0-9]+d[0-9]+h ago" as al send bo later "$T/m"
}
