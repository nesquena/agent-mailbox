# dir.sh: the directory adapter. The store is a plain folder that every agent can read and write: agents on one
# machine, or a shared or synced folder. There's no network and no history: `holds` sees only mail still in the
# inbox, so consumed releases are forgotten. Good for local setups and tests; use git when agents span machines.
# Contract: adapters/README.md.

# only the current files, so holds warns that it can't see consumed mail
AD_HISTORY=current
# writes into AD_DIR land directly in the store, without waiting for ad_commit
AD_IN_PLACE=1

# ad_known_absent <path>: 0 when <path> is known not to exist (its folder can be searched, or is absent under a
# searchable ancestor); 1 when it exists (including a dangling link) or its absence can't be confirmed
ad_known_absent() {
  ak_p=$1
  while :; do
    [ ! -e "$ak_p" ] && [ ! -L "$ak_p" ] || return 1
    ak_d=$(dirname -- "$ak_p")
    ( CDPATH= cd -P -- "$ak_d" ) 2>/dev/null && return 0
    [ "$ak_d" != "$ak_p" ] || return 1
    ak_p=$ak_d
  done
}
ad_open() {
  # a relative store path starting with '-' would be read as an option by mkdir and find
  case "$STORE" in (-*) AD_DIR="./$STORE" ;; (*) AD_DIR="$STORE" ;; esac
  if [ ! -d "$AD_DIR" ]; then
    # (checked without trailing slashes: to the shell, "file/" is neither there nor a link, and its folder can be searched)
    ao_p=$AD_DIR; while :; do case "$ao_p" in (?*/) ao_p=${ao_p%/} ;; (*) break ;; esac; done
    if [ -L "$ao_p" ] && [ ! -e "$ao_p" ]; then die "the store path $AD_DIR is a link to nothing you can reach"
    elif [ -e "$ao_p" ]; then die "the store path $AD_DIR isn't a folder"
    elif ! ad_known_absent "$ao_p"; then die "can't access the store folder $AD_DIR"
    elif [ -n "${AD_CREATE:-}" ]; then mkdir -p "$AD_DIR" || die "can't create the store folder $AD_DIR"
    else die "the store folder $AD_DIR doesn't exist (run 'agent-mailbox init' to create it, if that's what you were asked to do)"; fi
  fi
}
ad_sync() { :; }
# no clone of its own to guard: each write lands in place (a rename, or a hard link for a new message)
ad_unlock() { :; }
# writes already landed in place (the CLI writes each file to a temp name, then renames it into place, or, for a new
# message, hard-links it there so a name another send took first isn't replaced), so there's nothing to publish.
# ceiling: no lock, so two writers replacing the same file (a registry record) race, and a file system without hard
# links falls back to the rename for messages too; use git for many writers.
ad_commit() { :; }
# a mailbox folder (or its store.md) that's gone, say the store folder was moved away, fails the poll and the peek:
# cksum of no files still prints a value, and a missing folder would otherwise read as "no mail". An inbox folder that
# doesn't exist yet, in a mailbox that does, is no mail. Poll only the watched folder (<dir>, $ROOT/inbox/$ME from
# watch) via ad_peek: cheaper on large stores, works when mailbox/ or mailbox/inbox/ is traversable-only (chmod 111/711),
# and fails non-zero whenever the folder or store can't be read
ad_poll() { [ ! -L "$AD_DIR/$ROOT/store.md" ] && [ -f "$AD_DIR/$ROOT/store.md" ] || return 1
  ap=$(ad_peek "$1") || return 1
  printf '%s\n' "$ap" | LC_ALL=C sort | cksum | cut -d' ' -f1-2 | tr ' ' '-'; }
