#!/usr/bin/env bats
# What a git store's failed push left saved, once the store has changed: whether the next command publishes it.

# (each_call runs dozens of commands in one test, about a minute on a slow machine)
: "${BATS_TEST_TIMEOUT:=300}"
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
# edit_store <file in the mailbox> <sed script> <commit message>: change it in the store, as another client would
edit_store() {
  local e="$T/edit"
  [ -d "$e" ] || git clone -q "$T/s.git" "$e"
  git -C "$e" pull -q; sed "$2" "$e/mailbox/$1" > "$T/new.md"; cp "$T/new.md" "$e/mailbox/$1"
  git -C "$e" -c user.name=x -c user.email=x@example.invalid -c commit.gpgsign=false commit -qam "$3"
  git -C "$e" push -q origin HEAD:main
}
protocol() { edit_store store.md "s/^protocol: .*/protocol: $1/" "protocol $1"; }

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

@test "a missing store.md passes the protocol check and need_store reports the missing file" {
  local e="$T/edit"
  git clone -q "$T/s.git" "$e"
  git -C "$e" rm -q mailbox/store.md
  git -C "$e" -c user.name=x -c user.email=x@example.invalid -c commit.gpgsign=false commit -qm "remove store.md"
  git -C "$e" push -q origin HEAD:main
  run as al agents
  [ "$status" -eq 1 ] || { printf 'exit %s\n%s\n' "$status" "$output" >&2; return 1; }
  printf '%s\n' "$output" | grep -q "mailbox/store\.md is missing, but agents already use this mailbox"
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

@test "setup that changes the store's address says what the old copy still holds unpublished, and how to publish it" {
  local said="1 change\(s\) al saved stay with the old settings, in .*/checkouts/[0-9a-f]+-al\\. They may not be published"
  # (the same settings again leave nothing behind)
  run as al setup --store "$T/s.git" --adapter git --name al
  [ "$status" -eq 0 ] && [ "$output" = "wrote $T/h-al/.config/agent-mailbox/config" ] || { echo "$output"; return 1; }
  run env AGENT_MAILBOX_NAME=al HOME="$T/h-al" "$SH" "$CLI" setup --store "$T/s.git" --adapter git --name other
  [ "$status" -eq 0 ] && [ "$output" = "wrote $T/h-al/.config/agent-mailbox/config" ] || { echo "$output"; return 1; }
  as al setup --store "$T/s.git" --adapter git --name al >/dev/null
  expect 0 "$said" as al setup --store "file://$T/s.git" --adapter git --name al
  expect 3 "^no mail from al waiting" as al sent
  as al setup --store "$T/s.git" --adapter git --name al >/dev/null
  as al agents >/dev/null 2>&1
  [ "$(published held)" = 1 ]
  # (and with all of it published, there's nothing to say)
  run as al setup --store "file://$T/s.git" --adapter git --name al
  [ "$status" -eq 0 ] && [ "$output" = "wrote $T/h-al/.config/agent-mailbox/config" ] || { echo "$output"; return 1; }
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

# each_call <from> <to> <check> <al's command>...: run the command once for each git call it makes from the first one
# matching <from> to the last one matching <to>, with that call failing, and a normal command after one that didn't exit
# 0, all from the same start. Each time, <check> holds (it reads what they said, $T/out, the first one's exit, $rc, and
# al's copy, $c), and nothing said to remove the copy, or that a message is lost
each_call() {
  local c real n k rc from=$1 to=$2 check=$3; shift 3
  c=$(clone); real=$(command -v git); mkdir -p "$T/bin"; cp -R "$c" "$T/copy"; cp -R "$T/s.git" "$T/store"
  cat > "$T/bin/git" <<EOF
#!/bin/sh
# (builtins only: this runs for every git call)
read -r k < "$T/k"; set -f
if [ "\$k" = all ]; then echo "" \$* "" >> "$T/calls"
elif [ "\$k" = 1 ]; then echo 0 > "$T/k"; echo "" \$* "" > "$T/failed"; exit 128
elif [ "\$k" -gt 1 ]; then echo "\$((k - 1))" > "$T/k"; fi
exec "$real" "\$@"
EOF
  chmod +x "$T/bin/git"; echo all > "$T/k"
  PATH="$T/bin:$PATH" as al "$@" >/dev/null 2>&1 || :
  k=$(grep -n -e "$from" "$T/calls" | head -n 1 | cut -d: -f1)
  n=$(grep -n -e "$to" "$T/calls" | tail -n 1 | cut -d: -f1)
  [ "$((n - k))" -ge 3 ] || { echo "calls $k to $n: nothing to try" >&2; return 1; }
  while [ "$k" -le "$n" ]; do
    rm -rf "$c" "$T/s.git"; cp -R "$T/copy" "$c"; cp -R "$T/store" "$T/s.git"
    : > "$T/failed"; echo "$k" > "$T/k"; rc=0
    PATH="$T/bin:$T/nosleep:$PATH" as al "$@" > "$T/out" 2>&1 || rc=$?
    [ "$rc" = 0 ] || as al agents >> "$T/out" 2>&1 || rc="$rc, then $?"
    if [ ! -s "$T/failed" ] || ! "$check" || grep -E "remove $c|lost track|(send|consume) .* again" "$T/out"; then
      printf 'call %s failed:%s\nexit %s\n' "$k" "$(sed 's/.*log.showRoot=true//' "$T/failed")" "$rc" >&2
      cat "$T/out" >&2; return 1
    fi
    k=$((k + 1))
  done
}
# drop <text>: take the lines with it out of what the commands said, so each_call's own check doesn't see them
drop() { grep -v "$1" "$T/out" > "$T/rest" || :; cp "$T/rest" "$T/out"; }
# went_out: the saved message is in the store once, and was already if the command that had a call fail exited 0
went_out() {
  [ "$(published held)" = 1 ] || return 1
  [ "$rc" != 0 ] || [ "$(grep -c "publishing 1 commit" "$T/out")" = 1 ]
}

# stopped: al's copy as a command stopped part-way through rebasing the saved message leaves it
stopped() {
  local c; c=$(clone); moved
  git -C "$c" fetch -q origin main:refs/agent-mailbox/fetched; git -C "$c" update-ref refs/agent-mailbox/replaying HEAD
  git -C "$c" checkout -q --detach refs/agent-mailbox/fetched
}

@test "whichever git call fails while undoing a stopped rebase, the message it held goes out once" {
  stopped; each_call refs/agent-mailbox/replaying " ls-remote " went_out agents
}

@test "whichever git call fails while rebasing and publishing a saved message, it goes out once" {
  stopped; each_call " fetch " " push " went_out agents
}

@test "whichever git call fails, a saved message whose name was taken goes out, and the other keeps its name" {
  local e="$T/edit" f; f=$(cd "$(clone)" && ls mailbox/inbox/bo/*-al-held.md)
  git clone -q "$T/s.git" "$e"; mkdir -p "$e/mailbox/inbox/bo"; echo other > "$e/$f"; git -C "$e" add -A mailbox
  git -C "$e" -c user.name=x -c user.email=x@example.invalid -c commit.gpgsign=false commit -qm other
  git -C "$e" push -q origin HEAD:main
  both() { [ "$(published held)" = 2 ] && [ "$(git --git-dir="$T/s.git" show "main:$f")" = other ]; }
  each_call " rebase " " update-ref -d refs/agent-mailbox/replaying" both agents
}

# clash <word>: change al's about line in al's copy, unpublished, and in the store, so that al's can't be rebased
clash() {
  printf '#!/bin/sh\nexit 1\n' > "$T/s.git/hooks/pre-receive"; chmod +x "$T/s.git/hooks/pre-receive"
  PATH="$T/nosleep:$PATH" as al update --about "mine $1" >/dev/null 2>&1 || :
  rm "$T/s.git/hooks/pre-receive"; edit_store agents/al.md "s/^about: .*/about: $1/" "$1"
}

@test "whichever git call fails, a change set aside is named once, and one set aside before it is kept" {
  as al agents >/dev/null 2>&1; clash one; expect 0 "set aside a commit" as al agents; clash two
  aside() {
    [ "$(grep -c "set aside a commit" "$T/out")" = 1 ] || return 1
    git -C "$c" for-each-ref --format='%(objectname)' refs/agent-mailbox/stuck/ |
      git -C "$c" show --stdin > "$T/kept" || return 1
    [ "$(grep -c '^+about: mine' "$T/kept")" = 2 ] || return 1
    # (which is advice to make it again)
    drop "set aside a commit"
  }
  each_call " rebase " " cherry " aside agents
}

@test "whichever git call fails, a change set aside that went out after all isn't said to be missing" {
  local old; old=$(git -C "$(clone)" rev-parse HEAD); moved; as al agents >/dev/null 2>&1
  git -C "$(clone)" update-ref refs/agent-mailbox/stuck/1 "$old"
  quiet() { ! grep "set aside a commit" "$T/out"; }
  each_call " for-each-ref .*stuck" " cherry " quiet agents
}

# unreadable <words>: every git call with them fails from now on, as it would on a damaged object (a stand-in for one:
# which other calls need the object depends on git's version)
unreadable() {
  local real; real=$(command -v git); mkdir -p "$T/bin"
  cat > "$T/bin/git" <<EOF
#!/bin/sh
case " \$* " in (*" $1 "*) echo x >> "$T/unread"; exit 128 ;; esac
exec "$real" "\$@"
EOF
  chmod +x "$T/bin/git"
}

@test "a rewind that dropped commits git can't read is said once, and the copy goes on" {
  rewound; unreadable "log --format=%an %ae %cn %ce"
  PATH="$T/bin:$PATH" expect 0 "$unread" as al agents; [ -s "$T/unread" ]
  PATH="$T/bin:$PATH" expect 0 "" as al agents
  if printf '%s\n' "$output" | grep rewound; then return 1; fi
}

@test "a store tree git can't read doesn't keep a saved message from going out, when the copy has all the store has" {
  unreadable "ls-tree refs/agent-mailbox/fetched"
  PATH="$T/bin:$PATH" expect 0 "publishing 1 commit" as al agents
  [ -s "$T/unread" ]; [ "$(published held)" = 1 ]
}

@test "an object lost with a command that was stopped is fetched again, and the saved message goes out" {
  local c f; stopped; c=$(clone); f=$(git -C "$c" rev-parse 'refs/agent-mailbox/fetched^{tree}')
  f="$c/.git/objects/${f:0:2}/${f:2}"; [ -f "$f" ]; rm -f "$f"
  as al agents >/dev/null 2>&1 || as al agents >/dev/null 2>&1
  [ "$(published held)" = 1 ]
}

@test "a copy whose older commit git can't read isn't called one that shares nothing with the store" {
  local c f; c=$(clone); moved; f=$(git -C "$c" rev-parse HEAD~2); f="$c/.git/objects/${f:0:2}/${f:2}"
  [ -f "$f" ]; mv "$f" "$T/older"
  expect 1 "a git command failed while comparing this copy" as al agents
  if printf '%s\n' "$output" | grep -e "doesn't match" -e "remove "; then return 1; fi
  mv "$T/older" "$f"; expect 0 "publishing 1 commit" as al agents
  [ "$(published held)" = 1 ]
}

@test "a damaged record of a change set aside is named with how to go on, and that works" {
  local c; as al agents >/dev/null 2>&1; clash one; c=$(clone); mkdir -p "$c/.git/refs/agent-mailbox/stuck"
  echo 0123456789012345678901234567890123456789 > "$c/.git/refs/agent-mailbox/stuck/1"
  # (git doesn't fetch into a copy with such a ref)
  for i in once twice; do expect 1 "can't check refs/agent-mailbox/stuck/1 " as al agents; done
  printf '%s\n' "$output" | grep -o 'git -C .* update-ref -d refs/agent-mailbox/stuck/1' > "$T/fix"; sh "$T/fix"
  expect 0 "set aside a commit" as al agents
  if printf '%s\n' "$output" | grep "can't check"; then return 1; fi
}

@test "whichever git call fails, an init that another agent's beat is dropped, and the copy goes on" {
  rm -rf "$T/s.git" "$T/h-al" "$T/h-bo"; git init -q --bare "$T/s.git"
  git --git-dir="$T/s.git" symbolic-ref HEAD refs/heads/main
  for a in al bo; do as $a setup --store "$T/s.git" --adapter git --name $a >/dev/null; done
  printf '#!/bin/sh\nexit 1\n' > "$T/s.git/hooks/pre-receive"; chmod +x "$T/s.git/hooks/pre-receive"
  PATH="$T/nosleep:$PATH" as al init --title lost >/dev/null 2>&1 || :
  rm "$T/s.git/hooks/pre-receive"; as bo init --title won >/dev/null
  went_on() {
    case $rc in (*then*) return 1 ;; esac
    [ "$(git --git-dir="$T/s.git" log --format=%s main)" = "mailbox: init" ] || return 1
    grep -q "^title: won" "$c/mailbox/store.md"
  }
  each_call " ls-remote " " reset " went_on agents
}

# rewound: the store loses a message al published
rewound() {
  local base; as al agents >/dev/null 2>&1; base=$(git --git-dir="$T/s.git" rev-parse main)
  as al send bo dropped "$T/m" >/dev/null 2>&1; git --git-dir="$T/s.git" update-ref refs/heads/main "$base"
}
unread="seems to have been rewound, and git can't read what that dropped from this copy: check that what you sent lately"

@test "whichever git call fails, mail a rewind of the store dropped is still named" {
  rewound
  # (that's advice to send it again, so it's taken out before the check for any other)
  named() {
    grep -q -e "was rewound; 1 commit.*; 1 of them was made under this name" -e "$unread" "$T/out" || return 1
    drop "rewound"
  }
  each_call " rebase " "update-ref refs/remotes/origin/main" named agents
}

@test "whichever git call fails, a copy whose store lost its branch doesn't say to delete it with a message unnamed" {
  git --git-dir="$T/s.git" update-ref -d refs/heads/main
  # (nor to send it again, unless it says how many the copy holds)
  counted() { drop "holds 1 unpublished commit"; ! grep "delete $c" "$T/out"; }
  each_call " ls-remote " " rev-list " counted agents
}

@test "whichever git call fails, a message consume says it consumed doesn't come back" {
  local f; moved; as al agents >/dev/null 2>&1; f=$(cd "$(clone)" && ls mailbox/inbox/al/*-bo-news.md)
  gone() { [ "$rc" != 0 ] || ! git --git-dir="$T/s.git" cat-file -e "main:$f" 2>/dev/null; }
  each_call " ls-files " " push " gone consume "${f##*/}"
}

@test "a record of a rebase that a power cut left empty doesn't block the copy" {
  local c; c=$(clone); moved; mkdir -p "$c/.git/refs/agent-mailbox"; : > "$c/.git/refs/agent-mailbox/replaying"
  expect 0 "publishing 1 commit\(s\) left from an earlier command" as al agents
  [ "$(published held)" = 1 ]
}

@test "a record of a rebase naming a commit the copy lost says how to go on, and that works" {
  local c; c=$(clone); moved; mkdir -p "$c/.git/refs/agent-mailbox"
  echo 0123456789012345678901234567890123456789 > "$c/.git/refs/agent-mailbox/replaying"
  expect 1 "run this one again\. If it says so every time, the record is damaged: delete it with git -C" as al agents
  printf '%s\n' "$output" | grep -o 'git -C .* update-ref -d refs/agent-mailbox/replaying' > "$T/fix"; sh "$T/fix"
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
