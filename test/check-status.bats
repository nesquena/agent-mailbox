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
    (first)
      for a in "\$@"; do case "\$a" in (-path) echo first >> "$hit"; kill -KILL \$\$ ;; esac; done ;;
    (second)
      for a in "\$@"; do case "\$a" in (-path) exec "$REAL_FIND" "\$@" ;; esac; done
      echo second >> "$hit"; exit 127 ;;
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
  # (and when the config, readable at the start, can't be read again to be updated)
  rm -f "$shims/grep" "$hit"
  printf '#!/bin/sh\ncase "$*" in (*/config) echo x >> "%s"; [ "$(wc -l < "%s")" -lt 2 ] || exit 1 ;; esac\nexec "%s" "$@"\n' \
    "$hit" "$hit" "$(command -v cat)" > "$shims/cat"
  chmod +x "$shims/cat"
  expect 1 "couldn't be updated with the key" \
    env PATH="$shims:$PATH" HOME="$T/home-carol" AGENT_MAILBOX_NAME= "$SH" "$CLI" register --kind worker --about "agent carol" --key "$T/carol-key.pub"
  [ "$(wc -l < "$hit")" -ge 2 ] || { echo "the config wasn't read a second time" >&2; return 1; }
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

  # the same when the marks can't be compared with the inbox
  printf '#!/bin/sh\n[ "$1" != -qxF ] || { echo grep >> "%s"; exit 2; }\nexec "%s" "$@"\n' "$hit" "$REAL_GREP" > "$shims/grep"
  chmod +x "$shims/grep"
  rm -f "$hit"
  expect 0 "$m1" env PATH="$shims:$PATH" HOME="$T/home-alice" AGENT_MAILBOX_NAME= "$SH" "$CLI" list
  [ -s "$hit" ] || { echo "stand-in grep for later_prune was not reached" >&2; return 1; }
  expect 0 "^$m1$" as alice later
  rm -f "$shims/grep"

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

  # each step after find stops update --status retired too
  local tool when real
  for tool in 'sort|1|1' 'grep|$1|-E' 'sed|$1|s#.*/##' 'sed|$1$2|-ns#.*/##p'; do
    when=${tool#*|}; tool=${tool%%|*}; real=$(command -v "$tool")
    printf '#!/bin/sh\n[ "%s" != "%s" ] || { echo hit >> "%s"; exit 2; }\nexec "%s" "$@"\n' \
      "${when%%|*}" "${when#*|}" "$hit" "$real" > "$shims/$tool"
    chmod +x "$shims/$tool"
    rm -f "$hit"
    expect 1 "can't list mailbox/inbox/alice" \
      env PATH="$shims:$PATH" HOME="$T/home-alice" AGENT_MAILBOX_NAME= "$SH" "$CLI" update --status retired
    [ -s "$hit" ] || { echo "stand-in $tool ($when) was not reached" >&2; return 1; }
    grep -qx 'status: active' "$T/store/mailbox/agents/alice.md" || { echo "alice was retired despite failed $tool ($when)" >&2; return 1; }
    rm -f "$shims/$tool"
  done

  as alice consume "$m1" >/dev/null
}

@test "sent stops when its final sort fails, instead of saying no mail" {
  local shims="$T/s-sent" hit="$T/s-sent.hit" m1
  mkdir -p "$shims"
  as alice send bob sent1 "$T/body.md" >/dev/null
  m1=$(as bob list | head -n 1)
  cat > "$shims/sort" <<EOF
#!/bin/sh
n=0; [ ! -f "$hit" ] || n=\$(wc -l < "$hit" | tr -d ' ')
n=\$((n + 1)); echo "\$n" >> "$hit"
if [ "\$n" -ge 2 ]; then kill -KILL \$\$; fi
exec "$REAL_SORT" "\$@"
EOF
  chmod +x "$shims/sort"
  rm -f "$hit"
  expect 1 "can't sort waiting mail" \
    env PATH="$shims:$PATH" HOME="$T/home-alice" AGENT_MAILBOX_NAME= "$SH" "$CLI" sent
  [ "$(wc -l < "$hit" | tr -d ' ')" -ge 2 ] || { echo "stand-in sort was not reached for sent's final sort" >&2; return 1; }
  as bob consume "$m1" >/dev/null
}