# (the peek lists with find, immune to shell glob and ls environment settings, retrying once on failure so a message
# consumed between readdir and lstat doesn't abort holds or watch, while a real read error still fails closed; checks
# store.md before and after listing so a store moved away mid-peek fails rather than reading as empty or fewer rows)
# (a folder that isn't there is no files only when the folder above it can be searched: one that can't be hides it, and
# the peek fails, rather than reading an inbox it can't see as empty)
ad_peek() { [ ! -L "$AD_DIR/$ROOT/store.md" ] && [ -f "$AD_DIR/$ROOT/store.md" ] || return 1; pl=""
  # refuse a symlinked inbox or parent folder inside the store, as send and consume do
  ap_sub=$1 ap_cur=$AD_DIR
  while [ -n "$ap_sub" ]; do
    ap_part=${ap_sub%%/*}; [ "$ap_part" = "$ap_sub" ] && ap_sub="" || ap_sub=${ap_sub#*/}
    [ -n "$ap_part" ] || continue
    ap_cur="$ap_cur/$ap_part"
    [ ! -L "$ap_cur" ] || { printf 'agent-mailbox: refusing to read through a symlink in the store: %s\n' "${ap_cur#"$AD_DIR"/}" >&2; return 1; }
  done
  if [ -d "$AD_DIR/$1" ]; then
    pl=$(CDPATH= cd -P -- "$AD_DIR" 2>/dev/null && find "$1" -maxdepth 1 -type f ! -name "*${NL:-
}*" 2>/dev/null) ||
      pl=$(CDPATH= cd -P -- "$AD_DIR" 2>/dev/null && find "$1" -maxdepth 1 -type f ! -name "*${NL:-
}*" 2>/dev/null) || { printf "agent-mailbox: can't read %s\n" "$1" >&2; return 1; }
  elif ad_known_absent "$AD_DIR/$1"; then :
  else printf "agent-mailbox: can't read %s\n" "$1" >&2; return 1; fi
  [ ! -L "$AD_DIR/$ROOT/store.md" ] && [ -f "$AD_DIR/$ROOT/store.md" ] || return 1
  [ -z "$pl" ] || printf '%s\n' "$pl" | LC_ALL=C sort; }
# (a failed peek is the `! !` row, never fewer rows: holds then stops rather than read a gone store as an empty one)
ad_ro_sync() { [ ! -L "$AD_DIR/$ROOT/store.md" ] && [ -f "$AD_DIR/$ROOT/store.md" ] || return 1
  rs_o=$(ad_peek "$ROOT/agents") && rs_hr=$(no_dots "$ROOT") && rs_in=$(AD_RO=1; AD_BLOBS=; ad_history "${rs_hr:+$rs_hr/}inbox") || return 1
  case "$NL$rs_in$NL" in (*"$NL! !$NL"*) printf "can't list every inbox in %s/inbox (one is a link, or can't be read):\n" "$ROOT" >&2; return 1 ;; esac
  printf '%s\n%s\n%s\n' "$ROOT/store.md" "$rs_o" "$rs_in" | while IFS= read -r rs_l; do
    rs_p=${rs_l#- }; [ -n "$rs_p" ] || continue
    [ -f "$AD_DIR/$rs_p" ] && [ ! -L "$AD_DIR/$rs_p" ] && cksum "$AD_DIR/$rs_p" 2>/dev/null || printf '%s\n' "$rs_p"
  done | cksum | cut -d' ' -f1-2 | tr ' ' '-'; }
ad_history() {
  ah_list() { p=$(ad_peek "$1") || { echo '! !'; return 1; }
    [ -z "$p" ] || printf '%s\n' "$p" | while IFS= read -r l; do
      [ -n "${AD_BLOBS:-}" ] && printf '%s %s %s %s\n' - - - "$l" || printf '%s %s\n' - "$l"; done; }
  if [ "${AD_RO:-}" = 1 ] && case "$1" in (inbox|*/inbox) true ;; (*) false ;; esac; then
    [ ! -L "$AD_DIR/$1" ] || { echo '! !'; return 0; }
    if [ -d "$AD_DIR/$1" ]; then
      # (an inbox that is a link, or an agent's that is a file, can't be read as one: list and holds refuse it too)
      for ah_e in "$AD_DIR/$1"/*; do matches "$NAME_RE" "${ah_e##*/}" || continue
        [ ! -L "$ah_e" ] && { [ -d "$ah_e" ] || [ ! -e "$ah_e" ] || [ ! -f "$AD_DIR/$ROOT/agents/${ah_e##*/}.md" ]; } || { echo '! !'; return 0; }; done
      ah_ds=$(CDPATH= cd -P -- "$AD_DIR" 2>/dev/null && find "$1" -mindepth 1 -maxdepth 1 -type d ! -name "*${NL:-
}*" 2>/dev/null) && ah_ds=$(printf '%s\n' "$ah_ds" | LC_ALL=C sort) || { echo '! !'; return 0; }
      printf '%s\n' "$ah_ds" | while IFS= read -r ah_d; do [ -n "$ah_d" ] || continue; ah_list "$ah_d" || exit 0; done
    elif ! ad_known_absent "$AD_DIR/$1"; then echo '! !'; fi; return 0
  fi; ah_list "$1" || :; }
# (a plain file only: a link is no file of the store's, as read and verify also hold. 1: no such file, or not a plain
# file; 2: it's there and can't be read, or its folder can't be searched to tell whether it's there)
ad_show() {
  as_p="$AD_DIR/$2"
  if [ -L "$as_p" ]; then return 1; fi
  if [ -f "$as_p" ]; then cat -- "$as_p" 2>/dev/null || return 2; return 0; fi
  [ -e "$as_p" ] && return 1
  ad_known_absent "$as_p" && return 1
  return 2
}
