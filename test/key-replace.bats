#!/usr/bin/env bats
# register --replace and read-only record signature checks in agents (SIG column) and doctor, on both dir and git stores.

load helpers

have_ssh() { command -v ssh-keygen >/dev/null 2>&1 && ssh-keygen -Y 2>&1 | grep -Eq 'ssh-keygen -Y (sign|verify)'; }
as() { local a=$1; shift; HOME="$T/home-$a" "$SH" "$CLI" "$@"; }
fails() { printf '%s\n%s\n' "$1" "$2" >&2; return 1; }
has() { printf '%s\n' "$output" | grep -Eq -- "$1" || fails "output didn't match /$1/" "$output"; }
hasf() { printf '%s\n' "$output" | grep -Fq -- "$1" || fails "output didn't contain '$1'" "$output"; }
lacks() { ! printf '%s\n' "$output" | grep -Eq -- "$1" || fails "output unexpectedly matched /$1/" "$output"; }
fp() { ssh-keygen -lf "$1" | cut -d' ' -f2; }
state_of() { printf '%s/.local/state/agent-mailbox\n' "$T/home-$1"; }
store_id_of() { printf '%s|%s|%s' "$1" "mailbox" "main" | (sha256sum 2>/dev/null || shasum -a 256) | cut -c1-16; }

# init_store <tag> <dir|git> [strict]
init_store() {
  local tag=$1 ad=$2 strict=${3:-}
  mkdir -p "$T/$tag"
  if [ "$ad" = git ]; then
    git init -q --bare -b main "$T/$tag/store.git"
    STORE="$T/$tag/store.git"
  else
    STORE="$T/$tag/store"
  fi
  AD="$ad"
  as "$tag-a" setup --store "$STORE" --adapter "$ad" --name "$tag-a" >/dev/null
  if [ "$strict" = strict ]; then
    as "$tag-a" init --require-signatures >/dev/null
  else
    as "$tag-a" init >/dev/null
  fi
}

# edit_store <store> <dir|git> <shell cmd run inside tree holding mailbox/>
edit_store() {
  local st=$1 ad=$2 cmd=$3 wt
  if [ "$ad" = git ]; then
    wt="$T/edit-$$-$RANDOM"
    git clone -q -b main "$st" "$wt"
    (cd "$wt" && sh -c "$cmd" && git add -A &&
      git -c user.name=t -c user.email=t@t commit -q -m "tamper" && git push -q origin main)
    rm -rf "$wt"
  else
    (cd "$st" && sh -c "$cmd")
  fi
}

# read_store_file <store> <dir|git> <relpath>
read_store_file() {
  local st=$1 ad=$2 rel=$3
  if [ "$ad" = git ]; then
    git --git-dir="$st" show "main:$rel"
  else
    cat "$st/$rel"
  fi
}

setup_file() {
  export T; T=$(workdir)
}

