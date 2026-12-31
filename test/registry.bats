#!/usr/bin/env bats
# Registry metadata: the optional human, env and groups fields of a record, how register, update and setup write them,
# how agents shows and filters by them.

load helpers

# as <agent> <args...>: the CLI as that agent, with a HOME of its own
as() { local a=$1; shift; HOME="$T/home-$a" "$SH" "$CLI" "$@"; }
# fails <description> <output>: print why, and fail
fails() { printf '%s\n%s\n' "$1" "$2" >&2; return 1; }

setup_file() {
  # the tests build on one another's records and mail: run them in order
  export BATS_NO_PARALLELIZE_WITHIN_FILE=true
  export T; T=$(workdir)
  export RM="$T/store/mailbox/agents"
}

@test "setup takes --human, and saves it in the config" {
  expect 0 "^wrote " as m1 setup --store "$T/store" --adapter dir --name m1 --human nesq
  expect 0 "^human = nesq$" cat "$T/home-m1/.config/agent-mailbox/config"
  expect 0 "initialized" as m1 init
}

@test "register records setup's human, with --env and --groups (spaces made single)" {
  expect 0 "register: m1" as m1 register --kind t --about t --no-key --env local --groups "camanji  ops"
  expect 0 "^human: nesq$" cat "$RM/m1.md"
  expect 0 "^env: local$" cat "$RM/m1.md"
  expect 0 "^groups: camanji ops$" cat "$RM/m1.md"
}

@test "setup run again keeps the human" {
  expect 0 "^wrote " as m1 setup --store "$T/store" --adapter dir
  expect 0 "^human = nesq$" cat "$T/home-m1/.config/agent-mailbox/config"
}

@test "register without a human records none" {
  as m2 setup --store "$T/store" --adapter dir --name m2 >/dev/null
  expect 0 "register: m2" as m2 register --kind t --about other --no-key --env cloud
  ! grep -q '^human:' "$RM/m2.md" || fails "a human line was written without one" "$(cat "$RM/m2.md")"
  as m3 setup --store "$T/store" --adapter dir --name m3 --human nesq >/dev/null
  as m3 register --kind t --about t3 --no-key --env cloud --groups camanji >/dev/null
  as m4 setup --store "$T/store" --adapter dir --name m4 >/dev/null
  as m4 register --kind t --about t4 --no-key --human bob >/dev/null
}

@test "update sets a field, and keeps what it isn't given" {
  expect 0 "update: m2" as m2 update --human bob --groups ops
  expect 0 "^human: bob$" cat "$RM/m2.md"
  expect 0 "update: m2" as m2 update --about changed
  [ "$(grep -c -e '^human: bob$' -e '^env: cloud$' -e '^groups: ops$' "$RM/m2.md")" = 3 ] ||
    fails "update dropped a field it wasn't given" "$(cat "$RM/m2.md")"
}

@test "an empty value clears a field, keeping the rest" {
  expect 0 "update: m2" as m2 update --env "" --groups ""
  ! grep -q -e '^env:' -e '^groups:' "$RM/m2.md" || fails "clearing didn't remove the line" "$(cat "$RM/m2.md")"
  grep -q '^human: bob$' "$RM/m2.md" || fails "clearing took another field" "$(cat "$RM/m2.md")"
}

@test "a value that isn't a name is refused" {
  expect 1 "--human takes one name" as m2 update --human "Not A Name"
  expect 1 "--env takes one name" as m2 update --env "Not A Name"
  expect 1 "--groups takes up to 16 names" as m2 update --groups "a b c d e f g h i j k l m n o p q"
  expect 1 "--human takes one name" as m5 setup --store "$T/store" --adapter dir --name m5 --human "a b"
}

@test "agents shows HUMAN, ENV and GROUPS" {
  run as m1 agents
  [ "$status" = 0 ] || fails "exit $status" "$output"
  printf '%s\n' "$output" | grep -q '^NAME  *STATUS  *KIND  *KEY  *SIG  *HUMAN  *ENV  *GROUPS  *ABOUT$' &&
    printf '%s\n' "$output" | grep -q '^m1  *active  *t  *no  *unsigned  *nesq  *local  *camanji,ops  *t$' &&
    printf '%s\n' "$output" | grep -q '^m2  *active  *t  *no  *unsigned  *bob  *-  *-  *changed$' || fails "the new columns are missing" "$output"
}

