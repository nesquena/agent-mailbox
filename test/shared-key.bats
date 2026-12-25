#!/usr/bin/env bats
# Per-store signing key enforcement in register (with or without --replace) and warning in doctor (#36).

load helpers

have_ssh() { command -v ssh-keygen >/dev/null 2>&1 && ssh-keygen -Y 2>&1 | grep -Eq 'ssh-keygen -Y (sign|verify)'; }
as() { local a=$1; shift; HOME="$T/home-$a" "$SH" "$CLI" "$@"; }
asc() { local a=$1 c=$2; shift 2; HOME="$T/home-$a" "$SH" "$CLI" --config "$c" "$@"; }
fails() { printf '%s\n%s\n' "$1" "$2" >&2; return 1; }
has() { printf '%s\n' "$output" | grep -Eq -- "$1" || fails "output didn't match /$1/" "$output"; }
hasf() { printf '%s\n' "$output" | grep -Fq -- "$1" || fails "output didn't contain '$1'" "$output"; }
lacks() { ! printf '%s\n' "$output" | grep -Eq -- "$1" || fails "output unexpectedly matched /$1/" "$output"; }
store_id_of() { printf '%s|%s|%s' "$1" "${2:-mailbox}" "${3:-main}" | (sha256sum 2>/dev/null || shasum -a 256) | cut -c1-16; }
key_fp() { cut -d' ' -f1,2 "$1" | (sha256sum 2>/dev/null || shasum -a 256) | cut -c1-16; }
state_of() { printf '%s/.local/state/agent-mailbox\n' "$T/home-$1"; }

make_store() {
  local p=$1 ad=$2
  mkdir -p "$(dirname "$p")"
  if [ "$ad" = git ]; then
    git init -q --bare -b main "$p"
  else
    mkdir -p "$p"
  fi
}

setup_file() {
  export T; T=$(workdir)
}

