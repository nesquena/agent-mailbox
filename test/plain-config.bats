#!/usr/bin/env bats
# Config reading, session name lookup, store id hashing, doctor and watch --also under failed tools.

load helpers

as() { local a=$1; shift; HOME="$T/home-$a" AGENT_MAILBOX_NAME= "$SH" "$CLI" "$@"; }

setup_file() {
  export BATS_NO_PARALLELIZE_WITHIN_FILE=true
  export T; T=$(workdir)
  export REAL_SED; REAL_SED=$(command -v sed)
  export REAL_TAIL; REAL_TAIL=$(command -v tail)
  export REAL_TR; REAL_TR=$(command -v tr)
  export REAL_CUT; REAL_CUT=$(command -v cut)
  export REAL_AWK; REAL_AWK=$(command -v awk)
  export REAL_SHA256SUM; REAL_SHA256SUM=$(command -v sha256sum 2>/dev/null || true)
  export REAL_SHASUM; REAL_SHASUM=$(command -v shasum 2>/dev/null || true)

  for a in alice bob; do
    as "$a" setup --store "$T/store" --adapter dir --name "$a" >/dev/null
  done
  as alice init >/dev/null
  as alice register --kind worker --about "agent alice" --no-key >/dev/null
  as bob register --kind worker --about "agent bob" --no-key >/dev/null

  # second store with non-default root and branch
  mkdir -p "$T/store-custom"
  HOME="$T/home-custom" AGENT_MAILBOX_NAME= "$SH" "$CLI" setup \
    --store "$T/store-custom" --adapter dir --root custom-box --branch custom-branch --name alice-dev --human owner >/dev/null
  HOME="$T/home-custom" AGENT_MAILBOX_NAME= "$SH" "$CLI" init >/dev/null
  HOME="$T/home-custom" AGENT_MAILBOX_NAME= "$SH" "$CLI" register --kind worker --about "alice dev" --no-key >/dev/null
  printf 'hello\n' > "$T/body.md"
}

make_hasher_shims() {
  local dir=$1 body=$2
  mkdir -p "$dir"
  cat > "$dir/sha256sum" <<EOF
#!/bin/sh
$body
EOF
  cat > "$dir/shasum" <<EOF
#!/bin/sh
$body
EOF
  chmod +x "$dir/sha256sum" "$dir/shasum"
}