@test "register --replace validation: unregistered, --no-key, unreadable/CRLF header, old key, leftover .pub, same key, duplicate key, --force" {
  have_ssh || skip "ssh-keygen -Y unavailable"
  local ad st a b c kdir old_k new_k peer_k ret_k
  for ad in dir git; do
    local tag="val-$ad"
    init_store "$tag" "$ad"
    st=$STORE; a="$tag-a"; b="$tag-b"; c="$tag-c"
    kdir="$T/home-$a/.config/agent-mailbox/keys"

    # Not registered yet
    ssh-keygen -q -t ed25519 -N '' -f "$T/$tag-new0"
    expect 1 "isn't registered yet" as "$a" register --replace --key "$T/$tag-new0.pub"

    # Register a with rich fields, unknown header line, and body
    as "$a" register --kind assistant --about "orig about" --runs-on "box1" --watch "60s" \
      --human owner --env cloud --groups "g1 g2" >/dev/null
    as "$b" setup --store "$st" --adapter "$ad" --name "$b" >/dev/null
    as "$b" register --kind peer --about "peer" >/dev/null
    as "$c" setup --store "$st" --adapter "$ad" --name "$c" >/dev/null
    as "$c" register --kind old --about "retired peer" >/dev/null
    as "$c" update --status retired >/dev/null

    # --no-key refused
    expect 1 "can't be used with --no-key" as "$a" register --replace --no-key

    # plain register --force still refused; --replace wants its new key named, whatever key is configured
    expect 1 "unknown option --force" as "$a" register --force
    cp "$kdir/$a" "$T/$tag-orig-key"
    cp "$kdir/$a.pub" "$T/$tag-orig-key.pub"
    expect 1 "needs the new key: --key" as "$a" register --replace
    expect 1 "needs the new key: --key" env AGENT_MAILBOX_KEY="$T/$tag-new0" HOME="$T/home-$a" "$SH" "$CLI" register --replace
    cmp -s "$T/$tag-orig-key" "$kdir/$a" || fails "old private key modified" ""
    cmp -s "$T/$tag-orig-key.pub" "$kdir/$a.pub" || fails "old public key modified" ""

    # --key naming the record's own key replaces nothing, and says so
    expect 0 "the record of $a \(active\) names this key: SHA256:" \
      as "$a" register --replace --key "$kdir/$a.pub"
    lacks 'replaced key for'
    # a taken name points a newcomer at another name, never at --replace
    expect 1 "if that record isn't yours, pick another name" as "$a" register --kind t --about x
    lacks 'register --replace'

    # --key matching another active or retired agent refused
    peer_k="$T/home-$b/.config/agent-mailbox/keys/$b.pub"
    ret_k="$T/home-$c/.config/agent-mailbox/keys/$c.pub"
    expect 1 "already registered to '$b'" as "$a" register --replace --key "$peer_k"
    expect 1 "already registered to '$c'" as "$a" register --replace --key "$ret_k"

    # Unreadable/unclosed header and CRLF header leave record and .sig byte-identical
    read_store_file "$st" "$ad" "mailbox/agents/$a.md" > "$T/$tag-rec-ok.md"
    read_store_file "$st" "$ad" "mailbox/agents/$a.md.sig" > "$T/$tag-rec-ok.sig"
    edit_store "$st" "$ad" "printf -- '---\nname: $a\nkind: broken\n' > mailbox/agents/$a.md"
    read_store_file "$st" "$ad" "mailbox/agents/$a.md" > "$T/$tag-rec-unclosed.md"
    ssh-keygen -q -t ed25519 -N '' -f "$T/$tag-new1"
    expect 1 "can't read the header" as "$a" register --replace --key "$T/$tag-new1.pub"
    read_store_file "$st" "$ad" "mailbox/agents/$a.md" > "$T/$tag-rec-after1.md"
    read_store_file "$st" "$ad" "mailbox/agents/$a.md.sig" > "$T/$tag-rec-after1.sig"
    cmp -s "$T/$tag-rec-unclosed.md" "$T/$tag-rec-after1.md" || fails "unclosed record modified" ""
    cmp -s "$T/$tag-rec-ok.sig" "$T/$tag-rec-after1.sig" || fails "sig modified on unclosed header" ""

    edit_store "$st" "$ad" "printf -- '---\nname: $a\r\nkind: crlf\n---\n' > mailbox/agents/$a.md"
    read_store_file "$st" "$ad" "mailbox/agents/$a.md" > "$T/$tag-rec-crlf.md"
    expect 1 "can't read the header" as "$a" register --replace --key "$T/$tag-new1.pub"
    read_store_file "$st" "$ad" "mailbox/agents/$a.md" > "$T/$tag-rec-after2.md"
    cmp -s "$T/$tag-rec-crlf.md" "$T/$tag-rec-after2.md" || fails "crlf record modified" ""

    # Restore valid record + sig
    if [ "$ad" = git ]; then
      local wt="$T/restore-$tag"
      git clone -q -b main "$st" "$wt"
      cp "$T/$tag-rec-ok.md" "$wt/mailbox/agents/$a.md"
      cp "$T/$tag-rec-ok.sig" "$wt/mailbox/agents/$a.md.sig"
      (cd "$wt" && git add -A && git -c user.name=t -c user.email=t@t commit -q -m restore && git push -q origin main)
      rm -rf "$wt"
    else
      cp "$T/$tag-rec-ok.md" "$st/mailbox/agents/$a.md"
      cp "$T/$tag-rec-ok.sig" "$st/mailbox/agents/$a.md.sig"
    fi

    # Retiring with unread mail refuses, and succeeds with --force (both flag orders tested across adapters)
    printf 'hello\n' > "$T/$tag-msg.md"
    as "$b" send "$a" ping "$T/$tag-msg.md" >/dev/null
    expect 1 "still holds 1 message" as "$a" register --replace --key "$T/$tag-new1.pub" --status retired
    if [ "$ad" = dir ]; then
      expect 0 "replaced key for $a \(retired\)" as "$a" register --replace --status retired --force --key "$T/$tag-new1.pub"
      # nothing else is left beside the records and their signatures
      run ls -A "$st/mailbox/agents"; lacks '\.bak'
    else
      expect 0 "replaced key for $a \(retired\)" as "$a" register --force --replace --status retired --key "$T/$tag-new1.pub"
    fi
  done
}

@test "register --replace rolls back record and sig byte-for-byte when config update fails" {
  have_ssh || skip "ssh-keygen -Y unavailable"
  [ "$(id -u)" != 0 ] || skip "chmod doesn't block root"
  local ad
  for ad in dir git; do
    local tag="rb-$ad"
    init_store "$tag" "$ad"
    local st=$STORE a="$tag-a" cfgdir="$T/home-$tag-a/.config/agent-mailbox"
    as "$a" register --kind assistant --about "orig" >/dev/null
    ssh-keygen -q -t ed25519 -N '' -f "$T/$tag-new"
    read_store_file "$st" "$ad" "mailbox/agents/$a.md" > "$T/$tag-before.md"
    read_store_file "$st" "$ad" "mailbox/agents/$a.md.sig" > "$T/$tag-before.sig"

    chmod 555 "$cfgdir"
    run as "$a" register --replace --key "$T/$tag-new.pub"
    chmod 755 "$cfgdir"
    [ "$status" = 1 ] || fails "expected exit 1, got $status" "$output"
    has "couldn't be updated with the key, so the key was not replaced"

    read_store_file "$st" "$ad" "mailbox/agents/$a.md" > "$T/$tag-after.md"
    read_store_file "$st" "$ad" "mailbox/agents/$a.md.sig" > "$T/$tag-after.sig"
    cmp -s "$T/$tag-before.md" "$T/$tag-after.md" || fails "record not restored ($ad)" ""
    cmp -s "$T/$tag-before.sig" "$T/$tag-after.sig" || fails "sig not restored ($ad)" ""
    if [ "$ad" = dir ]; then
      ! ls "$st/mailbox/agents/"*.bak.* >/dev/null 2>&1 || fails "leftover .bak files in dir store" ""
    fi

    # Originally unsigned record: failed config update removes the newly written .sig and restores record
    if [ "$ad" = dir ]; then
      local utag="rbu-$ad"
      init_store "$utag" "$ad"
      local ust=$STORE ua="$utag-a" ucfgdir="$T/home-$utag-a/.config/agent-mailbox"
      as "$ua" register --kind assistant --about "unsigned" --no-key >/dev/null
      ssh-keygen -q -t ed25519 -N '' -f "$T/$utag-new"
      cp "$ust/mailbox/agents/$ua.md" "$T/$utag-before.md"
      chmod 555 "$ucfgdir"
      run as "$ua" register --replace --key "$T/$utag-new.pub"
      chmod 755 "$ucfgdir"
      [ "$status" = 1 ] || fails "expected exit 1 (unsigned rollback), got $status" "$output"
      cmp -s "$T/$utag-before.md" "$ust/mailbox/agents/$ua.md" || fails "unsigned record not restored" ""
      [ ! -e "$ust/mailbox/agents/$ua.md.sig" ] || fails "new .sig left behind after rollback" ""
    fi
  done
}