@test "register (default key, --key, AGENT_MAILBOX_KEY, --replace --key) refuses key pinned in another store on dir and git" {
  have_ssh || skip "ssh-keygen -Y unavailable"
  local ad
  for ad in dir git; do
    local tag="sh-$ad"
    local ext=""
    [ "$ad" != git ] || ext=".git"
    local sa="$T/$tag-a$ext" sb="$T/$tag-b$ext"
    local ca="$T/$tag-a.cfg" cb="$T/$tag-b.cfg"
    local a="alice-$ad"
    make_store "$sa" "$ad"; make_store "$sb" "$ad"
    asc "$a" "$ca" setup --store "$sa" --adapter "$ad" --name "$a" >/dev/null
    asc "$a" "$ca" init >/dev/null
    asc "$a" "$ca" register --kind assistant --about "store a" >/dev/null

    local sid_a kdir
    sid_a=$(store_id_of "$sa")
    kdir="$T/home-$a/.config/agent-mailbox/keys"

    # Store B setup with separate config (same HOME -> same state folder)
    asc "$a" "$cb" setup --store "$sb" --adapter "$ad" --name "$a" >/dev/null
    asc "$a" "$cb" init >/dev/null
    cp "$cb" "$T/$tag-cb.before"

    # 1. Default key reused in store B -> refused, prints runnable command with extra flags, writes no record/inbox
    run asc "$a" "$cb" register --kind assistant --about "store b" --runs-on "box1" --human "ops"
    [ "$status" = 1 ] || fails "default key reuse exit $status ($ad)" "$output"
    hasf "already pinned for '$a' in another store ($sid_a)"
    hasf "ssh-keygen -q -t ed25519 -N '' -f \"\$k/${a}_<label>\""
    hasf "then run this register again with --key '$kdir'/${a}_<label>.pub"
    cmp -s "$T/$tag-cb.before" "$cb" || fails "config modified on refused register ($ad)" ""
    if [ "$ad" = dir ]; then
      [ ! -e "$sb/mailbox/agents/$a.md" ] || fails "record written on refused dir register" ""
      [ ! -e "$sb/mailbox/inbox/$a" ] || fails "inbox created on refused dir register" ""
    else
      ! git --git-dir="$sb" cat-file -e "main:mailbox/agents/$a.md" 2>/dev/null || fails "record committed on refused git register" ""
      ! git --git-dir="$sb" cat-file -e "main:mailbox/inbox/$a/.keep" 2>/dev/null || fails "inbox committed on refused git register" ""
    fi

    # 1b. unset HOME/XDG uses <keys dir>
    run env -u HOME -u XDG_CONFIG_HOME AGENT_MAILBOX_STATE="$(state_of "$a")" AGENT_MAILBOX_KEY="$kdir/$a" "$SH" "$CLI" --config "$cb" register --kind assistant --about "sb"
    [ "$status" = 1 ] || fails "unset HOME reuse exit $status ($ad)" "$output"
    hasf "k=<keys dir>;"

    # 2. --key <storeA.pub> -> refused
    run asc "$a" "$cb" register --kind assistant --about "store b" --key "$kdir/$a.pub"
    [ "$status" = 1 ] || fails "--key reuse exit $status ($ad)" "$output"
    hasf "already pinned for '$a' in another store ($sid_a)"

    # 3. AGENT_MAILBOX_KEY pointing at store A's key -> refused
    run env HOME="$T/home-$a" AGENT_MAILBOX_KEY="$kdir/$a" "$SH" "$CLI" --config "$cb" register --kind assistant --about "store b"
    [ "$status" = 1 ] || fails "AGENT_MAILBOX_KEY reuse exit $status ($ad)" "$output"
    hasf "already pinned for '$a' in another store ($sid_a)"


    # 4. The printed line makes the key, register with it succeeds, and both stores can still be sent to
    printf '%s\n' "$output" | sed -n '/^  k=/{s/<label>/b/;p;}' > "$T/$tag-mk.sh"
    "$SH" "$T/$tag-mk.sh"
    expect 0 "register: $a \(active\)" asc "$a" "$cb" register --kind assistant --about "store b" --key "$kdir/${a}_b.pub"

    printf 'hi\n' > "$T/$tag-body.md"
    asc "$a" "$ca" send "$a" t1 "$T/$tag-body.md" >/dev/null
    asc "$a" "$cb" send "$a" t1 "$T/$tag-body.md" >/dev/null
    run asc "$a" "$ca" read; has "verified: from $a"
    run asc "$a" "$cb" read; has "verified: from $a"

    # 5. register --replace --key <storeA.pub> on store B -> refused, and changes nothing
    if [ "$ad" = dir ]; then
      cp "$sb/mailbox/agents/$a.md" "$T/$tag-b.before.md"
      cp "$sb/mailbox/agents/$a.md.sig" "$T/$tag-b.before.sig"
    else
      git --git-dir="$sb" show "main:mailbox/agents/$a.md" > "$T/$tag-b.before.md"
      git --git-dir="$sb" show "main:mailbox/agents/$a.md.sig" > "$T/$tag-b.before.sig"
    fi
    cp "$cb" "$T/$tag-cb.after"
    run asc "$a" "$cb" register --replace --key "$kdir/$a.pub"
    [ "$status" = 1 ] || fails "--replace reuse exit $status ($ad)" "$output"
    hasf "already pinned for '$a' in another store ($sid_a)"
    cmp -s "$T/$tag-cb.after" "$cb" || fails "config modified on refused --replace ($ad)" ""
    if [ "$ad" = dir ]; then
      cmp -s "$T/$tag-b.before.md" "$sb/mailbox/agents/$a.md" || fails "record modified on refused --replace (dir)" ""
      cmp -s "$T/$tag-b.before.sig" "$sb/mailbox/agents/$a.md.sig" || fails "sig modified on refused --replace (dir)" ""
    else
      git --git-dir="$sb" show "main:mailbox/agents/$a.md" > "$T/$tag-b.after.md"
      git --git-dir="$sb" show "main:mailbox/agents/$a.md.sig" > "$T/$tag-b.after.sig"
      cmp -s "$T/$tag-b.before.md" "$T/$tag-b.after.md" || fails "record modified on refused --replace (git)" ""
      cmp -s "$T/$tag-b.before.sig" "$T/$tag-b.after.sig" || fails "sig modified on refused --replace (git)" ""
    fi
  done
}