@test "cfg matches the old sed|tail pipeline across edge cases, shells and locales" {
  local utf_loc="" loc shbin shells=""
  for loc in C.UTF-8 en_US.UTF-8; do
    if LC_ALL="$loc" locale >/dev/null 2>&1; then utf_loc=$loc; break; fi
  done
  # collect shells to test: TEST_SHELL, dash, /bin/bash (bash 3.2 on macOS), bash, and busybox ash if present
  for shbin in "$SH" /opt/homebrew/bin/dash "$(command -v dash 2>/dev/null || true)" /bin/bash "$(command -v bash 2>/dev/null || true)"; do
    [ -n "$shbin" ] && [ -x "$shbin" ] || continue
    case " $shells " in (*" $shbin "*) ;; (*) shells="$shells $shbin" ;; esac
  done
  local bb; bb=$(command -v busybox 2>/dev/null || true)

  local cfgdir="$T/cfg-table"
  mkdir -p "$cfgdir"

  # Build one config per table row and compare whoami's `store:` value against the old LC_ALL=C sed|tail pipeline.
  # Format: <case-id>|<config content written with printf>
  local cases='
plain|store = /tmp/plain\n
no-spaces|store=/tmp/nospace\n
ws-around-eq|store \t\r\013\014= \t\r\013\014/tmp/ws-eq\n
trailing-spaces|store = /tmp/trail   \t \n
trailing-cr|store = /tmp/crlf\r\n
last-wins|store = /tmp/first\nstore = /tmp/second\n
last-empty|store = /tmp/first\nstore =\n
last-ws-empty|store = /tmp/first\nstore =   \t\r\013\014\n
only-at-start| store = /tmp/indented\n# store = /tmp/comment\nxstore = /tmp/prefix\nstore2 = /tmp/suffix\nother = store = /tmp/mid\n
no-eq-ignored|store = /tmp/keep\nstore   \nstore extra = /tmp/nope\n
blank-lines-only|\n\n
equals-in-val|store = a=b==c=\n
eq-right-after|store ==/tmp/eq\n
globs-in-val|store = * ? [a-z] [!x] [foo] ]bar\n
backslashes|store = \\a\\b\\\\c\\*\\?\\n\\\n
invalid-utf8|store =   \377\200\376  \n
trunc-utf8|store = \t\r\013\014\303\342\200  \n
utf8-nbsp|store = \302\240/tmp/nbsp\n
'

  local locales="C"
  [ -z "$utf_loc" ] || locales="$locales $utf_loc"

  local line cid spec f old_val old_hex got_hex
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    cid=${line%%|*}
    spec=${line#*|}
    f="$cfgdir/$cid.conf"
    # shellcheck disable=SC2059
    printf "$spec" > "$f"
    # Reference: exact old pipeline under LC_ALL=C (as bin/agent-mailbox runs)
    old_val=$(LC_ALL=C cat -- "$f" | LC_ALL=C sed -n 's/^store[[:space:]]*=[[:space:]]*//p' | LC_ALL=C tail -n 1)
    if [ -n "$old_val" ]; then
      old_hex=$(printf 'store:   %s\n' "$old_val" | od -An -tx1 | tr -s ' ')
    else
      old_hex=$(printf 'store:   <unset>\n' | od -An -tx1 | tr -s ' ')
    fi

    for loc in $locales; do
      for shbin in $shells; do
        got_hex=$(LC_ALL="$loc" HOME="$T/home-table" AGENT_MAILBOX_CONFIG="$f" "$shbin" "$CLI" whoami | LC_ALL=C grep '^store:   ' | od -An -tx1 | tr -s ' ')
        if [ "$got_hex" != "$old_hex" ]; then
          printf 'case %s (%s, %s) mismatch:\n  old: %s\n  got: %s\n' "$cid" "$shbin" "$loc" "$old_hex" "$got_hex" >&2
          return 1
        fi
      done
      if [ -n "$bb" ]; then
        got_hex=$(LC_ALL="$loc" HOME="$T/home-table" AGENT_MAILBOX_CONFIG="$f" "$bb" ash "$CLI" whoami | LC_ALL=C grep '^store:   ' | od -An -tx1 | tr -s ' ')
        if [ "$got_hex" != "$old_hex" ]; then
          printf 'case %s (busybox ash, %s) mismatch:\n  old: %s\n  got: %s\n' "$cid" "$loc" "$old_hex" "$got_hex" >&2
          return 1
        fi
      fi
    done
  done <<EOF
$cases
EOF

  # A line that reads as a file name pattern isn't one, whatever is in the folder the command is run from
  mkdir -p "$cfgdir/cwd"; : > "$cfgdir/cwd/store=other"
  printf 'store=*\n' > "$cfgdir/glob.conf"
  got_hex=$(cd "$cfgdir/cwd" && HOME="$T/home-table" AGENT_MAILBOX_CONFIG="$cfgdir/glob.conf" "$(command -v "$SH")" "$CLI" whoami | grep '^store: ')
  [ "$got_hex" = 'store:   *' ] || { printf 'store=* read as [%s]\n' "$got_hex" >&2; return 1; }

  # A config of a few thousand lines stays fast and still picks the last matching line.
  local big="$cfgdir/big.conf"
  awk 'BEGIN { for (i = 1; i <= 3000; i++) print "# comment " i " other = val_" i; print "store = /tmp/big-last" }' > "$big"
  local t0 t1
  t0=$(date +%s)
  expect 0 "^store:   /tmp/big-last$" env HOME="$T/home-table" AGENT_MAILBOX_CONFIG="$big" "$SH" "$CLI" whoami
  t1=$(date +%s)
  [ $((t1 - t0)) -lt 5 ] || { echo "3000-line config took $((t1 - t0))s" >&2; return 1; }
}