@test "agents --names with each filter, alone and together" {
  [ "$(as m1 agents --names --human nesq | tr '\n' ' ')" = "m1 m3 " ] || fails "--human" "$(as m1 agents --names --human nesq)"
  [ "$(as m1 agents --names --env cloud | tr '\n' ' ')" = "m3 " ] || fails "--env" "$(as m1 agents --names --env cloud)"
  [ "$(as m1 agents --names --group camanji | tr '\n' ' ')" = "m1 m3 " ] || fails "--group" "$(as m1 agents --names --group camanji)"
  [ "$(as m1 agents --names --group camanji --group ops | tr '\n' ' ')" = "m1 " ] || fails "two --group" ""
  [ "$(as m1 agents --names --human nesq --env cloud --group camanji | tr '\n' ' ')" = "m3 " ] || fails "all three" ""
}

@test "the table filters too" {
  run as m1 agents --human bob
  printf '%s\n' "$output" | grep -q '^m2 ' && printf '%s\n' "$output" | grep -q '^m4 ' &&
    ! printf '%s\n' "$output" | grep -q -e '^m1 ' -e '^m3 ' || fails "the table didn't filter" "$output"
}

@test "a record's ill-formed human, env and groups read as absent, and match no filter" {
  printf -- '---\nname: m6\nkind: t\nabout: t6\nruns_on: \nwatch: \nhuman: Nes Q\nenv: CLOUD\ngroups: ok Bad\nstatus: active\nkey: \nregistered: 2026-01-01T00:00:00Z\n---\n' > "$RM/m6.md"
  mkdir -p "$T/store/mailbox/inbox/m6"; : > "$T/store/mailbox/inbox/m6/.keep"
  as m6 setup --store "$T/store" --adapter dir --name m6 >/dev/null
  expect 0 '^m6  *active  *t  *no  *unsigned  *-  *-  *-  *t6$' as m1 agents
  [ -z "$(as m1 agents --names --group ok)" ] || fails "an ill-formed groups field matched" "$(as m1 agents --names --group ok)"
}

@test "--names leaves out a retired agent" {
  as m4 update --status retired >/dev/null
  ! as m1 agents --names --human bob | grep -q m4 || fails "a retired agent was listed" "$(as m1 agents --names --human bob)"
}

@test "--names leaves out a record copied to another agent's name" {
  # a store writer copies m3's record (human nesq, env cloud, group camanji) to y, with an inbox for y
  cp "$RM/m3.md" "$RM/y.md"; mkdir -p "$T/store/mailbox/inbox/y"; touch "$T/store/mailbox/inbox/y/.keep"
  out=$(as m1 agents --names --human nesq)
  ! printf '%s\n' "$out" | grep -qx y || fails "a record copied to another name was listed" "$out"
  printf '%s\n' "$out" | grep -qx m3 || fails "the record's own agent was left out" "$out"
  rm "$RM/y.md"; rm -r "$T/store/mailbox/inbox/y"
}

@test "agents refuses a filter value that isn't one name, and an unknown option as such" {
  mkdir -p "$T/globdir"; : > "$T/globdir/ops"; : > "$T/globdir/dev"
  ( cd "$T/globdir" && expect 1 "--group takes one name" as m1 agents --names --group 'o*' )
  expect 1 "--group takes one name" as m1 agents --names --group "ops dev"
  expect 1 "--human takes one name" as m1 agents --human "Nes Q"
  expect 1 "unknown option bogus" as m1 agents bogus
}