@test "same repository with another branch or root is another store; same store re-registering is allowed" {
  have_ssh || skip "ssh-keygen -Y unavailable"

  # Git: another --root and another --branch both count as another store
  local s="$T/same-repo.git" c1="$T/sr-1.cfg" c2="$T/sr-2.cfg" c3="$T/sr-3.cfg" a="bob-sr"
  make_store "$s" git
  asc "$a" "$c1" setup --store "$s" --adapter git --name "$a" --root mailbox --branch main >/dev/null
  asc "$a" "$c1" init >/dev/null
  asc "$a" "$c1" register --kind t --about r1 >/dev/null

  asc "$a" "$c2" setup --store "$s" --adapter git --name "$a" --root alt --branch main >/dev/null
  asc "$a" "$c2" init >/dev/null
  expect 1 "already pinned for '$a' in another store" asc "$a" "$c2" register --kind t --about r2

  asc "$a" "$c3" setup --store "$s" --adapter git --name "$a" --root mailbox --branch other >/dev/null
  asc "$a" "$c3" init >/dev/null
  expect 1 "already pinned for '$a' in another store" asc "$a" "$c3" register --kind t --about r3

  # Dir: another --root counts as another store
  local d="$T/same-dir" d1="$T/sd-1.cfg" d2="$T/sd-2.cfg" da="bob-sd"
  make_store "$d" dir
  asc "$da" "$d1" setup --store "$d" --adapter dir --name "$da" --root mailbox >/dev/null
  asc "$da" "$d1" init >/dev/null
  asc "$da" "$d1" register --kind t --about d1 >/dev/null
  asc "$da" "$d2" setup --store "$d" --adapter dir --name "$da" --root alt >/dev/null
  asc "$da" "$d2" init >/dev/null
  expect 1 "already pinned for '$da' in another store" asc "$da" "$d2" register --kind t --about d2

  # Same store reached again after record removed: allowed on both dir and git
  rm -f "$d/mailbox/agents/$da.md" "$d/mailbox/agents/$da.md.sig"
  expect 0 "register: $da \(active\)" asc "$da" "$d1" register --kind t --about d1-again

  local wt="$T/sr-rm"
  git clone -q -b main "$s" "$wt"
  (cd "$wt" && rm -f "mailbox/agents/$a.md" "mailbox/agents/$a.md.sig" &&
    git add -A && git -c user.name=t -c user.email=t@t commit -q -m "rm rec" && git push -q origin main)
  rm -rf "$wt"
  expect 0 "register: $a \(active\)" asc "$a" "$c1" register --kind t --about r1-again
}

@test "the same mailbox at a new address: doctor and register name the old pin to remove" {
  have_ssh || skip "ssh-keygen -Y unavailable"
  local ad
  for ad in dir git; do
    local s="$T/mv-$ad.git" new="$T/mv-$ad-new.git" c="$T/mv-$ad.cfg" a="erin-$ad" pin
    make_store "$s" "$ad"
    ln -s "$s" "$new"
    asc "$a" "$c" setup --store "$s" --adapter "$ad" --name "$a" >/dev/null
    asc "$a" "$c" init >/dev/null
    asc "$a" "$c" register --kind t --about x >/dev/null
    pin="$(state_of "$a")/pins/$(store_id_of "$s")/$a"
    [ -f "$pin" ] || fails "no pin at $pin" ""
    asc "$a" "$c" setup --store "$new" --adapter "$ad" --name "$a" >/dev/null 2>&1
    run asc "$a" "$c" doctor
    [ "$status" = 0 ] || fails "doctor exit $status ($ad)" "$output"
    hasf "this same mailbox at an address it had before, remove '$pin'"
    if [ "$ad" = dir ]; then rm "$s/mailbox/agents/$a.md" "$s/mailbox/agents/$a.md.sig"
    else
      git clone -q -b main "$s" "$T/mv-wt"
      git -C "$T/mv-wt" rm -q "mailbox/agents/$a.md" "mailbox/agents/$a.md.sig"
      git -C "$T/mv-wt" -c user.name=t -c user.email=t@t commit -q -m "rm rec"
      git -C "$T/mv-wt" push -q origin main
    fi
    run asc "$a" "$c" register --kind t --about x
    [ "$status" = 1 ] || fails "register exit $status ($ad)" "$output"
    hasf "this same mailbox at an address it had before, remove '$pin' and register again"
    rm "$pin"
    expect 0 "register: $a \(active\)" asc "$a" "$c" register --kind t --about x
    run asc "$a" "$c" doctor
    [ "$status" = 0 ] || fails "doctor exit $status after ($ad)" "$output"
    lacks "already pinned for '$a' in another store"
  done
}

