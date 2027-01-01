# git.sh: the git adapter. The store is any git repository you can push to (a dedicated private repo is best);
# the mailbox lives under $ROOT/ on $BRANCH. The CLI keeps its own clone of it under $STATE/checkouts/, so it never
# touches a working tree you use for anything else. Contract: adapters/README.md.
#
# Reliability rules this adapter keeps (each one was a real failure):
# - Never `git pull`: it reads FETCH_HEAD, which a watcher fetching in the same clone can rewrite mid-pull. Fetch
#   into a CLI-owned ref explicitly, rebase onto it, and advance origin/<branch> only once the rebase completes.
# - A rejected push (someone pushed first) fetches, rebases and retries, with a random pause.
# - A commit left unpublished by an earlier failure is published by the next command that syncs this clone; nothing is
#   resent.
# - A rebase that stops part-way is aborted, so the clone is never left mid-rebase. One that publishes what an earlier
#   command left, stopped by a conflict with the store, goes on instead (ad_unstick): that commit can't wedge the clone.
# - The watcher's peek fetch and holds' history fetch write only their own refs (`--refmap=`): git updates a ref only
#   from the value it read, so a peek that also moved origin/<branch> made a send's fetch or push in this clone fail;
#   and origin/<branch> is the clone's record of where it last synced, which tells it what it has published.
# - Commits carry the agent's mailbox name as author, never a person's name or email. It's set in each command's
#   environment, never in the clone's config, which commands sharing the clone would race to rewrite.
# - Symlinks in the store are checked out as plain files (core.symlinks=false), and `ad_peek` lists only regular
#   files, so a link a writer plants can't redirect writes or wake a watcher.
# - The store's own .gitattributes and .lfsconfig are inert here: .git/info/attributes, which outranks them, turns off
#   line-ending conversion, filters (Git LFS too) and diff drivers, and has merges use git's own text merge; git runs
#   with submodule recursion off, without hooks or a file-system monitor, and never on a repository the environment
#   names (GIT_DIR, as in a git hook), so every file is checked out exactly as stored and nothing the store names is
#   contacted.

# every version of every file is in the store's history, so holds sees consumed mail (adapters/README.md)
AD_HISTORY=full
# git's own terminal prompt is off (GIT_TERMINAL_PROMPT=0), and so is Git Credential Manager's (GCM_INTERACTIVE=never),
# so a credential that needs one fails at once with git's own message. An askpass program stays on (GIT_ASKPASS,
# core.askPass, SSH_ASKPASS): many just print a token. credential.interactive=false isn't set: from git 2.47 it turns
# askpass off too.
# ceiling: other prompts still wait until someone answers: an askpass program that opens a dialog; a credential helper
# that prompts on its own (after a git upgrade, macOS's git-credential-osxkeychain can make Keychain ask once to let the
# new helper in); and, for an SSH store, ssh's own prompts (a key's passphrase, an unknown host key)
# (user git signing settings are turned off too, so mailbox commits, rebases and pushes never prompt for a personal key,
# fail in a headless shell, or carry personal signing metadata; log.showSignature=false keeps git log from running
# signature verification or mixing verification lines into commit subjects, and log.showRoot=true keeps a root commit's
# files in the history holds reads)
# (AD_HTTP, AD_ASK and AD_SSH: ad_limits)
AD_HTTP="" AD_ASK="" AD_SSH=""
# shellcheck disable=SC2086
ad_g() { GIT_TERMINAL_PROMPT=0 GCM_INTERACTIVE=never GIT_EDITOR=: git -c submodule.recurse=false -c core.hooksPath=/dev/null \
  -c core.fsmonitor= -c gc.autoDetach=false -c maintenance.autoDetach=false \
  -c commit.gpgsign=false -c push.gpgSign=false -c tag.gpgSign=false -c log.showSignature=false -c log.showRoot=true \
  $AD_HTTP ${AD_SSH:+-c "core.sshCommand=$AD_SSH"} "$@"; }