@test "read stops when clean's sed or tr is killed, rather than printing an empty body" {
  local shims="$T/s-read" hit="$T/s-read.hit" m1 real_tr tool
  real_tr=$(command -v tr)
  mkdir -p "$shims"
  as bob send alice rd1 "$T/body.md" >/dev/null
  m1=$(as alice list | head -n 1)
  cat > "$shims/sed" <<EOF
#!/bin/sh
for a in "\$@"; do
  case "\$a" in ('s/^[^ -~]*=/ &/') echo hit >> "$hit"; kill -KILL \$\$ ;; esac
done
exec "$REAL_SED" "\$@"
EOF
  mkdir -p "$shims-tr"
  cat > "$shims-tr/tr" <<EOF
#!/bin/sh
case "\${1:-} \${2:-}" in ('\\000 \\377') echo hit >> "$hit"; kill -KILL \$\$ ;; esac
exec "$real_tr" "\$@"
EOF
  chmod +x "$shims/sed" "$shims-tr/tr"
  for tool in "$shims" "$shims-tr"; do
    rm -f "$hit"
    run env PATH="$tool:$PATH" HOME="$T/home-alice" AGENT_MAILBOX_NAME= "$SH" "$CLI" read
    [ "$status" -eq 1 ] || { printf 'exit %s, wanted 1\n%s\n' "$status" "$output" >&2; return 1; }
    printf '%s\n' "$output" | grep -q "can't show" || { printf 'missing error:\n%s\n' "$output" >&2; return 1; }
    ! printf '%s\n' "$output" | grep -q '^===== end ' || { printf 'printed message with empty body:\n%s\n' "$output" >&2; return 1; }
    [ -s "$hit" ] || { echo "the stand-in in $tool was not reached" >&2; return 1; }
  done
  as alice consume "$m1" >/dev/null
}

@test "read and watch find mail without basename" {
  local shims="$T/s-base" m1
  mkdir -p "$shims"
  as bob send alice bn1 "$T/body.md" >/dev/null
  m1=$(as alice list | head -n 1)
  cat > "$shims/basename" <<EOF
#!/bin/sh
case "\$*" in (*.md) kill -KILL \$\$ ;; esac
exec "$(command -v basename)" "\$@"
EOF
  chmod +x "$shims/basename"
  expect 0 "^===== end $m1" env PATH="$shims:$PATH" HOME="$T/home-alice" AGENT_MAILBOX_NAME= "$SH" "$CLI" read
  expect 0 "^$m1\$" env PATH="$shims:$PATH" HOME="$T/home-alice" AGENT_MAILBOX_NAME= "$SH" "$CLI" watch 1 2
  as alice consume "$m1" >/dev/null
}

@test "later --undo stops when grep fails, and still warns on an unmarked name" {
  local shims="$T/s-undo" hit="$T/s-undo.hit" m1 m2
  mkdir -p "$shims"
  as bob send alice u1 "$T/body.md" >/dev/null
  as bob send alice u2 "$T/body.md" >/dev/null
  m1=$(as alice list | head -n 1)
  m2=$(as alice list | tail -n 1)
  as alice later "$m1" >/dev/null

  # harmless grep exit 1 (unmarked name): warns for m2 and still unmarks m1
  expect 0 "not marked for later: ${m2##*/}" as alice later --undo "$m1" "$m2"
  expect 3 "no mail marked for later" as alice later

  # real grep failure (exit 2): stops before rewriting and leaves m1 marked
  as alice later "$m1" >/dev/null
  cat > "$shims/grep" <<EOF
#!/bin/sh
case "\${1:-}" in (-qxF) echo hit >> "$hit"; exit 2 ;; esac
exec "$REAL_GREP" "\$@"
EOF
  chmod +x "$shims/grep"
  rm -f "$hit"
  run env PATH="$shims:$PATH" HOME="$T/home-alice" AGENT_MAILBOX_NAME= "$SH" "$CLI" later --undo "$m1"
  [ "$status" -eq 1 ] || { printf 'exit %s, wanted 1\n%s\n' "$status" "$output" >&2; return 1; }
  printf '%s\n' "$output" | grep -q "can't check" || { printf 'missing error:\n%s\n' "$output" >&2; return 1; }
  ! printf '%s\n' "$output" | grep -q "not marked for later" || { printf 'misreported grep failure as unmarked:\n%s\n' "$output" >&2; return 1; }
  [ -s "$hit" ] || { echo "stand-in grep was not reached" >&2; return 1; }
  expect 0 "^$m1$" as alice later
  as alice consume "$m1" "$m2" >/dev/null
}