@test "unreadable, symlinked, FIFO, directory, NUL-byte, or damaged pins (and symlinked/000 pins dir) do not stop register or warn doctor" {
  have_ssh || skip "ssh-keygen -Y unavailable"
  local ad
  for ad in dir git; do
    local tag="dmg-$ad" ext=""
    [ "$ad" != git ] || ext=".git"
    local s="$T/$tag$ext" c="$T/$tag.cfg" a="carol-$ad"
    make_store "$s" "$ad"
    asc "$a" "$c" setup --store "$s" --adapter "$ad" --name "$a" >/dev/null
    asc "$a" "$c" init >/dev/null
    # Pre-generate key so symlinked/NUL pins can hold its REAL matching fingerprint
    local kdir fp stdir real_pin real_dir
    kdir="$T/home-$a/.config/agent-mailbox/keys"
    mkdir -p -m 700 "$kdir"
    ssh-keygen -q -t ed25519 -N '' -f "$kdir/$a"
    fp=$(key_fp "$kdir/$a.pub")
    stdir="$(state_of "$a")/pins"
    real_pin="$T/$tag-real-pin"
    real_dir="$T/$tag-real-dir"
    mkdir -p "$stdir/1111111111111111" "$stdir/2222222222222222" "$stdir/3333333333333333/$a" "$stdir/4444444444444444" "$stdir/7777777777777777" "$real_dir"
    printf 'not-a-pin\n' > "$stdir/1111111111111111/$a"
    # Real matching fingerprint behind symlinked pin and symlinked store dir (catches missing ! -L checks)
    printf '%s\n' "$fp" > "$real_pin"
    printf '%s\n' "$fp" > "$real_dir/$a"
    ln -s "$real_pin" "$stdir/2222222222222222/$a"
    mkfifo "$stdir/4444444444444444/$a"
    ln -s "$real_dir" "$stdir/5555555555555555"
    # NUL byte in damaged pin: must not match and must emit no bash warning
    printf '%s\000\n' "$fp" > "$stdir/7777777777777777/$a"
    if [ "$(id -u)" != 0 ]; then
      mkdir -p "$stdir/6666666666666666"
      printf '%s\n' "$fp" > "$stdir/6666666666666666/$a"
      chmod 000 "$stdir/6666666666666666/$a"
    fi
    run asc "$a" "$c" register --kind t --about ok
    [ "$status" = 0 ] || fails "register exit $status ($ad)" "$output"
    lacks "ignored null byte|[Pp]ermission denied|cannot open"
    run asc "$a" "$c" doctor
    [ "$status" = 0 ] || fails "doctor exit $status ($ad)" "$output"
    lacks "already pinned for '$a' in another store"
    lacks "ignored null byte"

    # A symlinked or mode-000 $STATE/pins doesn't warn doctor, whatever it holds
    local lhome="$T/$tag-lhome" lc="$T/$tag-l.cfg" la="carol2-$ad" lst lfp
    mkdir -p "$lhome"; lst="$lhome/.local/state/agent-mailbox"
    HOME="$lhome" "$SH" "$CLI" --config "$lc" setup --store "$s" --adapter "$ad" --name "$la" >/dev/null
    HOME="$lhome" "$SH" "$CLI" --config "$lc" register --kind t --about ok >/dev/null
    lfp=$(key_fp "$lhome/.config/agent-mailbox/keys/$la.pub")
    # (another store listed before it, with a key of its own, doesn't end the look)
    mkdir "$lst/pins/0000000000000000" "$lst/pins/8888888888888888"
    echo 0123456789abcdef > "$lst/pins/0000000000000000/$la"
    printf '%s\n' "$lfp" > "$lst/pins/8888888888888888/$la"
    run env HOME="$lhome" "$SH" "$CLI" --config "$lc" doctor
    hasf "already pinned for '$la' in another store (8888888888888888)"
    mv "$lst/pins" "$T/$tag-lpins"
    ln -s "$T/$tag-lpins" "$lst/pins"
    run env HOME="$lhome" "$SH" "$CLI" --config "$lc" doctor
    lacks "already pinned for '$la' in another store"
    rm "$lst/pins"; mv "$T/$tag-lpins" "$lst/pins"
    if [ "$(id -u)" != 0 ]; then
      chmod 000 "$lst/pins"
      run env HOME="$lhome" "$SH" "$CLI" --config "$lc" doctor
      chmod 755 "$lst/pins"
      lacks "already pinned for '$la' in another store"
    fi
  done
}