@test "config reading (root, branch, adapter, store, name, key, setup) never needs sed or tail" {
  local shims="$T/s-cfg" hit="$T/s-cfg.hit" mode
  mkdir -p "$shims"

  # Test both killed and partial-output-then-killed stand-ins for each tool in the old sed|tail pipe.
  for mode in kill-sed partial-sed kill-tail partial-tail; do
    rm -f "$shims/sed" "$shims/tail" "$hit"
    case "$mode" in
      (kill-sed)
        printf '#!/bin/sh\necho sed >> "%s"\nkill -KILL $$\n' "$hit" > "$shims/sed"
        chmod +x "$shims/sed" ;;
      (partial-sed)
        printf '#!/bin/sh\necho sed >> "%s"\nprintf "alice\\n"\nkill -KILL $$\n' "$hit" > "$shims/sed"
        chmod +x "$shims/sed" ;;
      (kill-tail)
        printf '#!/bin/sh\necho tail >> "%s"\nkill -KILL $$\n' "$hit" > "$shims/tail"
        chmod +x "$shims/tail" ;;
      (partial-tail)
        printf '#!/bin/sh\necho tail >> "%s"\nprintf "alice\\n"\nkill -KILL $$\n' "$hit" > "$shims/tail"
        chmod +x "$shims/tail" ;;
    esac

    # whoami reads custom store, adapter, root, branch, name, and key without sed or tail
    printf 'key = %s/custom-key\n' "$T" >> "$T/home-custom/.config/agent-mailbox/config"
    run env PATH="$shims:$PATH" HOME="$T/home-custom" AGENT_MAILBOX_NAME= "$SH" "$CLI" whoami
    # restore config to clean state for next iteration
    grep -v '^key = ' "$T/home-custom/.config/agent-mailbox/config" > "$T/home-custom/.config/agent-mailbox/config.tmp"
    mv "$T/home-custom/.config/agent-mailbox/config.tmp" "$T/home-custom/.config/agent-mailbox/config"
    [ "$status" -eq 0 ] || { printf '%s whoami failed (%s):\n%s\n' "$mode" "$status" "$output" >&2; return 1; }
    printf '%s\n' "$output" | grep -Fq "store:   $T/store-custom" || { printf '%s wrong store:\n%s\n' "$mode" "$output" >&2; return 1; }
    printf '%s\n' "$output" | grep -Eq "^adapter: dir$" || { printf '%s wrong adapter:\n%s\n' "$mode" "$output" >&2; return 1; }
    printf '%s\n' "$output" | grep -Eq "^root:    custom-box$" || { printf '%s wrong root:\n%s\n' "$mode" "$output" >&2; return 1; }
    printf '%s\n' "$output" | grep -Eq "^branch:  custom-branch$" || { printf '%s wrong branch:\n%s\n' "$mode" "$output" >&2; return 1; }
    printf '%s\n' "$output" | grep -Eq "^name:    alice-dev$" || { printf '%s wrong name:\n%s\n' "$mode" "$output" >&2; return 1; }
    printf '%s\n' "$output" | grep -Fq "key:     $T/custom-key" || { printf '%s wrong key:\n%s\n' "$mode" "$output" >&2; return 1; }
    [ ! -s "$hit" ] || { echo "$mode: whoami unexpectedly called $(cat "$hit")" >&2; return 1; }

    # list on custom root/branch reaches custom-box without falling back to mailbox/main
    expect 3 "^no mail for alice-dev$" \
      env PATH="$shims:$PATH" HOME="$T/home-custom" AGENT_MAILBOX_NAME= "$SH" "$CLI" list

    # setup updating one field preserves existing store, adapter, root, branch, name, key without sed or tail
    local scfg="$T/setup-$mode.conf"
    cat > "$scfg" <<EOF
store = $T/store-custom
adapter = dir
root = custom-box
branch = custom-branch
name = alice-dev
human = owner
key = $T/custom-key
EOF
    expect 0 "^wrote " env PATH="$shims:$PATH" HOME="$T/home-custom" AGENT_MAILBOX_CONFIG="$scfg" AGENT_MAILBOX_NAME= "$SH" "$CLI" setup --human newowner
    grep -Fq "store = $T/store-custom" "$scfg"
    grep -Eq "^adapter = dir$" "$scfg"
    grep -Eq "^root = custom-box$" "$scfg"
    grep -Eq "^branch = custom-branch$" "$scfg"
    grep -Eq "^name = alice-dev$" "$scfg"
    grep -Eq "^human = newowner$" "$scfg"
    grep -Fq "key = $T/custom-key" "$scfg"
    [ ! -s "$hit" ] || { echo "$mode: setup unexpectedly called $(cat "$hit")" >&2; return 1; }
  done
}

@test "setup says when it drops the config's key, and the line it gives brings the key back" {
  local h="$T/home-keyline" c="$T/keyline.conf" k="$T/keyline key" line
  mkdir -p "$h"
  printf 'store = %s\nadapter = dir\nname = alice\nkey = %s\n' "$T/store" "$k" > "$c"
  kl() { env HOME="$h" AGENT_MAILBOX_CONFIG="$c" AGENT_MAILBOX_NAME= "$SH" "$CLI" "$@"; }

  # the same name and store keep the line, and say nothing of it
  run kl setup --human jo
  [ "$status" -eq 0 ]
  [ "$output" = "wrote $c" ]
  # another store drops it, and says so
  run kl setup --store "$T/store-custom"
  [ "$status" -eq 0 ]
  line=$(printf '%s\n' "$output" | sed -n 's/.*put this line back in the config: //p')
  [ "$line" = "key = $k" ] || { echo "$output" >&2; return 1; }
  run grep '^key' "$c"
  [ "$status" -eq 1 ]
  # with no key line there's nothing to say
  run kl setup --store "$T/store"
  [ "$status" -eq 0 ]
  [ "$output" = "wrote $c" ]
  printf '%s\n' "$line" >> "$c"
  run kl whoami
  printf '%s\n' "$output" | grep -Fq "key:     $k" || { echo "$output" >&2; return 1; }
  # another name drops it too
  run kl setup --name bob
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -Fq "no longer names the signing key $k" || { echo "$output" >&2; return 1; }
  # when the line can't be shown, the config stays as it was
  printf '%s\n' "$line" >> "$c"; cp "$c" "$c.was"
  mkdir -p "$T/s-nosed"; printf '#!/bin/sh\nexit 1\n' > "$T/s-nosed/sed"; chmod +x "$T/s-nosed/sed"
  expect 1 "can't work out the config's key line" \
    env PATH="$T/s-nosed:$PATH" HOME="$h" AGENT_MAILBOX_CONFIG="$c" AGENT_MAILBOX_NAME= "$SH" "$CLI" setup --name carol
  cmp "$c" "$c.was"
}

