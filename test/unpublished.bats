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

# clone: al's copy of the store. moved: another agent changes the store, so al's saved message has to be rebased.
# stopped_rebase <commit> <topic>: leave al's copy as a version up to 0.2.0 stopped part-way through rebasing that
# commit does, with its message's file written but not added yet
clone() { find "$T/h-al" -type d -path '*/checkouts/*-al' | head -n 1; }
moved() { as bo send al news "$T/m" >/dev/null 2>&1; }
published() { waiting | grep -c -- "-al-$1\.md$"; }
stopped_rebase() {
  local c f; c=$(clone); [ -n "$c" ]; f=$(cd "$c" && ls mailbox/inbox/bo/*-al-"$2".md)
  git -C "$c" fetch -q origin main:refs/remotes/origin/main
  printf '#!/bin/sh\n{ echo "exec false"; cat "$1"; } > "$1.new" && mv "$1.new" "$1"\n' > "$T/seq"; chmod +x "$T/seq"
  if GIT_SEQUENCE_EDITOR="'$T/seq'" git -C "$c" -c user.name=x -c user.email=x@example.invalid rebase -i origin/main \
    >/dev/null 2>&1; then return 1; fi
  [ -d "$c/.git/rebase-merge" ]
  if git -C "$c" symbolic-ref -q HEAD >/dev/null; then return 1; fi
  mkdir -p "$c/mailbox/inbox/bo"; git -C "$c" show "$1:$f" > "$c/$f"
}

@test "a saved message still goes out after an earlier version was stopped part-way through rebasing it" {
  moved; stopped_rebase refs/heads/main held
  expect 0 "publishing 1 commit\(s\) left from an earlier command" as al agents
  [ "$(published held)" = 1 ]
  git -C "$(clone)" symbolic-ref -q HEAD | grep -qx refs/heads/main
  expect 0 "" as al agents
  if printf '%s\n' "$output" | grep -q publishing; then return 1; fi
  [ "$(published held)" = 1 ]
}

@test "a command stopped anywhere in that rebase loses nothing, whatever record git keeps of it" {
  local c at real; c=$(clone); real=$(command -v git); mkdir -p "$T/bin"
  # at the rebase, do part of it, then fail at once and in every later call, as if stopped there: off the branch with no
  # record of git's (its apply backend, before it has replayed anything), or done
  cat > "$T/bin/git" <<EOF
#!/bin/sh
[ ! -e "$T/dead" ] || exit 1
for a; do [ "\$a" != rebase ] || {
  case \$(cat "$T/at") in
    (off) "$real" -C "$c" checkout -q --detach refs/agent-mailbox/fetched ;;
    (done) "$real" "\$@" ;;
  esac
  : > "$T/dead"; exit 1; }; done
exec "$real" "\$@"
EOF
  chmod +x "$T/bin/git"
  for at in off done; do
    echo $at > "$T/at"; moved
    if PATH="$T/bin:$PATH" as al agents >/dev/null 2>&1; then return 1; fi
    [ -e "$T/dead" ]; rm "$T/dead"
    expect 0 "publishing 1 commit\(s\) left from an earlier command" as al agents
    if printf '%s\n' "$output" | grep -q 'lost track'; then printf '%s\n' "$output" >&2; return 1; fi
    # and one saved after that isn't taken for part of it
    printf '#!/bin/sh\nexit 1\n' > "$T/s.git/hooks/pre-receive"; chmod +x "$T/s.git/hooks/pre-receive"
    PATH="$T/nosleep:$PATH" expect 4 "written locally, not published" as al send bo "after-$at" "$T/m"
    rm "$T/s.git/hooks/pre-receive"
  done
  expect 0 "publishing 1 commit\(s\) left from an earlier command" as al agents
  [ "$(published held) $(published after-off) $(published after-done)" = "1 1 1" ]
}

# (git's own abort exits 0 on the first of these, with HEAD not back)
@test "a git lock file in the way of undoing that rebase stops the command, and the message waits" {
  moved; stopped_rebase refs/heads/main held; git -C "$(clone)" clean -fdqx mailbox
  local l c
  for l in refs/heads/main HEAD; do
    : > "$(clone)/.git/$l.lock"
    for c in agents list; do
      expect 1 "git can't undo that yet \(a lock file may be in the way\): run this one again" as al "$c"
    done
    [ "$(published held)" = 0 ]
    rm "$(clone)/.git/$l.lock"
  done
  expect 0 "publishing 1 commit\(s\) left from an earlier command" as al agents
  if printf '%s\n' "$output" | grep -q 'lost track'; then printf '%s\n' "$output" >&2; return 1; fi
  [ "$(published held)" = 1 ]
}

# lost: leave al's copy as a version up to 0.2.0 could, off its branch, which still has the saved message, with a message
# saved since
lost() {
  local c; c=$(clone); git -C "$c" fetch -q origin main:refs/remotes/origin/main
  git -C "$c" checkout -q --detach refs/remotes/origin/main
  mkdir -p "$c/mailbox/inbox/bo"; cp "$T/m" "$c/mailbox/inbox/bo/20260101T000000Z-al-since.md"; git -C "$c" add -A mailbox
  git -C "$c" -c user.name=x -c user.email=x@example.invalid -c commit.gpgsign=false commit -q -m since
}
# rejoined: al's next command publishes what was saved since, names the message lost track of without sending it, and
# says so once
rejoined() {
  expect 0 "an earlier command lost track of a commit the store doesn't have \(mail\(to-bo\): .*held.*it's kept: git -C .* show refs/agent-mailbox/stuck/lost-1\)" as al agents
  printf '%s\n' "$output" | grep -q "publishing 1 commit(s) left from an earlier command"
  [ "$(published since)" = 1 ]; [ "$(published held)" = 0 ]
  git -C "$(clone)" show refs/agent-mailbox/stuck/lost-1 | grep -qx '+hi'
  git -C "$(clone)" symbolic-ref -q HEAD | grep -qx refs/heads/main
  expect 0 "" as al agents
  if printf '%s\n' "$output" | grep -q -e 'lost track' -e publishing; then printf '%s\n' "$output" >&2; return 1; fi
}

@test "a copy that lost track of a saved message in an earlier version says so, and publishes what it saved since" {
  moved; lost; rejoined
}

@test "and a command stopped part-way through a rebase in such a copy loses nothing either" {
  moved; lost; as bo send al more "$T/m" >/dev/null 2>&1
  stopped_rebase "$(git -C "$(clone)" rev-parse HEAD)" since
  # (with a lock in the way first, where git's own abort exits 0 and forgets the message)
  git -C "$(clone)" clean -fdqx mailbox; : > "$(clone)/.git/HEAD.lock"
  expect 1 "git can't undo that yet" as al agents
  rm "$(clone)/.git/HEAD.lock"; rejoined
}

@test "going back to its branch, once a lock file is out of the way, names each of its own messages once" {
  local c; c=$(clone); moved
  # (the branch also has another agent's commit, as after a rewind of the store)
  git -C "$c" -c user.name=bo -c user.email=bo@example.invalid -c commit.gpgsign=false commit -q --allow-empty -m theirs
  lost; : > "$c/.git/refs/heads/main.lock"
  expect 1 "git can't undo that yet" as al agents
  rm "$c/.git/refs/heads/main.lock"; rejoined
  [ "$(git -C "$c" for-each-ref refs/agent-mailbox/stuck/ | wc -l)" -eq 1 ]
}

@test "a copy off a branch it can't read says so and changes nothing" {
  local c h; c=$(clone); git -C "$c" checkout -q --detach; h=$(cat "$c/.git/HEAD"); echo junk > "$c/.git/refs/heads/main"
  expect 1 "can't read this copy's branch ref refs/heads/main" as al agents
  [ "$(cat "$c/.git/HEAD") $(cat "$c/.git/refs/heads/main")" = "$h junk" ]
}

@test "a rebase stopped as it ended, with the message under a new name, is redone and sends it once" {
  local c f h; c=$(clone); h=$(git -C "$c" rev-parse HEAD); moved; stopped_rebase refs/heads/main held; f=$(cd "$c" && ls mailbox/inbox/bo/*-al-held.md)
  # (the message's name was taken, so the rebase saved it under another, and it had moved the branch to that)
  git -C "$c" add -A mailbox; git -C "$c" mv "$f" mailbox/inbox/bo/20260101T000000Z-al-held.md
  git -C "$c" -c user.name=al -c user.email=al@example.invalid -c commit.gpgsign=false commit -q -m "mail(to-bo): held"
  git -C "$c" update-ref refs/heads/main HEAD; [ -d "$c/.git/rebase-merge" ]
  git -C "$c" update-ref refs/agent-mailbox/replaying "$h"
  expect 0 "publishing 1 commit\(s\) left from an earlier command" as al agents
  if printf '%s\n' "$output" | grep -q 'lost track'; then printf '%s\n' "$output" >&2; return 1; fi
  [ "$(published held)" = 1 ]
}

@test "a stopped rebase whose start is gone doesn't block the copy, and what the branch has goes out or is named" {
  moved; stopped_rebase refs/heads/main held
  echo 0123456789012345678901234567890123456789 > "$(clone)/.git/rebase-merge/orig-head"
  expect 0 "lost track of a commit the store doesn't have \(mail\(to-bo\)" as al agents
}

@test "a record of a rebase that can't be cleared yet stops the command, and nothing saved is lost" {
  local c; c=$(clone); moved; : > "$c/.git/packed-refs.lock"
  expect 1 "can't update from the store" as al agents
  [ "$(published held)" = 0 ]; rm "$c/.git/packed-refs.lock"
  expect 0 "publishing 1 commit\(s\) left from an earlier command" as al agents
  [ "$(published held)" = 1 ]
}

@test "git's lock file on packed refs doesn't stop a command with nothing saved" {
  as al agents >/dev/null 2>&1; : > "$(clone)/.git/packed-refs.lock"
  expect 0 "^sent " as al send bo idle "$T/m"
}

# (after a stop at the rebase too, when what's saved is only in the record of it)
@test "one failed git call never drops a saved message without a word" {
  local real k c base ref; c=$(clone); moved; base=$(git --git-dir="$T/s.git" rev-parse main)
  git -C "$c" fetch -q origin main:refs/remotes/origin/main; real=$(command -v git); mkdir -p "$T/bin"
  # the k-th time git is asked for that ref, it fails
  cat > "$T/bin/git" <<EOF
#!/bin/sh
case " \$* " in (*" \$(cat "$T/ref") "*)
  echo x >> "$T/asked"; [ "\$(wc -l < "$T/asked")" -ne "\$(cat "$T/k")" ] || exit 1 ;;
esac
exec "$real" "\$@"
EOF
  chmod +x "$T/bin/git"; cp -R "$c/.git" "$T/keep-refs-heads-main"
  git -C "$c" update-ref refs/agent-mailbox/replaying HEAD; git -C "$c" checkout -q --detach refs/remotes/origin/main
  cp -R "$c/.git" "$T/keep-refs-agent-mailbox-replaying"
  for ref in refs/heads/main refs/agent-mailbox/replaying; do
    echo $ref > "$T/ref"
    for k in 1 2 3 4; do
      rm -rf "$c/.git"; cp -R "$T/keep-$(echo $ref | tr / -)" "$c/.git"
      git --git-dir="$T/s.git" update-ref refs/heads/main "$base"; echo $k > "$T/k"; : > "$T/asked"
      PATH="$T/bin:$PATH" as al agents >"$T/out" 2>&1 || :
      as al agents >>"$T/out" 2>&1
      [ "$(published held)" = 1 ] || { echo "lost when call $k for $ref failed" >&2; return 1; }
      # nor says one is lost that still goes out
      ! grep "lost track" "$T/out" >&2 || { echo "named as lost when call $k for $ref failed" >&2; return 1; }
    done
  done
}

@test "a record of a rebase that a power cut left empty doesn't block the copy" {
  local c; c=$(clone); moved; mkdir -p "$c/.git/refs/agent-mailbox"; : > "$c/.git/refs/agent-mailbox/replaying"
  expect 0 "publishing 1 commit\(s\) left from an earlier command" as al agents
  [ "$(published held)" = 1 ]
}

@test "a copy off its branch whose saved message is already in the store goes back to it without a word" {
  local c; c=$(clone); git -C "$c" checkout -q --detach; as bo send al news "$T/m" >/dev/null 2>&1
  expect 0 "publishing 1 commit" as al agents
  if printf '%s\n' "$output" | grep -q 'lost track'; then printf '%s\n' "$output" >&2; return 1; fi
  [ "$(published held)" = 1 ]; git -C "$c" symbolic-ref -q HEAD | grep -qx refs/heads/main
}

@test "a message whose commit was made is sent once, though git was killed right after making it" {
  as al agents >/dev/null 2>&1
  local real; real=$(command -v git); mkdir -p "$T/bin"
  printf '#!/bin/sh\nfor a; do [ "$a" != commit ] || { "%s" "$@"; kill -9 $$; }; done\nexec "%s" "$@"\n' "$real" "$real" > "$T/bin/git"
  chmod +x "$T/bin/git"
  PATH="$T/bin:$PATH" expect 0 "^sent " as al send bo once "$T/m"
  [ "$(published once)" = 1 ]
}

@test "a commit git didn't make still fails, and nothing is sent" {
  as al agents >/dev/null 2>&1
  local real; real=$(command -v git); mkdir -p "$T/bin"
  # (the second time, git can't say where HEAD was before the commit either)
  cat > "$T/bin/git" <<EOF
#!/bin/sh
for a; do
  case \$a in
    (commit) rm -f "$T/blind"; exit 1 ;;
    (--cached) [ ! -e "$T/twice" ] || : > "$T/blind" ;;
  esac
done
[ ! -e "$T/blind" ] || case " \$* " in (*" --cached "*) ;; (*) exit 1 ;; esac
exec "$real" "\$@"
EOF
  chmod +x "$T/bin/git"
  for i in once twice; do
    [ $i = once ] || : > "$T/twice"
    PATH="$T/bin:$PATH" expect 1 "git commit failed" as al send bo never "$T/m"
    expect 0 "" as al agents
    [ "$(published never)" = 0 ]
  done
}