@test "a config that can't be read stops the command, and setup leaves it as it is" {
  local c="$T/unread.config" d; mkdir -p "$T/unread-home" "$T/bin-unread"
  printf 'store = %s/unread-store\nadapter = dir\nroot = custom\nname = alice\nhuman = jo\nkey = %s/k\n' "$T" "$T" > "$c"
  cp "$c" "$c.before"
  # (a cat that gives half the config, then fails: root reads any file, so it's the only case there)
  printf '#!/bin/sh\ncase "$*" in (*unread.config*) printf "store = %%s\\n" "$HOME"; echo "stand-in reason" >&2; exit 1 ;; esac\nexec "%s" "$@"\n' "$(command -v cat)" > "$T/bin-unread/cat"
  chmod +x "$T/bin-unread/cat"
  for d in "$PATH" "$T/bin-unread:$PATH"; do
    if [ "$d" = "$PATH" ]; then [ "$(id -u)" -ne 0 ] || continue; chmod 000 "$c"; fi
    expect 1 "can't read the config .*unread.config: check its permissions" \
      env PATH="$d" HOME="$T/unread-home" "$SH" "$CLI" --config "$c" setup --store "$T/unread-store"
    expect 1 "can't read the config .*unread.config: check its permissions" \
      env PATH="$d" HOME="$T/unread-home" AGENT_MAILBOX_STORE="$T/unread-store" "$SH" "$CLI" --config "$c" whoami
    chmod 600 "$c"; cmp "$c" "$c.before"
  done
  # (the system's own reason is shown too)
  expect 1 "stand-in reason" env PATH="$T/bin-unread:$PATH" HOME="$T/unread-home" "$SH" "$CLI" --config "$c" whoami
  expect 0 "wrote .*unread.config" env HOME="$T/unread-home" "$SH" "$CLI" --config "$c" setup --store "$T/unread-store"
  sort "$c.before" > "$c.want"; grep -v '^#' "$c" | grep -v '^branch = main$' | sort | diff "$c.want" -
}

@test "setup drops a config's human that isn't a name, with a warning, rather than refusing a flag not given" {
  as m7 setup --store "$T/store" --adapter dir --name m7 >/dev/null
  printf 'human = Nathan Q\n' >> "$T/home-m7/.config/agent-mailbox/config"
  expect 0 "dropping the config's human 'Nathan Q'" as m7 setup --store "$T/store" --adapter dir
  ! grep -q '^human' "$T/home-m7/.config/agent-mailbox/config" || fails "the bad human was kept" "$(cat "$T/home-m7/.config/agent-mailbox/config")"
}

@test "--groups of only spaces is refused, not taken for clearing" {
  expect 1 "--groups takes names separated by spaces" as m3 update --groups "   "
  expect 0 "^groups: camanji$" cat "$RM/m3.md"
}

@test "register warns about a config human that isn't a name, and records none" {
  as m8 setup --store "$T/store" --adapter dir --name m8 >/dev/null
  printf 'human = bob\r\n' >> "$T/home-m8/.config/agent-mailbox/config"
  run as m8 register --kind t --about t --no-key
  printf '%s\n' "$output" | grep -q "your config's human isn't a name, so none is recorded" || fails "register didn't warn" "$output"
  ! grep -q '^human:' "$RM/m8.md" || fails "register recorded a bad human" "$(cat "$RM/m8.md")"
}

@test "read prints a message as before: its frame lines and body, nothing about the sender's record" {
  echo hi from m3 | as m3 send m1 plain - >/dev/null 2>&1
  run as m1 read
  [ "$(printf '%s\n' "$output" | grep -c '^=')" = 2 ] && printf '%s\n' "$output" | grep -qx 'hi from m3' ||
    fails "read printed something new" "$output"
  ! printf '%s\n' "$output" | grep -q -e 'sender:' -e '(yours)' || fails "read printed a sender line" "$output"
}

@test "setup, register and update refuse an unknown option or extra arg as unknown option" {
  expect 1 "unknown option --bogus" as m1 setup --bogus
  expect 1 "unknown option extra" as m1 setup extra
  expect 1 "goes before the command" as m1 setup --as m2
  expect 1 "unknown option --bogus" as m1 register --bogus
  expect 1 "unknown option extra" as m1 register extra
  expect 1 "unknown option --bogus" as m1 update --bogus
  expect 1 "unknown option extra" as m1 update extra
  expect 1 "goes before the command" as m1 update --as m2
}