@test "session_name never needs tr" {
  local shims="$T/s-tr" hit="$T/s-tr.hit" state="$T/home-alice/.local/state/agent-mailbox" mode
  mkdir -p "$shims" "$state/sessions"

  # tr killed or returning partial output on `-d ' \n'` is never called by session_name
  printf ' alice-dev \n' > "$state/sessions/s-tr"
  for mode in kill partial; do
    rm -f "$hit"
    if [ "$mode" = kill ]; then
      cat > "$shims/tr" <<EOF
#!/bin/sh
if [ "\${1:-}" = "-d" ] && [ "\${2:-}" = ' \\n' ]; then echo hit >> "$hit"; kill -KILL \$\$; fi
exec "$REAL_TR" "\$@"
EOF
    else
      cat > "$shims/tr" <<EOF
#!/bin/sh
if [ "\${1:-}" = "-d" ] && [ "\${2:-}" = ' \\n' ]; then echo hit >> "$hit"; printf 'alice'; kill -KILL \$\$; fi
exec "$REAL_TR" "\$@"
EOF
    fi
    chmod +x "$shims/tr"
    expect 0 "^name:    alice-dev$" \
      env PATH="$shims:$PATH" HOME="$T/home-alice" AGENT_MAILBOX_SESSION=s-tr AGENT_MAILBOX_NAME= "$SH" "$CLI" whoami
    [ ! -s "$hit" ] || { echo "session_name ($mode) unexpectedly called tr" >&2; return 1; }
  done
  rm -f "$state/sessions/s-tr"
}

@test "session_name stops when unreadable, keeps empty fallback, and skips when a name is given" {
  local state="$T/home-alice/.local/state/agent-mailbox"
  mkdir -p "$state/sessions"

  # Empty (or whitespace-only) session record keeps today's fallback to cfg name
  : > "$state/sessions/s-empty"
  expect 0 "^name:    alice$" \
    env HOME="$T/home-alice" AGENT_MAILBOX_SESSION=s-empty AGENT_MAILBOX_NAME= "$SH" "$CLI" whoami
  printf '   \n\n' > "$state/sessions/s-empty"
  expect 0 "^name:    alice$" \
    env HOME="$T/home-alice" AGENT_MAILBOX_SESSION=s-empty AGENT_MAILBOX_NAME= "$SH" "$CLI" whoami
  rm -f "$state/sessions/s-empty"

  # Unreadable session record stops naming the file and --as / AGENT_MAILBOX_NAME;
  # both --as and AGENT_MAILBOX_NAME skip reading it.
  if [ "$(id -u)" -ne 0 ]; then
    local sf="$state/sessions/s-unreadable"
    printf 'alice-dev\n' > "$sf"
    chmod 000 "$sf"
    run env HOME="$T/home-alice" AGENT_MAILBOX_SESSION=s-unreadable AGENT_MAILBOX_NAME= "$SH" "$CLI" whoami
    local rc=$status out=$output
    if [ "$rc" -ne 1 ]; then
      chmod 600 "$sf"; rm -f "$sf"
      printf 'unreadable session record exited %s, wanted 1:\n%s\n' "$rc" "$out" >&2; return 1
    fi
    printf '%s\n' "$out" | grep -Fq "$sf" || { chmod 600 "$sf"; rm -f "$sf"; printf 'missing file path:\n%s\n' "$out" >&2; return 1; }
    printf '%s\n' "$out" | grep -Fq -- "--as" || { chmod 600 "$sf"; rm -f "$sf"; printf 'missing --as hint:\n%s\n' "$out" >&2; return 1; }
    printf '%s\n' "$out" | grep -Fq "AGENT_MAILBOX_NAME" || { chmod 600 "$sf"; rm -f "$sf"; printf 'missing AGENT_MAILBOX_NAME hint:\n%s\n' "$out" >&2; return 1; }

    expect 0 "^name:    bob$" \
      env HOME="$T/home-alice" AGENT_MAILBOX_SESSION=s-unreadable AGENT_MAILBOX_NAME= "$SH" "$CLI" --as bob whoami
    expect 0 "^name:    bob$" \
      env HOME="$T/home-alice" AGENT_MAILBOX_SESSION=s-unreadable AGENT_MAILBOX_NAME=bob "$SH" "$CLI" whoami
    chmod 600 "$sf"

    # The records' folder, when it can't be searched, hides whether there is one, so that stops too
    chmod 000 "$state/sessions"
    run env HOME="$T/home-alice" AGENT_MAILBOX_SESSION=s-unreadable AGENT_MAILBOX_NAME= "$SH" "$CLI" whoami
    chmod 700 "$state/sessions"
    [ "$status" -eq 1 ] || { printf 'with its folder unsearchable, whoami exited %s, wanted 1:\n%s\n' "$status" "$output" >&2; return 1; }
    printf '%s\n' "$output" | grep -Fq "can't read this session's name from $sf" || { printf 'unexpected output:\n%s\n' "$output" >&2; return 1; }
    rm -f "$sf"

    # A relative state folder, from a folder that can't be searched: no record, and no hang looking for one
    mkdir -p "$T/shut"
    cd "$T/shut"; chmod 000 .
    run env HOME="$T/home-alice" AGENT_MAILBOX_STATE=rel AGENT_MAILBOX_SESSION=s-none AGENT_MAILBOX_NAME= \
      "$(command -v "$SH")" "$CLI" whoami
    chmod 700 "$T/shut"; cd "$T"
    [ "$status" -eq 0 ] || { printf 'a relative state folder: whoami exited %s, wanted 0:\n%s\n' "$status" "$output" >&2; return 1; }
  fi

  # A read that fails partway stops as well: what it gave could be another agent's name
  local shims="$T/s-cat"; mkdir -p "$shims"
  printf 'alice-dev\n' > "$state/sessions/s-cut"
  printf '#!/bin/sh\ncase "$*" in (*/sessions/*) printf bob; exit 1 ;; esac\nexec "%s" "$@"\n' "$(command -v cat)" > "$shims/cat"
  chmod +x "$shims/cat"
  expect 1 "can't read this session's name" \
    env PATH="$shims:$PATH" HOME="$T/home-alice" AGENT_MAILBOX_SESSION=s-cut AGENT_MAILBOX_NAME= "$SH" "$CLI" whoami
  rm -f "$state/sessions/s-cut"

  # No state folder at all, or a session with no record, is no name for the session: the config's is used
  expect 0 "^name:    alice$" \
    env HOME="$T/home-alice" AGENT_MAILBOX_STATE="$T/no/such/state" AGENT_MAILBOX_SESSION=s-none AGENT_MAILBOX_NAME= "$SH" "$CLI" whoami
  expect 0 "^name:    alice$" \
    env HOME="$T/home-alice" AGENT_MAILBOX_SESSION=s-none AGENT_MAILBOX_NAME= "$SH" "$CLI" whoami
}

