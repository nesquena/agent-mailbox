#!/usr/bin/env bats
# Commands stop before writing, sending, overwriting, or removing local marks when a check tool fails.

load helpers

as() { local a=$1; shift; HOME="$T/home-$a" AGENT_MAILBOX_NAME= "$SH" "$CLI" "$@"; }

setup_file() {
  export BATS_NO_PARALLELIZE_WITHIN_FILE=true
  export T; T=$(workdir)
  export REAL_GREP; REAL_GREP=$(command -v grep)
  export REAL_FIND; REAL_FIND=$(command -v find)
  export REAL_SORT; REAL_SORT=$(command -v sort)
  export REAL_SED; REAL_SED=$(command -v sed)
  for a in alice bob; do
    as "$a" setup --store "$T/store" --adapter dir --name "$a" >/dev/null
  done
  as alice init >/dev/null
  as alice register --kind worker --about "agent alice" --no-key >/dev/null
  as bob register --kind worker --about "agent bob" --no-key >/dev/null
  printf 'ordinary body\n' > "$T/body.md"
}

@test "send stops when it can't check the body before sending" {
  local shims="$T/s-body" hit="$T/s-body.hit"
  mkdir -p "$shims"
  cat > "$shims/grep" <<EOF
#!/bin/sh
for a in "\$@"; do
  case "\$a" in (*"PRIVATE KEY"*) echo hit >> "$hit"; exit 2 ;; esac
done
exec "$REAL_GREP" "\$@"
EOF
  chmod +x "$shims/grep"
  rm -f "$hit" "$T/store/mailbox/inbox/bob"/*.md
  expect 1 "can't check the body before sending" \
    env PATH="$shims:$PATH" HOME="$T/home-alice" AGENT_MAILBOX_NAME= "$SH" "$CLI" send bob check-body "$T/body.md"
  [ -s "$hit" ] || { echo "stand-in grep was not reached" >&2; return 1; }
  [ -z "$(ls "$T/store/mailbox/inbox/bob"/*.md 2>/dev/null)" ] || { echo "send wrote mail despite failed check" >&2; return 1; }
}

@test "send stops when it can't run the check for links in a protected folder" {
  local shims="$T/s-find" hit="$T/s-find.hit" mode
  mkdir -p "$shims" "$T/home-alice/.ssh" "$T/target"
  printf 'linked text\n' > "$T/target/note.txt"
  ln -sf "$T/target/note.txt" "$T/home-alice/.ssh/note-link"
  # check both the line-break scan (1st find on .ssh) and the link listing (2nd find on .ssh)
  for mode in first second; do
    cat > "$shims/find" <<EOF
#!/bin/sh
case "\${1:-}" in (*/.ssh|*/.ssh/.)
  case "$mode" in
    (first) echo first >> "$hit"; kill -KILL \$\$ ;;
    (second)
      for a in "\$@"; do case "\$a" in (-path) exec "$REAL_FIND" "\$@" ;; esac; done
      echo second >> "$hit"; kill -KILL \$\$ ;;
  esac ;;
esac
exec "$REAL_FIND" "\$@"
EOF
    chmod +x "$shims/find"
    rm -f "$hit" "$T/store/mailbox/inbox/bob"/*.md
    expect 1 "can't list links in" \
      env PATH="$shims:$PATH" HOME="$T/home-alice" AGENT_MAILBOX_NAME= "$SH" "$CLI" send bob "check-$mode" "$T/target/note.txt"
    [ -s "$hit" ] || { echo "stand-in find ($mode) was not reached" >&2; return 1; }
    [ -z "$(ls "$T/store/mailbox/inbox/bob"/*.md 2>/dev/null)" ] || { echo "send wrote mail despite failed find ($mode)" >&2; return 1; }
  done
  # (a find that lists what it could and exits 1, as when a folder there can't be read, doesn't stop an ordinary send)
  printf '#!/bin/sh\n"%s" "$@"\ncase "$1" in (*/.ssh|*/.ssh/.) echo partial >> "%s"; exit 1 ;; esac\n' "$REAL_FIND" "$hit" > "$shims/find"
  rm -f "$hit"
  expect 0 "^sent " env PATH="$shims:$PATH" HOME="$T/home-alice" AGENT_MAILBOX_NAME= "$SH" "$CLI" send bob check-partial "$T/body.md"
  [ -s "$hit" ] || { echo "stand-in find (partial) was not reached" >&2; return 1; }
  expect 1 "refusing to send" env PATH="$shims:$PATH" HOME="$T/home-alice" AGENT_MAILBOX_NAME= "$SH" "$CLI" send bob check-listed "$T/target/note.txt"
  rm -f "$T/home-alice/.ssh/note-link"
}