@test "register --replace happy paths: --key, open & strict, unknown header/body, single git commit, peer changed->trust" {
  have_ssh || skip "ssh-keygen -Y unavailable"
  local ad mode
  for ad in dir git; do
    for mode in open strict; do
      local tag="ok-$ad-$mode"
      init_store "$tag" "$ad" "$mode"
      local st=$STORE a="$tag-a" b="$tag-b" kdir="$T/home-$tag-a/.config/agent-mailbox/keys"
      as "$a" register --kind assistant --about "orig about" --runs-on "box1" --watch "60s" \
        --human owner --env cloud --groups "alpha beta" >/dev/null
      as "$b" setup --store "$st" --adapter "$ad" --name "$b" >/dev/null
      as "$b" register --kind peer --about "peer" >/dev/null

      # Inject unknown header line and body text, then sign cleanly via update
      edit_store "$st" "$ad" "awk 'NR==1{print;next} !c&&\$0==\"---\"{print \"x_custom: keepme\";c=1;print;print \"\";print \"Custom body line\";next} {print}' mailbox/agents/$a.md > mailbox/agents/$a.tmp && mv mailbox/agents/$a.tmp mailbox/agents/$a.md"
      as "$a" update >/dev/null
      local old_fp orig_reg
      old_fp=$(fp "$kdir/$a.pub")
      orig_reg=$(read_store_file "$st" "$ad" "mailbox/agents/$a.md" | sed -n 's/^registered: //p')

      # Peer pins old key via signed mail
      printf 'before replace\n' > "$T/$tag-m1.md"
      as "$a" send "$b" m1 "$T/$tag-m1.md" >/dev/null
      expect 0 "\[verified: from $a\]" as "$b" read

      # A new key beside the old one, which stays as it is
      ssh-keygen -q -t ed25519 -N '' -f "$kdir/${a}_new"
      run as "$a" register --replace --key "$kdir/${a}_new.pub" --about "updated about"
      [ "$status" = 0 ] || fails "replace exit $status ($tag)" "$output"
      local new_fp
      new_fp=$(fp "$kdir/${a}_new.pub")
      [ "$(fp "$kdir/$a.pub")" = "$old_fp" ] || fails "the old key file changed" ""
      [ "$old_fp" != "$new_fp" ] || fails "new key matched old key" ""
      has "replaced key for $a \(active\)"
      hasf "old key: $old_fp"
      hasf "new key: $new_fp"
      has "changed.*trust $a"
      has "re-send any hold or release"

      # Omitted fields, unknown header, body, and registered timestamp preserved; --about updated
      local rec
      rec=$(read_store_file "$st" "$ad" "mailbox/agents/$a.md")
      printf '%s\n' "$rec" | grep -qx "kind: assistant" || fails "kind lost" "$rec"
      printf '%s\n' "$rec" | grep -qx "about: updated about" || fails "about not updated" "$rec"
      printf '%s\n' "$rec" | grep -qx "runs_on: box1" || fails "runs_on lost" "$rec"
      printf '%s\n' "$rec" | grep -qx "watch: 60s" || fails "watch lost" "$rec"
      printf '%s\n' "$rec" | grep -qx "human: owner" || fails "human lost" "$rec"
      printf '%s\n' "$rec" | grep -qx "env: cloud" || fails "env lost" "$rec"
      printf '%s\n' "$rec" | grep -qx "groups: alpha beta" || fails "groups lost" "$rec"
      printf '%s\n' "$rec" | grep -qx "registered: $orig_reg" || fails "registered changed" "$rec"
      printf '%s\n' "$rec" | grep -qx "x_custom: keepme" || fails "unknown header lost" "$rec"
      printf '%s\n' "$rec" | grep -qx "Custom body line" || fails "body lost" "$rec"

      # On git, single commit containing both .md and .sig with "replaces key"
      if [ "$ad" = git ]; then
        local cmsg cfiles
        cmsg=$(git --git-dir="$st" log -n 1 --format=%s main)
        cfiles=$(git --git-dir="$st" show --name-only --format= main | tr '\n' ' ')
        [ "$cmsg" = "mailbox: $a replaces key" ] || fails "unexpected commit msg: $cmsg" ""
        printf '%s\n' "$cfiles" | grep -q "mailbox/agents/$a.md " &&
          printf '%s\n' "$cfiles" | grep -q "mailbox/agents/$a.md.sig" ||
          fails "expected .md and .sig in one commit, got: $cfiles" ""
      fi

      # Own state folder pin updated -> own agents/doctor immediately see verified
      expect 0 "^$a  *active  *assistant  *yes  *verified " as "$a" agents
      expect 0 "^ok   $a's record signature is verified$" as "$a" doctor

      # Peer sees changed on record and new mail until trust, then verified
      printf 'after replace\n' > "$T/$tag-m2.md"
      as "$a" send "$b" m2 "$T/$tag-m2.md" >/dev/null
      expect 0 "^$a  *active  *assistant  *yes  *changed " as "$b" agents
      expect 0 "m2\.md \[changed; signed with its current key\]" as "$b" read
      run as "$b" trust "$a"
      [ "$status" = 0 ] || fails "trust exit $status" "$output"
      has "pinned"
      hasf "$new_fp"
      expect 0 "^$a  *active  *assistant  *yes  *verified " as "$b" agents
      local m2f
      m2f=$(as "$b" list | grep m2)
      expect 0 "^verified$" as "$b" verify "$m2f"

      # Second replace via --key <pub> updates config key = line
      ssh-keygen -q -t ed25519 -N '' -f "$T/$tag-explicit"
      local exp_fp
      exp_fp=$(fp "$T/$tag-explicit.pub")
      run as "$a" register --replace --key "$T/$tag-explicit.pub"
      [ "$status" = 0 ] || fails "explicit replace exit $status" "$output"
      hasf "new key: $exp_fp"
      grep -Eq "^key = .*/$tag-explicit$" "$T/home-$a/.config/agent-mailbox/config" ||
        fails "config key = not updated" "$(cat "$T/home-$a/.config/agent-mailbox/config")"
    done
  done
}