@test "session_name reads every form of record as before" {
  local state="$T/home-alice/.local/state/agent-mailbox" spec want got
  mkdir -p "$state/sessions"
  # (the reference is the tr it replaced; an odd name still shows in whoami, so nothing else need accept it)
  for spec in 'alice-dev' 'alice-dev\n' ' al ice\n-dev \n\n' 'alice\n-dev' 'a\\tb\\n' '* ?\n' '\tbob\n' 'bob\r\n'; do
    # shellcheck disable=SC2059
    printf "$spec" > "$state/sessions/s-form"
    want=$(LC_ALL=C tr -d ' \n' < "$state/sessions/s-form")
    got=$(cd "$ROOTDIR" && HOME="$T/home-alice" AGENT_MAILBOX_SESSION=s-form AGENT_MAILBOX_NAME= "$SH" "$CLI" whoami 2>&1 | grep '^name: ')
    [ "$got" = "name:    $want" ] || { printf 'record %s: got [%s], wanted [%s]\n' "$spec" "$got" "$want" >&2; return 1; }
  done
  rm -f "$state/sessions/s-form"
}

@test "sha keeps exact store ids and never needs cut" {
  local ghome="$T/home-golden" gstate="$T/home-golden/.local/state/agent-mailbox"
  local expected_id
  expected_id=$(printf '%s' "$T/store|mailbox|main" | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-16)
  [ "${#expected_id}" -eq 16 ]
  # Pin an invariant literal store string against its precomputed 16-hex SHA-256 prefix
  local fixed_store="/tmp/known-store" fixed_id="a54b2ca78ef3e3f6"
  local got_fixed
  got_fixed=$(printf '%s' "$fixed_store|mailbox|main" | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-16)
  [ "$got_fixed" = "$fixed_id" ]
  # Verify CLI uses the exact 16-hex STORE_ID without ever calling cut (killed or partial-output)
  local shims_cut="$T/s-cut" hit_cut="$T/s-cut.hit"
  mkdir -p "$shims_cut"
  cat > "$shims_cut/cut" <<EOF
#!/bin/sh
echo "cut \$*" >> "$hit_cut"
printf '01234567'
kill -KILL \$\$
EOF
  chmod +x "$shims_cut/cut"
  rm -f "$hit_cut" "$T/home-alice/.local/state/agent-mailbox/run/alice@$expected_id.activity"
  as bob send alice id-check "$T/body.md" >/dev/null
  expect 0 "id-check" env PATH="$shims_cut:$PATH" HOME="$T/home-alice" AGENT_MAILBOX_NAME= "$SH" "$CLI" read
  [ -f "$T/home-alice/.local/state/agent-mailbox/run/alice@$expected_id.activity" ] || {
    echo "expected activity file for store id $expected_id" >&2; return 1
  }
  [ ! -s "$hit_cut" ] || { echo "sha/read unexpectedly called cut: $(cat "$hit_cut")" >&2; return 1; }
  local mf; mf=$(as alice list | head -n 1)
  as alice consume "$mf" >/dev/null

  # Verify the literal precomputed id a54b2ca78ef3e3f6 directly through setup's pins folder lookup
  mkdir -p "$gstate/pins/$fixed_id"
  printf 'dummy\n' > "$gstate/pins/$fixed_id/alice"
  expect 0 "stay with the old store settings" \
    env HOME="$ghome" AGENT_MAILBOX_STORE="$fixed_store" AGENT_MAILBOX_ADAPTER=dir AGENT_MAILBOX_NAME=alice \
      "$SH" "$CLI" setup --store "$T/store" --adapter dir --name alice
}

