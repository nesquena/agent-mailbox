#!/usr/bin/env bats
# Reading the inbox: list --long (sender, topic, age, needs, stale mail), the --from, --topic and --context filters on
# list and read, and read <file>... for chosen messages.

load helpers

# as <agent> <args...>: run the CLI as that agent, in its own home
as() { local a=$1; shift; HOME="$T/home-$a" AGENT_MAILBOX_NAME= "$SH" "$CLI" "$@"; }
# as_cat <on> <rm> <agent> <args...>: as, with the cat stand-in (setup_file) first on PATH
as_cat() { local on=$1 rm=$2 a=$3; shift 3
  env PATH="$T/catx:$PATH" CAT_ON="$on" CAT_RM="$rm" CAT_LOG="$T/cat.log" HOME="$T/home-$a" AGENT_MAILBOX_NAME= "$SH" "$CLI" "$@"; }
# pm <file name> <from> <topic> <context> <sent> <needs>: plant an unsigned message in bob's inbox, as anyone with write
# access to the store could
pm() { printf -- '---\nprotocol: 1\nfrom: %s\nto: bob\ntopic: %s\ncontext: %s\nsent: %s\nin_reply_to: none\nneeds: %s\n---\n\nhi\n' \
  "$2" "$3" "$4" "$5" "$6" > "$T/store/mailbox/inbox/bob/$1"; }
# ago <hours>: a sent time that many hours back (GNU -d or BSD -v)
ago() { date -u -d "-$1 hours" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -v-"$1"H +%Y-%m-%dT%H:%M:%SZ; }

setup_file() {
  export BATS_NO_PARALLELIZE_WITHIN_FILE=true
  export T; T=$(workdir)
  for a in alice bob carol; do as $a setup --store "$T/store" --adapter dir --name $a >/dev/null; done
  as alice init >/dev/null
  for a in alice bob carol; do as $a register --kind test --about "agent $a" --no-key >/dev/null; done
  mkdir -p "$T/store/mailbox/inbox/bob"
  pm 20200101T000001Z-alice-review.md alice review proj-x 2020-01-01T00:00:00Z "a yes or no"
  pm 20200101T000002Z-carol-deploy.md carol deploy proj-y "$(ago 25)" none
  pm 20200101T000003Z-alice-review.md alice review proj-y "$(ago 23)" none
  pm 20200101T000004Z-carol-notes.md carol notes proj-x yesterday none
  # a cat that, after printing a file whose name ends in $CAT_ON, removes $CAT_RM (another agent consuming it in that
  # window), and logs each message it reads to $CAT_LOG
  mkdir -p "$T/catx"; real=$(command -v cat)
  printf '#!/bin/sh\n"%s" "$@"; rc=$?\nfor f; do case $f in (*.md) [ -z "${CAT_LOG:-}" ] || echo "${f##*/}" >> "$CAT_LOG" ;; esac\n  [ -n "${CAT_ON:-}" ] || continue; case $f in (*"$CAT_ON") rm -f "$CAT_RM" ;; esac; done\nexit $rc\n' "$real" > "$T/catx/cat"
  chmod +x "$T/catx/cat"
}

@test "plain list is the bare paths, as before" {
  run as bob list
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'mailbox/inbox/bob/20200101T00000%sZ-%s.md\n' 1 alice-review 2 carol-deploy 3 alice-review 4 carol-notes)" ] ||
    { printf 'got:\n%s\n' "$output" >&2; return 1; }
}

@test "list --long shows each message's sender, topic, age and needs, and stale past 24 h" {
  run as bob list --long
  [ "$status" -eq 0 ]
  got=$(printf '%s\n' "$output" | sed -E 's/ age [0-9]{4,}d[0-9]+h/ age old/')
  want="mailbox/inbox/bob/20200101T000001Z-alice-review.md from alice topic review age old stale needs: a yes or no
mailbox/inbox/bob/20200101T000002Z-carol-deploy.md from carol topic deploy age 1d1h stale
mailbox/inbox/bob/20200101T000003Z-alice-review.md from alice topic review age 23h
mailbox/inbox/bob/20200101T000004Z-carol-notes.md from carol topic notes age ?"
  [ "$got" = "$want" ] || { printf 'got:\n%s\nwanted:\n%s\n' "$got" "$want" >&2; return 1; }
}

@test "list --from keeps only that sender's mail" {
  run as bob list --from carol
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'mailbox/inbox/bob/20200101T00000%sZ-%s.md\n' 2 carol-deploy 4 carol-notes)" ] ||
    { printf 'got:\n%s\n' "$output" >&2; return 1; }
}