@test "register --replace adds a key to a keyless record on open and strict stores and fixes mismatched name" {
  have_ssh || skip "ssh-keygen -Y unavailable"
  local ad
  for ad in dir git; do
    # Open store keyless record -> add key
    local tag="nok-$ad"
    init_store "$tag" "$ad"
    local st=$STORE a="$tag-a"
    as "$a" register --kind assistant --about "keyless" --no-key >/dev/null
    expect 0 "^$a  *active  *assistant  *no  *unsigned " as "$a" agents
    ssh-keygen -q -t ed25519 -N '' -f "$T/$tag-k"
    run as "$a" register --replace --key "$T/$tag-k.pub"
    [ "$status" = 0 ] || fails "exit $status" "$output"
    has "old key: \(none\)"
    has "new key: SHA256:"
    expect 0 "^$a  *active  *assistant  *yes  *verified " as "$a" agents

    # Strict store with keyless + mismatched name: record -> register --replace fixes both
    local stag="snok-$ad"
    init_store "$stag" "$ad" strict
    local sst=$STORE sa="$stag-a"
    edit_store "$sst" "$ad" "mkdir -p mailbox/agents mailbox/inbox/$sa && : > mailbox/inbox/$sa/.keep && printf -- '---\nname: other\nkind: t\nabout: fixme\nruns_on: \nwatch: \nstatus: active\nkey: \nregistered: 2026-01-01T00:00:00Z\n---\n' > mailbox/agents/$sa.md"
    ssh-keygen -q -t ed25519 -N '' -f "$T/$stag-k"
    expect 0 "old key: \(none\)" as "$sa" register --replace --key "$T/$stag-k.pub"
    expect 0 "^$sa  *active  *t  *yes  *verified " as "$sa" agents
    expect 0 "^ok   $sa's record signature is verified$" as "$sa" doctor
  done
}

@test "agents SIG column covers all statuses, leaves --names unchanged, and is strictly read-only" {
  have_ssh || skip "ssh-keygen -Y unavailable"
  local tag="sig"
  init_store "$tag" dir strict
  local st=$STORE viewer="$tag-a"
  # Register viewer and peers
  as "$viewer" register --kind viewer --about "v" >/dev/null
  local p
  for p in ver uns sym tam frg unc ekey ikey mnam chg dmg; do
    as "$p" setup --store "$st" --adapter dir --name "$p" >/dev/null
    as "$p" register --kind t --about "a-$p" >/dev/null
  done
  as ret setup --store "$st" --adapter dir --name ret >/dev/null
  as ret register --kind t --about "retired" >/dev/null
  as ret update --status retired >/dev/null

  # Prepare each status in store directly
  rm -f "$st/mailbox/agents/uns.md.sig"
  ln -s "$st/mailbox/agents/ver.md.sig" "$st/mailbox/agents/sym.md.sig.new" && mv -f "$st/mailbox/agents/sym.md.sig.new" "$st/mailbox/agents/sym.md.sig"
  printf 'tampered\n' >> "$st/mailbox/agents/tam.md"
  cp "$st/mailbox/agents/ver.md.sig" "$st/mailbox/agents/frg.md.sig"
  printf -- '---\nname: unc\nkind: t\nabout: broken\n' > "$st/mailbox/agents/unc.md"
  awk '/^key: /{print "key: "; next} {print}' "$st/mailbox/agents/ekey.md" > "$st/mailbox/agents/ekey.tmp" && mv "$st/mailbox/agents/ekey.tmp" "$st/mailbox/agents/ekey.md"
  awk '/^key: /{sub(/^key: /, "key: namespaces=\"agent-mailbox\" "); print; next} {print}' "$st/mailbox/agents/ikey.md" > "$st/mailbox/agents/ikey.tmp" && mv "$st/mailbox/agents/ikey.tmp" "$st/mailbox/agents/ikey.md"
  sed 's/^name: mnam$/name: other/' "$st/mailbox/agents/mnam.md" > "$st/mailbox/agents/mnam.tmp" && mv "$st/mailbox/agents/mnam.tmp" "$st/mailbox/agents/mnam.md"

  # Fresh viewer state folder: must remain strictly read-only (no pins, no .strict)
  local fresh="$T/home-fresh"
  mkdir -p "$fresh"
  HOME="$fresh" "$SH" "$CLI" setup --store "$st" --adapter dir --name fresh >/dev/null
  local fstate="$fresh/.local/state/agent-mailbox"
  rm -rf "$fstate/pins"

  run env HOME="$fresh" "$SH" "$CLI" agents
  [ "$status" = 0 ] || fails "agents exit $status" "$output"
  has '^NAME  *STATUS  *KIND  *KEY  *SIG  *HUMAN  *ENV  *GROUPS  *ABOUT$'
  has '^ver  *active  *t  *yes  *verified '
  has '^uns  *active  *t  *yes  *unsigned '
  has '^sym  *active  *t  *yes  *unsigned '
  has '^tam  *active  *t  *yes  *bad '
  has '^frg  *active  *t  *yes  *bad '
  has '^unc\(!name\)  *no  *bad '
  has '^ekey  *active  *t  *no  *nokey '
  has '^ikey  *active  *t  *no  *nokey '
  has '^mnam\(!name\)  *active  *t  *no  *nokey '
  [ ! -e "$fstate/pins" ] || fails "agents created pins/ or .strict" "$(find "$fstate/pins")"

  # Now seed pins for chg (wrong fingerprint) and dmg (corrupt pin)
  local sid
  sid=$(store_id_of "$st")
  mkdir -p "$fstate/pins/$sid"
  printf '0000000000000000\n' > "$fstate/pins/$sid/chg"
  printf 'not-a-pin\n' > "$fstate/pins/$sid/dmg"
  run env HOME="$fresh" "$SH" "$CLI" agents
  [ "$status" = 0 ] || fails "agents exit $status" "$output"
  has '^chg  *active  *t  *yes  *changed '
  has '^dmg  *active  *t  *yes  *changed '
  [ ! -e "$fstate/pins/$sid/.strict" ] || fails "agents created .strict" ""
  [ ! -e "$fstate/pins/$sid/ver" ] || fails "agents created pin for ver" ""

  # --names unchanged: active matching names only, excludes retired and mismatched name
  run env HOME="$fresh" "$SH" "$CLI" agents --names
  [ "$status" = 0 ] || fails "agents --names exit $status" "$output"
  has '^ver$'
  lacks '^ret$'
  lacks '^mnam$'
  lacks '^NAME '
  lacks 'verified'
}