@test "doctor warns when it can't list the inbox to check waiting reported mail" {
  local shims="$T/s-doc" hit="$T/s-doc.hit" m1 hf old
  mkdir -p "$shims"
  as bob send alice doc1 "$T/body.md" >/dev/null
  m1=$(as alice list | head -n 1)
  as alice watch 1 2 >/dev/null
  rm -f "$T/home-alice/.local/state/agent-mailbox/run"/alice@*.activity
  hf=$(ls "$T/home-alice/.local/state/agent-mailbox/run"/alice@*.health)
  old=$(( $(date +%s) - 660 ))
  sed "s/^last_mail [0-9]*/last_mail $old/" "$hf" > "$hf.tmp" && mv -f "$hf.tmp" "$hf"

  cat > "$shims/find" <<EOF
#!/bin/sh
case "\${1:-}" in (*/inbox/alice) echo hit >> "$hit"; exit 1 ;; esac
exec "$REAL_FIND" "\$@"
EOF
  chmod +x "$shims/find"
  rm -f "$hit"
  expect 0 "couldn't be listed to check whether it's still waiting" \
    env PATH="$shims:$PATH" HOME="$T/home-alice" AGENT_MAILBOX_NAME= "$SH" "$CLI" doctor
  [ -s "$hit" ] || { echo "stand-in find was not reached in doctor" >&2; return 1; }
  # (and stderr stays empty: the warning is on stdout)
  env PATH="$shims:$PATH" HOME="$T/home-alice" AGENT_MAILBOX_NAME= "$SH" "$CLI" doctor 2>"$T/doc.err" >/dev/null
  [ ! -s "$T/doc.err" ] || { cat "$T/doc.err" >&2; return 1; }

  # nor can the count fail unseen
  mkdir -p "$shims-count"
  cat > "$shims-count/grep" <<EOF
#!/bin/sh
case "\$*" in ('-c .') echo hit >> "$hit"; exit 2 ;; esac
exec "$REAL_GREP" "\$@"
EOF
  chmod +x "$shims-count/grep"; rm -f "$hit"
  expect 0 "couldn't be listed to check whether it's still waiting" \
    env PATH="$shims-count:$PATH" HOME="$T/home-alice" AGENT_MAILBOX_NAME= "$SH" "$CLI" doctor
  [ -s "$hit" ] || { echo "stand-in grep was not reached in doctor" >&2; return 1; }

  # a store that can't be opened just then (another command holds it, say) isn't an inbox that couldn't be listed
  local lib="$T/doc-lib" opens="$T/doc-opens" i
  cp -R "$ROOTDIR/adapters" "$lib"
  printf '%s\n' "echo x >> '$opens'; [ \"\$(wc -l < '$opens' | tr -d ' ')\" != \"\$DOC_FAIL\" ] || die busy" >> "$lib/dir.sh"
  for i in 1 2 3 4; do
    rm -f "$opens"
    run env DOC_FAIL=$i AGENT_MAILBOX_LIB="$lib" HOME="$T/home-alice" AGENT_MAILBOX_NAME= "$SH" "$CLI" doctor
    ! printf '%s\n' "$output" | grep -q "couldn't be listed to check" || { printf 'open %s: %s\n' $i "$output" >&2; return 1; }
  done
  [ -s "$opens" ] || { echo "the stand-in adapter was not used" >&2; return 1; }

  # harmless grep -c exit 1 (0 reported messages still waiting after consume): stays quiet
  as alice consume "$m1" >/dev/null
  # (as if it was consumed elsewhere: with no activity recorded here, doctor counts what's left of the reported mail)
  rm -f "$T/home-alice/.local/state/agent-mailbox/run"/alice@*.activity
  run as alice doctor
  [ "$status" -eq 0 ] || { printf 'doctor exit %s\n%s\n' "$status" "$output" >&2; return 1; }
  ! printf '%s\n' "$output" | grep -q "was reported" || { printf 'unexpected wake warning after consume:\n%s\n' "$output" >&2; return 1; }
}