@test "sha rejects failed, partial or malformed hasher output across callers" {
  local expected_id
  expected_id=$(printf '%s' "$T/store|mailbox|main" | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-16)
  # 1. Failed, killed, partial-output, short, and non-lowercase-hex hashers stop load_adapter
  local shims="$T/s-sha" hit="$T/s-sha.hit" mode
  for mode in partial-kill full-exit1 empty-exit0 short-exit0 upper-exit0 badchar-exit0 kill; do
    rm -f "$hit"
    case "$mode" in
      (kill)          make_hasher_shims "$shims" "echo hit >> '$hit'; kill -KILL \$\$" ;;
      (partial-kill)  make_hasher_shims "$shims" "echo hit >> '$hit'; printf '01234567'; kill -KILL \$\$" ;;
      (full-exit1)    make_hasher_shims "$shims" "echo hit >> '$hit'; printf '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef  -\n'; exit 1" ;;
      (empty-exit0)   make_hasher_shims "$shims" "echo hit >> '$hit'; exit 0" ;;
      (short-exit0)   make_hasher_shims "$shims" "echo hit >> '$hit'; printf '01234567  -\n'; exit 0" ;;
      (upper-exit0)   make_hasher_shims "$shims" "echo hit >> '$hit'; printf '0123456789ABCDEF  -\n'; exit 0" ;;
      (badchar-exit0) make_hasher_shims "$shims" "echo hit >> '$hit'; printf '0123456789abcdeg  -\n'; exit 0" ;;
    esac
    expect 1 "can't work out this store's id" \
      env PATH="$shims:$PATH" HOME="$T/home-alice" AGENT_MAILBOX_NAME= "$SH" "$CLI" list
    [ -s "$hit" ] || { echo "hasher shim ($mode) was not reached" >&2; return 1; }
  done

  # 2. With neither hasher installed, there's no id either (a PATH of links to every other tool)
  local bare="$T/s-nohash" p
  mkdir -p "$bare"
  for p in /bin /usr/bin /usr/local/bin /opt/homebrew/bin; do ln -s "$p"/* "$bare/" 2>/dev/null || true; done
  rm -f "$bare/sha256sum" "$bare/shasum"
  expect 1 "can't work out this store's id" \
    env PATH="$bare" HOME="$T/home-alice" AGENT_MAILBOX_NAME= "$(command -v "$SH")" "$CLI" list

  # 3. Caller check: trust stops when the 2nd sha call (key fingerprint) fails or prints partial output
  if command -v ssh-keygen >/dev/null 2>&1; then
    as dave setup --store "$T/store" --adapter dir --name dave >/dev/null
    as dave register --kind worker --about "agent dave" >/dev/null
    local cnt="$T/s-sha-cnt"
    for mode in partial-kill full-exit1; do
      rm -f "$cnt" "$T/home-alice/.local/state/agent-mailbox/pins/$expected_id/dave"
      local real_h="" real_a=""
      if [ -n "$REAL_SHA256SUM" ]; then real_h=$REAL_SHA256SUM; else real_h=$REAL_SHASUM; real_a="-a 256"; fi
      if [ "$mode" = partial-kill ]; then
        make_hasher_shims "$shims" "echo x >> '$cnt'; if [ \$(wc -l < '$cnt') -ge 2 ]; then printf 'deadbeef'; kill -KILL \$\$; fi; exec '$real_h' $real_a"
      else
        make_hasher_shims "$shims" "echo x >> '$cnt'; if [ \$(wc -l < '$cnt') -ge 2 ]; then printf '0123456789abcdef  -\n'; exit 1; fi; exec '$real_h' $real_a"
      fi
      expect 1 "can't work out the fingerprint of dave's key" \
        env PATH="$shims:$PATH" HOME="$T/home-alice" AGENT_MAILBOX_NAME= "$SH" "$CLI" trust dave
      [ ! -e "$T/home-alice/.local/state/agent-mailbox/pins/$expected_id/dave" ] || {
        echo "trust wrote a pin after failed sha ($mode)" >&2; return 1
      }
    done
  fi

  # 4. Caller check: cfg_matches_store stops when the 2nd sha call fails during watch in a session
  local real_h="" real_a="" cnt2="$T/s-sha-cfg.cnt"
  if [ -n "$REAL_SHA256SUM" ]; then real_h=$REAL_SHA256SUM; else real_h=$REAL_SHASUM; real_a="-a 256"; fi
  rm -f "$cnt2"
  make_hasher_shims "$shims" "echo x >> '$cnt2'; if [ \$(wc -l < '$cnt2') -ge 2 ]; then printf '01234567'; kill -KILL \$\$; fi; exec '$real_h' $real_a"
  expect 1 "can't work out the store's id for" \
    env PATH="$shims:$PATH" HOME="$T/home-alice" AGENT_MAILBOX_SESSION=s-sha-cfg AGENT_MAILBOX_NAME= "$SH" "$CLI" watch 1 1
}

@test "doctor reports when it can't work out the store's id and goes on with other checks" {
  local shims="$T/s-doc" cnt="$T/s-doc.cnt"
  local cdir="$T/doc-claude"
  mkdir -p "$shims" "$cdir"
  # Configure a Claude settings.json pointing to this repo's wake hook so a check AFTER STORE_ID runs too
  printf '{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"%s/hooks/claude-rewake.sh"}]}]}}\n' "$ROOTDIR" > "$cdir/settings.json"

  # 1. Every hasher call fails (partial output then killed)
  make_hasher_shims "$shims" "printf '01234567'; kill -KILL \$\$"
  run env PATH="$shims:$PATH" HOME="$T/home-alice" CLAUDE_CONFIG_DIR="$cdir" AGENT_MAILBOX_NAME= "$SH" "$CLI" doctor
  [ "$status" -eq 1 ] || { printf 'doctor exited %s, wanted 1:\n%s\n' "$status" "$output" >&2; return 1; }
  printf '%s\n' "$output" | grep -Fq "FAIL can't work out this store's id" || { printf 'missing store id FAIL:\n%s\n' "$output" >&2; return 1; }
  printf '%s\n' "$output" | grep -Fq "ok   a store is configured" || { printf 'missing earlier check:\n%s\n' "$output" >&2; return 1; }
  printf '%s\n' "$output" | grep -Fq "info wake hook runs this CLI" || { printf 'missing post-STORE_ID hook check:\n%s\n' "$output" >&2; return 1; }
  ! printf '%s\n' "$output" | grep -Fq "no watcher for alice is running on this store" || {
    printf 'doctor still ran watcher check with empty STORE_ID:\n%s\n' "$output" >&2; return 1
  }

  # 2. Only doctor's own STORE_ID call (3rd sha call, after load_adapter and dstat) fails
  local real_h="" real_a=""
  if [ -n "$REAL_SHA256SUM" ]; then real_h=$REAL_SHA256SUM; else real_h=$REAL_SHASUM; real_a="-a 256"; fi
  local bad
  for bad in "printf '01234567'; kill -KILL \$\$" "exit 0"; do
    rm -f "$cnt"
    make_hasher_shims "$shims" "echo x >> '$cnt'; if [ \$(wc -l < '$cnt') -ge 3 ]; then $bad; fi; exec '$real_h' $real_a"
    run env PATH="$shims:$PATH" HOME="$T/home-alice" CLAUDE_CONFIG_DIR="$cdir" AGENT_MAILBOX_NAME= "$SH" "$CLI" doctor
    [ "$status" -eq 1 ] || { printf 'doctor (3rd sha: %s) exited %s, wanted 1:\n%s\n' "$bad" "$status" "$output" >&2; return 1; }
    printf '%s\n' "$output" | grep -Fq "ok   the store is reachable and initialized" || { printf 'expected store check ok:\n%s\n' "$output" >&2; return 1; }
    printf '%s\n' "$output" | grep -Fq "FAIL can't work out this store's id" || { printf 'missing store id FAIL:\n%s\n' "$output" >&2; return 1; }
    printf '%s\n' "$output" | grep -Fq "info wake hook runs this CLI" || { printf 'missing post-STORE_ID hook check:\n%s\n' "$output" >&2; return 1; }
    ! printf '%s\n' "$output" | grep -Fq "no watcher for alice is running on this store" || {
      printf 'doctor ran watcher check despite failed STORE_ID:\n%s\n' "$output" >&2; return 1
    }
  done

  # 3. With no store or name there's no id to work out: doctor says what's missing, and nothing about an id
  run env HOME="$T/home-none" AGENT_MAILBOX_NAME= "$SH" "$CLI" doctor
  [ "$status" -eq 1 ] || { printf 'doctor with no store exited %s, wanted 1:\n%s\n' "$status" "$output" >&2; return 1; }
  ! printf '%s\n' "$output" | grep -Eq "store's id|STORE_ID" || { printf 'doctor with no store:\n%s\n' "$output" >&2; return 1; }
}

@test "watch --also stops when checking session-stores fails and still passes when no other store is recorded" {
  local shims="$T/s-also" hit="$T/s-also.hit" state="$T/home-alice/.local/state/agent-mailbox"
  mkdir -p "$shims" "$state/session-stores"
  local ss="$state/session-stores/s-also"
  # Record another store in session-stores/s-also
  printf '1111111111111111 bob %s/other.conf\n' "$T" > "$ss"
  # Mismatched config (names $T/store, while AGENT_MAILBOX_STORE overrides to $T/store-custom)
  local wrong_cfg="$T/home-alice/.config/agent-mailbox/config"

  # Control: real awk sees the other store and refuses the mismatched config
  expect 1 "doesn't name this store" \
    env HOME="$T/home-alice" AGENT_MAILBOX_SESSION=s-also AGENT_MAILBOX_STORE="$T/store-custom" \
      AGENT_MAILBOX_ROOT=custom-box AGENT_MAILBOX_BRANCH=custom-branch AGENT_MAILBOX_ADAPTER=dir \
      AGENT_MAILBOX_CONFIG="$wrong_cfg" AGENT_MAILBOX_NAME=alice-dev "$SH" "$CLI" watch 1 1 --also

  # Killed awk and partial-output-then-failing awk both stop watch --also instead of skipping the check
  local mode
  for mode in kill partial-fail; do
    rm -f "$hit"
    if [ "$mode" = kill ]; then
      cat > "$shims/awk" <<EOF
#!/bin/sh
if [ -n "\${SS_K:-}" ]; then echo hit >> "$hit"; kill -KILL \$\$; fi
exec "$REAL_AWK" "\$@"
EOF
    else
      cat > "$shims/awk" <<EOF
#!/bin/sh
if [ -n "\${SS_K:-}" ]; then echo hit >> "$hit"; printf 'partial'; exit 2; fi
exec "$REAL_AWK" "\$@"
EOF
    fi
    chmod +x "$shims/awk"
    expect 1 "can't read this session's stores" \
      env PATH="$shims:$PATH" HOME="$T/home-alice" AGENT_MAILBOX_SESSION=s-also AGENT_MAILBOX_STORE="$T/store-custom" \
        AGENT_MAILBOX_ROOT=custom-box AGENT_MAILBOX_BRANCH=custom-branch AGENT_MAILBOX_ADAPTER=dir \
        AGENT_MAILBOX_CONFIG="$wrong_cfg" AGENT_MAILBOX_NAME=alice-dev "$SH" "$CLI" watch 1 1 --also
    [ -s "$hit" ] || { echo "awk shim ($mode) was not reached" >&2; return 1; }
  done
  rm -f "$shims/awk"

  # Unreadable session-stores/$SESSION also stops watch --also
  if [ "$(id -u)" -ne 0 ]; then
    chmod 000 "$ss"
    run env HOME="$T/home-alice" AGENT_MAILBOX_SESSION=s-also AGENT_MAILBOX_STORE="$T/store-custom" \
      AGENT_MAILBOX_ROOT=custom-box AGENT_MAILBOX_BRANCH=custom-branch AGENT_MAILBOX_ADAPTER=dir \
      AGENT_MAILBOX_CONFIG="$wrong_cfg" AGENT_MAILBOX_NAME=alice-dev "$SH" "$CLI" watch 1 1 --also
    chmod 600 "$ss"
    [ "$status" -eq 1 ] || { printf 'unreadable session-stores exited %s, wanted 1:\n%s\n' "$status" "$output" >&2; return 1; }
    printf '%s\n' "$output" | grep -Fq "can't read this session's stores" || { printf 'unexpected output:\n%s\n' "$output" >&2; return 1; }
  fi

  # Harmless no-other-stores cases (empty file, or only retired "-" entries): watch --also still runs and times out (exit 2)
  : > "$ss"
  expect 2 "^no mail for alice-dev after 1s$" \
    env HOME="$T/home-alice" AGENT_MAILBOX_SESSION=s-also AGENT_MAILBOX_STORE="$T/store-custom" \
      AGENT_MAILBOX_ROOT=custom-box AGENT_MAILBOX_BRANCH=custom-branch AGENT_MAILBOX_ADAPTER=dir \
      AGENT_MAILBOX_CONFIG="$wrong_cfg" AGENT_MAILBOX_NAME=alice-dev "$SH" "$CLI" watch 1 1 --also

  printf '1111111111111111 bob %s/other.conf\n1111111111111111 bob -\n' "$T" > "$ss"
  expect 2 "^no mail for alice-dev after 1s$" \
    env HOME="$T/home-alice" AGENT_MAILBOX_SESSION=s-also AGENT_MAILBOX_STORE="$T/store-custom" \
      AGENT_MAILBOX_ROOT=custom-box AGENT_MAILBOX_BRANCH=custom-branch AGENT_MAILBOX_ADAPTER=dir \
      AGENT_MAILBOX_CONFIG="$wrong_cfg" AGENT_MAILBOX_NAME=alice-dev "$SH" "$CLI" watch 1 1 --also
  rm -f "$ss"
}