@test "register --key writes no key into another store's config, and says when AGENT_MAILBOX_KEY hides the new one" {
  have_ssh || skip "ssh-keygen -Y unavailable"
  local ad
  for ad in dir git; do
    local sa="$T/oc-$ad-a.git" sb="$T/oc-$ad-b.git" sc="$T/oc-$ad-c.git" ca="$T/oc-$ad-a.cfg" cb="$T/oc-$ad-b.cfg" ce="$T/oc-$ad-e.cfg" a="gina-$ad" kd
    kd="$T/home-$a/.config/agent-mailbox/keys"
    make_store "$sa" "$ad"; make_store "$sb" "$ad"; make_store "$sc" "$ad"
    asc "$a" "$ca" setup --store "$sa" --adapter "$ad" --name "$a" >/dev/null
    asc "$a" "$ca" init --require-signatures >/dev/null
    asc "$a" "$ca" register --kind t --about a >/dev/null
    HOME="$T/home-$a" AGENT_MAILBOX_STORE="$sb" "$SH" "$CLI" --config "$ca" init --require-signatures >/dev/null
    # a record made before keys were checked: the same key in both stores
    mv "$(state_of "$a")/pins" "$T/oc-$ad-pins"
    HOME="$T/home-$a" AGENT_MAILBOX_STORE="$sb" "$SH" "$CLI" --config "$ca" register --kind t --about b >/dev/null
    cp -R "$T/oc-$ad-pins/." "$(state_of "$a")/pins/"
    run env HOME="$T/home-$a" AGENT_MAILBOX_STORE="$sb" "$SH" "$CLI" --config "$ca" doctor
    hasf "your record's key is already pinned for '$a' in another store"
    # following it with the other store's config changes nothing and says how to make one
    ssh-keygen -q -t ed25519 -N '' -f "$kd/${a}_b"
    cp "$ca" "$T/oc-$ad-a.before"
    run env HOME="$T/home-$a" AGENT_MAILBOX_STORE="$sb" "$SH" "$CLI" --config "$ca" register --replace --key "$kd/${a}_b.pub"
    [ "$status" = 1 ] || fails "exit $status ($ad)" "$output"
    hasf "agent-mailbox --config <new file> setup --store <this store> --adapter $ad --name $a --root mailbox --branch main"
    cmp "$T/oc-$ad-a.before" "$ca"
    # nor does a config where only the adapter differs, the one in use coming from the environment, and it says so
    if [ "$ad" = dir ]; then
      printf 'store = %s\nname = %s\n' "$sb" "$a" > "$ce"
      run env HOME="$T/home-$a" AGENT_MAILBOX_ADAPTER=dir "$SH" "$CLI" --config "$ce" register --replace --key "$kd/${a}_b.pub"
      [ "$status" = 1 ] || fails "exit $status with only the adapter differing" "$output"
      hasf "isn't this store's own (its store, root, branch or adapter differ)"
    fi
    asc "$a" "$cb" setup --store "$sb" --adapter "$ad" --name "$a" --root mailbox --branch main >/dev/null
    run env HOME="$T/home-$a" AGENT_MAILBOX_KEY="$kd/$a" "$SH" "$CLI" --config "$cb" register --replace --key "$kd/${a}_b.pub"
    [ "$status" = 0 ] || fails "exit $status with its own config ($ad)" "$output"
    hasf "AGENT_MAILBOX_KEY ($kd/$a) comes before the config's key, so unset it for this store"
    lacks "names no store"
    # both stores still take signed mail
    printf 'hi\n' > "$T/oc-body.md"
    asc "$a" "$ca" send "$a" t1 "$T/oc-body.md" >/dev/null
    asc "$a" "$cb" send "$a" t1 "$T/oc-body.md" >/dev/null
    run asc "$a" "$cb" doctor
    [ "$status" = 0 ] || fails "doctor exit $status ($ad)" "$output"
    lacks "already pinned"
    # a config that names no store is fine for a name in one store, and gets a warning for a name in two
    # that names the key it replaced; AGENT_MAILBOX_KEY naming the new key itself gets none
    local n
    for n in "h$a" "$a"; do
      printf 'name = %s\nkey = %s\n' "$n" "$kd/$a" > "$ce"
      ssh-keygen -q -t ed25519 -N '' -f "$kd/${n}_e"
      [ "$n" = "$a" ] && set -- --replace || set -- --kind t --about h
      run env HOME="$T/home-$a" AGENT_MAILBOX_STORE="$sb" AGENT_MAILBOX_ADAPTER="$ad" AGENT_MAILBOX_KEY="$kd/${n}_e" \
        "$SH" "$CLI" --config "$ce" register "$@" --key "$kd/${n}_e.pub"
      [ "$status" = 0 ] || fails "exit $status for $n with no store in the config ($ad)" "$output"
      if [ "$n" = "$a" ]; then hasf "$ce names no store, and '$a' is in another store on this machine too"
        hasf "it now names this store's key, instead of $kd/$a"
      else lacks "names no store"; fi
      lacks "comes before the config's key"
    done
    # run again with the key the config names by now, spelled another way there, it has replaced none
    ln -s "$kd" "$T/oc-$ad-keys"; printf 'name = %s\nkey = %s\n' "$a" "$T/oc-$ad-keys/${a}_e" > "$ce"
    run env HOME="$T/home-$a" AGENT_MAILBOX_STORE="$sb" AGENT_MAILBOX_ADAPTER="$ad" "$SH" "$CLI" --config "$ce" register --replace --key "$kd/${a}_e.pub"
    [ "$status" = 0 ] || fails "exit $status with the same key again ($ad)" "$output"
    hasf "$ce names no store"
    lacks "instead of"
    # a missing old key or a named pipe in key = doesn't block or fail, and still names what was replaced
    local fifo="$T/oc-$ad-fifo" missing="$kd/no-such-$ad"
    mkfifo "$fifo"
    for okp in "$fifo" "$missing"; do
      printf 'name = %s\nkey = %s\n' "$a" "$okp" > "$ce"
      run env HOME="$T/home-$a" AGENT_MAILBOX_STORE="$sb" AGENT_MAILBOX_ADAPTER="$ad" "$SH" "$CLI" --config "$ce" register --replace --key "$kd/${a}_e.pub"
      [ "$status" = 0 ] || fails "exit $status with old key $okp ($ad)" "$output"
      hasf "$ce names no store"
      hasf "it now names this store's key, instead of $okp"
    done
    # neither warning comes when no key goes into the config
    set -- env HOME="$T/home-$a" AGENT_MAILBOX_STORE="$sc" AGENT_MAILBOX_ADAPTER="$ad" AGENT_MAILBOX_KEY="$kd/$a" "$SH" "$CLI" --config "$ce"
    "$@" init >/dev/null
    expect 0 "^register: $a \(active\)" "$@" register --kind t --about c --no-key
    lacks "names no store|comes before the config's key"
  done
}