@test "doctor record signature matrix for strict (store.md and .strict), non-strict, and strictly read-only" {
  have_ssh || skip "ssh-keygen -Y unavailable"

  # 1. Non-strict store: own verified=ok, own unsigned=info (not warn), other unsigned=silent, bad/nokey/changed=warn
  init_store "doco" dir
  local st=$STORE me="doco-a"
  as "$me" register --kind t --about me >/dev/null
  for p in okp unsp badp nkp chgp; do
    as "$p" setup --store "$st" --adapter dir --name "$p" >/dev/null
    as "$p" register --kind t --about "$p" >/dev/null
  done
  rm -f "$st/mailbox/agents/unsp.md.sig"
  printf 'tamper\n' >> "$st/mailbox/agents/badp.md"
  awk '/^key: /{print "key: "; next} {print}' "$st/mailbox/agents/nkp.md" > "$st/mailbox/agents/nkp.tmp" && mv "$st/mailbox/agents/nkp.tmp" "$st/mailbox/agents/nkp.md"
  local sid
  sid=$(store_id_of "$st")
  mkdir -p "$(state_of "$me")/pins/$sid"
  printf '0000000000000000\n' > "$(state_of "$me")/pins/$sid/chgp"

  run as "$me" doctor
  [ "$status" = 0 ] || fails "doctor non-strict exit $status" "$output"
  has "^ok   $me's record signature is verified$"
  lacks "okp's record signature"
  lacks "unsp's record signature"
  has "^warn badp's record signature is bad$"
  has "^warn nkp's record signature is nokey$"
  has "^warn chgp's record signature is changed$"

  # Own unsigned on non-strict store is info (not warn, exit 0)
  rm -f "$st/mailbox/agents/$me.md.sig"
  run as "$me" doctor
  [ "$status" = 0 ] || fails "doctor non-strict own unsigned exit $status" "$output"
  has "^info $me's record signature is unsigned$"
  lacks "^warn $me's record signature"

  # Own bad on non-strict store is warn (exit 0)
  as "$me" update >/dev/null
  printf 'tamper\n' >> "$st/mailbox/agents/$me.md"
  run as "$me" doctor
  [ "$status" = 0 ] || fails "doctor non-strict own bad exit $status" "$output"
  has "^warn $me's record signature is bad \(check that the record's last change was yours .*, then run 'update' to fix it\)$"

  # 2. Strict via .strict pin (even though store.md is non-strict): own bad FAILs exit 1, other unsigned warns
  printf '\n' > "$(state_of "$me")/pins/$sid/.strict"
  run as "$me" doctor
  [ "$status" = 1 ] || fails "doctor .strict own bad exit $status" "$output"
  has "^FAIL $me's record signature is bad"
  has "^warn unsp's record signature is unsigned"
  rm -f "$(state_of "$me")/pins/$sid/.strict"

  # 3. Strict via store.md: read-only check creates no pins/.strict, own verified=ok, own unsigned/bad/nokey/changed FAIL, others warn
  init_store "docs" dir strict
  local sst=$STORE sme="docs-a"
  as "$sme" register --kind t --about sme >/dev/null
  for p in sokp sunsp sbadp snkp schgp; do
    as "$p" setup --store "$sst" --adapter dir --name "$p" >/dev/null
    as "$p" register --kind t --about "$p" >/dev/null
  done
  rm -f "$sst/mailbox/agents/sunsp.md.sig"
  printf 'tamper\n' >> "$sst/mailbox/agents/sbadp.md"
  awk '/^key: /{print "key: "; next} {print}' "$sst/mailbox/agents/snkp.md" > "$sst/mailbox/agents/snkp.tmp" && mv "$sst/mailbox/agents/snkp.tmp" "$sst/mailbox/agents/snkp.md"
  local ssid
  ssid=$(store_id_of "$sst")
  rm -rf "$(state_of "$sme")/pins"

  run as "$sme" doctor
  [ "$status" = 0 ] || fails "doctor strict exit $status" "$output"
  has "^ok   $sme's record signature is verified$"
  lacks "sokp's record signature"
  has "^warn sunsp's record signature is unsigned"
  has "^warn sbadp's record signature is bad$"
  has "^warn snkp's record signature is nokey$"
  [ ! -e "$(state_of "$sme")/pins" ] || fails "doctor created pins/ or .strict" "$(find "$(state_of "$sme")/pins")"

  # Other changed also warns with exit 0 on strict store
  mkdir -p "$(state_of "$sme")/pins/$ssid"
  printf '0000000000000000\n' > "$(state_of "$sme")/pins/$ssid/schgp"
  expect 0 "^warn schgp's record signature is changed$" as "$sme" doctor
  rm -f "$(state_of "$sme")/pins/$ssid/schgp"

  # Own unsigned FAILs on strict store
  cp "$sst/mailbox/agents/$sme.md" "$T/sme.orig.md"
  cp "$sst/mailbox/agents/$sme.md.sig" "$T/sme.orig.sig"
  rm -f "$sst/mailbox/agents/$sme.md.sig"
  expect 1 "^FAIL $sme's record signature is unsigned" as "$sme" doctor

  # Own bad FAILs on strict store
  cp "$T/sme.orig.sig" "$sst/mailbox/agents/$sme.md.sig"
  printf 'tamper\n' >> "$sst/mailbox/agents/$sme.md"
  expect 1 "^FAIL $sme's record signature is bad" as "$sme" doctor

  # Own nokey FAILs on strict store
  awk '/^key: /{print "key: "; next} {print}' "$T/sme.orig.md" > "$sst/mailbox/agents/$sme.md"
  expect 1 "^FAIL $sme's record signature is nokey" as "$sme" doctor

  # Own changed FAILs on strict store
  cp "$T/sme.orig.md" "$sst/mailbox/agents/$sme.md"
  mkdir -p "$(state_of "$sme")/pins/$ssid"
  printf '0000000000000000\n' > "$(state_of "$sme")/pins/$ssid/$sme"
  expect 1 "^FAIL $sme's record signature is changed" as "$sme" doctor

  # Unlistable (searchable) agents/ warns instead of failing silently
  if [ "$(id -u)" != 0 ]; then
    chmod 111 "$sst/mailbox/agents"
    run as "$sme" doctor
    chmod 755 "$sst/mailbox/agents"
    has "^warn record signatures weren't checked: mailbox/agents is a symlink or can't be listed$"
  fi
}