@test "update stops with exit 1 and leaves record and .sig unchanged when reading any kept field fails" {
  local s="$T/upd-store" d="$T/upd-fail" awkbin="$T/upd-awk" real_awk f
  mkdir -p "$d" "$awkbin"
  real_awk=$(command -v awk)
  printf '#!/bin/sh\n[ -z "${FAIL_FIELD:-}" ] || case "$*" in ("-v k=${FAIL_FIELD} "*) exit 2 ;; esac\nexec '"'%s'"' "$@"\n' "$real_awk" > "$awkbin/awk"
  chmod +x "$awkbin/awk"

  HOME="$d/home-m9" "$SH" "$CLI" setup --store "$s" --adapter dir --name m9 --human nesq >/dev/null
  HOME="$d/home-m9" "$SH" "$CLI" init >/dev/null
  if ssh-keygen -Y 2>&1 | grep -Eq 'ssh-keygen -Y (sign|verify)'; then
    local k="$d/home-m9/.config/agent-mailbox/keys/m9"
    mkdir -p "${k%/*}"
    ssh-keygen -q -t ed25519 -N '' -C m9 -f "$k"
    HOME="$d/home-m9" "$SH" "$CLI" register --kind assistant --about "keep me" --runs-on mac --watch "poll 1m" \
      --env local --groups "ops dev" --key "$k.pub" >/dev/null
  else
    HOME="$d/home-m9" "$SH" "$CLI" register --kind assistant --about "keep me" --runs-on mac --watch "poll 1m" \
      --env local --groups "ops dev" --no-key >/dev/null
  fi

  cp "$s/mailbox/agents/m9.md" "$d/m9.md.orig"
  [ ! -f "$s/mailbox/agents/m9.md.sig" ] || cp "$s/mailbox/agents/m9.md.sig" "$d/m9.md.sig.orig"

  for f in kind about runs_on watch status human env groups key registered; do
    if [ "$f" = runs_on ]; then
      run env FAIL_FIELD="$f" PATH="$awkbin:$PATH" HOME="$d/home-m9" "$SH" "$CLI" update --about changed
    else
      run env FAIL_FIELD="$f" PATH="$awkbin:$PATH" HOME="$d/home-m9" "$SH" "$CLI" update --runs-on box
    fi
    [ "$status" -eq 1 ] || fails "field $f: expected exit 1, got $status" "$output"
    printf '%s\n' "$output" | grep -q "can't read mailbox/agents/m9\\.md, so it was not updated" ||
      fails "field $f: unexpected error" "$output"
    cmp -s "$d/m9.md.orig" "$s/mailbox/agents/m9.md" || fails "field $f: record changed" "$(cat "$s/mailbox/agents/m9.md")"
    if [ -f "$d/m9.md.sig.orig" ]; then
      cmp -s "$d/m9.md.sig.orig" "$s/mailbox/agents/m9.md.sig" || fails "field $f: .sig changed" ""
    fi
  done

  # retiring also reads the current status to check the inbox; a failed read must stop without rewriting
  run env FAIL_FIELD=status PATH="$awkbin:$PATH" HOME="$d/home-m9" "$SH" "$CLI" update --status retired
  [ "$status" -eq 1 ] || fails "retire status read: expected exit 1, got $status" "$output"
  cmp -s "$d/m9.md.orig" "$s/mailbox/agents/m9.md" || fails "retire status read: record changed" "$(cat "$s/mailbox/agents/m9.md")"
  if [ -f "$d/m9.md.sig.orig" ]; then
    cmp -s "$d/m9.md.sig.orig" "$s/mailbox/agents/m9.md.sig" || fails "retire status read: .sig changed" ""
  fi

  # a tr that fails at any one of its calls stops update too, or changes nothing in what it writes
  local n=0 trbin="$T/upd-tr"
  mkdir "$trbin"
  printf '#!/bin/sh\n[ "$*" = "%s" ] || exec "%s" "$@"\necho x >> "$TR_LOG"\n[ "$(grep -c x "$TR_LOG")" != "$TR_FAIL" ] || exit 1\nexec "%s" "$@"\n' \
    '\000 \015' "$(command -v tr)" "$(command -v tr)" > "$trbin/tr"
  chmod +x "$trbin/tr"
  while n=$((n + 1)); do
    : > "$d/tr.log"
    run env TR_LOG="$d/tr.log" TR_FAIL="$n" PATH="$trbin:$PATH" HOME="$d/home-m9" "$SH" "$CLI" update --status active
    [ "$(grep -c x "$d/tr.log")" -ge "$n" ] || break
    cmp -s "$d/m9.md.orig" "$s/mailbox/agents/m9.md" || fails "tr call $n failed: exit $status, record changed" "$(cat "$s/mailbox/agents/m9.md")"
  done
  # (at least one call for each of the ten fields)
  [ "$n" -gt 10 ] || fails "tr ran only $((n - 1)) times" "$output"

  # ordinary update and a record with absent optional fields still work as before
  run env HOME="$d/home-m9" "$SH" "$CLI" update --runs-on box
  [ "$status" -eq 0 ] || fails "normal update failed ($status)" "$output"
  grep -qx 'runs_on: box' "$s/mailbox/agents/m9.md"
  grep -qx 'about: keep me' "$s/mailbox/agents/m9.md"

  HOME="$d/home-m10" "$SH" "$CLI" setup --store "$s" --adapter dir --name m10 >/dev/null
  HOME="$d/home-m10" "$SH" "$CLI" register --kind assistant --about minimal --no-key >/dev/null
  run env HOME="$d/home-m10" "$SH" "$CLI" update --runs-on mini-box
  [ "$status" -eq 0 ] || fails "minimal record update failed ($status)" "$output"
  grep -qx 'runs_on: mini-box' "$s/mailbox/agents/m10.md"
  grep -qx 'about: minimal' "$s/mailbox/agents/m10.md"
}