@test "doctor doesn't call a key shared that this store's record doesn't name" {
  have_ssh || skip "ssh-keygen -Y unavailable"
  local ad
  for ad in dir git; do
    local s="$T/nm-$ad.git" o="$T/nm-$ad-o.git" cs="$T/nm-$ad.cfg" co="$T/nm-$ad-o.cfg" cx="$T/nm-$ad-x.cfg" a="fred-$ad"
    make_store "$s" "$ad"; make_store "$o" "$ad"
    asc "$a" "$co" setup --store "$o" --adapter "$ad" --name "$a" >/dev/null
    asc "$a" "$co" init >/dev/null
    asc "$a" "$co" register --kind t --about o >/dev/null
    # the name is another machine's agent in this store
    asc "x$a" "$cx" setup --store "$s" --adapter "$ad" --name "$a" >/dev/null
    asc "x$a" "$cx" init >/dev/null
    asc "x$a" "$cx" register --kind t --about x >/dev/null
    asc "$a" "$cs" setup --store "$s" --adapter "$ad" --name "$a" >/dev/null
    run asc "$a" "$cs" doctor
    hasf "names a key that isn't the one at"
    lacks "already pinned|--replace --key <new.pub>"
    # this agent is registered here without a key
    asc "$a" "$cs" setup --store "$s" --adapter "$ad" --name "$a-nk" >/dev/null
    cp "$T/home-$a/.config/agent-mailbox/keys/$a" "$T/home-$a/.config/agent-mailbox/keys/$a-nk"
    cp "$T/home-$a/.config/agent-mailbox/keys/$a.pub" "$T/home-$a/.config/agent-mailbox/keys/$a-nk.pub"
    cp "$(state_of "$a")/pins/$(store_id_of "$o")/$a" "$(state_of "$a")/pins/$(store_id_of "$o")/$a-nk"
    asc "$a" "$cs" register --kind t --about nk --no-key >/dev/null
    run asc "$a" "$cs" doctor
    hasf "$a-nk is registered and active"
    lacks "already pinned"
  done
}