ad_git() { ad_g -C "$AD_DIR" "$@"; }
# ad_ask <ref pattern...>: what the store has for them
# shellcheck disable=SC2086
ad_ask() { ad_git $AD_ASK ls-remote origin "$@"; }
ad_jitter() { sleep "$(od -An -N1 -tu1 /dev/urandom | awk 'NF {printf "%.2f", 0.2 + $1 / 255 * 1.8; exit}')"; }
# ad_gist: git's error output as one line for a die or warn. In the C locale, so a byte that isn't UTF-8 can't make grep
# take it for binary and drop it, and through clean: git masks ASCII controls in its errors, but not C1 ones. What
# comes before an address's @ is left out: up to the last @ when a : is followed by what can't be a port and then a /,
# since git calls that address invalid and repeats it whole (ceiling: not with a space before that /, or for an address
# git takes as valid but reads another way)
ad_gist() { ( LC_ALL=C && export LC_ALL && sed -E 's#://[^][/:[:space:]]*:([0-9]*[^0-9/@[:space:]][^/@[:space:]]*|[0-9]{6,})/[^[:space:]]*@#://#g; s#//[^/[:space:]]*@#//#g' | grep -v '^hint:' | tail -n 3 | tr '\n' ' ' | clean ); }
ad_remote_has_branch() { ad_git show-ref -q --verify "refs/remotes/origin/$BRANCH"; }
# ad_ref_state <ref>: inspect <ref>, distinguishing present-valid from genuinely-missing from broken/unreadable:
#   0: present and resolves to a commit (sets rs_oid, clears rs_err)
#   1: genuinely absent (clears rs_oid and rs_err)
#   2: exists or git failed, but cannot be resolved to a commit (sets rs_err, clears rs_oid)
ad_ref_state() {
  rs_oid="" rs_err="" rs_ref=$1
  rs_out=$( ( LC_ALL=C && export LC_ALL && ad_git for-each-ref --format='%(objectname) %(objecttype) %(refname)' -- "$rs_ref" ) 2>/dev/null ); rs_rc=$?
  if [ "$rs_rc" -ne 0 ]; then
    rs_err="git for-each-ref exited $rs_rc"
    return 2
  fi
  if [ -n "$rs_out" ]; then
    set -f; set -- $rs_out; set +f
    if [ $# -eq 3 ] && ad_is_oid "$1" && [ "$2" = commit ] && [ "$3" = "$rs_ref" ]; then
      rs_rp=$( ( LC_ALL=C && export LC_ALL && ad_git rev-parse --verify "${rs_ref}^{commit}" ) 2>/dev/null ); rs_rrc=$?
      if [ "$rs_rrc" = 0 ] && [ "$rs_rp" = "$1" ]; then
        rs_oid=$1
        return 0
      fi
      rs_err="$rs_ref cannot be resolved consistently"
      return 2
    fi
    rs_err=$(printf '%s\n' "$rs_out" | ad_gist)
    return 2
  fi
  # for-each-ref exited 0 with empty stdout: verify no broken loose ref, symlink, dangling symref, or packed-refs entry
  # sits at $rs_ref (an empty directory at $rs_ref is what git reads as absent, so check -f || -L, not -e)
  rs_f="$AD_DIR/.git/$rs_ref"
  if [ -f "$rs_f" ] || [ -L "$rs_f" ]; then
    rs_err="$rs_ref exists on disk but cannot be resolved"
    return 2
  fi
  # (--no-recurse also catches a symref loop; plain symbolic-ref on older git, exit 129;
  # any exit other than 0 or 1 means git couldn't inspect the ref, e.g. an unsearchable refs folder)
  ad_git symbolic-ref --no-recurse -q "$rs_ref" >/dev/null 2>&1; rs_src=$?
  [ "$rs_src" = 129 ] && { ad_git symbolic-ref -q "$rs_ref" >/dev/null 2>&1; rs_src=$?; }
  case "$rs_src" in
    (0) rs_err="$rs_ref is a dangling symbolic ref"; return 2 ;;
    (1) ;;
    (*) rs_err="git symbolic-ref exited $rs_src"; return 2 ;;
  esac
  if [ -f "$AD_DIR/.git/packed-refs" ] &&
    { awk -v r="$rs_ref" '$2 == r { found = 1; exit } END { exit !found }' < "$AD_DIR/.git/packed-refs"; } 2>/dev/null; then
    rs_err="$rs_ref is listed in packed-refs but cannot be resolved"
    return 2
  fi
  # a ref no listing shows that git still resolves (a reftable entry naming a missing object) is broken; rev-parse also
  # finds other refs by a shorter name (refs/heads/refs/heads/main), so it counts only when it names this ref
  if ad_git rev-parse -q --verify "$rs_ref" >/dev/null 2>&1; then
    rs_full=$(ad_git rev-parse --symbolic-full-name "$rs_ref" 2>/dev/null) && [ "$rs_full" != "$rs_ref" ] && return 1
    rs_err="$rs_ref names an object that can't be read"
    return 2
  fi
  return 1
}
# ad_tracking_ref: classify refs/remotes/origin/$BRANCH using ad_ref_state, exposing tr_oid, tr_err and tr_ref
ad_tracking_ref() {
  tr_ref="refs/remotes/origin/$BRANCH"
  ad_ref_state "$tr_ref"; tr_rc=$?
  tr_oid=$rs_oid tr_err=$rs_err
  return "$tr_rc"
}
ad_ref_oid() { ad_git show-ref --verify -s "$1" 2>/dev/null; }
ad_is_oid() { case $1 in (''|*[!0-9a-f]*) return 1 ;; esac; [ "${#1}" = 40 ] || [ "${#1}" = 64 ]; }
# ad_head_oid: current commit id of this clone's HEAD without git's short-name ref lookup rules
# (empty/non-zero when HEAD is unborn, missing, or corrupt; uses show-ref --head when detached so reftable clones work)
ad_head_oid() {
  if ho_ref=$(ad_git symbolic-ref -q HEAD 2>/dev/null); then
    ho_id=$(ad_ref_oid "$ho_ref") || return 1
    ad_is_oid "$ho_id" || return 1
    ad_git rev-parse -q --verify "${ho_id}^{commit}" 2>/dev/null
    return
  fi
  ho_id=$(ad_git show-ref --head 2>/dev/null | awk '$2 == "HEAD" { print $1; exit }')
  ad_is_oid "$ho_id" || return 1
  ad_git rev-parse -q --verify "${ho_id}^{commit}" 2>/dev/null
}
# ad_lost_head_oid <tracking oid>: when refs/heads/$BRANCH is absent with HEAD on it, print a readable commit id from
# HEAD's reflog if the tracking ref doesn't reach it (an unpublished commit on the files ref backend), else fail.
# Reads .git/logs/HEAD directly (`git reflog show HEAD` and `git log -g HEAD` fail with "ambiguous argument 'HEAD'" once
# HEAD's branch is gone), takes the last non-zero new-oid that isn't a `clone: from ` line or empty-message no-op and
# verifies it resolves to a commit. Only the tracking ref counts as published: other refs (peek, fetched, stuck) can hold
# commits the store no longer has, and a check git can't complete stops sync.
# ceiling: with no tracking ref there's nothing to compare against, so it reads as unborn (an unpublished init, or a
# clone that lost both refs, is cleared as before); so do reftable clones (no .git/logs/HEAD), an unreadable or
# symlinked .git/logs/HEAD, core.logAllRefUpdates=false, an expired or empty reflog, and a pruned/unreadable last
# reflog commit. A tracking ref that lags the store (a push the store took, cut off before the tracking update) can stop
# sync with nothing unpublished; the printed recovery then publishes nothing new
ad_lost_head_oid() {
  [ -n "$1" ] && [ -f "$AD_DIR/.git/logs/HEAD" ] && [ ! -L "$AD_DIR/.git/logs/HEAD" ] || return 1
  lh_oid=$({ LC_ALL=C awk '
    {
      n = $2
      if ((length(n) != 40 && length(n) != 64) || n ~ /[^0-9a-f]/ || n ~ /^0+$/) next
      tab = index($0, "\t")
      msg = tab ? substr($0, tab + 1) : ""
      if (index(msg, "clone: from ") == 1) next
      if (msg == "" && $1 == n) next
      oid = n
    }
    END { if (oid != "") print oid }
  ' < "$AD_DIR/.git/logs/HEAD"; } 2>/dev/null)
  ad_is_oid "$lh_oid" || return 1
  lh_oid=$(ad_git rev-parse -q --verify "${lh_oid}^{commit}" 2>/dev/null) || return 1
  lh_new=$(ad_git rev-list -n 1 "$lh_oid" --not "$1" -- 2>/dev/null) && [ -z "$lh_new" ] && return 1
  printf '%s\n' "$lh_oid"
}
# ad_rebase_head_oid: stopped commit id during ad_unstick, read from git's state files rather than by short name
# (REBASE_HEAD on git 2.17+; rebase-merge/stopped-sha writes a full id from git 2.29 and abbreviated ids are rejected
# fail-closed; rebase-apply/original-commit on git 2.9+; refuse if a fresh REBASE_HEAD.lock is held)
ad_rebase_head_oid() {
  [ ! -e "$AD_DIR/.git/REBASE_HEAD.lock" ] && [ ! -L "$AD_DIR/.git/REBASE_HEAD.lock" ] || return 1
  for rh_f in "$AD_DIR/.git/REBASE_HEAD" "$AD_DIR/.git/rebase-merge/stopped-sha" "$AD_DIR/.git/rebase-apply/original-commit"; do
    [ -f "$rh_f" ] || continue
    IFS= read -r rh_id < "$rh_f" 2>/dev/null || continue
    ad_is_oid "$rh_id" || continue
    ad_git rev-parse -q --verify "${rh_id}^{commit}" 2>/dev/null && return 0
  done
  return 1
}
# ad_clone: clone the store into $AD_DIR, in the C locale so its messages read the same everywhere. git clone takes a
# name that exists as a repository or bundle where it runs as that local path first, even a URL's (ssh://h/x is also
# the path ssh:/h/x), so a store named by a URL, host:path or an absolute path is cloned from the agent's own folder,
# where nothing else can put one. A relative path is the caller's own folder, read from where the command runs; a name
# with a colon and no slash before it is taken as host:path, even if a folder of that name is there (write ./a:b for a
# folder). The remote is always origin. Relative paths in your own git setup (GIT_SSH, core.sshCommand, an insteadOf
# target) are read from the state folder for that clone.
# ceiling: an insteadOf alias spelled like a path (a slash before its colon) is read as that path where the command
# runs, as git reads it; name such a store by its URL
ad_cd_state() { CDPATH= cd -P -- "$STATE/checkouts" || exit; }
ad_clone() { ( to=$AD_DIR; case $to in (/*) ;; (*) to=$PWD/$to ;; esac
  case $STORE in (/*) ad_cd_state ;; (*:*) case ${STORE%%:*} in (*/*) ;; (*) ad_cd_state ;; esac ;; esac
  LC_ALL=C && export LC_ALL && ad_g clone -q --no-checkout --single-branch --origin origin "$@" -- "$STORE" "$to" ) 2>&1; }
# ad_list_extra_refs [fresh] / ad_clean_refs [fresh]: keep tag auto-following off and drop refs with --no-deref (one
# batch, with a per-ref fallback). A new clone (`fresh`, nothing of the user's in it yet) keeps only the mailbox branch,
# its remote tracking ref, and refs/agent-mailbox/* (peek, history, fetched, replaying, stuck/*). An existing clone drops only tags, the
# refs git's rules match for HEAD (refs/HEAD, refs/heads/HEAD, refs/remotes/HEAD, refs/remotes/HEAD/HEAD, and case
# variants when core.ignorecase is true, except the configured mailbox branch and its tracking ref), and
# refs/remotes/origin/HEAD, so any other local branch, stash, or tracking ref survives untouched.
ad_list_extra_refs() {
  if [ "${1:-}" = fresh ]; then
    ad_git for-each-ref --format='%(refname)' | awk -v b="$BRANCH" '
      $0 == "refs/heads/" b || $0 == "refs/remotes/origin/" b || index($0, "refs/agent-mailbox/") == 1 { next }
      { print }'
  else
    cr_ic=""
    [ "$(ad_git config --bool core.ignorecase 2>/dev/null)" = true ] && cr_ic=1
    ad_git for-each-ref --format='%(refname)' | ( LC_ALL=C && export LC_ALL && awk -v ic="$cr_ic" -v b="$BRANCH" '
      $0 == "refs/heads/" b || $0 == "refs/remotes/origin/" b { next }
      {
        r = ic ? tolower($0) : $0
        if (index($0, "refs/tags/") == 1 ||
            r == (ic ? "refs/head" : "refs/HEAD") ||
            r == (ic ? "refs/heads/head" : "refs/heads/HEAD") ||
            r == (ic ? "refs/remotes/head" : "refs/remotes/HEAD") ||
            r == (ic ? "refs/remotes/head/head" : "refs/remotes/HEAD/HEAD") ||
            r == (ic ? "refs/remotes/origin/head" : "refs/remotes/origin/HEAD")) print
      }' )
  fi
}
ad_clean_refs() {
  cr_mode=${1:-}
  [ "$(ad_git config remote.origin.tagOpt)" = --no-tags ] || ad_git config remote.origin.tagOpt --no-tags
  if [ -n "$(ad_list_extra_refs "$cr_mode" | head -n 1)" ]; then
    ad_list_extra_refs "$cr_mode" | awk '{ print "delete " $0 }' | ad_git update-ref --stdin --no-deref 2>/dev/null ||
      ad_list_extra_refs "$cr_mode" | while IFS= read -r cr_r; do
        [ -z "$cr_r" ] || ad_git update-ref --no-deref -d "$cr_r" 2>/dev/null || :
      done
  fi
  # for-each-ref skips dangling symrefs (such as refs/remotes/origin/HEAD pointing at a removed ref);
  # --no-recurse also catches a case-folded self-loop (refs/remotes/origin/HEAD -> refs/remotes/origin/head),
  # falling back to plain symbolic-ref on older git (exit 129)
  cr_ic=""; [ "$(ad_git config --bool core.ignorecase 2>/dev/null)" = true ] && cr_ic=1
  cr_syms="refs/HEAD refs/heads/HEAD refs/remotes/HEAD refs/remotes/HEAD/HEAD refs/remotes/origin/HEAD"
  [ -z "$cr_ic" ] ||
    cr_syms="$cr_syms refs/head refs/heads/head refs/remotes/head refs/remotes/head/head refs/remotes/origin/head"
  for cr_s in $cr_syms; do
    ad_git symbolic-ref --no-recurse -q "$cr_s" >/dev/null 2>&1; cr_rc=$?
    [ "$cr_rc" = 129 ] && { ad_git symbolic-ref -q "$cr_s" >/dev/null 2>&1; cr_rc=$?; }
    [ "$cr_rc" != 0 ] || ad_git update-ref --no-deref -d "$cr_s" 2>/dev/null || :
  done
}

# ad_fetch_branch [--no-gc] <dest> [<fetch-opt>...]: fetch the store's exact refs/heads/$BRANCH into <dest>.
# Exit 0 on success, 2 when the store has no exact refs/heads/$BRANCH (leaving <dest> untouched), 1 on error or
# mismatch (printing the error and restoring <dest>). Checking ls-remote before and comparing the fetched object id
# stops git's refspec abbreviation from fetching another store ref (such as refs/tags/refs/heads/$BRANCH) instead.
# Under contention, retries up to 5 times while the exact tip keeps advancing; a non-moving mismatch fails closed on
# the first try.
# ceiling: one ls-remote per fetch (~2x round trips), so a fetch never downloads objects from another ref when
# refs/heads/$BRANCH is absent; can be dropped once git offers an exact-only fetch refspec.
ad_fetch_branch() {
  fb_gc=""
  if [ "${1:-}" = --no-gc ]; then fb_gc=1; shift; fi
  fb_dst=$1; shift
  fb_lb=$( ( LC_ALL=C && export LC_ALL && ad_ask "refs/heads/$BRANCH" ) 2>&1 ) ||
    { printf '%s\n' "$fb_lb"; return 1; }
  fb_want=$(printf '%s\n' "$fb_lb" | awk -F'\t' -v r="refs/heads/$BRANCH" \
    '$2 == r && $1 ~ /^[0-9a-f]+$/ && length($1) >= 40 { print $1; f = 1; exit } END { exit f ? 0 : 2 }') || return 2
  fb_prev=$(ad_ref_oid "$fb_dst") || fb_prev=""
  fb_got="" fb_want2="" fb_try=0
  while [ $fb_try -lt 5 ]; do
    fb_try=$((fb_try+1))
    if [ -n "$fb_gc" ]; then
      fb_err=$(ad_git -c gc.auto=0 -c maintenance.auto=false fetch -q --no-tags --refmap= "$@" origin "+refs/heads/$BRANCH:$fb_dst" 2>&1)
    else
      fb_err=$(ad_git fetch -q --no-tags --refmap= "$@" origin "+refs/heads/$BRANCH:$fb_dst" 2>&1)
    fi
    if [ $? != 0 ]; then
      fb_cur=$(ad_ref_oid "$fb_dst") || fb_cur=""
      if [ -n "$fb_prev" ]; then ad_git update-ref "$fb_dst" "$fb_prev" ${fb_cur:+"$fb_cur"} 2>/dev/null || :
      else ad_git update-ref -d "$fb_dst" ${fb_cur:+"$fb_cur"} 2>/dev/null || :; fi
      ad_ls_branch >/dev/null 2>&1; [ $? -ne 2 ] || return 2
      printf '%s\n' "$fb_err"; return 1
    fi
    # options such as --unshallow apply only to the first successful fetch, never to a retry on a complete repo
    set --
    fb_got=$(ad_ref_oid "$fb_dst") || fb_got=""
    if [ -n "$fb_got" ] && [ "$fb_got" = "$fb_want" ]; then return 0; fi
    # the branch may have moved between ls-remote and fetch; re-check against the exact branch tip
    fb_want2=$(ad_ls_branch 2>/dev/null); fb_rc2=$?
    if [ "$fb_rc2" = 0 ] && [ -n "$fb_got" ] && [ "$fb_got" = "$fb_want2" ]; then return 0; fi
    if [ "$fb_rc2" = 2 ]; then
      if [ -n "$fb_prev" ]; then ad_git update-ref "$fb_dst" "$fb_prev" ${fb_got:+"$fb_got"} 2>/dev/null || :
      else ad_git update-ref -d "$fb_dst" ${fb_got:+"$fb_got"} 2>/dev/null || :; fi
      return 2
    fi
    if [ "$fb_rc2" = 0 ] && [ -n "$fb_want2" ] && [ "$fb_want2" != "$fb_want" ]; then
      fb_want=$fb_want2
      continue
    fi
    break
  done
  if [ -n "$fb_prev" ]; then ad_git update-ref "$fb_dst" "$fb_prev" ${fb_got:+"$fb_got"} 2>/dev/null || :
  else ad_git update-ref -d "$fb_dst" ${fb_got:+"$fb_got"} 2>/dev/null || :; fi
  fb_amb=$(ad_ambiguous_refs | awk '{ s = (s ? s ", " : "") $0 } END { print s }' | clean "$CAP")
  if [ -n "$fb_amb" ]; then
    printf 'fetched commit (%s) did not match refs/heads/%s (%s); remove %s from the store\n' "${fb_got:-none}" "$BRANCH" "${fb_want2:-$fb_want}" "$fb_amb"
  else
    printf 'fetched commit (%s) did not match refs/heads/%s (%s)\n' "${fb_got:-none}" "$BRANCH" "${fb_want2:-$fb_want}"
  fi
  return 1
}

# ad_ambiguous_refs: store refs that git's refspec abbreviation rules match for refs/heads/$BRANCH, one per line
ad_ambiguous_refs() {
  ar_out=$(ad_ask \
    "refs/refs/heads/$BRANCH" \
    "refs/tags/refs/heads/$BRANCH" \
    "refs/heads/refs/heads/$BRANCH" \
    "refs/remotes/refs/heads/$BRANCH" \
    "refs/remotes/refs/heads/$BRANCH/HEAD" 2>/dev/null) || return 1
  printf '%s\n' "$ar_out" | awk -F'\t' -v b="$BRANCH" '
    $2 == "refs/refs/heads/" b ||
    $2 == "refs/tags/refs/heads/" b ||
    $2 == "refs/heads/refs/heads/" b ||
    $2 == "refs/remotes/refs/heads/" b ||
    $2 == "refs/remotes/refs/heads/" b "/HEAD" { if (!seen[$2]++) print $2 }'
}

# ad_attrs [<first line>]: make the store's own attributes inert in this clone; succeeds only when it had to write the
# file. A first line (a comment) marks work still to do: the file counts as done only once it starts with the rules.
# merge and diff come first, so a store macro of either name ([attr]merge ...) can't undo the neutral settings after them
AD_ATTRS='* merge !diff -text -eol -filter -ident -working-tree-encoding'
# (written as put does: a size limit fails the write rather than ending the shell, nothing it couldn't write is printed,
# and a failed write removes its temp)
ad_attrs_put() { mkdir -p "$AD_DIR/.git/info" &&
  ( trap '' XFSZ; printf '%s\n' ${1:+"$1"} "$AD_ATTRS" > "$af.$$" ) >/dev/null 2>&1 && mv -f "$af.$$" "$af" ||
  { rm -f "$af.$$"; false; }; }
ad_attrs() {
  af="$AD_DIR/.git/info/attributes" al=
  [ ! -f "$af" ] || IFS= read -r al < "$af"
  [ "$al" = "$AD_ATTRS" ] && return 1
  ad_attrs_put "${1:-}" || die "can't write $af"
}

# ad_limits: a store that takes the connection and then goes silent would hold a command for good. So have git and ssh
# give up on one that gives no first answer for a minute, or nothing for five once it's under way: a server at work on
# a fetch or a push, or a slow line, can look silent for a while. Over http a git call gets one limit, so the short one
# is for asking what the store has (AD_ASK), as a fetch does first. All are git's and ssh's own settings. For http
# they're passed as general ones, so a user's for one site still wins there, and so does what the user set in general or
# in the environment. For ssh, a user's own command is used as it is, and so is a kind of ssh they've named, which may
# not know these options.
# ceiling: a server or line so slow that nothing comes in that time is taken for silent; curl's own 300 s while an https
# connection is being set up; a push that alone gets no answer is tried 10 times; the ssh options outrank ~/.ssh/config,
# count the time a jump host or ProxyCommand takes, prompts included, and need git 2.10. Nothing limits a credential
# program or prompt that waits, a git:// store, or ssh on a connection that's already shared or whose server answers
# while the git on it hangs. A first clone has no ssh limit, and may miss a user's http one: its own config (an
# includeIf for its folder, say) can't be read yet
ad_limits() {
  li_d=$AD_DIR AD_HTTP="" AD_ASK="" AD_SSH=""; [ -d "$li_d/.git" ] || li_d=$STATE/checkouts
  li_c=" $(ad_g -C "$li_d" config --name-only --get-regexp \
    '^(core\.sshcommand|ssh\.variant|http\.lowspeed(limit|time))$' 2>/dev/null | tr '\n' ' ')"
  case $li_c in (*" http.lowspeedlimit "*) ;; (*) AD_HTTP="-c http.lowSpeedLimit=1" ;; esac
  case $li_c in (*" http.lowspeedtime "*) ;; (*)
    AD_HTTP="$AD_HTTP -c http.lowSpeedTime=300" AD_ASK="-c http.lowSpeedTime=60" ;; esac
  case $li_c in (*" core.sshcommand "*|*" ssh.variant "*) ;; (*)
    [ "$li_d" != "$AD_DIR" ] || [ -n "${GIT_SSH_COMMAND:-}${GIT_SSH:-}${GIT_SSH_VARIANT:-}" ] ||
      AD_SSH='ssh -o ConnectTimeout=60 -o ServerAliveInterval=15 -o ServerAliveCountMax=20' ;; esac
}

ad_open() {
  command -v git >/dev/null 2>&1 || die "the git adapter needs git"
  # git acts on this clone only, never on a repository the environment names (GIT_DIR and the like, as in a git hook);
  # config passed through the environment (GIT_CONFIG_COUNT and the like: insteadOf, credentials, proxies) still applies,
  # but not GIT_CONFIG, which would send this clone's own config writes to another file
  # shellcheck disable=SC2046
  unset $(git rev-parse --local-env-vars | grep -v '^GIT_CONFIG_')
  # one clone per agent name, so names sharing a state folder (one HOME, a config each) never work in the same clone
  AD_ID=$STORE_ID; [ -z "${ME:-}" ] || ! matches "$NAME_RE" "$ME" || AD_ID="$STORE_ID-$ME"
  [ -z "${AD_RO:-}" ] || AD_ID="$STORE_ID.export"  # (a dot, so no agent's name makes it: theirs follow a dash)
  AD_DIR="$STATE/checkouts/$AD_ID"
  mkdir -p "$STATE/checkouts" || die "can't create $STATE/checkouts"
  # stop git repository discovery at the checkouts parent folder, so git keeps its usual repository checks. The check
  # below already refuses a clone git doesn't find as its own; this covers one damaged after that check, while a
  # command runs (a path with ':' can't be a ceiling: there only that check applies)
  if co_p=$(phys "$STATE/checkouts"); then
    case "$co_p" in (*:*) ;; (*) GIT_CEILING_DIRECTORIES=$co_p; export GIT_CEILING_DIRECTORIES ;; esac
  fi
  ad_lock
  ad_clear_locks
  if [ -d "$AD_DIR/.git" ]; then
    # (the answer is stdout only: git may print warnings or traces on stderr for a healthy clone). The clone is damaged
    # only when git finds no repository there, or finds another one; any other refusal (ownership, a config error, a
    # repository format this git doesn't know) is git's to explain, and its message is passed on
    gd=$(ad_git rev-parse --git-dir 2>/dev/null) || {
      gerr=$(LC_ALL=C ad_git rev-parse --git-dir 2>&1 >/dev/null)
      case "$(printf '%s\n' "$gerr" | tr 'A-Z' 'a-z')" in
        (*"not a git repository"*) ;;
        (*) gerr=$(printf '%s\n' "$gerr" | grep -v '^[[:space:]]*$' | ad_gist)
            die "${gerr:-git failed in the clone $AD_DIR: run this one again}" ;;
      esac
      die "the clone $AD_DIR is damaged: remove it and run again; anything it hadn't published goes with it"
    }
    [ "$gd" = .git ] || die "the clone $AD_DIR is damaged: remove it and run again; anything it hadn't published goes with it"
    ad_clean_refs
  fi
  ad_limits
  if [ ! -d "$AD_DIR/.git" ]; then
    # set the clone up under a temporary name and move it into place once it's complete, so a command cut off
    # part-way never leaves a clone that later commands take as ready. ceiling: that cut-off one's .<id>.<pid> folder
    # stays behind (removing another command's could break a setup still running); delete it by hand
    d=$AD_DIR AD_DIR="$STATE/checkouts/.$AD_ID.$$"
    # clone only the mailbox branch; a store that doesn't have it yet is cloned without it. clone itself says which it
    # is (git's message), so nothing reads the store's name any other way than clone does; any other
    # failure is an error
    rm -rf "$AD_DIR"
    err=$(ad_clone --branch "$BRANCH") || { rm -rf "$AD_DIR"
      case $err in (*"Remote branch $BRANCH not found in upstream"*) err=$(ad_clone) ;; (*) false ;; esac; } ||
      { rm -rf "$AD_DIR"; die "can't clone the store: $(printf '%s\n' "$err" | ad_gist)"; }
    ad_git config core.symlinks false
    ad_git symbolic-ref HEAD "refs/heads/$BRANCH" 2>/dev/null || :
    ad_clean_refs fresh
    ad_attrs || :
    # check out the mailbox branch itself, whatever the store's default branch is; a store without it gets an empty
    # one, holding none of the default branch's files
    ferr=$(ad_fetch_branch "refs/remotes/origin/$BRANCH"); fr=$?
    case $fr in
      (0) ;;
      (2)
        ad_git update-ref -d "refs/remotes/origin/$BRANCH" 2>/dev/null || :
        ad_git update-ref -d "refs/heads/$BRANCH" 2>/dev/null || : ;;
      (*) rm -rf "$AD_DIR"; die "can't clone the store: $(printf '%s\n' "$ferr" | ad_gist)" ;;
    esac
    # (git's output is kept for the one die line, never passed through: it prints a path it can't create as it is)
    cerr=""
    if [ "$fr" = 0 ] && ad_remote_has_branch; then cerr=$(ad_git checkout -q -B "$BRANCH" "refs/remotes/origin/$BRANCH" 2>&1)
    else cerr=$( { ad_git symbolic-ref HEAD "refs/heads/$BRANCH" && ad_git read-tree --empty; } 2>&1 )
    fi || { rm -rf "$AD_DIR"; die "can't check out the store${cerr:+: $(printf '%s\n' "$cerr" | ad_gist)}"; }
    # another command may set up the same clone meanwhile: whichever moves first is kept, and is never removed. A loser
    # that moved after it lands inside it, so that copy goes too
    [ -e "$d" ] || mv "$AD_DIR" "$d" 2>/dev/null || [ -d "$d/.git" ] || { rm -rf "$AD_DIR"; die "can't move a new clone to $d"; }
    rm -rf "$AD_DIR" "$d/${AD_DIR##*/}"; AD_DIR=$d
    [ -d "$AD_DIR/.git" ] || die "$AD_DIR isn't a clone: remove it, then run this again"
    ad_limits  # (again, now that the clone can say which ssh command it uses: a watch goes on from here)
  # an older clone may hold files checked out under the store's attributes: check them out again, as stored (read-tree
  # first drops the index's stat data, which would otherwise let git skip files it thinks unchanged). The attributes are
  # in force from the start, marked for retry until that succeeds, so a failed or interrupted run is redone next time
  elif ad_attrs '# retry'; then
    if ! ao_h=$(ad_head_oid) ||
      { ad_git read-tree "$ao_h" && ad_git checkout-index -q -a -f -u; } 2>/dev/null; then ad_attrs_put || :; fi
  fi
  # an older clone may hold links checked out before this rule: replace them with plain files
  if [ "$(ad_git config core.symlinks)" != false ]; then
    ad_git config core.symlinks false
    ad_git ls-files -s | awk '$1 == "120000" { sub(/^[^\t]*\t/, ""); print }' | while IFS= read -r l; do
      rm -f "$AD_DIR/$l" && ad_git checkout -q -- "$l"; done
  fi
  GIT_AUTHOR_NAME="${ME:-agent-mailbox}" GIT_AUTHOR_EMAIL="${ME:-agent-mailbox}@agent-mailbox.invalid"
  GIT_COMMITTER_NAME=$GIT_AUTHOR_NAME GIT_COMMITTER_EMAIL=$GIT_AUTHOR_EMAIL
  export GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL
}

# ad_track <tip>: (for ad_pull, whose pre is what the tracking ref holds) record a store tip HEAD now contains as where
# this clone last saw the store's branch. Commits the tracking ref holds that <tip> lacks were dropped by a rewind:
# warn about them first, so a stop before the record repeats the warning rather than losing it; then advance
# refs/remotes/origin/<branch> and drop the fetched ref
ad_track() {
  tk_pre=$pre
  if [ -n "$tk_pre" ] && ! ad_git merge-base --is-ancestor "$tk_pre" "$1" 2>/dev/null; then
    # (these only fill in the warning, so a git that can't say doesn't stop the update)
    rw_n=$(ad_git rev-list --count "$1..$tk_pre" --) || rw_n=""
    rw_sub=$(ad_git log --reverse --format='%s' "$1..$tk_pre" -- | awk '{ s = (s ? s ", " : "") $0 } END { if (s != "") print s }' | clean "$CAP")
    rw_own=0
    if [ -n "${ME:-}" ]; then
      rw_own=$(ad_git log --format='%an %ae %cn %ce' "$1..$tk_pre" --) || rw_n=""
      rw_own=$(printf '%s\n' "$rw_own" | awk -v m="$ME ${ME}@agent-mailbox.invalid $ME ${ME}@agent-mailbox.invalid" '$0 == m { c++ } END { print c + 0 }')
    fi
    if [ -z "$rw_n" ]; then
      warn "the store's branch seems to have been rewound, and git can't read what that dropped from this copy: check that what you sent lately has arrived"
    elif [ "$rw_n" != 0 ]; then
      rw_mine=""
      if [ "${rw_own:-0}" = 1 ]; then
        rw_mine="; 1 of them was made under this name: send that mail again, consume it again, or re-run update or register if still needed"
      elif [ "${rw_own:-0}" -gt 1 ]; then
        rw_mine="; $rw_own of them were made under this name: send that mail again, consume it again, or re-run update or register if still needed"
      fi
      warn "the store's branch was rewound; $rw_n commit(s) the store's branch no longer has were dropped from this copy, not republished${rw_sub:+ ($rw_sub)}$rw_mine"
    fi
  fi
  uerr=$(ad_git update-ref "refs/remotes/origin/$BRANCH" "$1" 2>&1) || { printf '%s\n' "$uerr"; return 1; }
  ad_git update-ref -d "$fetched" 2>/dev/null || :
}

# fetch, then rebase local commits onto refs/agent-mailbox/fetched, advancing refs/remotes/origin/<branch> only once
# the reset or rebase completes; prints git's error on failure
ad_pull() {
  # whether this clone had seen the store's branch before this fetch, and where it was then; refuse an unreadable or
  # broken tracking ref rather than treating it as a first sync (which would miss a rewind and republish dropped commits)
  fetched="refs/agent-mailbox/fetched"
  seen="" pre=""
  ad_tracking_ref; tr=$?
  case $tr in
    (0) seen=1; pre=$tr_oid ;;
    (1) ;;
    (*) printf "can't read this copy's tracking ref refs/remotes/origin/%s in %s%s\n" "$BRANCH" "$AD_DIR" "${tr_err:+ ($tr_err)}"
        return 1 ;;
  esac
  # durable checkpoint: a leftover $fetched tip that HEAD contains and the tracking ref doesn't is a store tip an earlier
  # command already took in (fast-forwarded, rebased or replayed a rewind onto) and was stopped before recording; it is
  # where this clone is, whatever refs/remotes/origin/$BRANCH says, so record it (with any rewind warning still owed)
  # before fetching over it: a later rewind is then judged against it and only this clone's own commits are replayed
  # ceiling: one git can't read is passed over, so a damaged one can't block the clone. A git that fails just here,
  # after such a stop and a rewind, can bring back commits the rewind dropped
  if ck=$(ad_ref_oid "$fetched") && [ -n "$ck" ] && ck_h=$(ad_head_oid) && [ -n "$ck_h" ] &&
    ad_git merge-base --is-ancestor "$ck" "$ck_h" 2>/dev/null &&
    { [ -z "$pre" ] || { ad_git merge-base --is-ancestor "$ck" "$pre" 2>/dev/null; [ $? = 1 ]; }; }; then
    ad_track "$ck" || return 1
    seen=1; pre=$ck
  fi
  # fetch into a CLI-owned ref so a kill or failure before the reset/rebase finishes leaves refs/remotes/origin/$BRANCH
  # at pre, preserving the rewind record for the next command
  ferr=$(ad_fetch_branch "$fetched"); fr=$?
  case $fr in
    (0) ;;
    (2)
      # an empty store has no branch yet: that's not an error (exit 2), but a store that can't be reached is, and so is
      # a branch gone from the store since this clone fetched it
      [ -n "$seen" ] || return 0
      ad_pull_head || return 1
      un=0; [ -z "$pl_h" ] || un=$(ad_git rev-list --count "$pre..$pl_h" --) || { ad_cant; return 1; }
      if [ "$un" -gt 0 ]; then
        printf 'the store no longer has the branch %s; this copy holds %s unpublished commit(s) in %s: if the branch is restored, keep %s and run a syncing command (such as agents or list) with the same name to publish them; if the branch was re-created, delete %s and send again what they held\n' \
          "$BRANCH" "$un" "$AD_DIR" "$AD_DIR" "$AD_DIR"
        return 2
      fi
      printf 'the store no longer has the branch %s; if it was re-created, delete %s and run this again\n' "$BRANCH" "$AD_DIR"
      return 1 ;;
    (*) printf '%s\n' "$ferr"; return 1 ;;
  esac
  post=$(ad_ref_oid "$fetched") || return 1
  # the mailbox folder as git prints paths, without ./ parts, and whether the store's branch has a mailbox there
  rr=$(printf '%s\n' "$ROOT" | sed -e ':a' -e 's#/\./#/#' -e 'ta' -e ':b' -e 's#^\./##' -e 'tb' -e 's#/\.$##' -e 's#^\.$##')
  ad_at "$fetched" "${rr:+$rr/}store.md"; case $? in
    (0) taken=1 ;; (1) taken="" ;;
    # (that decides nothing below when this copy already holds all the store has, so a damaged tree can't block it)
    (*) taken=""; ad_git merge-base --is-ancestor "$fetched" HEAD 2>/dev/null || { ad_cant; return 1; } ;;
  esac
  ad_pull_head || { ad_git update-ref -d "$fetched" 2>/dev/null || :; return 1; }
  # an init an earlier command made but never published (its push failed), when the branch now has a mailbox in its
  # folder: another agent's init won while this one waited. It's dropped, and the clone goes on with that mailbox. Only
  # a lone commit `init` writes (store.md and the two .keep files) that the store never had is dropped; a clone holding
  # anything more, or one whose init the store once had (a mailbox since reset), fails below as before
  li=1; if [ -n "$taken" ] && [ -z "${AD_INIT:-}" ] && [ -n "$pl_h" ]; then ad_lone_init; li=$?; fi
  if [ "$li" = 2 ]; then ad_cant; return 1
  elif [ "$li" = 0 ]; then
    # (git prints a path it can't create as it is, line breaks included, and a store writer chooses paths: its output
    # is returned for the one die line, never passed through)
    rerr=$(ad_git reset -q --hard "$fetched" -- 2>&1) || { ad_git update-ref -d "$fetched" 2>/dev/null || :; printf '%s\n' "$rerr"; return 1; }
    uerr=$(ad_git update-ref "refs/remotes/origin/$BRANCH" "$post" 2>&1) || { printf '%s\n' "$uerr"; return 1; }
    ad_git update-ref -d "$fetched" 2>/dev/null || :
    warn "dropped an init this clone made earlier but never published: another agent has since started the mailbox at '$ROOT/' (require_signatures: $(field require_signatures "$AD_DIR/$ROOT/store.md" | clean "$CAP"); its settings are in $ROOT/store.md)"
    return 0
  fi
  # the commit `init` made in this same command (AD_INIT), when the branch now has a mailbox in its folder, is a race
  # lost just now: init saw no mailbox there, and its own sync published anything left before, so that commit is all
  # this clone holds unpublished. It's dropped, and init reports the winner
  un=""; if [ -n "${AD_INIT:-}" ] && [ -n "$taken" ] && [ -n "$pl_h" ]; then
    un=$(ad_git rev-list --count "$fetched..$pl_h" --) || { ad_cant; return 1; }
  fi
  if [ "$un" = 1 ]; then
    rerr=$(ad_git reset -q --hard "$fetched" -- 2>&1) || { ad_git update-ref -d "$fetched" 2>/dev/null || :; printf '%s\n' "$rerr"; return 1; }
    uerr=$(ad_git update-ref "refs/remotes/origin/$BRANCH" "$post" 2>&1) || { printf '%s\n' "$uerr"; return 1; }
    ad_git update-ref -d "$fetched" 2>/dev/null || :
    return 0
  fi
  # a clone whose history shares nothing with the store's branch fails, saying how to recover, and is never rebased onto
  # it, so nothing it holds is published into that mailbox, when it had seen the store's branch before (one since
  # reset, deleted or re-created) or the branch now has a mailbox in its own folder (another agent's init took it). A
  # clone that never saw the branch, whose mailbox folder the branch doesn't have (a mailbox in another folder of the
  # same branch), is rebased and published as before. It returns 3, so a push retrying doesn't add "don't resend"
  if [ -n "$pl_h" ]; then
    ad_git merge-base "$pl_h" "$fetched" >/dev/null; mb=$?
    [ "$mb" -le 1 ] || { ad_cant; return 1; }
    if [ "$mb" = 1 ] && { [ -n "$seen" ] || [ -n "$taken" ]; }; then
      # (merge-base says 1 too when it can't read an older commit)
      ad_git rev-list --count "$pl_h" "$fetched" -- >/dev/null || { ad_cant; return 1; }
      # (what goes with the clone: its commits the store never had, past where it last saw the store's branch)
      un=$(ad_git rev-list --count "${pre:+$pre..}$pl_h" --) || { ad_cant; return 1; }
      lost=""; [ "$un" = 0 ] || lost=" (its $un unpublished commit(s) go with it: send again what they held)"
      printf "this clone's history doesn't match the store's (another agent's init took this mailbox's folder, or the mailbox was re-created): remove %s%s and run this again\n" "$AD_DIR" "$lost"
      ad_git update-ref -d "$fetched" 2>/dev/null || :
      return 3
    fi
    if [ -n "$pre" ] && ! ad_git merge-base --is-ancestor "$pre" "$post"; then
      # the store's branch was rewound: replay only this clone's own unpublished commits (pre..HEAD) onto fetched,
      # dropping commits the store no longer has rather than republishing them
      ad_replay --onto "$fetched" "$pre" || return 1
      ad_track "$post" || return 1
    else
      ad_replay "$fetched" || return 1
      uerr=$(ad_git update-ref "refs/remotes/origin/$BRANCH" "$post" 2>&1) || { printf '%s\n' "$uerr"; return 1; }
      ad_git update-ref -d "$fetched" 2>/dev/null || :
    fi
  else
    rerr=$(ad_git reset -q --hard "$fetched" -- 2>&1) || { ad_git update-ref -d "$fetched" 2>/dev/null || :; printf '%s\n' "$rerr"; return 1; }
    uerr=$(ad_git update-ref "refs/remotes/origin/$BRANCH" "$post" 2>&1) || { printf '%s\n' "$uerr"; return 1; }
    ad_git update-ref -d "$fetched" 2>/dev/null || :
  fi
}

# git answers a yes-or-no question with 0 or 1. Any other status is a git that failed, not an answer: what the clone
# holds is kept, and a command that needs the answer stops, or says it isn't published
# ad_cant: print that, and drop the fetched ref: while it's there, git takes all it leads to as present, and never
# fetches a missing object again
ad_cant() {
  ad_git update-ref -d refs/agent-mailbox/fetched 2>/dev/null || :
  printf "a git command failed while comparing this copy (%s) with the store; if every command says so, the copy is damaged: move it aside, and send what it hadn't published\n" "$AD_DIR"
}
# ad_at <commit> <path>: 0 if it has that path, 1 if not, 2 if git couldn't say
ad_at() { at_o=$(ad_git --literal-pathspecs ls-tree "$1" -- "$2") || return 2; [ -n "$at_o" ]; }
# ad_lone_init: (for ad_pull) whether all this clone holds past the store is an init's own commit, which the store never
# had: 0 if so, 1 if not, 2 if git couldn't say
ad_lone_init() {
  li=$(ad_git rev-list --count "$pl_h" --not "$fetched" --) || return 2; [ "$li" = 1 ] || return 1
  li=$(ad_git log -1 --format=%s "$pl_h") || return 2; [ "$li" = "mailbox: init" ] || return 1
  if [ -n "$pre" ]; then
    ad_git merge-base --is-ancestor "$pl_h" "$pre"; case $? in (0) return 1 ;; (1) ;; (*) return 2 ;; esac
  fi
  li=$(ad_git diff-tree --no-commit-id --name-only -r --root "$pl_h") || return 2
  [ -z "$(printf '%s\n' "$li" |
    grep -vxF -e "${rr:+$rr/}store.md" -e "${rr:+$rr/}agents/.keep" -e "${rr:+$rr/}inbox/.keep")" ]
}
# ad_pull_head: (for ad_pull) set pl_h to this clone's commit, or to nothing on a branch that has none yet. One git
# couldn't read just now isn't that: it may hold unpublished commits, so it's an error, printed, with status 1
ad_pull_head() {
  ! pl_h=$(ad_head_oid) || return 0
  pl_h=""; ad_ref_state "refs/heads/$BRANCH"; [ $? != 1 ] || return 0
  printf "can't read this copy's branch ref refs/heads/%s in %s%s\n" "$BRANCH" "$AD_DIR" "${rs_err:+ ($rs_err)}"; return 1; }
# ad_replay <git rebase arguments>: (for ad_pull) rebase this clone's unpublished commits. Where they were is kept in
# refs/agent-mailbox/replaying until the rebase is done, so a stop anywhere in it can be undone: git's own record of that
# isn't always there (its apply backend, the default before git 2.26, writes one only when it stops by itself)
ad_replay() {
  ar_rec=1; [ "$(ad_git rev-list --count "$pl_h" --not "$fetched" -- 2>/dev/null)" != 0 ] || ar_rec=""
  [ -z "$ar_rec" ] || rb=$(ad_git update-ref refs/agent-mailbox/replaying "$pl_h" 2>&1) || { ad_replay_failed; return 1; }
  rb=$(ad_git rebase -q --autostash "$@" 2>&1 >/dev/null) || { [ -n "${AD_UNSTICK:-}" ] && ad_unstick "$fetched"; } ||
    { ad_undo_rebase; ad_replay_failed; return 1; }
  # (before anything moves on from here, so an undo never goes back past a later change)
  [ -z "$ar_rec" ] || rb=$(ad_git update-ref -d refs/agent-mailbox/replaying 2>&1) || { ad_replay_failed; return 1; }
}
ad_replay_failed() { ad_git update-ref -d "$fetched" 2>/dev/null || :; printf '%s\n' "$rb"; }
# ad_undo_rebase: put the branch, HEAD and the files back as they were before a rebase that was stopped or failed, and
# only then drop the records of it. Status 1, with all of it kept, when a lock file is in the way or git can't read the
# record (as_no then says so). (Not by git's own abort:
# it can exit 0 and drop its record with HEAD not back, when a ref is locked)
ad_undo_rebase() {
  # (a power cut can leave that ref's file empty, which git can neither replace nor delete)
  ur_f="$AD_DIR/.git/refs/agent-mailbox/replaying"
  if [ -f "$ur_f" ] && { ur_o=$(tr -d '\000' < "$ur_f"); } 2>/dev/null && ! ad_is_oid "$ur_o"; then rm -f "$ur_f"; fi
  # (one git couldn't read just now isn't one that's absent: left behind, it would undo what's saved after this)
  ad_ref_state refs/agent-mailbox/replaying; ur_s=$?
  if [ "$ur_s" = 2 ]; then
    as_no="can't read refs/agent-mailbox/replaying, this copy's record of a stopped update, in $AD_DIR ($rs_err): run this one again. If it says so every time, the record is damaged: delete it with git -C $(word "$AD_DIR") update-ref -d refs/agent-mailbox/replaying, then run this one again"
    return 1
  elif [ "$ur_s" = 0 ]; then
    ad_git update-ref "refs/heads/$BRANCH" "$rs_oid" 2>/dev/null && ad_git symbolic-ref HEAD "refs/heads/$BRANCH" 2>/dev/null || return 1
  elif [ -d "$AD_DIR/.git/rebase-merge" ] || [ -d "$AD_DIR/.git/rebase-apply" ]; then
    # (stopped by a version up to 0.2.0, which kept no record of its own: git's, unless it names a commit the clone lacks)
    ur_o=""; for ur_f in "$AD_DIR/.git/rebase-merge/orig-head" "$AD_DIR/.git/rebase-apply/orig-head"; do
      [ ! -f "$ur_f" ] || read -r ur_o < "$ur_f" || :; done
    ! ad_is_oid "$ur_o" || ad_git update-ref --no-deref HEAD "$ur_o" 2>/dev/null ||
      ! ad_git cat-file -e "$ur_o^{commit}" 2>/dev/null || return 1
  else return 0; fi
  rm -rf "$AD_DIR/.git/rebase-merge" "$AD_DIR/.git/rebase-apply" "$AD_DIR/.git/REBASE_HEAD"
  ad_git reset -q --hard 2>/dev/null || :
  ad_git update-ref -d refs/agent-mailbox/replaying 2>/dev/null; }
# ad_unstick: finish a rebase of commits an earlier command left that stopped on a conflict with the store, so they
# can't wedge the clone. A message such a commit added, whose name the store now has for another message (two senders
# whose name and topic join to one file name, in one second), is moved to a new stamp, with its .sig: a signature
# covers the bytes, not the name. Any other conflicting commit is set aside under refs/agent-mailbox/stuck/<n> in the
# clone (one ref per commit, kept if a run cut short made it already), and skipped. What it did is said once the rebase
# is done, and only then. Status 1 (a rebase that failed without stopping, or that didn't end on the store) leaves it
# to be aborted, as before
ad_unstick() { k=0 said="" rr=$(printf '%s\n' "$ROOT" | sed -e ':a' -e 's#/\./#/#' -e 'ta' -e ':b' -e 's#^\./##' -e 'tb' -e 's#/\.$##' -e 's#^\.$##')
  [ -d "$AD_DIR/.git/rebase-merge" ] || [ -d "$AD_DIR/.git/rebase-apply" ] || return 1
  while [ -d "$AD_DIR/.git/rebase-merge" ] || [ -d "$AD_DIR/.git/rebase-apply" ]; do
    k=$((k+1)); [ $k -le 50 ] || return 1
    c=$(ad_rebase_head_oid) || return 1
    u=$(ad_git -c core.quotePath=false diff --name-only --diff-filter=U); [ -n "$u" ] || return 1
    ad_restamp; case $? in
      (0) ad_git rebase --continue >/dev/null 2>&1 || : ;;
      (1) ad_set_aside "$c" || return 1
          ad_git rebase --skip >/dev/null 2>&1 || : ;;
      (*) rb=$(ad_cant); return 1 ;;
    esac
  done
  au_h=$(ad_head_oid) && ad_git merge-base --is-ancestor "${1:-refs/remotes/origin/$BRANCH}" "$au_h" || return 1
  printf '%s\n' "$said" | while IFS= read -r w; do [ -z "$w" ] || warn "$w"; done
  ad_warn_stuck; }
# ad_set_aside <commit> [prefix]: keep it as refs/agent-mailbox/stuck/<prefix><n>, unless a ref there already has it
ad_set_aside() {
  sa_l=$(ad_git for-each-ref --format='%(objectname)' refs/agent-mailbox/stuck/) || return 1
  ! printf '%s\n' "$sa_l" | grep -qxF -- "$1" || return 0
  # (a ref whose commit is missing isn't free: show-ref exits 128 for it, 1 for one that's absent)
  sa_n=1; while ad_git show-ref -q --verify "refs/agent-mailbox/stuck/${2:-}$sa_n" 2>/dev/null; [ $? != 1 ]; do
    sa_n=$((sa_n+1)); [ $sa_n -le 1000 ] || return 1; done
  ad_git update-ref "refs/agent-mailbox/stuck/${2:-}$sa_n" "$1" ""; }
# ad_warn_stuck: warn for every set-aside commit under refs/agent-mailbox/stuck/* that isn't already recorded as told,
# isn't an ancestor of HEAD, and isn't already carried by HEAD under another id (a commit replayed cleanly after a
# killed unstick), recording it in .git/agent-mailbox-stuck-told after warn so a kill before warn still announces it on
# the next command. One git couldn't check is named as that, on every command until it can or the ref is deleted
ad_warn_stuck() {
  ws_list=$(ad_git for-each-ref --format='%(objectname) %(refname)' refs/agent-mailbox/stuck/ 2>/dev/null)
  [ -n "$ws_list" ] || return 0
  ws_told="$AD_DIR/.git/agent-mailbox-stuck-told"
  ws_h="" ws_hc=""
  printf '%s\n' "$ws_list" | while IFS=' ' read -r ws_c ws_ref; do
    [ -n "$ws_c" ] && [ -n "$ws_ref" ] || continue
    if [ -f "$ws_told" ] && grep -qxF -- "$ws_ref $ws_c" "$ws_told" 2>/dev/null; then continue; fi
    if [ -z "$ws_hc" ]; then ad_pull_head >/dev/null || return 0; ws_h=$pl_h ws_hc=1; fi
    if [ -n "$ws_h" ]; then
      ad_git merge-base --is-ancestor "$ws_c" "$ws_h" 2>/dev/null; ws_s=$?; [ "$ws_s" != 0 ] || continue
      if [ "$ws_s" != 1 ] || ! ws_e=$(ad_git cherry "$ws_h" "$ws_c" 2>/dev/null); then
        warn "can't check $ws_ref in $AD_DIR, a commit an earlier command set aside: it may hold something that wasn't published. If every command says so, it's damaged: check that what you did last arrived, then delete it with git -C $(word "$AD_DIR") update-ref -d $ws_ref"
        continue
      fi
      if printf '%s\n' "$ws_e" | grep -qxF -- "- $ws_c"; then
        printf '%s %s\n' "$ws_ref" "$ws_c" >> "$ws_told" 2>/dev/null || :
        continue
      fi
    fi
    ws_s=$(ad_git log -1 --format=%s "$ws_c" | clean "$CAP")
    case $ws_ref in
      (*/lost-*) warn "an earlier command lost track of a commit the store doesn't have ($ws_s): if what it held is still wanted, run again the command that made it (it's kept: git -C $(word "$AD_DIR") show $ws_ref)" ;;
      (*) warn "set aside a commit an earlier command left unpublished ($ws_s), which conflicts with the store: what it held isn't published, so run again the command that made it: send that mail again, consume it again, or re-run update or register (it's kept as $ws_ref in $AD_DIR); this clone goes on from the store" ;;
    esac
    printf '%s %s\n' "$ws_ref" "$ws_c" >> "$ws_told" 2>/dev/null || :
  done
}
# ad_restamp: (for ad_unstick) resolve the stopped commit's conflicts when each is a message that commit added, under a
# name the store took meanwhile, by moving it (and its .sig) to the next free stamp; status 1 when any isn't, 2 when git
# failed or a file couldn't be written
ad_restamp() { ms=""
  ar_h=$(ad_head_oid) || return 2
  # (a line at a time, so a path the store chose is never expanded as a pattern)
  while IFS= read -r f; do m=${f%.sig}
    printf '%s\n' "$m" | grep -Eq "^${rr:+$rr/}inbox/[a-z0-9][a-z0-9.-]{0,62}/[0-9]{8}T[0-9]{6}Z-[A-Za-z0-9._-]+\\.md\$" || return 1
    ar_s=$(ad_git diff-tree --root -r --no-commit-id --name-status "$c" -- "$m") || return 2
    [ "$(printf '%s\n' "$ar_s" | cut -f1)" = A ] || return 1
    # (and the store has a message of that name: a conflict git reports at a path the store lacks, as a reply quoting a
    # message it consumes, against an edit to that message, is no name taken)
    ad_at "$ar_h" "$m" || return
    case " $ms " in (*" $m "*) ;; (*) ms="$ms $m" ;; esac
  done <<EOF
$u
EOF
  for m in $ms; do d=${m%/*} b=${m##*/}; rest=${b#*Z-} i=0
    st=$(date -u +%Y%m%dT%H%M%SZ)
    while ad_at "$ar_h" "$d/$st-$rest" || { [ $? = 1 ] || return 2; [ -e "$AD_DIR/$d/$st-$rest" ]; }; do
      i=$((i+1)); [ $i -le 10 ] || return 1; sleep 1; st=$(date -u +%Y%m%dT%H%M%SZ); done
    nm="$d/$st-$rest"
    ad_git show "$c:$m" > "$AD_DIR/$nm" || return 2; set -- "$nm"
    ad_at "$c" "$m.sig"; case $? in
      (0) ad_git show "$c:$m.sig" > "$AD_DIR/$nm.sig" || return 2; set -- "$nm" "$nm.sig" ;;
      (2) return 2 ;;
    esac
    # the store's own message keeps its name, as the store has it
    for f in "$m" "$m.sig"; do
      ad_at "$ar_h" "$f"; case $? in
        (0) ad_git checkout -q "$ar_h" -- "$f" || return 2 ;;
        (1) ad_git rm -q -f --cached --ignore-unmatch -- "$f" >/dev/null || return 2; rm -f "$AD_DIR/$f" ;;
        (*) return 2 ;;
      esac
    done
    ad_git add -f -- "$@" || return 2
    said="$said${NL}moved ${m##*/} to ${nm##*/} (published with this clone's next push): the store already had another message by that name"
  done
  ar_s=$(ad_git diff --name-only --diff-filter=U) || return 2; [ -z "$ar_s" ]; }

# ad_unpublished <why>: say what's saved locally but not published. A command publishing what an earlier one left
# (AD_LEFTOVER, from ad_sync) has written nothing of its own yet, so it says so: that one is to be run again
ad_unpublished() {
  if [ -n "${AD_LEFTOVER:-}" ]; then
    warn "this command wrote nothing: an earlier command's change is saved locally but not published ($1); run a syncing command (such as agents or list) with the same name to publish it, then run this one again"
  else warn "written locally, not published ($1); run a syncing command (such as agents or list) with the same name to publish it, don't resend"; fi
}
# ad_sig_unpublished: exit-4 notice when a stop signal interrupted commit or push. A group signal (Ctrl-C, timeout) can
# kill git push after the store accepted the commit, so say the push may or may not have reached the store without
# making another network call
ad_sig_unpublished() {
  if [ -n "${AD_LEFTOVER:-}" ]; then
    warn "this command wrote nothing: an earlier command's change is saved locally and may or may not have reached the store (stopped by a signal); run a syncing command (such as agents or list) with the same name to publish it if it didn't, then run this one again"
  else warn "written locally, and the push may or may not have reached the store (stopped by a signal); run a syncing command (such as agents or list) with the same name to publish it if it didn't, don't resend"; fi
}
# ad_sig_stop: on a watch sync stopped by a signal (AD_STOP_ON_SIG=1), exit 130 so callers such as claude-rewake.sh
# read it as a stop rather than a publish failure; one-shot commands still exit 4 with the unpublished notice
ad_sig_stop() { [ -z "${AD_STOP_ON_SIG:-}" ] || exit 130; ad_sig_unpublished; exit 4; }
# ad_sig_trap: stop-signal trap while holding or waiting on the clone lock
ad_sig_trap() { trap 'exit 130' INT TERM HUP; }
# ad_full <message>: the clone lock can't be written or made: stop (export --watch waits instead, and the lock is tried
# again when this returns)
ad_full() { die "$1"; }
# (then its folder may have to be made again, if the state folder is still there, and the wait for another command's lock
# starts over)
ad_again() { ad_full "$1"; [ ! -d "$STATE" ] || mkdir -p "$ld" 2>/dev/null || :; t0=$(date +%s); }

ad_push() {
  # once a commit is saved locally, a stop signal during push must not exit 130 silently: catch it so a push that
  # finished before the stop still updates the tracking ref and reports success, while an interrupted/failed push stops
  # at once with exit 4 (don't resend) without retrying further (watch sets AD_STOP_ON_SIG=1 so a stop still exits 130)
  trap 'ap_sig=1' INT TERM HUP
  [ -z "${ap_sig:-}" ] || ad_sig_stop
  # before creating a new branch on a store without one yet, check for refs that git's push refspec rules match in its place
  if ! ad_remote_has_branch; then
    ap_amb=$(ad_ambiguous_refs | awk '{ s = (s ? s ", " : "") $0 } END { print s }' | clean "$CAP")
    [ -z "${ap_sig:-}" ] || ad_sig_stop
    [ -z "$ap_amb" ] || { ad_unpublished "store ref collides with refs/heads/$BRANCH ($ap_amb); remove $ap_amb from the store and try again"; exit 4; }
  fi
  n=0
  while :; do
    # compare-and-swap the store's branch against what this clone last synced (only when HEAD descends from it, so push
    # can never rewrite the store): a rewind landing between sync and push is rejected as "(stale info)" and retried
    # through ad_pull's rewind path instead of fast-forwarding the dropped commits back (--force-with-lease: git 1.8.5+).
    # With no commit to compare against (first publish, or a tracking ref that's missing, broken or unreadable) the push
    # expects the store to have no branch yet, so it can only create one, never move one (written as the null id, which
    # git before 2.9.4 also reads, rather than an empty value, which it doesn't); a non-ancestor HEAD
    # (merge-base exit 1, where a plain push is refused as non-fast-forward) pushes without a lease; any other merge-base
    # error or a signal stops before pushing
    # ceiling: if refs/remotes/origin/$BRANCH is deleted cleanly (gone from disk and packed-refs, not broken or
    # unreadable), ad_pull cannot tell it from a never-fetched clone, so a rewind that landed while it was gone isn't
    # spotted
    # ceiling: a clone that fetches from a mirror lagging its push URL sees its own just-pushed commits as rewound and
    # its next push rejected as stale; compare against the push URL's tip instead if such setups need supporting
    ap_h=$(ad_head_oid) && [ -n "$ap_h" ] || { [ -z "${ap_sig:-}" ] || ad_sig_stop; ad_unpublished "no commit to push"; exit 4; }
    ap_o=$(ad_git rev-parse -q --verify "refs/remotes/origin/$BRANCH^{commit}" 2>/dev/null) || ap_o=""
    ap_lease="--force-with-lease=refs/heads/$BRANCH:$(printf '%s' "$ap_h" | tr '0-9a-f' '0')"
    if [ -n "$ap_o" ]; then
      ap_merr=$( ( LC_ALL=C && export LC_ALL && ad_git merge-base --is-ancestor "$ap_o" "$ap_h" ) 2>&1 ); ap_mrc=$?
      case $ap_mrc in
        (0) ap_lease="--force-with-lease=refs/heads/$BRANCH:$ap_o" ;;
        (1) ap_lease="" ;;
        (*) [ -z "${ap_sig:-}" ] || ad_sig_stop
            ap_mg=$(printf '%s\n' "$ap_merr" | ad_gist)
            ad_unpublished "can't check the store's branch before pushing${ap_mg:+: $ap_mg}"; exit 4 ;;
      esac
    fi
    [ -z "${ap_sig:-}" ] || ad_sig_stop
    if perr=$( ( LC_ALL=C && export LC_ALL && ad_git push -q ${ap_lease:+"$ap_lease"} \
      origin "${ap_h}^{commit}:refs/heads/$BRANCH" ) 2>&1 ); then
      break
    fi
    [ -z "${ap_sig:-}" ] || ad_sig_stop
    case $perr in
      (*"matches more than one"*)
        ap_amb=$(ad_ambiguous_refs | awk '{ s = (s ? s ", " : "") $0 } END { print s }' | clean "$CAP")
        if [ -n "$ap_amb" ]; then
          ad_unpublished "push destination refs/heads/$BRANCH matches more than one ref in the store ($ap_amb); remove $ap_amb from the store and try again"
        else
          ad_unpublished "$(printf '%s\n' "$perr" | ad_gist)"
        fi
        exit 4 ;;
    esac
    n=$((n+1))
    [ $n -lt 10 ] || { ad_unpublished "push failed 10 times: $(printf '%s\n' "$perr" | ad_gist)"; exit 4; }
    ad_jitter
    [ -z "${ap_sig:-}" ] || ad_sig_stop
    rerr=$(ad_pull); pr=$?
    # (a clone whose history the store doesn't share: its own message says what to do, and what goes with the clone)
    [ "$pr" != 3 ] || die "$(printf '%s\n' "$rerr" | ad_gist)"
    [ -z "${ap_sig:-}" ] || ad_sig_stop
    if [ "$pr" = 2 ]; then
      if [ -n "${AD_LEFTOVER:-}" ]; then
        warn "this command wrote nothing: $(printf '%s\n' "$rerr" | ad_gist); then run this one again"
      else
        warn "written locally, not published: $(printf '%s\n' "$rerr" | ad_gist)"
      fi
      exit 4
    fi
    [ "$pr" = 0 ] || { ad_unpublished "$(printf '%s\n' "$rerr" | ad_gist)"; exit 4; }
  done
  # the push finished: update the tracking ref with stop signals ignored in that child so a group signal cannot leave
  # refs/remotes/origin/$BRANCH stale (a clone made from a store with no branch yet fetches it only on its next command,
  # so a branch deleted from the store before that is seen as deleted, not as one this clone has yet to publish). For a
  # leftover push in ad_sync, keep ap_sig trapping in the shell so a signal during update-ref still stops this command
  # with exit 130 before it writes anything of its own; otherwise ignore signals in the shell too while the caller
  # reports success
  # ceiling: an update-ref failure or kill between the store accepting the push and this update-ref leaves
  # refs/remotes/origin/$BRANCH behind the pushed tip, so a rewind of that commit before the next command can still
  # republish it; upgrade path: record the pushed tip durably in a ref of its own before pushing, and on the next
  # ad_pull trust it as the tracking position only once the store's branch is seen to contain it
  if [ -n "${AD_LEFTOVER:-}" ]; then
    ( trap '' INT TERM HUP; ad_git update-ref "refs/remotes/origin/$BRANCH" "$ap_h" 2>/dev/null || : )
    ad_sig_trap
    [ -z "${ap_sig:-}" ] || exit 130
  else
    trap '' INT TERM HUP
    ad_git update-ref "refs/remotes/origin/$BRANCH" "$ap_h" 2>/dev/null || :
  fi
}

# ad_lock: take this clone's lock, held until the command exits (or ad_unlock), so commands under one name take turns
# in its clone instead of working in it at once. The lock is a file in the state folder's locks/<clone id>/ (where no
# clone name can reach it), created with noclobber, naming its holder: "<pid> <epoch it took the lock> <host> <the
# holder's start, from ad_started>". A holder on this host that's gone (or a zombie), or a pid now another process's (its start
# differs), is broken at once; a lock that can't be read is broken once it's a minute old; a holder on another host (a
# state folder shared between machines, or this one's name since changed) can't be checked, so it's waited for, and the
# message says which file to delete if nothing is running there. Breaking a lock takes a guard file first, so two
# waiters never both break it. A command waits up to AGENT_MAILBOX_LOCK_WAIT seconds (120), then stops, naming the
# holder.
# ceiling: a breaker killed while holding the guard leaves it; it's taken as abandoned, and removed, once a minute old
# ad_started <pid>: when that process started, in a form that reads the same every time. Where /proc has it (Linux), its
# start in clock ticks since boot (field 22 of /proc/<pid>/stat, counted after the name's closing parenthesis, since a
# name can hold spaces) and the boot's id: a clock step moves ps's start time for every process, but not these, and a
# lock from an earlier boot reads as another process's. Elsewhere, ps's start time, in UTC and the C locale
ad_started() {
  if [ -r "/proc/$1/stat" ]; then
    st=$(cat "/proc/$1/stat" 2>/dev/null) || return 0; st=${st##*')'}
    set -f; set -- $st; set +f; [ $# -ge 20 ] || return 0
    # (without a boot id, the ticks alone, with no trailing space: a waiter reads the lock's fields split on spaces)
    eval "st=\${20}"; bi=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null); printf '%s\n' "$st${bi:+ $bi}"; return 0
  fi
  LC_ALL=C TZ=UTC0 ps -o lstart= -p "$1" 2>/dev/null | tr -s ' ' | sed 's/^ //; s/ $//'
}
# ad_same_start <one> <other>: two ad_started values name the same start. When both are /proc's ticks and one has no
# boot id (its side couldn't read it, in a sandbox that hides /proc/sys, say), the ticks alone decide
ad_same_start() {
  [ "$1" = "$2" ] && return 0
  case "${1%% *}" in (''|*[!0-9]*) return 1 ;; esac; case "${2%% *}" in (''|*[!0-9]*) return 1 ;; esac
  { [ "${1#* }" = "$1" ] || [ "${2#* }" = "$2" ]; } && [ "${1%% *}" = "${2%% *}" ]
}
# ad_live <pid>: that process exists and isn't a zombie (an unreaped zombie still answers kill -0 and keeps its
# start time in /proc/<pid>/stat, which would otherwise wedge the lock until its parent reaps it)
ad_live() {
  kill -0 "$1" 2>/dev/null || return 1
  if [ -r "/proc/$1/stat" ]; then
    al_s=$(cat "/proc/$1/stat" 2>/dev/null) || { kill -0 "$1" 2>/dev/null; return; }
    al_s=${al_s##*')'}
    set -f; set -- $al_s; set +f
    [ "${1:-}" != Z ] || return 1
    return 0
  fi
  al_s=$(ps -o stat= -p "$1" 2>/dev/null)
  set -f; set -- $al_s; set +f
  case "${1:-}" in (Z*) return 1 ;; esac
}
AD_LOCK="" AD_LOCKED=""
# ad_lock_there: a lock file (or a link where it goes) is there
ad_lock_there() { [ -e "$lk" ] || [ -L "$lk" ]; }
# ad_can_make: a file can be made in the lock folder. Tried by making one, not by -w, which says yes where a sandbox,
# a disk with no free inodes or a folder that can't be searched refuses one; in a subshell, since a failed redirection
# on : ends a POSIX shell
ad_can_make() { ( : > "$ld/probe.$$" ) 2>/dev/null && rm -f "$ld/probe.$$"; }
# ad_take: make the lock (noclobber, so only one taker does) and write its holder line, in one process, which leaves
# only the moment between the open and the write for a kill to leave an empty lock behind (two processes left far
# more; a stale empty lock is broken once it's a minute old). A write that fails (a disk whose blocks are full makes an empty
# file but no more) removes the lock that same process made, and stops the command (export --watch waits and tries again),
# rather than leaving an empty lock that later takers wait out and blame on an unknown holder. (`|| exit 1` after the exec: a non-POSIX bash goes on
# after a failed `exec 3>`, and would remove another taker's lock; XFSZ ignored, so a size limit fails the write
# rather than killing the shell)
# (its own output goes nowhere: bash's printf, failing under a size limit, prints what it couldn't write there on exit)
ad_take() { while :; do
    ( trap '' XFSZ; set -C; exec 3> "$lk" || exit 1; printf '%s\n' "$mine" >&3 && exit 0; rm -f "$lk"; exit 3 ) >/dev/null 2>&1
    case $? in (0) return 0 ;; (3) ad_again "can't write the lock $lk (is the disk full?)" ;; (*) return 1 ;; esac; done; }
ad_lock() {
  ld="$STATE/locks/$AD_ID"; mkdir -p "$ld" 2>/dev/null || die "can't create $ld"
  lk="$ld/lock" host=$(uname -n 2>/dev/null | tr -cd 'A-Za-z0-9._-'); host=${host:-unknown}
  mine="$$ $(date +%s) $host $(ad_started $$)"
  lw=${AGENT_MAILBOX_LOCK_WAIT:-120}; case "$lw" in (''|*[!0-9]*) lw=120 ;; esac; [ "${#lw}" -le 5 ] || lw=120
  t0=$(date +%s)
  # (the traps, and what they release, are set before the lock is taken, so a TERM the moment it's written still removes
  # it; ad_unlock removes it only while it holds this command's own line, so one another command holds is left alone)
  AD_LOCK=$lk AD_LOCKED=$mine
  trap ad_unlock EXIT; ad_sig_trap
  while :; do
    stale=""
    ad_take && break
    # (no lock there, so it couldn't be created: try once more, in case one was released just then. Still none, and no
    # file can be made in the folder: it can't be made. One that can is another taker's lock, come and gone between the
    # two tries: wait, and try again)
    if ! ad_lock_there; then
      ad_take && break
      ad_lock_there || ad_can_make || { ad_again "can't create the lock $lk"; continue; }
    fi
    held=$(cat "$lk" 2>/dev/null); hp="" he="" hh="" hs=""
    set -f; set -- $held; set +f; hp=${1:-} he=${2:-} hh=${3:-}; [ $# -lt 3 ] || { shift 3; hs="$*"; }
    case "$hp$he" in
      (''|*[!0-9]*) [ -z "$(find "$lk" -prune -mmin +1 2>/dev/null)" ] || stale=1 ;;
      (*) [ "$hh" != "$host" ] || { ad_live "$hp" && ad_same_start "$(ad_started "$hp")" "$hs"; } || stale=1 ;;
    esac
    if [ -n "$stale" ]; then
      # (a guard just released by another waiter is tried once more)
      if (set -C; : > "$ld/break") 2>/dev/null || { [ ! -e "$ld/break" ] && (set -C; : > "$ld/break") 2>/dev/null; }; then
        # (removed only while it still holds what was found stale)
        if [ "$(cat "$lk" 2>/dev/null)" = "$held" ]; then
          rm -f "$lk" 2>/dev/null || { rm -f "$ld/break"; die "can't remove the stale lock $lk"; }
        fi
        rm -f "$ld/break"; continue
      fi
      # (still no guard there, and the folder can't be written: the stale lock can't be removed either. One that can
      # be is only another waiter's guard, come and gone: wait, and try again)
      [ -e "$ld/break" ] || ad_can_make || { ad_again "can't remove the stale lock $lk"; continue; }
      [ -z "$(find "$ld/break" -prune -mmin +1 2>/dev/null)" ] || rm -f "$ld/break"
    fi
    [ $(( $(date +%s) - t0 )) -lt "$lw" ] || {
      case "$he" in (''|*[!0-9]*) age="" ;; (*) age=" for $(( $(date +%s) - he ))s" ;; esac
      if [ -n "$hh" ] && [ "$hh" != "$host" ]; then
        die "another agent-mailbox command (pid ${hp:-unknown} on $hh) has been working in this name's copy of the store$age: if none is running on $hh (or this machine's name has changed), delete $lk, then run this again"
      fi
      die "another agent-mailbox command (pid ${hp:-unknown}) has been working in this name's copy of the store$age: let it finish, or stop it, then run this again (its lock: $lk)"; }
    sleep 1
  done
}
# ad_unlock: release the lock, if this command still holds it
ad_unlock() { [ -n "$AD_LOCK" ] || return 0; [ "$(cat "$AD_LOCK" 2>/dev/null)" != "$AD_LOCKED" ] || rm -f "$AD_LOCK"; AD_LOCK=""; }

# ad_clear_locks: under ad_lock, remove any regular, non-symlink git lock file older than a minute (outside objects/),
# plus index.lock at once (as before). Git holds ref, HEAD, packed-refs, rebase and peek locks for milliseconds, so a
# lock older than a minute is debris from a command killed mid-git; a fresh one may belong to a live watcher's peek or
# an orphaned git child whose shell was killed, so it's left alone. Runs inside .git with relative paths so
# metacharacters in $STATE never confuse -path './objects'.
# ceiling: BusyBox `find -mmin +1` rounds down to whole minutes, so a stale lock waits up to 120 s there (GNU and BSD
# find clear it after 60 s); a lock with a future mtime (clock stepped back) is never cleared; and
# objects/maintenance.lock (inside objects/, left if a group kill cuts off foreground maintenance) isn't cleared, so
# auto-maintenance skips until that file is deleted by hand
ad_clear_locks() { [ -d "$AD_DIR/.git" ] || return 0
  ( CDPATH= cd -P -- "$AD_DIR/.git" || exit 0
    if [ -f index.lock ] && [ ! -L index.lock ]; then rm -f -- index.lock; fi
    find . -path './objects' -prune -o -type f -name '*.lock' -mmin +1 -exec rm -f -- {} + ) >/dev/null 2>&1 || :; }

# ad_branch_readable: (for ad_sync) stop if this clone's branch ref is damaged, else set as_rs to ad_ref_state's answer
ad_branch_readable() { ad_ref_state "refs/heads/$BRANCH"; as_rs=$?
  [ "$as_rs" != 2 ] || die "can't read this copy's branch ref refs/heads/$BRANCH in $AD_DIR${rs_err:+ ($rs_err)}"; }
# ad_rejoin: (for ad_sync) put a HEAD that's off this clone's branch back on it, at the commit HEAD is at (as_h). The
# branch may still have commits HEAD lacks: a version up to 0.2.0 could leave them there, unpublished, when it was
# stopped in a rebase. They may be old, or sent again since, so they're set aside and named, not published
ad_rejoin() {
  ad_git symbolic-ref -q HEAD >/dev/null 2>&1; case $? in
    (0) return 0 ;; (1) ;; (*) die "can't read this copy's HEAD in $AD_DIR: run this one again" ;; esac
  ad_branch_readable
  if [ "$as_rs" = 0 ]; then
    # (its own commits only: after a rewind of the store, others' may be there too)
    as_l=$(ad_git rev-list --reverse --basic-regexp --author="^${ME:-agent-mailbox} <" "$rs_oid" --not "$as_h" 2>/dev/null) ||
      die "can't read this copy's branch refs/heads/$BRANCH in $AD_DIR"
    for as_c in $as_l; do ad_set_aside "$as_c" lost- || die "$as_no"; done
  fi
  ad_git update-ref "refs/heads/$BRANCH" "$as_h" 2>/dev/null && ad_git symbolic-ref HEAD "refs/heads/$BRANCH" 2>/dev/null ||
    die "$as_no"
}

ad_sync() {
  # under the lock, nothing else works in this clone, so what a command cut off part-way left is debris (ad_open already
  # cleared stale git lock files): a rebase it was in, and changes it never committed (a message written but not added,
  # a consumed one removed but not committed, or an init's files staged on an unborn branch). Commits it made but
  # couldn't push are kept, and published below
  as_no="an earlier command was stopped while updating $AD_DIR, and git can't undo that yet (a lock file may be in the way): run this one again in a minute"
  ad_undo_rebase || { ad_branch_readable; die "$as_no"; }
  if as_h=$(ad_head_oid); then ad_git reset -q --hard "$as_h" 2>/dev/null
  else
    # only a truly unborn branch is read as empty: the branch ref absent, HEAD on it, the tracking ref not broken, and
    # no commit at the end of HEAD's reflog that a present tracking ref doesn't reach (an interrupted v0.1.x pull can leave
    # refs/remotes/origin/<branch> present on an unborn clone with nothing committed locally, so a valid tracking ref
    # alone is not a lost branch ref). The branch ref is classified first, so git's own HEAD read below can't follow a
    # damaged one to another name; see ad_lost_head_oid for the reflog ceiling
    ad_branch_readable
    as_href=$(ad_git symbolic-ref -q HEAD 2>/dev/null)
    [ "$as_href" = "refs/heads/$BRANCH" ] ||
      die "this copy's HEAD in $AD_DIR isn't on refs/heads/$BRANCH${as_href:+ (it points at $as_href)}"
    [ "$as_rs" = 1 ] || die "can't read this copy's branch ref refs/heads/$BRANCH in $AD_DIR"
    ad_tracking_ref; as_tr=$?
    case $as_tr in
      (0|1) ;;
      (*) die "can't read this copy's tracking ref refs/remotes/origin/$BRANCH in $AD_DIR${tr_err:+ ($tr_err)}" ;;
    esac
    if [ "$as_tr" = 0 ] && as_lost=$(ad_lost_head_oid "$tr_oid"); then
      die "this copy's branch ref refs/heads/$BRANCH is missing in $AD_DIR (HEAD's reflog last pointed at $as_lost): restore it with: git -C $(word "$AD_DIR") update-ref refs/heads/$BRANCH $as_lost (then run agents or another syncing command to publish anything it hadn't pushed)"
    fi
    as_h=""; ad_git read-tree --empty 2>/dev/null || rm -f "$AD_DIR/.git/index"
  fi
  # (-x: files the store's own .gitignore names are debris too)
  ad_git clean -fdqx -- "$ROOT" 2>/dev/null
  # seed the stuck-ref record on first sync after upgrade so pre-existing set-aside refs aren't announced again;
  # create it even when empty (temp file then rename) so any ref set aside from this run onward is tracked
  as_told="$AD_DIR/.git/agent-mailbox-stuck-told"
  if [ ! -f "$as_told" ] && [ -d "$AD_DIR/.git" ]; then
    as_tmp="$as_told.tmp.$$"
    ad_git for-each-ref --format='%(objectname) %(refname)' refs/agent-mailbox/stuck/ 2>/dev/null |
      while IFS=' ' read -r ws_c ws_ref; do
        [ -n "$ws_c" ] && [ -n "$ws_ref" ] || continue
        [ -z "$as_h" ] || ! ad_git merge-base --is-ancestor "$ws_c" "$as_h" 2>/dev/null || continue
        printf '%s %s\n' "$ws_ref" "$ws_c"
      done > "$as_tmp" 2>/dev/null && mv -f "$as_tmp" "$as_told" 2>/dev/null || rm -f "$as_tmp" 2>/dev/null || :
  fi
  [ -z "$as_h" ] || ad_rejoin
  err=$(AD_UNSTICK=1; ad_pull); sr=$?
  [ "$sr" = 0 ] || {
    ad_warn_stuck
    [ "$sr" = 2 ] && die "can't update from the store: $(printf '%s\n' "$err" | ad_gist); then run this one again"
    die "can't update from the store: $(printf '%s\n' "$err" | ad_gist)"
  }
  ad_warn_stuck
  # publish anything an earlier command committed but couldn't push; on a store with no mailbox branch yet, that's every
  # commit this clone has (an init whose push failed)
  ad_pull_head >/dev/null || die "can't read this copy's branch ref refs/heads/$BRANCH in $AD_DIR"
  as_h=$pl_h
  ad_tracking_ref; as_tr=$?
  case $as_tr in
    (0)
      [ -n "$as_h" ] || return 0
      as_n=$(ad_git rev-list --count "$tr_oid..$as_h" --) || die "$(ad_cant)"
      [ "$as_n" != 0 ] || return 0
      known_protocol
      warn "publishing $as_n commit(s) left from an earlier command" ;;
    (1)
      [ -n "$as_h" ] || return 0
      warn "publishing $(ad_git rev-list --count "$as_h") commit(s) left from an earlier command, to a store with no $BRANCH yet" ;;
    (*)
      die "can't read this copy's tracking ref refs/remotes/origin/$BRANCH in $AD_DIR${tr_err:+ ($tr_err)}" ;;
  esac
  AD_LEFTOVER=1 ap_sig=""; ad_push; AD_LEFTOVER= AD_PUBLISHED=1 ap_sig=""
}

# ad_commit <message> <path>...: publish exactly these paths (added, changed or removed), nothing else
ad_commit() {
  msg=$1; shift; keep=""; AD_UNCHANGED=""
  for p in "$@"; do
    [ -e "$AD_DIR/$p" ] || ad_git ls-files --error-unmatch -- "$p" >/dev/null 2>&1 ||
      { [ $? = 1 ] || die "git ls-files failed"; continue; }
    keep="$keep $p"
  done
  [ -n "$keep" ] || return 0
  # shellcheck disable=SC2086
  ad_git add -A -f -- $keep || die "git add failed"
  # nothing staged (the files came out as they were: an ed25519 signature of the same bytes is the same bytes) is
  # nothing to publish, not a failure; AD_UNCHANGED tells the caller
  # shellcheck disable=SC2086
  if ad_git diff --cached --quiet -- $keep; then AD_UNCHANGED=1; return 0; fi
  # (catch stop signals around git commit too: a signal right as commit succeeds, or a group signal that kills git commit
  # during foreground gc --auto after HEAD already moved, enters ad_push's exit-4 path instead of exiting 130 silently)
  ac_tr=""
  if [ -z "${AD_INIT:-}" ] && [ -n "${ME:-}" ] && matches "$NAME_RE" "$ME"; then
    ac_sid=$(session_id_ensure) && ac_tr="Agent-Mailbox-Session: $ac_sid" || :
  fi
  ac_pre=$(ad_head_oid) || ac_pre=""
  ap_sig=""; trap 'ap_sig=1' INT TERM HUP
  # shellcheck disable=SC2086
  if [ -n "$ac_tr" ]; then
    ad_git commit -q -m "$msg" -m "$ac_tr" -- $keep >/dev/null
  else
    ad_git commit -q -m "$msg" -- $keep >/dev/null
  fi
  if [ $? -ne 0 ]; then
    # (HEAD, not the status, says whether the commit was made: git can be killed on its own right after moving HEAD)
    ac_post=$(ad_head_oid) || ac_post=""
    if [ -n "$ap_sig" ]; then [ "$ac_post" != "$ac_pre" ] || { ad_sig_trap; exit 130; }
    elif [ -z "$ac_pre" ] || [ -z "$ac_post" ] || [ "$ac_post" = "$ac_pre" ]; then die "git commit failed"; fi
  fi
  ad_push
}

# ad_ls_branch: the store's mailbox branch tip, or exit 2 when the store has no such branch (any other failure is git's
# own exit). ls-remote matches a pattern against the end of ref names, so refs/heads/x/refs/heads/main matches main too:
# only the exact name counts
ad_ls_branch() {
  lb=$(ad_ask "refs/heads/$BRANCH") || return
  printf '%s\n' "$lb" | awk -F'\t' -v r="refs/heads/$BRANCH" \
    '$2 == r && $1 ~ /^[0-9a-f]+$/ && length($1) >= 40 { print $1; f = 1; exit } END { exit f ? 0 : 2 }'
}

# a cheap token that changes whenever the store changes: the branch tip, from one small network round trip; empty
# while the store has no mailbox branch
ad_poll() { ad_ls_branch; pr=$?; [ "$pr" -ne 2 ] || pr=0; return "$pr"; }

# ad_peek <dir>: files under <dir> in the store's latest state, without touching the working tree
# (no auto-gc/maintenance outside ad_lock: a watcher shouldn't run pack-refs or repack concurrently with lock-holding commands)
# (it lists the commit its own fetch got, not the ref: another watcher for the name fetches into that too, and can put an
# older one there in between)
ad_peek() {
  ad_fetch_branch --no-gc refs/agent-mailbox/peek >/dev/null || return 1
  pl=$(ad_git ls-tree "$fb_got" "$1/" 2>/dev/null) || return 1
  [ -z "$pl" ] || printf '%s\n' "$pl" | awk -F'\t' '$1 ~ /^100(644|755) blob / { print $2 }'
}

# ad_ro_sync: fetch the mailbox branch into refs/agent-mailbox/export and check it out in the read-only export clone.
# Never pushes or touches any agent's tracking ref. Prints the fetched tip oid (empty when the branch doesn't exist yet).
ad_ro_sync() {
  u=; [ "$(ad_git rev-parse --is-shallow-repository)" = true ] && u=--unshallow
  ferr=$(ad_fetch_branch refs/agent-mailbox/export $u); case $? in (0) ;; (2) return 0 ;; (*) printf '%s\n' "$ferr" | ad_gist >&2; return 1 ;; esac
  # (made to match whatever an earlier run left: one stopped partway through writing the files leaves some behind)
  ad_clear_locks
  tip=$(ad_git rev-parse -q --verify refs/agent-mailbox/export 2>/dev/null) &&
    ferr=$( ( ad_git symbolic-ref HEAD "refs/heads/$BRANCH" && ad_git reset -q --hard "$tip" && ad_git clean -fdqx ) 2>&1 ) ||
    { printf "can't update the export's copy of the store: %s\n" "$(printf '%s\n' "$ferr" | ad_gist)" >&2; return 1; }
  printf '%s\n' "$tip"; }
# ad_after <commit> <other>: whether <commit> was made on top of <other>, going by parents, never dates
ad_after() { [ "$1" != "$2" ] && ad_git merge-base --is-ancestor "$2" "$1" 2>/dev/null; }
# ad_history <dir> [<ERE>]: "<ref> <path>" (or "<ref> <msg_blob> <sig_blob> <path>" when AD_BLOBS=1, with a version
# listed again when it comes back, then the files there now, their ref =)
# for every version of every file that was ever under <dir>, oldest first
# (consumed files included), however it got there. holds builds a security gate on this, so no git history filter
# may hide a version: --full-history and -m visit every commit and both sides of every merge (history
# simplification could skip a commit), with log.diffMerges pinned so a user's setting can't turn -m off;
# --no-renames counts a renamed file as added; A, M and T count added, rewritten and retyped files, and a commit that
# adds or updates only <msg>.md.sig also lists <msg>.md at that commit when it exists there. A pattern (git
# log -G, an extended regex, searching every file as plain text) narrows only the added versions, whose whole content
# is in the diff; a rewritten version is always listed, since its diff shows only the lines that changed. A commit
# comes after its parents, whatever their dates (--date-order; commits on separate branches have no order of their
# own, and come in the one git gives them by date), and one that adds a version again lists it again, since a record
# with no usable time counts from its place in this order. A merge lists only what no earlier row has (the same path,
# content and signature, the <path>.sig at that commit), so merges can't multiply the work, and no copy of a file
# under another signature can stand in for it; the CLI checks every listed file. A history it can't read in full (a
# failed fetch, which also means the store can't be reached, or a failed git log), is reported as the single row
# "! !", never as fewer rows: holds stops on it rather than decide from part of the history. A gitlink isn't a file,
# so it's never listed.
ad_history() {
  # a fetch of its own proves the store is reachable, and the walk reads what it fetched (never a stale HEAD). It
  # fetches into a ref of its own, as ad_peek does, so the clone's tracking ref still says where the clone last synced:
  # ad_pull reads it to tell what this clone published, and a store re-created in between mustn't move it
  if [ -n "${AD_EXPORT_TIP:-}" ]; then tip=$AD_EXPORT_TIP
  else
    u=; [ "$(ad_git rev-parse --is-shallow-repository)" = true ] && u=--unshallow
    ad_fetch_branch refs/agent-mailbox/history $u >/dev/null || { echo '! !'; return 0; }
    tip=$(ad_git rev-parse -q --verify refs/agent-mailbox/history) || { echo '! !'; return 0; }
  fi
  AD_ROWS=$({ if [ -n "${2:-}" ]; then ad_git -c log.diffMerges=separate log --full-history -m --no-renames --diff-filter=A --raw --no-abbrev \
      --format='C %H' --text --no-textconv "-G$2" "$tip" -- "$1/" 2>/dev/null || echo '!'; fi | sed 's/^/G /'
    ad_git -c log.diffMerges=separate log --reverse --date-order --full-history -m --no-renames --diff-filter=AMT --raw --no-abbrev \
      --format='C %H %P' "$tip" -- "$1/" 2>/dev/null || echo '!'; } |
    awk -v g="${2:+1}" -v bl="${AD_BLOBS:-}" '
      function flush(  j, b, k) {
        for (j = 1; j <= ns; j++) { b = sigp[j]; if (!(b in ct) && !seen[c " " b]++) print c "\t" b "\t?\t" mg }
        ns = 0; for (k in ct) delete ct[k]
      }
      $1 == "!" || ($1 == "G" && $2 == "!") { print "!"; next }
      $1 == "G" { if ($2 == "C") c = $3; else if ($2 ~ /^:/) { i = index($0, "\t"); m[c " " substr($0, i + 1)] = 1 }; next }
      $1 == "C" { flush(); c = $2; mg = NF > 3; next }
      /^:/ { i = index($0, "\t"); p = substr($0, i + 1); split(substr($0, 1, i - 1), f, " ")
             if (f[2] == "160000") next
             ct[p] = 1
             if (bl && f[2] !~ /^100/) next
             if (p ~ /\.md\.sig$/) { sigp[++ns] = substr(p, 1, length(p) - 4); next }
             if (g && f[5] == "A" && !((c " " p) in m)) next
             if (!seen[c " " p]++) print c "\t" p "\t" f[4] "\t" mg }
      END { flush() }')
  [ -n "$AD_ROWS" ] || return 0
  # every row starts with a commit id, so a row starting with "!" is a failure marker: report it, and nothing else
  if printf '%s\n' "$AD_ROWS" | grep -q '^!'; then echo '! !'; return 0; fi
  # the signature blob of each row (and the message blob when a row came from a .md.sig-only commit); if cat-file
  # fails or ends short, normal rows are still listed (never dropped) and any unresolved .md.sig-only row reports "! !"
  # so holds fails closed rather than decide from partial history
  { printf '%s\n' "$AD_ROWS"; echo =
    printf '%s\n' "$AD_ROWS" | awk -F'\t' '{ if ($3 == "?") print $1 ":" $2; print $1 ":" $2 ".sig" }' |
      ad_git cat-file --batch-check='%(objecttype) %(objectname)' 2>/dev/null; } |
    awk -F'\t' -v bl="${AD_BLOBS:-}" '
      function emit() { if (bl) print f[1], f[3], b, f[2]; else print f[1], f[2] }
      !s { if ($0 == "=") s = 1; else r[++m] = $0; next }
      pending { pending = 0; if (f[3] == "") next
                b = ($0 ~ /^blob [0-9a-f]+$/) ? substr($0, 6) : "-"
                if (!seen[f[2] "\t" f[3] "\t" b]++ || bl || !f[4]) emit(); next }
      { split(r[++n], f, "\t")
        if (f[3] == "?") { f[3] = ($0 ~ /^blob [0-9a-f]+$/) ? substr($0, 6) : ""; pending = 1; next }
        b = ($0 ~ /^blob [0-9a-f]+$/) ? substr($0, 6) : "-"
        if (!seen[f[2] "\t" f[3] "\t" b]++ || bl || !f[4]) emit() }
      END { if (pending) { print "! !"; exit }
            while (n < m) { split(r[++n], f, "\t"); if (f[3] == "?" || bl) { print "! !"; exit }; print f[1], f[2] } }'
  [ -z "${AD_BLOBS:-}" ] || { ad_git ls-tree -r "$tip" -- "$1/" 2>/dev/null || echo '!'; } | awk -F'\t' '
    $0 == "!" { print "! !"; exit }
    { split($1, f, " "); if (f[1] !~ /^100(644|755)$/) next
      if ($2 ~ /\.md\.sig$/) sig[substr($2, 1, length($2) - 4)] = f[3]; else if ($2 ~ /\.md$/) { p[++n] = $2; b[n] = f[3] } }
    END { for (i = 1; i <= n; i++) print "=", b[i], (p[i] in sig ? sig[p[i]] : "-"), p[i] }'
}
# ad_show <ref> <path>: a file's content as of <ref>; 1 when that version has no such file (ls-tree lists no blob there:
# a folder isn't one), 2 when it has and it can't be read, or when ls-tree itself fails (then it can't be told)
# (one entry, exactly: ls-tree of an exact path lists one line or none, so more than one line can't be told, and is 2)
ad_show() { as_l=$(ad_git --literal-pathspecs ls-tree "$1" -- "$2" 2>/dev/null) || return 2
  case $as_l in (*"$NL"*) return 2 ;; ([0-7]*" blob "*) ;; (*) return 1 ;; esac
  ad_git show "$1:$2" -- 2>/dev/null || return 2; }
ad_blob() { ad_git cat-file blob "$1" 2>/dev/null; }

# ad_other_session [peek]: print "<session-id> <epoch>" lines, newest first, for other state folders that wrote
# under $ME within the last hour (with +5 min future skew tolerance), after this one's own newest commit. One that never
# wrote here sees none, so taking over from a session that stopped, in a new container say, doesn't warn; one that did,
# and comes back after another took over, does until it writes (it can't be told from one that was only idle). Reads
# refs/agent-mailbox/peek when peek is passed, or refs/remotes/origin/$BRANCH otherwise. Never writes to $STATE. Exits 0
# if any found, 1 otherwise.
# ceilings: inspects up to 200 recent commits matching both author and committer within --max-age (now - 7200 s),
# so a burst of >200 matching commits, or one commit by anyone dated before that, can hide an older commit; ROOT=. scans
# the whole branch and may see commits from a sibling root on the same branch; a mailbox reached by two spellings of its
# address or folder from one state folder counts as two sessions; copies of one state folder (a snapshot or a container
# image that holds it, say) count as one.
ad_other_session() {
  [ -n "${ME:-}" ] && matches "$NAME_RE" "$ME" || return 1
  if [ "${1:-}" = peek ]; then os_ref="refs/agent-mailbox/peek"; else os_ref="refs/remotes/origin/$BRANCH"; fi
  os_tip=$(ad_ref_oid "$os_ref") && [ -n "$os_tip" ] || return 1
  os_own=$(session_id_read) && [ -n "$os_own" ] || return 1
  os_now=$(date +%s)
  case "$os_now" in (''|*[!0-9]*) return 1 ;; esac
  os_min=$((os_now - 3600)); [ "$os_min" -ge 1 ] || os_min=1
  os_max=$((os_now + 300))
  os_age=$((os_now - 7200)); [ "$os_age" -ge 1 ] || os_age=1
  os_rr=$(printf '%s\n' "$ROOT" | sed -e ':a' -e 's#/\./#/#' -e 'ta' -e ':b' -e 's#^\./##' -e 'tb' -e 's#/\.$##' -e 's#^\.$##')
  os_sep=$(session_id_gen) && [ -n "$os_sep" ] && os_sep="AMSEP-$os_sep" || os_sep="AMSEP-$$-$os_now"
  os_l=$(if [ -n "$os_rr" ]; then
    ad_git -c log.mailmap=false log --full-history --max-age="$os_age" -n 200 --fixed-strings \
      --author="$ME <$ME@agent-mailbox.invalid>" --committer="$ME <$ME@agent-mailbox.invalid>" \
      --format="$os_sep%x09%ct%x09%an%x09%ae%x09%cn%x09%ce%n%B" "$os_tip" -- "$os_rr/" 2>/dev/null
  else
    ad_git -c log.mailmap=false log --full-history --max-age="$os_age" -n 200 --fixed-strings \
      --author="$ME <$ME@agent-mailbox.invalid>" --committer="$ME <$ME@agent-mailbox.invalid>" \
      --format="$os_sep%x09%ct%x09%an%x09%ae%x09%cn%x09%ce%n%B" "$os_tip" -- 2>/dev/null
  fi | LC_ALL=C tr '\000' '?' | LC_ALL=C awk \
    -v sep="$os_sep" -v me="$ME" -v own="$os_own" -v tmin="$os_min" -v tmax="$os_max" -v cr="$CR" -v tab="$TAB" '
    function flush(  i, k, has_subj, sid, v) {
      if (done || !in_c || !ok_c) { in_c = 0; ok_c = 0; nb = 0; return }
      while (nb > 0 && b[nb] == "") nb--
      k = 0
      for (i = nb; i >= 1; i--) if (b[i] == "") { k = i; break }
      if (k > 1) {
        has_subj = 0
        for (i = 1; i < k; i++) if (b[i] != "") { has_subj = 1; break }
        if (has_subj) {
          sid = ""
          for (i = k + 1; i <= nb; i++) {
            if (!(b[i] ~ /^[A-Za-z0-9-]+: / || (i > k + 1 && b[i] ~ ("^[ " tab "]")))) { sid = ""; break }
            if (index(b[i], "Agent-Mailbox-Session: ") == 1) {
              v = substr(b[i], 24)
              if (length(v) == 16 && v !~ /[^0-9a-f]/) sid = v
              else sid = ""
            }
          }
          if (sid == own) done = 1
          else if (sid != "" && in_t) {
            if (!(sid in latest) || ct > latest[sid]) latest[sid] = ct
          }
        }
      }
      in_c = 0; ok_c = 0; nb = 0
    }
    {
      line = $0
      if (cr != "" && length(line) > 0 && substr(line, length(line)) == cr) line = substr(line, 1, length(line) - 1)
      if (index(line, sep tab) == 1 && split(line, f, tab) == 6 && f[1] == sep) {
        flush()
        in_c = 1; nb = 0
        in_t = (f[2] ~ /^[1-9][0-9]*$/ && f[2] + 0 >= tmin && f[2] + 0 <= tmax)
        ok_c = (f[3] == me && f[4] == me "@agent-mailbox.invalid" &&
          f[5] == me && f[6] == me "@agent-mailbox.invalid")
        ct = f[2] + 0
        next
      }
      if (in_c && ok_c) b[++nb] = line
    }
    END {
      flush()
      n = 0
      for (k in latest) keys[++n] = k
      for (i = 1; i <= n; i++) {
        for (j = i + 1; j <= n; j++) {
          if (latest[keys[j]] > latest[keys[i]] || (latest[keys[j]] == latest[keys[i]] && keys[j] < keys[i])) {
            tmp = keys[i]; keys[i] = keys[j]; keys[j] = tmp
          }
        }
      }
      for (i = 1; i <= n; i++) print keys[i] " " latest[keys[i]]
      if (n > 0 && !done) print "-"
    }')
  # (none of its own among those: one from before then still counts, however old)
  case $os_l in
    ('') return 1 ;;
    (*"$NL-") os_l=${os_l%"$NL-"}
      os_o=$(ad_git -c log.mailmap=false log -n 1 --fixed-strings --author="$ME <$ME@agent-mailbox.invalid>" \
        --grep="Agent-Mailbox-Session: $os_own" --format=%H "$os_tip" -- 2>/dev/null) && [ -n "$os_o" ] || return 1 ;;
  esac
  printf '%s\n' "$os_l"
}