@test "register --key stops without overwriting the config when updating it can't check existing lines" {
  command -v ssh-keygen >/dev/null 2>&1 || skip "ssh-keygen not available"
  local shims="$T/s-cfg" hit="$T/s-cfg.hit" cfg="$T/home-carol/.config/agent-mailbox/config" before
  mkdir -p "$shims"
  as carol setup --store "$T/store" --adapter dir --name carol --human owner >/dev/null
  ssh-keygen -q -t ed25519 -N '' -f "$T/carol-key"
  before=$(cat "$cfg")
  cat > "$shims/grep" <<EOF
#!/bin/sh
case "\${1:-}" in (-v) echo hit >> "$hit"; exit 2 ;; esac
exec "$REAL_GREP" "\$@"
EOF
  chmod +x "$shims/grep"
  rm -f "$hit"
  expect 1 "couldn't be updated with the key" \
    env PATH="$shims:$PATH" HOME="$T/home-carol" AGENT_MAILBOX_NAME= "$SH" "$CLI" register --kind worker --about "agent carol" --key "$T/carol-key.pub"
  [ -s "$hit" ] || { echo "stand-in grep -v was not reached" >&2; return 1; }
  [ "$(cat "$cfg")" = "$before" ] || { printf 'config changed:\n%s\n' "$(cat "$cfg")" >&2; return 1; }
  [ ! -e "$T/store/mailbox/agents/carol.md" ] || { echo "carol record was left in the store" >&2; return 1; }
  [ ! -e "$T/store/mailbox/inbox/carol" ] || { echo "carol inbox was left in the store" >&2; return 1; }
}

@test "later keeps existing marks when sorting or pruning can't run" {
  local shims="$T/s-later" hit="$T/s-later.hit" m1 m2
  mkdir -p "$shims"
  as bob send alice lat1 "$T/body.md" >/dev/null
  as bob send alice lat2 "$T/body.md" >/dev/null
  m1=$(as alice list | head -n 1)
  m2=$(as alice list | tail -n 1)
  as alice later "$m1" >/dev/null
  # later_write: failing sort -u stops later without removing existing marks
  cat > "$shims/sort" <<EOF
#!/bin/sh
for a in "\$@"; do
  if [ "\$a" = "-u" ]; then echo sort >> "$hit"; exit 2; fi
done
exec "$REAL_SORT" "\$@"
EOF
  chmod +x "$shims/sort"
  rm -f "$hit"
  expect 1 "can't write" \
    env PATH="$shims:$PATH" HOME="$T/home-alice" AGENT_MAILBOX_NAME= "$SH" "$CLI" later "$m2"
  [ -s "$hit" ] || { echo "stand-in sort -u was not reached" >&2; return 1; }
  expect 0 "^$m1$" as alice later
  rm -f "$shims/sort"

  # later_prune: failing sed on the prune call during list leaves marks untouched
  cat > "$shims/sed" <<EOF
#!/bin/sh
if [ "\${1:-}" = 's#.*/##' ]; then
  n=\$(cat "$T/s-later.sedn" 2>/dev/null || echo 0)
  n=\$((n + 1)); echo "\$n" > "$T/s-later.sedn"
  if [ "\$n" -eq 2 ]; then echo sed >> "$hit"; exit 1; fi
fi
exec "$REAL_SED" "\$@"
EOF
  chmod +x "$shims/sed"
  rm -f "$hit" "$T/s-later.sedn"
  expect 0 "$m1" \
    env PATH="$shims:$PATH" HOME="$T/home-alice" AGENT_MAILBOX_NAME= "$SH" "$CLI" list
  [ -s "$hit" ] || { echo "stand-in sed for later_prune was not reached" >&2; return 1; }
  expect 0 "^$m1$" as alice later
  rm -f "$shims/sed"

  as alice consume "$m1" "$m2" >/dev/null
}

