# dir.sh: the directory adapter. The store is a plain folder that every agent can read and write: agents on one
# machine, or a shared or synced folder. There's no network and no history: `holds` sees only mail still in the
# inbox, so consumed releases are forgotten. Good for local setups and tests; use git when agents span machines.
# Contract: adapters/README.md.

# only the current files, so holds warns that it can't see consumed mail
AD_HISTORY=current
# writes into AD_DIR land directly in the store, without waiting for ad_commit
AD_IN_PLACE=1

ad_open() {
  # a relative store path starting with '-' would be read as an option by mkdir and find
  case "$STORE" in (-*) AD_DIR="./$STORE" ;; (*) AD_DIR="$STORE" ;; esac
  [ -d "$AD_DIR" ] || mkdir -p "$AD_DIR" || die "can't create the store folder $AD_DIR"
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
# doesn't exist yet, in a mailbox that does, is no mail. When given a <dir> (watch passes $ROOT/inbox/$ME), poll only
# that folder via ad_peek: cheaper on large stores, works when mailbox/ or mailbox/inbox/ is traversable-only
# (chmod 111/711), and fails non-zero whenever the folder or store can't be read. Without an argument, walk the mailbox
# with the same ls -A / ad_peek rule so unreadable folders fail rather than hashing a partial listing
ad_poll() { [ -f "$AD_DIR/$ROOT/store.md" ] || return 1
  if [ -n "${1:-}" ]; then
    ap=$(ad_peek "$1") || return 1
  else
    ap=$(ad_peek "$ROOT" && ad_peek "$ROOT/agents" && {
      if [ -d "$AD_DIR/$ROOT/inbox" ] && [ ! -L "$AD_DIR/$ROOT/inbox" ]; then
        ib=$(CDPATH= cd -P -- "$AD_DIR/$ROOT/inbox" 2>/dev/null && ls -A 2>/dev/null) || exit 1
        printf '%s\n' "$ib" | while IFS= read -r d; do
          [ -n "$d" ] && [ -d "$AD_DIR/$ROOT/inbox/$d" ] && [ ! -L "$AD_DIR/$ROOT/inbox/$d" ] || continue
          ad_peek "$ROOT/inbox/$d" || exit 1
        done
      elif [ ! -e "$AD_DIR/$ROOT/inbox" ] && [ ! -L "$AD_DIR/$ROOT/inbox" ]; then :
      else exit 1; fi
    }) || return 1
  fi
  printf '%s\n' "$ap" | LC_ALL=C sort | cksum | cut -d' ' -f1-2 | tr ' ' '-'; }
# (the peek reads names with ls -A so a real directory read error fails non-zero rather than silently dropping rows,
# then keeps regular non-symlink entries so a file consumed concurrently drops out without failing the listing. It also
# checks store.md and folder presence before and after listing so a store or folder moved away mid-peek fails it)
# (a folder that isn't there is no files only when the folder above it can be searched: one that can't be hides it, and
# the peek fails, rather than reading an inbox it can't see as empty)
ad_peek() { [ -f "$AD_DIR/$ROOT/store.md" ] || return 1; pl=""
  if [ -d "$AD_DIR/$1" ] && [ ! -L "$AD_DIR/$1" ]; then
    pl=$(CDPATH= cd -P -- "$AD_DIR/$1" 2>/dev/null && ls -A 2>/dev/null) || return 1
    [ -d "$AD_DIR/$1" ] && [ ! -L "$AD_DIR/$1" ] || return 1
    [ -z "$pl" ] || pl=$(CDPATH= cd -P -- "$AD_DIR/$1" 2>/dev/null && {
      printf '%s\n' "$pl" | while IFS= read -r f; do
        [ -n "$f" ] && [ -f "$f" ] && [ ! -L "$f" ] && printf '%s/%s\n' "$1" "$f"
      done | LC_ALL=C sort -u
    }) || return 1
  elif [ ! -e "$AD_DIR/$1" ] && [ ! -L "$AD_DIR/$1" ]; then
    ( CDPATH= cd -P -- "$AD_DIR/$(dirname -- "$1")" ) 2>/dev/null || [ ! -e "$AD_DIR/$(dirname -- "$1")" ] || return 1; fi
  [ -f "$AD_DIR/$ROOT/store.md" ] || return 1
  [ -z "$pl" ] || printf '%s\n' "$pl"; }
# (a failed peek is the `! !` row, never fewer rows: holds then stops rather than read a gone store as an empty one)
ad_history() { p=$(ad_peek "$1") || { echo '! !'; return 0; }
  [ -z "$p" ] || printf '%s\n' "$p" | while IFS= read -r l; do printf '%s %s\n' - "$l"; done; }
# (a plain file only: a link is no file of the store's, as read and verify also hold. 1: no such file; 2: it's there,
# and can't be read)
ad_show() { [ -f "$AD_DIR/$2" ] && [ ! -L "$AD_DIR/$2" ] || return 1; cat "$AD_DIR/$2" 2>/dev/null || return 2; }