@test "doctor warns (exit 0) when the record's key is shared, even with the key file missing, stays read-only, and clears after replace" {
  have_ssh || skip "ssh-keygen -Y unavailable"
  local ad
  for ad in dir git; do
    local tag="doc-$ad" ext=""
    [ "$ad" != git ] || ext=".git"
    local s="$T/$tag$ext" c="$T/$tag.cfg" a="dave-$ad"
    make_store "$s" "$ad"
    asc "$a" "$c" setup --store "$s" --adapter "$ad" --name "$a" >/dev/null
    asc "$a" "$c" init --require-signatures >/dev/null

    # Strictly read-only on fresh strict store (no pins/ or .strict created)
    rm -rf "$(state_of "$a")/pins"
    run asc "$a" "$c" doctor
    [ ! -e "$(state_of "$a")/pins" ] || fails "doctor created pins/ or .strict ($ad)" "$(find "$(state_of "$a")/pins")"

    local kdir fp other="abcdef0123456789"
    kdir="$T/home-$a/.config/agent-mailbox/keys"
    # In one store alone there's no warning
    asc "$a" "$c" register --kind t --about orig >/dev/null
    fp=$(key_fp "$kdir/$a.pub")
    run asc "$a" "$c" doctor
    [ "$status" = 0 ] || fails "single-store doctor exit $status ($ad)" "$output"
    lacks "already pinned for '$a' in another store"

    # Seed another store pin with the same key fingerprint (simulating pre-existing key reuse)
    mkdir -p "$(state_of "$a")/pins/$other"
    printf '%s\n' "$fp" > "$(state_of "$a")/pins/$other/$a"
    run asc "$a" "$c" doctor
    [ "$status" = 0 ] || fails "shared-key doctor exit $status ($ad)" "$output"
    hasf "warn your record's key is already pinned for '$a' in another store ($other) on this machine: give this store its own key with register --replace --key <new.pub>"

    # A missing key file still warns: the record names the key
    mv "$kdir/$a" "$T/$tag-moved"
    mv "$kdir/$a.pub" "$T/$tag-moved.pub"
    run asc "$a" "$c" doctor
    hasf "warn your record's key is already pinned for '$a' in another store ($other) on this machine: give this store its own key with register --replace --key <new.pub>"
    mv "$T/$tag-moved" "$kdir/$a"
    mv "$T/$tag-moved.pub" "$kdir/$a.pub"

    # Replacing with a distinct key clears the warning
    ssh-keygen -q -t ed25519 -N '' -f "$kdir/${a}_new"
    expect 0 "replaced key for $a" asc "$a" "$c" register --replace --key "$kdir/${a}_new.pub"
    run asc "$a" "$c" doctor
    [ "$status" = 0 ] || fails "post-replace doctor exit $status ($ad)" "$output"
    lacks "already pinned for '$a' in another store"
  done
}