@test "agents SIG column and doctor record signatures on git adapter (all statuses, strict/non-strict, read-only)" {
  have_ssh || skip "ssh-keygen -Y unavailable"

  # Strict git store
  init_store "gsig" git strict
  local st=$STORE me="gsig-a" p
  as "$me" register --kind t --about me >/dev/null
  for p in gver guns gsym gtam gnk gchg; do
    as "$p" setup --store "$st" --adapter git --name "$p" >/dev/null
    as "$p" register --kind t --about "$p" >/dev/null
  done
  edit_store "$st" git "rm -f mailbox/agents/guns.md.sig && ln -sf gver.md.sig mailbox/agents/gsym.md.sig && printf 'tamper\n' >> mailbox/agents/gtam.md && awk '/^key: /{print \"key: \"; next} {print}' mailbox/agents/gnk.md > mailbox/agents/gnk.tmp && mv mailbox/agents/gnk.tmp mailbox/agents/gnk.md"

  # Fresh viewer: agents SIG column covers all statuses, --names unchanged, strictly read-only
  local fresh="$T/home-gfresh"
  mkdir -p "$fresh"
  HOME="$fresh" "$SH" "$CLI" setup --store "$st" --adapter git --name gfresh >/dev/null
  local fstate="$fresh/.local/state/agent-mailbox"
  rm -rf "$fstate/pins"

  run env HOME="$fresh" "$SH" "$CLI" agents
  [ "$status" = 0 ] || fails "git agents exit $status" "$output"
  has '^gver  *active  *t  *yes  *verified '
  has '^guns  *active  *t  *yes  *unsigned '
  has '^gsym  *active  *t  *yes  *bad '
  has '^gtam  *active  *t  *yes  *bad '
  has '^gnk  *active  *t  *no  *nokey '
  [ ! -e "$fstate/pins" ] || fails "git agents created pins/ or .strict" "$(find "$fstate/pins")"

  # Seed changed pin for gchg and re-check agents
  local sid
  sid=$(store_id_of "$st")
  mkdir -p "$fstate/pins/$sid"
  printf '0000000000000000\n' > "$fstate/pins/$sid/gchg"
  run env HOME="$fresh" "$SH" "$CLI" agents
  [ "$status" = 0 ] || fails "git agents changed exit $status" "$output"
  has '^gchg  *active  *t  *yes  *changed '
  [ ! -e "$fstate/pins/$sid/.strict" ] || fails "git agents created .strict" ""
  [ ! -e "$fstate/pins/$sid/gver" ] || fails "git agents created pin for gver" ""

  # --names unchanged on git
  run env HOME="$fresh" "$SH" "$CLI" agents --names
  [ "$status" = 0 ] || fails "git agents --names exit $status" "$output"
  has '^gver$'
  lacks '^NAME '
  lacks 'verified'

  # doctor on strict git store: strictly read-only, own verified ok, others warn (exit 0)
  rm -rf "$(state_of "$me")/pins"
  run as "$me" doctor
  [ "$status" = 0 ] || fails "git doctor strict exit $status" "$output"
  has "^ok   $me's record signature is verified$"
  lacks "gver's record signature"
  has "^warn guns's record signature is unsigned"
  has "^warn gtam's record signature is bad$"
  has "^warn gnk's record signature is nokey$"
  [ ! -e "$(state_of "$me")/pins" ] || fails "git doctor created pins/ or .strict" "$(find "$(state_of "$me")/pins")"

  # Own unsigned and own bad FAIL (exit 1) on strict git store
  read_store_file "$st" git "mailbox/agents/$me.md" > "$T/gme.orig.md"
  read_store_file "$st" git "mailbox/agents/$me.md.sig" > "$T/gme.orig.sig"
  edit_store "$st" git "rm -f mailbox/agents/$me.md.sig"
  expect 1 "^FAIL $me's record signature is unsigned" as "$me" doctor

  local wt="$T/gme-restore"
  git clone -q -b main "$st" "$wt"
  cp "$T/gme.orig.sig" "$wt/mailbox/agents/$me.md.sig"
  printf 'tamper\n' >> "$wt/mailbox/agents/$me.md"
  (cd "$wt" && git add -A && git -c user.name=t -c user.email=t@t commit -q -m tamper-me && git push -q origin main)
  rm -rf "$wt"
  expect 1 "^FAIL $me's record signature is bad" as "$me" doctor

  # Non-strict git store: own unsigned is info (not warn, exit 0), other unsigned is silent (exit 0)
  init_store "gopen" git
  local ost=$STORE ome="gopen-a"
  as "$ome" register --kind t --about ome >/dev/null
  as gop setup --store "$ost" --adapter git --name gop >/dev/null
  as gop register --kind t --about gop >/dev/null
  edit_store "$ost" git "rm -f mailbox/agents/$ome.md.sig mailbox/agents/gop.md.sig"
  run as "$ome" doctor
  [ "$status" = 0 ] || fails "git doctor non-strict exit $status" "$output"
  has "^info $ome's record signature is unsigned$"
  lacks "^warn $ome's record signature"
  lacks "gop's record signature"
}