@test "inbox listing stops when find or sort fails, and still tolerates a one-time find race" {
  local shims="$T/s-inb" hit="$T/s-inb.hit" m1
  mkdir -p "$shims"
  as bob send alice inb1 "$T/body.md" >/dev/null
  m1=$(as alice list | head -n 1)
  as alice later "$m1" >/dev/null

  # persistent find failure stops update --status retired and list, preserving status and later marks
  cat > "$shims/find" <<EOF
#!/bin/sh
case "\${1:-}" in (*/inbox/alice) echo find >> "$hit"; exit 1 ;; esac
exec "$REAL_FIND" "\$@"
EOF
  chmod +x "$shims/find"
  rm -f "$hit"
  expect 1 "can't list mailbox/inbox/alice" \
    env PATH="$shims:$PATH" HOME="$T/home-alice" AGENT_MAILBOX_NAME= "$SH" "$CLI" update --status retired
  [ "$(wc -l < "$hit" | tr -d ' ')" -eq 2 ] || { echo "stand-in find was not reached twice (initial + retry)" >&2; return 1; }
  grep -qx 'status: active' "$T/store/mailbox/agents/alice.md" || { echo "alice was retired despite failed find" >&2; return 1; }
  rm -f "$hit"
  expect 1 "can't list mailbox/inbox/alice" \
    env PATH="$shims:$PATH" HOME="$T/home-alice" AGENT_MAILBOX_NAME= "$SH" "$CLI" list
  [ -s "$hit" ] || { echo "stand-in find was not reached on list" >&2; return 1; }
  expect 0 "^$m1$" as alice later

  # one-time find failure (concurrent consume between readdir and lstat) recovers on the single retry
  cat > "$shims/find" <<EOF
#!/bin/sh
case "\${1:-}" in (*/inbox/alice)
  if [ ! -f "$hit" ]; then echo once > "$hit"; exit 1; fi ;;
esac
exec "$REAL_FIND" "\$@"
EOF
  chmod +x "$shims/find"
  rm -f "$hit"
  expect 0 "^$m1$" \
    env PATH="$shims:$PATH" HOME="$T/home-alice" AGENT_MAILBOX_NAME= "$SH" "$CLI" list
  [ -s "$hit" ] || { echo "one-time stand-in find was not reached" >&2; return 1; }
  rm -f "$shims/find"

  # failing sort in inbox_files stops update --status retired too
  cat > "$shims/sort" <<EOF
#!/bin/sh
echo sort >> "$hit"
exit 2
EOF
  chmod +x "$shims/sort"
  rm -f "$hit"
  expect 1 "can't list mailbox/inbox/alice" \
    env PATH="$shims:$PATH" HOME="$T/home-alice" AGENT_MAILBOX_NAME= "$SH" "$CLI" update --status retired
  [ -s "$hit" ] || { echo "stand-in sort was not reached" >&2; return 1; }
  grep -qx 'status: active' "$T/store/mailbox/agents/alice.md" || { echo "alice was retired despite failed sort" >&2; return 1; }
  rm -f "$shims/sort"

  as alice consume "$m1" >/dev/null
}