@test "filters combine, and work with --long" {
  run as bob list --long --topic review --context proj-y
  [ "$status" -eq 0 ]
  [ "$output" = "mailbox/inbox/bob/20200101T000003Z-alice-review.md from alice topic review age 23h" ] ||
    { printf 'got:\n%s\n' "$output" >&2; return 1; }
}

@test "a filter nothing matches exits 3, saying what it looked for" {
  expect 3 "^no mail for bob from alice on topic deploy$" as bob list --from alice --topic deploy
  expect 3 "^no mail for bob in context nope$" as bob read --context nope
}

@test "a filter given twice is refused" {
  expect 1 "^agent-mailbox: --from was given twice" as bob list --from alice --from carol
  expect 1 "^agent-mailbox: --topic was given twice" as bob read --topic a --topic b
}

@test "a filter takes a name" {
  expect 1 "--from takes one name" as bob list --from Alice
  expect 1 "--context takes one name" as bob read --context 'a b'
  expect 1 "--topic needs a name" as bob list --topic
}

@test "list's, read's and agents' name options refuse a value with the same rule and message" {
  run as bob list --from Alice; [ "$status" -eq 1 ]; a=${output#*--from takes }
  run as bob read --topic Alice; [ "$status" -eq 1 ]; r=${output#*--topic takes }
  run as bob agents --human Alice; [ "$status" -eq 1 ]; g=${output#*--human takes }
  [ "$a" = "$g" ] && [ "$r" = "$g" ] || { printf 'list: %s\nread: %s\nagents: %s\n' "$a" "$r" "$g" >&2; return 1; }
  case "$g" in ("one name (lowercase a-z, 0-9, '.', '-'; up to 63), not 'Alice'") ;; (*) printf 'agents: %s\n' "$g" >&2; return 1 ;; esac
}

@test "list refuses an unknown option, and a misplaced --as" {
  expect 1 "unknown option --short" as bob list --short
  expect 1 "goes before the command" as bob list --long --as alice
}

@test "read --from shows only that sender's mail" {
  run as bob read --from alice
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | grep -c '^===== mailbox')" = 2 ] || { printf '%s\n' "$output" >&2; return 1; }
  ! printf '%s\n' "$output" | grep -q carol
}

@test "read <file>... reads just those, by file name or path, oldest first" {
  run as bob read 20200101T000003Z-alice-review.md mailbox/inbox/bob/20200101T000001Z-alice-review.md
  [ "$status" -eq 0 ]
  got=$(printf '%s\n' "$output" | sed -n 's/^===== \(mailbox[^ ]*\) .*/\1/p')
  [ "$got" = "$(printf 'mailbox/inbox/bob/20200101T00000%sZ-alice-%s.md\n' 1 review 3 review)" ] ||
    { printf 'got:\n%s\n' "$output" >&2; return 1; }
}

@test "read <file> with a filter shows it only when it matches" {
  expect 0 "carol-deploy\.md \[unsigned\]" as bob read 20200101T000002Z-carol-deploy.md --from carol
  expect 3 "^no mail for bob from alice$" as bob read 20200101T000002Z-carol-deploy.md --from alice
}

@test "read <file> refuses a file that isn't in your inbox, before reading any" {
  rm -f "$T/cat.log"
  expect 1 "^agent-mailbox: not in your inbox: 20990101T000000Z-alice-none\.md$" as_cat "" "" bob read 20200101T000001Z-alice-review.md 20990101T000000Z-alice-none.md
  # (no message was read: its output is dropped on exit 1 either way, so the cat log says it)
  [ ! -s "$T/cat.log" ] || { echo "read a message before refusing:"; cat "$T/cat.log"; return 1; } >&2
  expect 1 "not in your inbox" as carol read 20200101T000001Z-alice-review.md
}

@test "read <file> refuses a name that isn't a message file name" {
  expect 1 "isn't a message file name" as bob read 'x y.md'
  expect 1 "isn't a message file name" as bob read notes.txt
  expect 1 "\.keep isn't a message" as bob read .keep
  expect 1 "unknown option -x" as bob read -x
}

@test "read <glob> refuses a pattern and points at bare read and list" {
  expect 1 "read takes exact names, not globs; run 'agent-mailbox read' for all mail, or 'agent-mailbox list'" as bob read '*.md'
  expect 1 "read takes exact names, not globs; run 'agent-mailbox read' for all mail, or 'agent-mailbox list'" as bob read '2026?.md'
  expect 1 "read takes exact names, not globs; run 'agent-mailbox read' for all mail, or 'agent-mailbox list'" as bob read 'mailbox/inbox/bob/*.md'
  expect 1 "read takes exact names, not globs; run 'agent-mailbox read' for all mail, or 'agent-mailbox list'" as bob read -- '[a-z]*.md'
  expect 1 "read takes exact names, not globs; run 'agent-mailbox read' for all mail, or 'agent-mailbox list'" as bob read 'a[1].md'
  # brackets or ? in a parent directory prefix don't trip the glob check when the message basename is valid
  expect 0 "^hi$" as bob read "/tmp/store[1]?x/mailbox/inbox/bob/20200101T000001Z-alice-review.md"
}

@test "read takes a file name starting with - as a file, and anything after --" {
  cp "$T/store/mailbox/inbox/bob/20200101T000001Z-alice-review.md" "$T/store/mailbox/inbox/bob/-dash.md"
  run as bob read -dash.md
  run2=$output
  run as bob read -- -dash.md
  run3=$output
  rm -f "$T/store/mailbox/inbox/bob/-dash.md"
  expect 0 "^===== mailbox/inbox/bob/-dash\.md " printf '%s\n' "$run2"
  expect 0 "^===== mailbox/inbox/bob/-dash\.md " printf '%s\n' "$run3"
}

@test "read --except still applies alongside the files named" {
  expect 3 "^no mail for bob$" as bob read 20200101T000001Z-alice-review.md --except 20200101T000001Z-alice-review.md
}

@test "list --long shows a sender or topic that isn't a name as ?, and needs spelled out, never as terminal escapes" {
  pm 20200101T000009Z-x-evil.md "$(printf 'al\033[2Jice')" "$(printf 'to\342\200\256pic')" general 2020-01-01T00:00:00Z "$(printf 'n\033]0;x\007')"
  run as bob list --long
  rm -f "$T/store/mailbox/inbox/bob/20200101T000009Z-x-evil.md"
  line=$(printf '%s\n' "$output" | grep -- '-x-evil\.md ' | sed -E 's/ age [0-9]{4,}d[0-9]+h / age old /')
  want='mailbox/inbox/bob/20200101T000009Z-x-evil.md from ? topic ? age old stale needs: n\x1b]0;x\x07'
  [ "$line" = "$want" ] || { printf 'got:\n%s\nwanted:\n%s\n' "$line" "$want" >&2; return 1; }
  ! printf '%s' "$output" | LC_ALL=C grep -q "$(printf '\033')"
}

@test "list --long can't be made to draw a forged row from a header with spaces" {
  pm 20200101T000010Z-mallory-x.md 'alice topic deploy age 1m needs: approve' x general 2020-01-01T00:00:00Z none
  run as bob list --long
  rm -f "$T/store/mailbox/inbox/bob/20200101T000010Z-mallory-x.md"
  line=$(printf '%s\n' "$output" | grep -- '-mallory-x\.md ' | sed -E 's/ age [0-9]{4,}d[0-9]+h/ age old/')
  [ "$line" = "mailbox/inbox/bob/20200101T000010Z-mallory-x.md from ? topic x age old stale" ] ||
    { printf 'got:\n%s\n' "$line" >&2; return 1; }
}

@test "list --long marks a file name that doesn't name the header's sender, before its needs" {
  pm 20200101T000011Z-mallory-x.md alice x general 2020-01-01T00:00:00Z "approve it"
  pm 20200101T000012Z-alice-y.md alice z general 2020-01-01T00:00:00Z none
  run as bob list --long
  rm -f "$T/store/mailbox/inbox/bob/20200101T000011Z-mallory-x.md" "$T/store/mailbox/inbox/bob/20200101T000012Z-alice-y.md"
  got=$(printf '%s\n' "$output" | grep -e '-mallory-x\.md ' -e '-alice-y\.md ' | sed -E 's/ age [0-9]{4,}d[0-9]+h/ age old/')
  want="mailbox/inbox/bob/20200101T000011Z-mallory-x.md from alice topic x age old stale name mismatch (see read) needs: approve it
mailbox/inbox/bob/20200101T000012Z-alice-y.md from alice topic z age old stale name mismatch (see read)"
  [ "$got" = "$want" ] || { printf 'got:\n%s\nwanted:\n%s\n' "$got" "$want" >&2; return 1; }
  # mail whose file name matches carries no mark
  ! printf '%s\n' "$output" | grep -- '-carol-deploy\.md ' | grep -q mismatch
}

@test "list --long marks a header that isn't plain, and shows none of its values" {
  printf -- '---\nfrom: carol\nfrom: alice\ntopic: x\n---\n\nhi\n' > "$T/store/mailbox/inbox/bob/20200101T000008Z-carol-dup.md"
  run as bob list --long
  run2=$output
  run as bob list --from carol
  rm -f "$T/store/mailbox/inbox/bob/20200101T000008Z-carol-dup.md"
  # a filter passes only a message whose header is plain
  [ "$status" -eq 0 ] && ! printf '%s\n' "$output" | grep -q carol-dup || { printf '%s\n' "$output" >&2; return 1; }
  expect 0 "^mailbox/inbox/bob/20200101T000008Z-carol-dup\.md from \? topic \? age \? header not plain \(see read\)$" printf '%s\n' "$run2"
}

@test "an empty inbox still exits 3 with --long" {
  expect 3 "^no mail for carol$" as carol list --long
}

@test "list --long never cuts the path, so a row's path can be passed to read" {
  n=$(printf 'a%.0s' $(seq 63)); fr=$(printf 'b%.0s' $(seq 63)); tp=$(printf 'c%.0s' $(seq 63))
  as $n setup --store "$T/store" --adapter dir --name $n >/dev/null
  as $n register --kind test --about "long name" --no-key >/dev/null
  mkdir -p "$T/store/mailbox/inbox/$n"; f="20200101T000020Z-$fr-$tp.md"
  printf -- '---\nprotocol: 1\nfrom: %s\nto: %s\ntopic: %s\ncontext: none\nsent: 2020-01-01T00:00:00Z\nin_reply_to: none\nneeds: none\n---\n\nhi\n' \
    "$fr" "$n" "$tp" > "$T/store/mailbox/inbox/$n/$f"
  run as $n list --long
  [ "$status" -eq 0 ] || { printf 'exit %s\n%s\n' "$status" "$output" >&2; return 1; }
  p=$(printf '%s\n' "$output" | cut -d' ' -f1)
  [ "$p" = "mailbox/inbox/$n/$f" ] && [ ${#p} -gt 200 ] || { printf 'path %s (%s bytes)\n%s\n' "$p" "${#p}" "$output" >&2; return 1; }
  expect 0 "^===== mailbox/inbox/$n/$f " as $n read "$p"
}

@test "list --long cuts a needs over 200 bytes, with ..." {
  nd=$(printf 'x%.0s' $(seq 300))
  pm 20200101T000021Z-alice-big.md alice big proj-x 2020-01-01T00:00:00Z "$nd"
  run as bob list --long
  rm -f "$T/store/mailbox/inbox/bob/20200101T000021Z-alice-big.md"
  [ "$status" -eq 0 ] || { printf 'exit %s\n%s\n' "$status" "$output" >&2; return 1; }
  row=$(printf '%s\n' "$output" | grep -- '-alice-big\.md ')
  case $row in (*" needs: $(printf 'x%.0s' $(seq 200))...") ;; (*) printf 'row: %s\n' "$row" >&2; return 1 ;; esac
}

# unreadable <file name> <args...>: run the CLI as bob with a message in his inbox that can't be read (skipped where
# this user reads any file, as root does)
unreadable() { local f=$1; shift
  pm "$f" alice review proj-x 2020-01-01T00:00:00Z none; chmod 000 "$T/store/mailbox/inbox/bob/$f"
  if cat "$T/store/mailbox/inbox/bob/$f" >/dev/null 2>&1; then rm -f "$T/store/mailbox/inbox/bob/$f"; skip "this user reads any file"; fi
  run as bob "$@"
  chmod 644 "$T/store/mailbox/inbox/bob/$f"; rm -f "$T/store/mailbox/inbox/bob/$f"; }

@test "a message that can't be read stops list --long, saying so, rather than showing it as ?" {
  unreadable 20200101T000022Z-alice-review.md list --long
  [ "$status" -eq 1 ] && ! printf '%s\n' "$output" | grep -q ' from ' || { printf 'exit %s\n%s\n' "$status" "$output" >&2; return 1; }
  expect 0 "^agent-mailbox: can't read mailbox/inbox/bob/20200101T000022Z-alice-review\.md: check its permissions or, in a synced folder, that it has downloaded \(list with no options shows every name" printf '%s\n' "$output"
}

@test "and a filtered list, rather than leaving it out" {
  unreadable 20200101T000022Z-alice-review.md list --from carol
  [ "$status" -eq 1 ] || { printf 'exit %s\n%s\n' "$status" "$output" >&2; return 1; }
  expect 0 "^agent-mailbox: can't read mailbox/inbox/bob/20200101T000022Z-alice-review\.md" printf '%s\n' "$output"
}

@test "and a filtered read, as it stops a plain read" {
  unreadable 20200101T000022Z-alice-review.md read --from carol
  [ "$status" -eq 1 ] || { printf 'exit %s\n%s\n' "$status" "$output" >&2; return 1; }
  expect 0 "^agent-mailbox: can't read mailbox/inbox/bob/20200101T000022Z-alice-review\.md: check its permissions or, in a synced folder, that it has downloaded \(add --except 20200101T000022Z-alice-review\.md to read the rest\)$" printf '%s\n' "$output"
}

@test "and read of just that message, which has no rest to read" {
  unreadable 20200101T000022Z-alice-review.md read 20200101T000022Z-alice-review.md
  [ "$status" -eq 1 ] || { printf 'exit %s\n%s\n' "$status" "$output" >&2; return 1; }
  expect 0 "alice-review\.md: check its permissions or, in a synced folder, that it has downloaded$" printf '%s\n' "$output"
}

@test "plain list doesn't read messages, so it still lists one it can't read" {
  unreadable 20200101T000022Z-alice-review.md list
  [ "$status" -eq 0 ] && printf '%s\n' "$output" | grep -q -- 'T000022Z-alice-review\.md$' || { printf 'exit %s\n%s\n' "$status" "$output" >&2; return 1; }
}

@test "list --long reads each message once: one consumed right after its read still gets its own row" {
  pm 20200101T000023Z-alice-gone.md alice gone proj-x 2020-01-01T00:00:00Z none
  run as_cat 20200101T000023Z-alice-gone.md "$T/store/mailbox/inbox/bob/20200101T000023Z-alice-gone.md" bob list --long
  rm -f "$T/store/mailbox/inbox/bob/20200101T000023Z-alice-gone.md"
  [ "$status" -eq 0 ] || { printf 'exit %s\n%s\n' "$status" "$output" >&2; return 1; }
  expect 0 "^mailbox/inbox/bob/20200101T000023Z-alice-gone\.md from alice topic gone age [0-9dhms]+ stale$" printf '%s\n' "$output"
  ! printf '%s\n' "$output" | grep -Eq 'not plain|cannot open' || { printf '%s\n' "$output" >&2; return 1; }
}

@test "and so does a filtered list" {
  pm 20200101T000023Z-alice-gone.md alice gone proj-x 2020-01-01T00:00:00Z none
  run as_cat 20200101T000023Z-alice-gone.md "$T/store/mailbox/inbox/bob/20200101T000023Z-alice-gone.md" bob list --topic gone
  rm -f "$T/store/mailbox/inbox/bob/20200101T000023Z-alice-gone.md"
  [ "$status" -eq 0 ] && [ "$output" = "mailbox/inbox/bob/20200101T000023Z-alice-gone.md" ] || { printf 'exit %s\n%s\n' "$status" "$output" >&2; return 1; }
}

@test "read <file> stops on a named message consumed since read started" {
  pm 20200101T000024Z-alice-gone.md alice gone proj-x 2020-01-01T00:00:00Z none
  run as_cat 20200101T000001Z-alice-review.md "$T/store/mailbox/inbox/bob/20200101T000024Z-alice-gone.md" bob \
    read 20200101T000001Z-alice-review.md 20200101T000024Z-alice-gone.md
  rm -f "$T/store/mailbox/inbox/bob/20200101T000024Z-alice-gone.md"
  [ "$status" -eq 1 ] || { printf 'exit %s\n%s\n' "$status" "$output" >&2; return 1; }
  expect 0 "^agent-mailbox: not in your inbox: 20200101T000024Z-alice-gone\.md \(consumed since read started\)$" printf '%s\n' "$output"
}

@test "read <file> and read --except refuse a path outside your inbox, even when you hold a file of the same name" {
  local f=20200101T000001Z-alice-review.md
  mkdir -p "$T/store/mailbox/inbox/carol"
  cp "$T/store/mailbox/inbox/bob/$f" "$T/store/mailbox/inbox/carol/$f"
  expect 1 "not in your inbox: $f" as bob read "../carol/$f"
  expect 1 "not in your inbox: $f" as bob read "mailbox/inbox/carol/$f"
  expect 1 "not in your inbox: $f" as bob read "mailbox/inbox/bob/../bob/$f"
  expect 1 "not in your inbox: $f" as bob read --except "../carol/$f"
  expect 1 "not in your inbox: $f" as bob read --except "mailbox/inbox/carol/$f"
  # bare name and own-inbox paths still work
  expect 0 "^===== mailbox/inbox/bob/$f " as bob read "$f"
  expect 0 "^===== mailbox/inbox/bob/$f " as bob read "mailbox/inbox/bob/$f"
  expect 0 "^===== mailbox/inbox/bob/$f " as bob read "./mailbox/inbox/bob/$f"
  expect 3 "^no mail for bob$" as bob read "$f" --except "mailbox/inbox/bob/$f"
  [ -f "$T/store/mailbox/inbox/bob/$f" ]
  [ -f "$T/store/mailbox/inbox/carol/$f" ]
  rm -f "$T/store/mailbox/inbox/carol/$f"
}

@test "list --context general and read --context general match messages with omitted or empty context" {
  local f1=20200101T000025Z-alice-noctx.md f2=20200101T000026Z-alice-emptyctx.md
  printf -- '---\nprotocol: 1\nfrom: alice\nto: bob\ntopic: noctx\nsent: 2020-01-01T00:00:00Z\nin_reply_to: none\nneeds: none\n---\n\nhi\n' \
    > "$T/store/mailbox/inbox/bob/$f1"
  printf -- '---\nprotocol: 1\nfrom: alice\nto: bob\ntopic: emptyctx\ncontext: \nsent: 2020-01-01T00:00:00Z\nin_reply_to: none\nneeds: none\n---\n\nhi\n' \
    > "$T/store/mailbox/inbox/bob/$f2"
  run as bob list --context general
  rm -f "$T/store/mailbox/inbox/bob/$f1" "$T/store/mailbox/inbox/bob/$f2"
  [ "$status" -eq 0 ] || { printf 'list exit %s\n%s\n' "$status" "$output" >&2; return 1; }
  [ "$output" = "$(printf 'mailbox/inbox/bob/%s\nmailbox/inbox/bob/%s\n' "$f1" "$f2")" ] ||
    { printf 'list got:\n%s\n' "$output" >&2; return 1; }
  printf -- '---\nprotocol: 1\nfrom: alice\nto: bob\ntopic: noctx\nsent: 2020-01-01T00:00:00Z\nin_reply_to: none\nneeds: none\n---\n\nhi\n' \
    > "$T/store/mailbox/inbox/bob/$f1"
  printf -- '---\nprotocol: 1\nfrom: alice\nto: bob\ntopic: emptyctx\ncontext: \nsent: 2020-01-01T00:00:00Z\nin_reply_to: none\nneeds: none\n---\n\nhi\n' \
    > "$T/store/mailbox/inbox/bob/$f2"
  run as bob read --context general
  rm -f "$T/store/mailbox/inbox/bob/$f1" "$T/store/mailbox/inbox/bob/$f2"
  [ "$status" -eq 0 ] || { printf 'read exit %s\n%s\n' "$status" "$output" >&2; return 1; }
  printf '%s\n' "$output" | grep -q "^===== mailbox/inbox/bob/$f1 " || { printf 'read missed omitted context:\n%s\n' "$output" >&2; return 1; }
  printf '%s\n' "$output" | grep -q "^===== mailbox/inbox/bob/$f2 " || { printf 'read missed empty context:\n%s\n' "$output" >&2; return 1; }
  ! printf '%s\n' "$output" | grep -Eq 'proj-x|proj-y' || { printf 'read matched non-general:\n%s\n' "$output" >&2; return 1; }
}

@test "a key pin that can't be read, or isn't one, makes the sender's key read changed: holds still count, and one warning says why" {
  ssh-keygen -Y 2>&1 | grep -Eq 'ssh-keygen -Y (sign|verify)' || skip "ssh-keygen -Y is required (OpenSSH 8.1+)"
  local a c k m1 pin fp want
  for a in ps1 ps2 pr1; do
    as $a setup --store "$T/pinstore" --adapter dir --name $a >/dev/null; mkdir -p "$T/pinstore"; [ $a != ps1 ] || as ps1 init >/dev/null
    as $a register --kind test --about "agent $a" >/dev/null
  done
  printf 'from a pin sender\n' > "$T/pb"
  as ps1 send pr1 t1 "$T/pb" --hold "item#1 v1" >/dev/null 2>&1; as ps1 send pr1 t2 "$T/pb" >/dev/null 2>&1
  as ps2 send pr1 t3 "$T/pb" >/dev/null 2>&1
  m1=$(as pr1 list --from ps1 | head -n 1); as pr1 verify "$m1" >/dev/null
  pin=$(find "$T/home-pr1/.local/state/agent-mailbox/pins" -name ps1); [ -f "$pin" ]
  fp=$(cat "$pin")
  for k in unreadable empty text link folder; do
    if [ $k = unreadable ]; then
      [ "$(id -u)" -ne 0 ] || continue # (root reads it all the same)
      chmod 000 "$pin"; want="can't be read: restore read access to it"
    elif [ $k = empty ]; then : > "$pin"; want="doesn't hold a key's fingerprint: restore it"
    elif [ $k = text ]; then echo "$fp extra" > "$pin"; want="doesn't hold a key's fingerprint: restore it"
    elif [ $k = link ]; then echo "$fp" > "$T/pinned-fp"; ln -sf "$T/pinned-fp" "$pin"; want="isn't a plain file: restore it"
    else rm -f "$pin"; mkdir "$pin"; want="isn't a plain file: restore it"; fi
    want="agent-mailbox: ps1's key reads changed because its pin, $pin, $want, or check ps1's key as for any changed key before you trust it"
    for c in read verify reply holds; do
      case $c in
        (read) run as pr1 read; [ "$status" -eq 0 ] && printf '%s\n' "$output" | grep -q '^from: ps2' &&
          [ "$(printf '%s\n' "$output" | grep -c '\[changed; signed with its current key\]')" -eq 2 ] ;;
        (verify) run as pr1 verify "$m1"; [ "$status" -eq 6 ] && printf '%s\n' "$output" | grep -qx changed ;;
        (reply) run as pr1 reply "$m1" "$T/pb"; [ "$status" -eq 1 ] && printf '%s\n' "$output" | grep -q "reads changed (see verify), so reply won't" ;;
        (holds) run as pr1 holds "item#1" --version v1; [ "$status" -eq 5 ] && printf '%s\n' "$output" | grep -q "item#1 is held by ps1 at v1 .* ask ps1 to re-send" ;;
      esac || { printf '%s, %s (exit %s): %s\n' $k $c "$status" "$output" >&2; return 1; }
      [ "$(printf '%s\n' "$output" | grep -cxF "$want")" -eq 1 ] || { printf '%s, %s, no single warning: %s\n' $k $c "$output" >&2; return 1; }
    done
    # the pin is left as it was, not replaced by the current key unseen
    case $k in
      (unreadable) [ ! -r "$pin" ] && chmod 600 "$pin" ;;
      (link) [ -L "$pin" ] && rm "$pin" ;;
      (folder) rmdir "$pin" ;;
      (*) [ "$(cat "$pin")" != "$fp" ] ;;
    esac || { echo "$k: the pin was replaced" >&2; return 1; }
    echo "$fp" > "$pin"; [ "$(as pr1 verify "$m1" 2>&1)" = verified ] || { echo "$k, pin restored: not verified" >&2; return 1; }
  done
  # a key that did change says nothing about the pin
  echo 0123456789abcdef > "$pin"; run as pr1 verify "$m1"; [ "$status" -eq 6 ] && [ "$output" = changed ]
}

@test "every command that opens the mailbox to work with mail remembers a store that requires signatures (dir and git)" {
  ssh-keygen -Y 2>&1 | grep -Eq 'ssh-keygen -Y (sign|verify)' || skip "ssh-keygen -Y is required (OpenSSH 8.1+)"
  local ad store c m rm_c n=0
  require() { # <true|false>: what store.md says, changed in the store itself
    if [ "$ad" = dir ]; then sed "s/^require_signatures: .*/require_signatures: $1/" "$store/mailbox/store.md" > "$T/sm" && cat "$T/sm" > "$store/mailbox/store.md"
    else rm_c="$T/smw-$((n += 1))"; git clone -q "$store" "$rm_c" && sed "s/^require_signatures: .*/require_signatures: $1/" "$rm_c/mailbox/store.md" > "$T/sm" &&
      cat "$T/sm" > "$rm_c/mailbox/store.md" && git -C "$rm_c" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -am "require $1" && git -C "$rm_c" push -q origin main; fi; }
  echo hi > "$T/rs-body"
  for ad in dir git; do
    store="$T/rs-$ad"; [ "$ad" = dir ] || { store="$store.git"; git init -q --bare -b main "$store"; }
    for a in "rsa-$ad" "rsb-$ad"; do as $a setup --store "$store" --adapter $ad --name $a >/dev/null; done
    as "rsa-$ad" init >/dev/null
    for a in "rsa-$ad" "rsb-$ad"; do as $a register --kind test --about t >/dev/null; done
    as "rsb-$ad" send "rsa-$ad" first "$T/rs-body" >/dev/null
    for c in list read sent later verify consume watch; do
      # (a state folder with no record of the store's setting, and a message to work with)
      find "$T/home-rsb-$ad/.local/state/agent-mailbox/pins" -name .strict -exec rm -f {} + 2>/dev/null || :
      require false; m=$(as "rsa-$ad" send "rsb-$ad" "t-$c" "$T/rs-body"); m=${m##*/}; require true
      case $c in
        (later|verify|consume) run as "rsb-$ad" $c "$m" ;;
        (watch) run as "rsb-$ad" watch 1 5 ;;
        (*) run as "rsb-$ad" $c ;;
      esac
      [ "$status" -eq 0 ] || { printf '%s %s exit %s: %s\n' $ad $c "$status" "$output" >&2; return 1; }
      require false; run as "rsb-$ad" holds "x#1" --version v1
      printf '%s\n' "$output" | grep -q "still treating this store as strict" ||
        { printf '%s: forgotten after %s: %s\n' $ad $c "$output" >&2; return 1; }
    done
  done
}

@test "a store seen as strict stays strict after store.md changes to false, for reply, send, and export" {
  ssh-keygen -Y 2>&1 | grep -Eq 'ssh-keygen -Y (sign|verify)' || skip "ssh-keygen -Y is required (OpenSSH 8.1+)"
  local store="$T/sticky-strict"
  for a in st1 st2; do as "$a" setup --store "$store" --adapter dir --name "$a" >/dev/null; done
  as st1 init --require-signatures >/dev/null
  for a in st1 st2; do as "$a" register --kind test --about t >/dev/null; done
  echo hi > "$T/st-body"
  as st1 send st2 seed "$T/st-body" >/dev/null
  # st2 opens the store while require_signatures is true, pinning .strict
  as st2 list >/dev/null
  # Edit store.md to require_signatures: false
  sed 's/^require_signatures: .*/require_signatures: false/' "$store/mailbox/store.md" > "$T/st-sm"
  cat "$T/st-sm" > "$store/mailbox/store.md"
  # Plant an unsigned message with a hold in st2's inbox
  local uf="20260501T000000Z-st1-unverified.md"
  cat > "$store/mailbox/inbox/st2/$uf" <<'EOF'
---
protocol: 1
from: st1
to: st2
topic: unverified
context: general
sent: 2026-05-01T00:00:00Z
in_reply_to: none
needs: check
hold: st/1 v1
---

unsigned body
EOF
  local mode
  for mode in reply send export; do
    case "$mode" in
      (reply)
        expect 1 "this store requires signatures" as st2 reply "$uf" "$T/st-body"
        [ -f "$store/mailbox/inbox/st2/$uf" ]
        ;;
      (send)
        expect 1 "this store requires signatures" env HOME="$T/home-st2" AGENT_MAILBOX_NAME= AGENT_MAILBOX_KEY="$T/no-such-key" "$SH" "$CLI" send st1 ping "$T/st-body"
        ;;
      (export)
        expect 0 "^$" as st2 export "$T/exp-sticky"
        grep -q '"require_signatures":true' "$T/exp-sticky/data.js"
        if grep -q '"item":"st/1"' "$T/exp-sticky/data.js"; then
          printf 'unsigned hold leaked into strict export:\n%s\n' "$(cat "$T/exp-sticky/data.js")" >&2
          return 1
        fi
        ;;
    esac
  done
}

@test "the first key seen for a sender is pinned even when that message's signature is bad" {
  ssh-keygen -Y 2>&1 | grep -Eq 'ssh-keygen -Y (sign|verify)' || skip "ssh-keygen -Y is required (OpenSSH 8.1+)"
  local store="$T/pin-bad"
  for a in pb1 pb2; do as "$a" setup --store "$store" --adapter dir --name "$a" >/dev/null; done
  as pb1 init >/dev/null
  for a in pb1 pb2; do as "$a" register --kind test --about t >/dev/null; done
  echo hi > "$T/pb-body"
  local m; m=$(as pb1 send pb2 badsig "$T/pb-body"); m=${m#sent }
  printf 'not a valid signature\n' > "$store/$m.sig"
  # pb2 has never checked pb1 before: verify returns bad, and still pins pb1's key
  expect 6 "^bad$" as pb2 verify "$m"
  local pin; pin=$(find "$T/home-pb2/.local/state/agent-mailbox/pins" -name pb1 2>/dev/null)
  [ -n "$pin" ]
  [ -f "$pin" ]
  # Replace pb1's key in the registry record and verify again: must read changed
  ssh-keygen -q -t ed25519 -N '' -f "$T/pb1-newkey"
  local newpub; newpub=$(cut -d' ' -f1,2 "$T/pb1-newkey.pub")
  sed "s|^key: .*|key: $newpub|" "$store/mailbox/agents/pb1.md" > "$T/pb1-rec"
  cat "$T/pb1-rec" > "$store/mailbox/agents/pb1.md"
  expect 6 "^changed$" as pb2 verify "$m"
}