@test "later_read and later_write guards stop on grep, sed, and partial or empty sort failures" {
  local shims="$T/s-lguards" hit="$T/s-lguards.hit" m1 m2 lf
  mkdir -p "$shims"
  as bob send alice lg1 "$T/body.md" >/dev/null
  as bob send alice lg2 "$T/body.md" >/dev/null
  m1=$(as alice list | head -n 1)
  m2=$(as alice list | tail -n 1)
  as alice later "$m1" >/dev/null
  lf=$(ls "$T/home-alice/.local/state/agent-mailbox/later"/*/alice)

  # harmless exit 1 in later_read (a stray non-message line is skipped while m1 stays)
  printf 'not a message\n' >> "$lf"
  expect 0 "^$m1$" as alice later

  # later_read: grep exit 2 stops later instead of wiping the marks file
  cat > "$shims/grep" <<EOF
#!/bin/sh
case "\${1:-}|\${3:-}" in ('-Eq|'*'\.md$') echo hit >> "$hit"; exit 2 ;; esac
exec "$REAL_GREP" "\$@"
EOF
  chmod +x "$shims/grep"
  rm -f "$hit"
  expect 1 "can't read" \
    env PATH="$shims:$PATH" HOME="$T/home-alice" AGENT_MAILBOX_NAME= "$SH" "$CLI" later
  [ -s "$hit" ] || { echo "stand-in grep for later_read was not reached" >&2; return 1; }
  expect 0 "^$m1$" as alice later
  rm -f "$shims/grep"

  # later_write: sed '/^$/d' failure stops later without wiping m1
  cat > "$shims/sed" <<EOF
#!/bin/sh
case "\${1:-}" in ('/^$/d') echo hit >> "$hit"; exit 1 ;; esac
exec "$REAL_SED" "\$@"
EOF
  chmod +x "$shims/sed"
  rm -f "$hit"
  expect 1 "can't write" \
    env PATH="$shims:$PATH" HOME="$T/home-alice" AGENT_MAILBOX_NAME= "$SH" "$CLI" later "$m2"
  [ -s "$hit" ] || { echo "stand-in sed for later_write was not reached" >&2; return 1; }
  expect 0 "^$m1$" as alice later
  rm -f "$shims/sed"

  # later_write: sort -u printing partial output then exiting 2 stops later (checks sort's exit status)
  cat > "$shims/sort" <<EOF
#!/bin/sh
for a in "\$@"; do
  if [ "\$a" = "-u" ]; then echo hit >> "$hit"; head -n 1; exit 2; fi
done
exec "$REAL_SORT" "\$@"
EOF
  chmod +x "$shims/sort"
  rm -f "$hit"
  expect 1 "can't write" \
    env PATH="$shims:$PATH" HOME="$T/home-alice" AGENT_MAILBOX_NAME= "$SH" "$CLI" later "$m2"
  [ -s "$hit" ] || { echo "stand-in partial sort for later_write was not reached" >&2; return 1; }
  expect 0 "^$m1$" as alice later

  # later_write: sort -u printing nothing and exiting 0 stops later (checks non-empty output guard)
  cat > "$shims/sort" <<EOF
#!/bin/sh
for a in "\$@"; do
  if [ "\$a" = "-u" ]; then echo hit >> "$hit"; exit 0; fi
done
exec "$REAL_SORT" "\$@"
EOF
  chmod +x "$shims/sort"
  rm -f "$hit"
  expect 1 "can't write" \
    env PATH="$shims:$PATH" HOME="$T/home-alice" AGENT_MAILBOX_NAME= "$SH" "$CLI" later "$m2"
  [ -s "$hit" ] || { echo "stand-in empty sort for later_write was not reached" >&2; return 1; }
  expect 0 "^$m1$" as alice later
  rm -f "$shims/sort"

  as alice consume "$m1" "$m2" >/dev/null
}

@test "an inbox is listed from a current folder that can't be entered" {
  [ "$(id -u)" -ne 0 ] || skip "root can enter any folder"
  as bob send alice cwd1 "$T/body.md" >/dev/null
  mkdir "$T/closed"
  ( cd "$T/closed" && chmod 000 . && expect 0 "-bob-cwd1[.]md$" as alice list ) || { chmod 700 "$T/closed"; return 1; }
  chmod 700 "$T/closed"
  as alice consume "$(as alice list | head -n 1)" >/dev/null
}

@test "watch doesn't say there's no mail when it can't check the messages' names" {
  local shims="$T/s-watch" hit="$T/s-watch.hit"
  mkdir -p "$shims"
  as bob send alice wat1 "$T/body.md" >/dev/null
  printf '#!/bin/sh\ncase "$*" in (-Eq*.md*) echo hit >> "%s"; exit 2 ;; esac\nexec "%s" "$@"\n' "$hit" "$REAL_GREP" > "$shims/grep"
  chmod +x "$shims/grep"
  # (it retries first: ten tries in a row, one a second here)
  expect 1 "can't read the store .10 tries in a row" \
    env PATH="$shims:$PATH" HOME="$T/home-alice" AGENT_MAILBOX_NAME= "$SH" "$CLI" watch 1 40
  [ -s "$hit" ] || { echo "stand-in grep was not reached" >&2; return 1; }
  as alice consume "$(as alice list | head -n 1)" >/dev/null
}