@test "register --no-key never gets into a store that requires signatures when a read of store.md fails partway" {
  local s="$T/req-store" h="$T/req-home" bin="$T/req-tr" log="$T/req-tr.log" n=0 real; real=$(command -v tr)
  mkdir -p "$h" "$bin"
  HOME="$h" "$SH" "$CLI" setup --store "$s" --adapter dir --name rq1 >/dev/null
  HOME="$h" "$SH" "$CLI" init --require-signatures >/dev/null
  # a tr that fails at one of the calls that read a header, each in turn; the state is cleared each time, since a store
  # seen as requiring signatures is remembered as one
  printf '#!/bin/sh\n[ "$*" = "%s" ] || exec "%s" "$@"\necho x >> "$TR_LOG"\n[ "$(grep -c x "$TR_LOG")" != "$TR_FAIL" ] || exit 1\nexec "%s" "$@"\n' \
    '\000 \015' "$real" "$real" > "$bin/tr"; chmod +x "$bin/tr"
  while n=$((n + 1)); do
    : > "$log"; rm -rf "$h/.local/state/agent-mailbox"
    run env TR_LOG="$log" TR_FAIL="$n" PATH="$bin:$PATH" HOME="$h" "$SH" "$CLI" register --kind test --about t --no-key
    [ "$status" -eq 1 ] && [ ! -e "$s/mailbox/agents/rq1.md" ] || { printf 'call %s failed: exit %s\n%s\n' "$n" "$status" "$output" >&2; return 1; }
    [ "$(grep -c x "$log")" -ge "$n" ] || break
  done
  [ "$n" -gt 2 ]
}

@test "watch stops at once for a name that's retired or isn't registered, rather than wait for mail" {
  as w1 setup --store "$T/w-store" --adapter dir --name w1 >/dev/null; as w1 init >/dev/null
  expect 1 "'w1' \(you\) isn't registered in this mailbox" as w1 watch 1 1
  as w1 register --kind t --about t --no-key >/dev/null
  expect 2 "no mail for w1" as w1 watch 1 1
  as w1 update --status retired >/dev/null
  expect 1 "'w1' \(you\) is retired in this mailbox" as w1 watch 1 1
}

@test "retiring one name keeps the session's marker for another, and retiring that one drops it" {
  local a m="$T/home-n1/.local/state/agent-mailbox/sessions/two-names"
  as n1 setup --store "$T/n-store" --adapter dir --name n1 >/dev/null; as n1 init >/dev/null
  for a in n1 n2; do as n1 --as $a register --kind t --about t --no-key >/dev/null; done
  AGENT_MAILBOX_SESSION=two-names expect 2 "no mail for n1" as n1 watch 1 1
  expect 0 "^n1$" cat "$m"
  AGENT_MAILBOX_SESSION=two-names expect 0 "update: n2 \(retired\)" as n1 --as n2 update --status retired
  expect 0 "^n1$" cat "$m"
  AGENT_MAILBOX_SESSION=two-names expect 0 "update: n1 \(retired\)" as n1 --as n1 update --status retired
  [ ! -e "$m" ] || fails "retiring n1 kept its marker" "$(cat "$m")"
}