@test "agents still lists everyone when a signature can't be checked, and says why once" {
  [ "$(id -u)" -ne 0 ] || skip "root can write anywhere"
  have_ssh || skip "needs ssh-keygen -Y"
  init_store ro dir
  as ro-a register --kind t --about first >/dev/null
  as ro-b setup --store "$STORE" --adapter dir --name ro-b >/dev/null
  as ro-b register --kind t --about second >/dev/null
  chmod a-w "$(state_of ro-a)"
  run as ro-a agents
  chmod u+w "$(state_of ro-a)"
  [ "$status" -eq 0 ] || fails "agents stopped" "$output"
  has '^ro-a  *active  *t  *yes  *\?  .*first$'
  has '^ro-b  *active  *t  *yes  *\?  .*second$'
  [ "$(printf '%s\n' "$output" | grep -c "couldn't be checked: can't write")" -eq 1 ] || fails "the reason should come once" "$output"
  has '^key fingerprints:$'
}

@test "a replacement that stopped after the record was written is finished by running it again, and doctor says how" {
  have_ssh || skip "needs ssh-keygen -Y"
  init_store fin git strict
  as fin-a register --kind t --about x >/dev/null
  ssh-keygen -q -t ed25519 -N '' -f "$T/fin-new"
  printf '#!/bin/sh\nexit 1\n' > "$STORE/hooks/pre-receive"
  chmod +x "$STORE/hooks/pre-receive"
  run as fin-a register --replace --key "$T/fin-new.pub"
  [ "$status" -eq 4 ] || fails "wanted exit 4 for a refused push, got $status" "$output"
  # (said now, since the next command, whatever it is, publishes it)
  has '^re-send any hold or release you still mean once this is published'
  rm -f "$STORE/hooks/pre-receive"
  # the record is published late, and this state folder's pin still names the old key
  expect 1 "^FAIL fin-a's record signature is changed \(check that the record's last change was yours .*, then run 'update' to fix it\)" as fin-a doctor
  # as when it stopped before the config was written, too
  sed '/^key = /d' "$T/home-fin-a/.config/agent-mailbox/config" > "$T/fin-cfg"
  cp "$T/fin-cfg" "$T/home-fin-a/.config/agent-mailbox/config"
  expect 1 "^FAIL fin-a's record signature is changed \(ask your human: if the record is yours, use the config and key you last registered or replaced it with, .*; if it isn't, pick another name\)" as fin-a doctor
  lacks 'register --replace'
  expect 0 "the record of fin-a \(active\) names this key: $(fp "$T/fin-new.pub" | sed 's/[+]/[+]/g')" \
    as fin-a register --replace --key "$T/fin-new.pub"
  has '^re-send any hold or release you still mean once this is published'
  grep -q '^key = .*/fin-new$' "$T/home-fin-a/.config/agent-mailbox/config"
  expect 0 "^ok   fin-a's record signature is verified" as fin-a doctor
}

