#!/usr/bin/env bats
# send and reply say when mail you sent the same agent earlier is stale: still in their inbox after 24 hours.

load helpers

# as <agent> <args...>: run the CLI as that agent, in its own home
as() { local a=$1; shift; HOME="$T/home-$a" AGENT_MAILBOX_NAME= "$SH" "$CLI" "$@"; }
# ago <hours>: a sent time that many hours back (GNU -d or BSD -v)
ago() { date -u -d "-$1 hours" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -v-"$1"H +%Y-%m-%dT%H:%M:%SZ; }
# pm <to> <file's sender> <topic> <from:> <hours ago> [<extra header line>] [<sent:>]: put a message sent that long ago in
# an inbox (its file name's time; its sent: line too, unless given)
pm() { local s; s=$(ago "$5")
  mkdir -p "$T/store/mailbox/inbox/$1"
  printf -- '---\nprotocol: 1\nfrom: %s\nto: %s\ntopic: %s\ncontext: general\nsent: %s\nin_reply_to: none\nneeds: none\n%s---\n\nhi\n' \
    "$4" "$1" "$3" "${7:-$s}" "${6:+$6
}" > "$T/store/mailbox/inbox/$1/$(printf '%s' "$s" | tr -d ':-')-$2-$3.md"; }
# send_as <agent> <args...>: run it with stdout in $T/out and stderr (without the unsigned notice) in $T/err
send_as() { local rc=0; as "$@" > "$T/out" 2> "$T/err.all" < "$T/body.md" || rc=$?
  grep -v 'sending unsigned' "$T/err.all" > "$T/err" || :
  [ "$rc" = 0 ] || { printf 'exit %s\n' "$rc" >&2; cat "$T/err.all" >&2; return 1; }; }
# quiet: the last send said nothing more
quiet() { [ ! -s "$T/err" ] || { cat "$T/err" >&2; return 1; }; }

setup() {
  T=$(workdir)/$BATS_TEST_NUMBER; mkdir -p "$T"
  for a in alice alice-x bob; do as $a setup --store "$T/store" --adapter dir --name $a >/dev/null; done
  as alice init >/dev/null
  for a in alice alice-x bob; do as $a register --kind test --about "agent $a" --no-key >/dev/null; done
  echo hello > "$T/body.md"
}

@test "send says how long your oldest mail to them has waited, once it's over 24 hours, and still sends" {
  pm bob alice one alice 23
  send_as alice send bob new "$T/body.md"
  quiet
  pm bob alice two alice 49
  pm bob alice three alice 30
  send_as alice send bob newer "$T/body.md"
  [ "$(cat "$T/err")" = "agent-mailbox: bob hasn't consumed mail you sent 2d1h ago, so this may wait too ('agent-mailbox sent bob' lists what's waiting)" ] ||
    { cat "$T/err" >&2; return 1; }
  # stdout is the one line, as before, and the message is there
  grep -Eqx 'sent mailbox/inbox/bob/[0-9]{8}T[0-9]{6}Z-alice-newer\.md' "$T/out"
  [ "$(wc -l < "$T/out")" -eq 1 ]
  [ -f "$T/store/$(sed 's/^sent //' "$T/out")" ]
}

@test "send says nothing about another agent's mail, mail to someone else, or mail since consumed" {
  pm bob alice-x one alice-x 49
  pm bob alice two alice-x 49
  pm bob carol three alice 49
  pm alice-x alice four alice 49
  send_as alice send bob new "$T/body.md"
  quiet
  pm bob alice five alice 49
  send_as alice send bob newer "$T/body.md"
  grep -q "mail you sent 2d1h ago" "$T/err"
  rm "$T/store/mailbox/inbox/bob/"*-alice-five.md
  send_as alice send bob newest "$T/body.md"
  quiet
}

@test "a message sent shows no age for (a bad header, no real time, a time ahead) is passed over for the next" {
  pm bob alice bad alice 73 "needs: twice"
  pm bob alice notime alice 74 "" 2020-13-01T00:00:00Z
  pm bob alice ahead alice 75 "" 2999-01-01T00:00:00Z
  pm bob alice zone alice 76 "" 2020-01-01T00:00:00+02:00
  send_as alice send bob new "$T/body.md"
  quiet
  pm bob alice two alice 49
  send_as alice send bob newer "$T/body.md"
  grep -q "mail you sent 2d1h ago" "$T/err"
}

@test "reply says it too" {
  pm bob alice old alice 49
  pm alice bob ask bob 1
  f=$(cd "$T/store/mailbox/inbox/alice" && ls ./*-bob-ask.md)
  send_as alice reply "${f#./}" "$T/body.md"
  grep -q "^agent-mailbox: bob hasn't consumed mail you sent 2d1h ago" "$T/err"
  [ ! -e "$T/store/mailbox/inbox/alice/${f#./}" ]
}

@test "the note never changes how send ends: a reader that stops at the sent line, or a closed stderr or stdout" {
  pm bob alice old alice 49
  for i in 1 2 3; do
    run bash -c 'set -o pipefail; "$@" 2>&1 | grep -q "^sent "' _ env HOME="$T/home-alice" "$SH" "$CLI" send bob "piped$i" "$T/body.md"
    [ "$status" -eq 0 ] || { printf 'exit %s\n' "$status" >&2; return 1; }
  done
  rc=0; as alice send bob noerr "$T/body.md" > "$T/out" 2>&- || rc=$?
  [ "$rc" -eq 0 ] || { printf 'exit %s\n' "$rc" >&2; return 1; }
  grep -q '^sent ' "$T/out"
  # (send says it couldn't print its line, as it did before there was a note)
  rc=0; as alice send bob noout "$T/body.md" >&- 2>/dev/null || rc=$?
  [ "$rc" -eq 1 ] || { printf 'exit %s\n' "$rc" >&2; return 1; }
  ls "$T/store/mailbox/inbox/bob/" | grep -q -- '-alice-noout\.md$'
}