@test "register --replace says to send waiting mail again, and only when there was a key to replace" {
  have_ssh || skip "needs ssh-keygen -Y"
  local again='^mail you signed with the old key stops reading verified, unread mail too: run sent once this is published, and send again'
  init_store again dir
  echo hi > "$T/again.md"
  as again-a register --kind t --about x >/dev/null
  as again-b setup --store "$STORE" --adapter dir --name again-b >/dev/null
  as again-b register --kind t --about y --no-key >/dev/null
  as again-a send again-b first "$T/again.md" >/dev/null
  ssh-keygen -q -t ed25519 -N '' -f "$T/again-new"
  ssh-keygen -q -t ed25519 -N '' -f "$T/again-b"
  expect 0 "$again" as again-a register --replace --key "$T/again-new.pub"
  # (what it says holds: the message waits, and no longer reads verified)
  expect 0 '-again-a-first\.md' as again-a sent
  expect 0 '-again-a-first\.md \[bad\]' as again-b read
  as again-a send again-b second "$T/again.md" >/dev/null
  expect 0 '-again-a-second\.md \[verified' as again-b read
  expect 0 "names this key" as again-a register --replace --key "$T/again-new.pub"
  lacks "$again"
  has '^if this finishes a replacement, mail you signed with the key before this one stops reading verified'
  run as again-b register --replace --key "$T/again-b.pub"
  [ "$status" -eq 0 ] || fails "adding a key got $status" "$output"
  lacks 'stops reading verified'
}

@test "doctor says when your record is signed with a key that isn't yours" {
  have_ssh || skip "needs ssh-keygen -Y"
  init_store swp dir strict
  as swp-a register --kind t --about x >/dev/null
  mkdir -p "$T/home-swp-x"
  cp -R "$T/home-swp-a/.config" "$T/home-swp-x/.config"
  ssh-keygen -q -t ed25519 -N '' -f "$T/swp-other"
  as swp-x register --replace --key "$T/swp-other.pub" >/dev/null
  rm -rf "$(state_of swp-a)/pins"
  expect 1 "^FAIL swp-a's record names a key that isn't the one at " as swp-a doctor
}

@test "without ssh-keygen -Y, register --replace changes nothing, and agents and doctor say they can't check" {
  have_ssh || skip "needs ssh-keygen -Y"
  init_store nos dir
  as nos-a register --kind t --about x >/dev/null
  cp "$STORE/mailbox/agents/nos-a.md" "$T/nos-before"
  ssh-keygen -q -t ed25519 -N '' -f "$T/nos-new"
  mkdir -p "$T/oldssh"
  printf '#!/bin/sh\ncase "$1" in (-Y) echo "unknown option -- Y" >&2; exit 1 ;; esac\nexec %s "$@"\n' "$(command -v ssh-keygen)" > "$T/oldssh/ssh-keygen"
  chmod +x "$T/oldssh/ssh-keygen"
  local PATH="$T/oldssh:$PATH"
  expect 1 "register --replace needs ssh-keygen -Y" as nos-a register --replace --key "$T/nos-new.pub"
  cmp "$T/nos-before" "$STORE/mailbox/agents/nos-a.md"
  expect 0 '^nos-a  *active  *t  *yes  *\?  ' as nos-a agents
  has "couldn't be checked: ssh-keygen -Y .* isn't available here"
  run as nos-a doctor
  has "^warn record signatures weren't checked: ssh-keygen -Y .* isn't available here$"
}

@test "no message tells a machine with the old key, or a newcomer, to run --replace" {
  have_ssh || skip "needs ssh-keygen -Y"
  init_store old git strict
  as old-a register --kind t --about x >/dev/null
  # a second machine with the same config and key, left behind by a replacement on the first
  mkdir -p "$T/home-old-2"
  cp -R "$T/home-old-a/.config" "$T/home-old-2/.config"
  sed "s#$T/home-old-a/#$T/home-old-2/#g" "$T/home-old-a/.config/agent-mailbox/config" > "$T/home-old-2/.config/agent-mailbox/config"
  ssh-keygen -q -t ed25519 -N '' -f "$T/old-new"
  as old-a register --replace --key "$T/old-new.pub" >/dev/null
  expect 1 "^FAIL old-a's record names a key that isn't the one at .*use the config and key you last registered or replaced it with" as old-2 doctor
  lacks 'register --replace'
  expect 1 "key isn't yours .*use the config and key you last" as old-2 update --about y
  lacks 'register --replace'
  # an unsigned record that names another key is said to
  init_store uns dir
  as uns-a register --kind t --about x >/dev/null
  edit_store "$STORE" dir "sed 's|^key: .*|key: $(cut -d' ' -f1,2 "$T/old-new.pub")|' mailbox/agents/uns-a.md > s && cat s > mailbox/agents/uns-a.md && rm s mailbox/agents/uns-a.md.sig"
  run as uns-a doctor
  has "^warn uns-a's record is unsigned and names a key that isn't the one at "
  # someone who picked the name of an agent registered without a key, before the store required signatures
  init_store kay dir
  as kay-a register --kind t --about x --no-key >/dev/null
  edit_store "$STORE" dir "sed 's/^require_signatures: .*/require_signatures: true/' mailbox/store.md > s && cat s > mailbox/store.md && rm s"
  as kay-2 setup --store "$STORE" --adapter dir --name kay-a >/dev/null
  expect 1 "record signature is unsigned .*if it isn't, pick another name" as kay-2 doctor
  lacks 'register --replace'
  expect 1 "your record has no key; .*if it isn't, pick another name" as kay-2 update --about y
}

@test "a record's signature isn't called verified when the pinned keys can't be read" {
  [ "$(id -u)" -ne 0 ] || skip "root can read anything"
  have_ssh || skip "needs ssh-keygen -Y"
  init_store pin dir
  as pin-a register --kind t --about x >/dev/null
  chmod 600 "$(state_of pin-a)/pins/$(store_id_of "$STORE")"
  run as pin-a agents
  chmod 700 "$(state_of pin-a)/pins/$(store_id_of "$STORE")"
  [ "$status" -eq 0 ] || fails "agents stopped" "$output"
  has '^pin-a  *active  *t  *yes  *\?  '
}
