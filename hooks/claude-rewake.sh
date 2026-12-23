#!/bin/sh
# claude-rewake.sh: the session's mailbox watcher, run as a Claude Code Stop, StopFailure and SessionStart hook with
# "asyncRewake": true (hooks/hooks.json). Claude Code starts it in the background at every turn end (including a turn
# that ends on an API error, via StopFailure) and when a session starts or resumes, and an asyncRewake hook that exits 2
# wakes the session, even an idle one, with what it printed on stderr. So nothing has to be re-armed by hand:
# - new mail: it exits 2 with how many new messages there are and the read command (never the store's own text, file
#   names included);
# - a watcher that can't go on (the store unreachable, the name retired): it exits 2 naming the commands that show why,
#   once per distinct error, then keeps retrying quietly, so the session hears once and still wakes when mail comes;
# - once the running hook has been up for a few hours (AGENT_MAILBOX_REWAKE_REFRESH, default 14400 s / 4 h), a later
#   turn's hook silently stops it (when it hasn't committed a wake) and takes over with a fresh budget;
# - just before the hook's timeout (a day) it exits 2 with a one-line note telling the agent there's nothing to do
#   except end the turn, so a session with no turn end between the refresh age and the day's limit is woken once and
#   its turn end starts a new watcher; otherwise the watcher would stop without a word;
# - stopped (Claude Code ends the session, or the hook is killed): it exits 0, silently (once a wake has passed its
#   commit point, stop signals are ignored so it finishes exiting 2 instead of dropping the wake).
# It acts only where it can tell that Claude Code (2.1.78 or later) runs it in the background: a session in a terminal,
# the cloud's launch, or a session the Claude desktop app starts on macOS (see the checks below). Anywhere else it
# exits 0 at once, and claude-watch-guard.sh asks for a re-arm as before.
# One instance per session: a pid file that counts only while that pid is still this script and the Claude Code it
# ran under is still alive (so neither a pid reused after a restart nor a hook left behind by a crash counts). Mail
# it already woke the session for is passed to `watch` as --except at its next start, so mail you read but haven't
# consumed doesn't wake the session at every turn end; only new mail does. When the turn it woke ends on an API error
# (StopFailure), it wakes the session again for that mail, if it's still in the inbox and not marked `later`, after
# AGENT_MAILBOX_REWAKE_RETRY seconds (default 300), doubling at each further failure up to AGENT_MAILBOX_REWAKE_RETRY_MAX
# (default 3600), until a turn ends normally. New mail still wakes at once.
#
# It acts only in a session that has run `agent-mailbox watch`, which records the session's name (and config) under
# the CLI's state folder; any other session exits 0 at once. A session that ran `watch` on several stores (each store
# and name a line in session-stores/<session id>) gets a watcher for each: this hook runs itself once per store
# (`--store <store id> <name> <config>`), each run with its own lock, notes and list of mail it woke for, and passes on
# the first that has something to say, with anything another has said by then. It finds those records through the
# same state path the CLI uses (AGENT_MAILBOX_STATE, else XDG_STATE_HOME, else ~/.local/state).
# AGENT_MAILBOX_REWAKE_INTERVAL and AGENT_MAILBOX_REWAKE_MAX set watch's interval and limit in seconds (120 and 86100,
# five minutes under the timeout). AGENT_MAILBOX_REWAKE_REFRESH (default 14400, 4 h) is how old a running hook must be
# before a later turn's hook silently takes over with a fresh budget. AGENT_MAILBOX_REWAKE_CHECK (1 to 15 s, default 15)
# is how often the hook checks that its session is still there and its deadline not passed; the tests set it low.
# shell options a caller can export (SHELLOPTS, BASHOPTS) are reset: this script relies on the defaults. Those every
# POSIX shell has are cleared at once; the others only where this shell has them, tried in a subshell first (an option
# a shell doesn't know ends it)
set +e +f +C +m
(set +o pipefail) 2>/dev/null && set +o pipefail
(set +o keyword) 2>/dev/null && set +o keyword
(shopt -u failglob) 2>/dev/null && shopt -u failglob nullglob dotglob nocaseglob 2>/dev/null
# the C locale for everything this runs: bracket ranges such as [a-z] in its checks match ASCII bytes only (some
# locales' collation puts uppercase letters or other bytes inside them), and text is handled byte by byte
LC_ALL=C; export LC_ALL
input=$(cat 2>/dev/null)
if command -v jq >/dev/null 2>&1; then sid=$(printf '%s' "$input" | jq -r '.session_id // empty' 2>/dev/null)
else sid=$(printf '%s' "$input" | sed -n 's/.*"session_id"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1); fi
[ -n "$sid" ] || sid="${CLAUDE_CODE_SESSION_ID:-}"
case "$sid" in (''|.|..|*/*) exit 0 ;; esac
# the event (one with an error and no name is a StopFailure). A subagent's API error fires StopFailure too, with its
# agent_id, while the session's own turn goes on: that's no turn end
if command -v jq >/dev/null 2>&1; then
  ev=$(printf '%s' "$input" | jq -r '.hook_event_name // (if .error then "StopFailure" else "" end)' 2>/dev/null | head -n 1)
  aid=$(printf '%s' "$input" | jq -r '.agent_id // empty' 2>/dev/null | head -n 1)
else
  ev=$(printf '%s' "$input" | sed -n 's/.*"hook_event_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)
  [ -n "$ev" ] || ! printf '%s' "$input" | grep -Eq '"error"[[:space:]]*:[[:space:]]*"[^"]' || ev=StopFailure
  aid=$(printf '%s' "$input" | sed -n 's/.*"agent_id"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)
fi
[ "$ev" != StopFailure ] || [ -z "$aid" ] || exit 0
# this stop's prompt id, which the Stop guard gets too: the notes below that tell the guard what this hook did at this
# turn end carry it. SessionStart is no turn end, so it takes @<epoch> instead: after a compaction it carries the running
# turn's prompt_id, and a wake noted under that would make the turn's own Stop look like one that waited for this hook
# (looped, below). A Stop from a Claude Code that sends no prompt_id takes the same fallback
# (read the way the guard reads it: with jq where there is one)
if command -v jq >/dev/null 2>&1; then key=$(printf '%s' "$input" | jq -r '.prompt_id // empty' 2>/dev/null | head -n 1)
else key=$(printf '%s' "$input" | sed -n 's/.*"prompt_id"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1); fi
[ -n "$key" ] && [ "$ev" != SessionStart ] || key="@$(date +%s)"
if command -v jq >/dev/null 2>&1; then sha=$(printf '%s' "$input" | jq -r '.stop_hook_active // false' 2>/dev/null)
else sha=$(printf '%s' "$input" | sed -n 's/.*"stop_hook_active"[[:space:]]*:[[:space:]]*\(true\).*/\1/p' | head -n 1); fi
state="${AGENT_MAILBOX_STATE:-${XDG_STATE_HOME:-$HOME/.local/state}/agent-mailbox}"
# stores: this session's stores, as "<store id> <name> <config>": session-stores/<id> is a log `watch` appends to, a
# line per store and name, its latest config (or -, retired) counting
# a state file is read only when it is a regular file and not a link: a link can name a file outside the state
# folder, and a FIFO can block the hook
plain() { [ -f "$1" ] && [ ! -L "$1" ]; }
# clear_way <path>: remove what is at <path> unless it's a regular file, so a write there can't land on a link's target or
# block on a FIFO. A folder stays, and it fails (nothing there is left alone: another hook may be creating the file)
clear_way() { if [ -L "$1" ] || { [ -e "$1" ] && [ ! -f "$1" ]; }; then rm -f -- "$1" 2>/dev/null; fi; }
# state_replace <path> [<ref-time>]: replace <path> with stdin, unless a folder is there. When <ref-time> is set, copy its
# timestamp onto the temp before renaming. Once commit_wake or finish has ignored stop signals (sr_ign=1), keep them
# ignored instead of re-enabling a trap inside the subshell
sr_ign=""
state_replace() ( sr_f=$1 sr_r=${2:-}; sr_d=${sr_f%/*}; sr_t="$sr_d/.${sr_f##*/}.tmp.$$"
  [ -n "$sr_ign" ] || trap 'rm -f -- "$sr_t" 2>/dev/null; exit 130' INT TERM HUP
  clear_way "$sr_f" || exit 1
  rm -f -- "$sr_t" 2>/dev/null || exit 1
  [ ! -e "$sr_t" ] && [ ! -L "$sr_t" ] || exit 1
  ( trap '' XFSZ; set -C; cat > "$sr_t" ) 2>/dev/null && [ -f "$sr_t" ] && [ ! -L "$sr_t" ] &&
    { [ -z "$sr_r" ] || touch -r "$sr_r" "$sr_t" 2>/dev/null || :; } &&
    mv -f -- "$sr_t" "$sr_f" 2>/dev/null || { rm -f -- "$sr_t" 2>/dev/null; exit 1; } )
# state_append <path>: append stdin to <path> in place, so two hooks appending at once both keep their lines
state_append() ( sa_f=$1
  clear_way "$sa_f" || exit 1
  trap '' XFSZ; { cat >> "$sa_f"; } 2>/dev/null )
state_touch() { state_replace "$1" < /dev/null; }
# stage <path>: stdin at <path> in the hook's own temporary folder, whole or not at all
stage() { ( trap '' XFSZ; cat > "$1" ) 2>/dev/null || { rm -f -- "$1"; return 1; }; }
# unsaved <path>: what the session was just told couldn't be recorded there, so say why it may hear it again
unsaved() { printf '%s\n' "agent-mailbox: couldn't record that in $1 (is the disk full, or the file read-only?), so you may be told again." >&2; }
stores() { plain "$state/session-stores/$sid" || return 0
  { awk 'NF >= 3 && $1 ~ /^[A-Za-z0-9]+$/ && length($1) <= 64 && $2 ~ /^[a-z0-9][a-z0-9.-]*$/ && length($2) <= 63 {
    k = $1 " " $2; c = $0; sub(/^[^ ]+ [^ ]+ /, "", c); if (!(k in cf)) o[++n] = k; cf[k] = c }
  END { for (i = 1; i <= n; i++) if (cf[o[i]] != "-") print o[i] " " cf[o[i]] }' < "$state/session-stores/$sid"; } 2>/dev/null; }
# split <line>: its store, name and config (the config is the rest of the line, as it is)
split() { store=${1%% *}; r=${1#* }; name=${r%% *}; conf=${r#"$name" }; }
# the session's name and config: from its store line, else (before store lines) from the name and config `watch`
# recorded; a run for one of several stores gets its own
store="" n=0 kid="" legacy="" commit=""
if [ "${1:-}" = --store ]; then store=${2:-} name=${3:-} conf=${4:-} commit=${5:-} kid=1
  printf '%s\n' "$store" | grep -Eq '^[A-Za-z0-9]{1,64}$' || exit 0
else n=$(stores | wc -l)
  if [ "$n" -ge 1 ]; then split "$(stores | head -n 1)"
  else name=$(plain "$state/sessions/$sid" && tr -d ' \n' 2>/dev/null < "$state/sessions/$sid"); conf=$(plain "$state/session-configs/$sid" && cat -- "$state/session-configs/$sid" 2>/dev/null); legacy=1; fi
fi
printf '%s\n' "$name" | grep -Eq '^[a-z0-9][a-z0-9.-]{0,62}$' || exit 0
# (a plugin folder whose path can't be read back comes back empty from some shells' pwd: then there's no CLI to run)
pd=$(CDPATH= cd -P -- "$(dirname "$0")/.." && pwd -P) && [ -n "$pd" ] || exit 0
# (claude.ai plugin uploads rename bin/ to cli/ and arrive without execute bits: fall back to cli/, and run through sh
# when the CLI isn't executable)
if [ -f "$pd/bin/agent-mailbox" ]; then cli="$pd/bin/agent-mailbox"
elif [ -f "$pd/cli/agent-mailbox" ]; then cli="$pd/cli/agent-mailbox"
else exit 0; fi
if [ -x "$cli" ]; then cli_sh=""; else cli_sh=sh; fi
# args <pid>: that process's command line, its arguments joined by spaces
args() { if [ -r "/proc/$1/cmdline" ]; then tr '\0' ' ' < "/proc/$1/cmdline"; else ps -p "$1" -o args= 2>/dev/null; fi; }
# ppid <pid>: its parent's pid
ppid() { q=$(ps -o ppid= -p "$1" 2>/dev/null | tr -d ' ')
  [ -n "$q" ] || q=$(sed -n 's/.*) [A-Za-z] \([0-9][0-9]*\) .*/\1/p' "/proc/$1/stat" 2>/dev/null); echo "$q"; }
# live <pid>: that process exists and isn't a zombie (one no parent has reaped yet still answers kill -0)
live() {
  kill -0 "$1" 2>/dev/null || return 1
  if [ -r "/proc/$1/stat" ]; then
    lv_s=$(cat "/proc/$1/stat" 2>/dev/null) || { kill -0 "$1" 2>/dev/null; return; }
    lv_s=${lv_s##*')'}
    set -f; set -- $lv_s; set +f
    [ "${1:-}" != Z ] || return 1
    return 0
  fi
  lv_s=$(ps -o stat= -p "$1" 2>/dev/null)
  set -f; set -- $lv_s; set +f
  case "${1:-}" in (Z*) return 1 ;; esac
}
# proc_started / same_start: match a pid's start time against what a lock or watcher pid file recorded
proc_started() {
  if [ -r "/proc/$1/stat" ]; then
    ps_s=$(cat "/proc/$1/stat" 2>/dev/null) || return 0; ps_s=${ps_s##*')'}
    set -f; set -- $ps_s; set +f; [ $# -ge 20 ] || return 0
    eval "ps_s=\${20}"; ps_b=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)
    printf '%s\n' "$ps_s${ps_b:+ $ps_b}"; return 0
  fi
  LC_ALL=C TZ=UTC0 ps -o lstart= -p "$1" 2>/dev/null | tr -s ' ' | sed 's/^ //; s/ $//'
}
same_start() {
  [ -n "$1" ] && [ -n "$2" ] || return 1
  [ "$1" = "$2" ] && return 0
  case "${1%% *}" in (''|*[!0-9]*) return 1 ;; esac; case "${2%% *}" in (''|*[!0-9]*) return 1 ;; esac
  { [ "${1#* }" = "$1" ] || [ "${2#* }" = "$2" ]; } && [ "${1%% *}" = "${2%% *}" ]
}
# mine: the pid file (pid, session id, Claude Code's pid, and optionally this hook's start time) names a live
# claude-rewake.sh, not this one, for this session, whose Claude Code is still alive and whose start matches
mine() {
  set -f; set -- $({ plain "$run/pid" && cat -- "$run/pid"; } 2>/dev/null); set +f
  mp=${1:-} ms=${2:-} mc=${3:-}; [ $# -lt 4 ] && mt="" || { shift 3; mt="$*"; }
  case "$mp" in ''|*[!0-9]*) return 1 ;; esac
  [ "$mp" != $$ ] && [ "$ms" = "$sid" ] && live "$mp" || return 1
  [ -z "$mc" ] || [ "$mc" = - ] || live "$mc" || return 1
  [ -z "$mt" ] || same_start "$(proc_started "$mp")" "$mt" || return 1
  case "$(args "$mp")" in (*claude-rewake.sh*) return 0 ;; (*) return 1 ;; esac
}
# hook_old <pid>: that live hook recorded its start epoch in $run/started and has run for at least $refresh seconds
hook_old() {
  [ -z "$resched" ] || return 0
  ho_p=$1
  set -f; set -- $({ plain "$run/started" && cat -- "$run/started"; } 2>/dev/null); set +f
  [ "${1:-}" = "$ho_p" ] || return 1
  case "${2:-}" in (''|0*|*[!0-9]*) return 1 ;; esac
  [ "${#2}" -le 12 ] && [ $(( $(date +%s) - $2 )) -ge "$refresh" ]
}
# several stores: one run of this hook for each (its stdin this stop's input), its stderr kept; the first to exit 2
# ends the others, and everything any of them said is passed on. A run whose parent is gone (this one, killed) stops
# itself, as below. A run stages the mail or error it woke for beside its wake marker in this hook's temp folder;
# this hook adds it to that store's state only once it has passed the wake on, so a stop in between wakes the session
# for it again rather than never, and concurrent hooks never step on each other's pending mail or errors
if [ "$n" -ge 2 ]; then
  # (in the temporary folder, so one a killed hook leaves is cleared as other temporary files are. Named under TMPDIR:
  # macOS's mktemp with no template ignores TMPDIR, and a sandbox that gives the hook its own TMPDIR denies the folder
  # it would use instead, so the hook would end without watching)
  # (and when TMPDIR names a folder that isn't there, the system's own: a plain mktemp -d with TMPDIR unset, since GNU's
  # and busybox's mktemp build theirs under TMPDIR too. The unset is in this substitution's subshell: the hook's own
  # TMPDIR stays as it was)
  each=$(mktemp -d "${TMPDIR:-/tmp}/agent-mailbox-rewake.XXXXXX" 2>/dev/null || { unset TMPDIR; mktemp -d; } 2>/dev/null) || exit 0
  printf '%s' "$input" > "$each/in"; stores > "$each/list"; kids="" i=0
  while IFS= read -r l; do split "$l"; printf '%s\n' "$state/rewake/$name/$sid@$store"; done < "$each/list" > "$each/dirs"
  # Claude Code waited for this hook at this prompt (a store's run woke the session at it): every store steps aside;
  # not when the Stop guard blocked this stop (it notes that), which kept the turn going itself
  w=""; [ "$sha" != true ] || while IFS= read -r d; do [ "$({ plain "$d/last" && cat -- "$d/last"; } 2>/dev/null)" != "$key" ] ||
    [ "$({ plain "$d/blocked" && cat -- "$d/blocked"; } 2>/dev/null)" = "$key" ] || w=1; done < "$each/dirs"
  if [ -n "$w" ]; then
    while IFS= read -r d; do mkdir -p "$d" 2>/dev/null && printf '%s\n' "$key" | state_replace "$d/declined"; done < "$each/dirs"; rm -rf "$each"; exit 0
  fi
  # (each run as <pid>:<its line>, with a marker file it creates at its commit point so finish decides exit 2 from state
  # rather than from wait's status, which some shells can lose when wait runs inside a signal trap)
  while IFS= read -r l; do i=$((i+1)); split "$l"
    sh "$0" --store "$store" "$name" "$conf" "$each/wake.$i" < "$each/in" > /dev/null 2> "$each/err.$i" & kids="$kids $!:$i"
  done < "$each/list"
  # (a run that's been waited for answers no more; one still running is stopped, then waited for. Any run that has
  # passed its commit point ignores TERM/INT/HUP, finishes writing its notice/pending file, and leaves $each/wake.$j,
  # so finish always exits 2 and promotes that store's pending mail or error even if a stop signal hit the parent first
  # — except when the shell Claude Code started this hook through is gone, where exiting 2 goes to no one and pending
  # must stay unpromoted so the next run wakes)
  # (since <record> <staged> <now>: the record is there and not older than the staged file, nor newer than <now>, a
  # file made beside it as the check starts: only a clock that was ahead dates it later, and that one is ignored, so
  # it can't silence every error to come)
  since() { plain "$1" && ! [ "$1" -ot "$2" ] && ! [ "$1" -nt "$3" ]; }
  finish() { trap '' TERM INT HUP; sr_ign=1; fr=$1
    for k in $kids; do kill "${k%%:*}" 2>/dev/null; done
    for k in $kids; do wait "${k%%:*}" 2>/dev/null; done
    live "$top" || gone=1
    if [ -z "$gone" ]; then
      for f in "$each"/err.*; do [ ! -s "$f" ] || cat "$f" >&2; done
      j=1; while [ "$j" -le "$i" ]; do
        if [ -f "$each/wake.$j" ]; then
          fr=2
          # (from the list its run was started from: dirs may have found no room)
          split "$(sed -n "${j}p" "$each/list")"; d="$state/rewake/$name/$sid@$store"
          # (a run that woke always says why: with nothing here, the temporary folder had no room for it)
          [ -s "$each/err.$j" ] || printf '%s\n' "agent-mailbox: a watcher woke this session, but what it said couldn't be kept in ${each%/*} (is the disk full?): read your mail, or run doctor." >&2
          if [ -f "$each/wake.$j.pending" ]; then
            state_append "$d/woke" < "$each/wake.$j.pending" || unsaved "$d/woke"
            state_append "$d/retry" < "$each/wake.$j.pending" || :; rm -f -- "$d/due" 2>/dev/null
          fi
          # (a staged error is recorded only if the store's error state hasn't changed since it was staged: a newer
          # hook that cleared it with a wake, or recorded another, wins. The record keeps the time its error was
          # staged, so of two hooks' errors the newer stays, whichever hook finishes last; a tie records nothing, so
          # the error is announced again rather than never)
          # ceiling: the times come from the temporary folder and the state folder, which can sit on file systems
          # whose clocks or precision differ; some shells' test compares whole seconds (macOS /bin/sh, busybox), so
          # of two errors staged in one second the first recorded stays; and the check and the write are two steps.
          # Then an older error can still replace a newer hook's wake or error, and that error recurring isn't
          # announced until the store's state changes again. Order by a counter kept under the store's lock if
          # that's ever seen. Where the state folder can't take the staged time, the record gets the time it's
          # written
          if [ -f "$each/wake.$j.err" ]; then
            if state_touch "$d/now.$$"; then
              since "$d/error" "$each/wake.$j.err" "$d/now.$$" || since "$d/error.cleared" "$each/wake.$j.err" "$d/now.$$" ||
                state_replace "$d/error" "$each/wake.$j.err" < "$each/wake.$j.err" || unsaved "$d/error"
              rm -f -- "$d/now.$$" 2>/dev/null
            else unsaved "$d/error"; fi
          fi
        fi
        j=$((j+1))
      done
    fi
    rm -rf "$each"; exit "$fr"; }
  # (and once the shell Claude Code started this hook through is gone, as a single store's run stops then)
  top=$PPID
  gone=""; trap 'finish 0' TERM INT HUP
  while :; do
    live "$top" || { gone=1; finish 0; }
    left="" woke=""
    for k in $kids; do
      if live "${k%%:*}"; then left="$left $k"
      else wait "${k%%:*}" 2>/dev/null; fi
    done
    j=1; while [ "$j" -le "$i" ]; do [ ! -f "$each/wake.$j" ] || woke=1; j=$((j+1)); done
    kids=$left; [ -z "$woke" ] || finish 2; [ -n "$kids" ] || finish 0
    sleep 1 & wait $!
  done
fi
# this session's files: its lock, the mail it woke for, its last error: a folder per session (so two sessions that use
# one name, against the protocol, don't share them) and store, once `watch` has recorded the store
# ceiling: a finished session's folder stays (a few small files); upgrade path: prune folders whose lock is stale
run="$state/rewake/$name/$sid${store:+@$store}"; mkdir -p "$run" 2>/dev/null || exit 0
# ready: each file this hook or the Stop guard keeps there is a regular file or missing, anything else but a folder
# cleared out of its way. With a folder at one, what that file says would be lost (a lock, the mail it woke for), so the
# hook steps aside, with a note for the guard, which then asks for a re-arm (doctor has the same list, and names the
# folder)
ready() { for rf in pid key start declined last started blocked child woke list out error error.cleared retry kept backoff due; do
    clear_way "$run/$rf" || return 1; done; }
ready || { mine || printf '%s\n' "$key" | state_replace "$run/declined" || :; exit 0; }
# record the CLI this hook runs for `doctor` (one file per agent name; skip paths with a line break, never fail the hook)
case "$cli" in (*'
'*) ;; (*) printf '%s\n' "$cli" | state_replace "$state/rewake/$name/cli" || : ;;
esac
# this stop's key, for a hook already watching that may wake the session during this stop
printf '%s\n' "$key" | state_replace "$run/key" || :
# secs <value> <default>: that many seconds, a whole number from 1 to a day, else the default
secs() { sv=${1#"${1%%[!0]*}"}
  case "$sv" in (''|*[!0-9]*) sv=$2 ;; esac; { [ "${#sv}" -le 5 ] && [ "$sv" -le 86400 ]; } || sv=$2; echo "$sv"; }
refresh=$(secs "${AGENT_MAILBOX_REWAKE_REFRESH:-}" 14400)
# The mail to wake for again after a failed turn. `retry` lists the mail it woke for whose turn hasn't ended normally,
# `kept` the part of it that has had a turn end since, `backoff` the last wait and `due` when the next retry is
# (the epoch), so whichever hook runs then does it.
# - A turn that fails: every listed message has had its turn. With no retry ahead, one is set, and a hook already
#   running, which doesn't know of it, is taken over (resched).
# - A turn that a hook woke (stop_hook_active) and that ends normally: the session has seen the mail, so nothing's left.
# - Any other turn that ends normally: mail that came during it can still be waiting for its own turn, so what isn't in
#   `kept` stays listed for one more turn end.
# ceiling: the input doesn't say which wakes a turn took in. So mail left waiting by a user's turn that a wake joined is
# announced once more if the next turn fails, and a second wake during a turn a hook woke isn't retried. Upgrade path:
# read it from the input once Claude Code sends it
resched=""
if [ "$ev" = StopFailure ]; then
  if plain "$run/retry" && [ -s "$run/retry" ]; then
    state_replace "$run/kept" < "$run/retry" || :
    now=$(date +%s); due=$(secs "$({ plain "$run/due" && cat -- "$run/due"; } 2>/dev/null | awk -v n="$now" '/^[1-9][0-9]*$/ && length($0) <= 12 { print $0 - n; exit }')" 0)
    if [ "$due" = 0 ]; then
      rmin=$(secs "${AGENT_MAILBOX_REWAKE_RETRY:-}" 300) rmax=$(secs "${AGENT_MAILBOX_REWAKE_RETRY_MAX:-}" 3600)
      [ "$rmax" -ge "$rmin" ] || rmax=$rmin
      rb=$(secs "$({ plain "$run/backoff" && head -n 1 -- "$run/backoff"; } 2>/dev/null)" 0); rb=$((rb * 2))
      [ "$rb" -ge "$rmin" ] || rb=$rmin; [ "$rb" -le "$rmax" ] || rb=$rmax
      printf '%s\n' "$rb" | state_replace "$run/backoff" || :
      ! printf '%s\n' $((now + rb)) | state_replace "$run/due" || resched=1
    fi
  fi
elif [ "$ev" != SessionStart ] && { ! mine || ! plain "$run/committed.$mp"; }; then
  rm -f -- "$run/backoff" "$run/due" 2>/dev/null
  if [ "$sha" = true ] || ! plain "$run/retry"; then rm -f -- "$run/retry" "$run/kept" 2>/dev/null
  else
    { ! plain "$run/kept" || cat -- "$run/kept"; echo /; cat -- "$run/retry"; } 2>/dev/null |
      awk '$0 == "/" { r = 1; next } !r { k[$0]; next } !($0 in k)' | state_replace "$run/retry" || rm -f -- "$run/retry" 2>/dev/null
    if [ -s "$run/retry" ]; then state_replace "$run/kept" 2>/dev/null < "$run/retry" || :
    else rm -f -- "$run/retry" "$run/kept" 2>/dev/null; fi
  fi
fi
mine && { ! hook_old "$mp" || plain "$run/committed.$mp"; } && exit 0
# tell the guard this hook is starting at this stop (it waits for the outcome, which can take a few seconds on a node
# install's --version), and drop the outcome (a wake or a decline) of an earlier stop; keep `last` if it already names
# this stop's key (an older hook may have committed this stop's wake between the check above and here)
prev=$({ plain "$run/last" && cat -- "$run/last"; } 2>/dev/null); printf '%s\n' "$key" | state_replace "$run/start" || :; rm -f -- "$run/declined" 2>/dev/null
[ "$prev" = "$key" ] || rm -f -- "$run/last" 2>/dev/null

# The plugin requires Claude Code 2.1.78 or later (StopFailure; earlier versions drop hooks.json), and in newer
# versions Claude Code runs asyncRewake hooks in the background only in a session that is interactive or has streaming
# input. Anywhere else (an older version, `claude -p`, output to a file
# or pipe) it runs the hook synchronously, and the run would wait at every turn end and session start until mail came.
# So the hook acts only on positive evidence of both, and declines when it can't tell.
# The version: from AI_AGENT when Claude Code set it for its hooks (claude-code_2-1-318_harness; another suffix is a
# value passed down from an outer Claude Code), with Claude Code's pid from CLAUDE_PID; else from a native install,
# whose `claude` links to .../claude/versions/<version> (the path /proc shows), asked for --version by that absolute
# path. Either must be the hook's nearest parent that isn't a shell (Claude Code runs a hook through sh -c, and maybe
# a wrapper script, CLAUDE_CODE_SHELL_PREFIX), up to 16 steps: an npm install renames its process, so without
# AI_AGENT its version can't be told, and an outer Claude Code is never read for an inner one; the hook declines. ccver
# prints the version and Claude Code's pid.
ccver() {
  v=$(printf '%s\n' "${AI_AGENT:-}" | sed -n 's/^claude-code_\([0-9][0-9]*\)-\([0-9][0-9]*\)-\([0-9][0-9]*\)_harness$/\1.\2.\3/p')
  p=$PPID n=0
  while [ $n -lt 16 ]; do
    case "$p" in ''|*[!0-9]*|0|1) return 1 ;; esac
    [ -z "$v" ] || [ "$p" != "${CLAUDE_PID:-}" ] || { echo "$v $p"; return 0; }
    if [ -r "/proc/$p/cmdline" ]; then x=$(readlink "/proc/$p/exe" 2>/dev/null); else x=$(ps -o comm= -p "$p" 2>/dev/null); fi
    case "${x##*/}" in
      # Claude Code runs a hook through a shell (sh -c, a wrapper script): pass over those
      (sh|dash|bash|zsh|ksh|mksh|ash|busybox) p=$(ppid "$p") n=$((n+1)); continue ;;
    esac
    # the first other process is Claude Code: told by AI_AGENT (above), or a native install asked for its version
    # (asked whatever AI_AGENT says: 2.1.120 to 2.1.212 set it but not CLAUDE_PID)
    case "$x" in (/*/claude|/*/claude.exe|/*/claude/versions/[0-9]*)
      w=$(printf '%s\n' "$("$x" --version 2>/dev/null)" | sed -n '1s/^\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\) (Claude Code).*/\1/p')
      [ -z "$w" ] || { echo "$w $p"; return 0; } ;;
    esac
    return 1
  done
  return 1
}
# background: Claude Code (ccpid) runs this hook in the background. With none of the options that make it headless
# (-p alone or in a group of short options such as -pc, --print, --init-only, --sdk-url), three cases are taken as
# evidence:
# - an interactive session: its output a terminal;
# - the cloud's launch, a session with streaming input: `--preload` as its first argument, and its input not a
#   terminal;
# - the Claude desktop app's launch, a session with streaming input: its entrypoint (claude-desktop), started by the
#   app's launcher (`Claude.app/Contents/Helpers/disclaimer`), never by a shell or a Claude Code, so a claude started
#   from a session can't pass for it, whatever its arguments; and its input not a terminal.
# Other hosts with streaming input (`--input-format stream-json`) decline: the flag alone doesn't show that Claude
# Code reads streaming input (a later `--input-format`, or input from a terminal, undoes it). Each argument is read
# on its own where /proc has them, else from the command line split at spaces.
# ceiling: without /proc (macOS), a word like -help in a prompt given on the command line reads as -p, and the hook
# declines; and a cloud launch gets its real arguments only once a session claims it, which /proc doesn't show, so
# one claimed for a headless run would be taken as streaming. A wrongly-detected synchronous run on SessionStart would
# hold the session's start, just as it already holds a Stop. Upgrade path: a field in the hook's input saying whether
# it runs in the background
term() { case "$1" in (/dev/pts/*|/dev/tty*|/dev/console) return 0 ;; esac; return 1; }
# fdname <pid> <fd>: what that descriptor names, from /proc, else lsof (which macOS keeps in /usr/sbin)
fdname() { readlink "/proc/$1/fd/$2" 2>/dev/null ||
  { lsof -a -p "$1" -d "$2" -Fn || /usr/sbin/lsof -a -p "$1" -d "$2" -Fn; } 2>/dev/null | sed -n 's/^n//p' | head -n 1; }
background() {
  [ -n "$ccpid" ] || return 1
  case "${CLAUDE_CODE_ENTRYPOINT:-}" in (sdk-*|claude-code-github-action) return 1 ;; esac
  # one argument per line, a line break inside an argument (a multi-line prompt) kept apart as \001; without /proc,
  # the command line split at spaces, where a prompt's words can't be told from options, so only a terminal counts
  if [ -r "/proc/$ccpid/cmdline" ]; then av=$(tr '\n\0' '\001\n' < "/proc/$ccpid/cmdline") px=1
  else av=$(args "$ccpid" | tr ' ' '\n') px=""; fi
  # (no arguments read at all, as where ps can't start, in a macOS sandbox that blocks setuid programs: that's no
  # evidence, and a headless run's -p would go unseen, so it declines)
  [ -n "$(printf '%s' "$av" | tr -d '\n')" ] || return 1
  printf '%s\n' "$av" | sed 1d | grep -Eq -e '^--print(=|$)' -e '^-[A-Za-z]*p' -e '^--init-only$' -e '^--sdk-url' && return 1
  # (its input checked only where it can be read)
  if [ -n "$px" ] && [ "$(printf '%s\n' "$av" | sed -n 2p)" = --preload ]; then
    i=$(readlink "/proc/$ccpid/fd/0" 2>/dev/null) && [ -n "$i" ] && ! term "$i" && return 0
  fi
  # (the parent's executable: /proc's link where there is one, else the path ps shows)
  if [ "${CLAUDE_CODE_ENTRYPOINT:-}" = claude-desktop ]; then
    pp=$(ppid "$ccpid"); x=""
    [ -z "$pp" ] || x=$(readlink "/proc/$pp/exe" 2>/dev/null) || x=$(ps -o comm= -p "$pp" 2>/dev/null)
    case "$x" in (*/Claude.app/Contents/Helpers/disclaimer)
      i=$(fdname "$ccpid" 0); [ -n "$i" ] && ! term "$i" && return 0 ;;
    esac
  fi
  o=$(fdname "$ccpid" 1)
  term "$o"
}
# a stop that a Stop hook already kept going (stop_hook_active, read above) at the prompt this hook already woke the
# session at means Claude Code waited for it: run as an ordinary Stop hook after all, so it steps aside
# (but not a stop the Stop guard blocked, which kept the turn going itself)
looped() { [ "$sha" = true ] && [ "$prev" = "$key" ] && [ "$({ plain "$run/blocked" && cat -- "$run/blocked"; } 2>/dev/null)" != "$key" ]; }
cc=$(ccver); ccv=${cc%% *}; ccpid=${cc#"$ccv"}; ccpid=${ccpid# }
case "$ccpid" in (*[!0-9]*) ccpid="" ;; esac
if ! printf '%s\n' "$ccv" | awk -F. '{ exit !($1 > 2 || $1 == 2 && ($2 > 1 || $2 == 1 && $3 >= 78)) }' || ! background || looped
then
  # a note for claude-watch-guard.sh (this stop's key), which then asks for a re-arm at once instead of waiting
  # (leave any already-running hook's guard state untouched if this turn's hook declined during a hand-off check)
  mine || printf '%s\n' "$key" | state_replace "$run/declined" || :; exit 0
fi
rm -f "$run/declined" 2>/dev/null
# a watcher already running for this name (one the agent started by hand) wakes the session itself; this hook starts
# at the turn end after it exits. A stopped hook's own watcher, still finishing its last poll, isn't one: `child` names it;
# for a run that watches one of several stores, only a watcher on that store counts (its own pid file)
# (or the name's own pid file when it names this store, as an older CLI's watcher writes only that). The recorded start
# time (when present) keeps a pid reused by another agent's watcher from counting as this one's
set -f; set -- $({ plain "$state/run/$name@$store.pid" && cat -- "$state/run/$name@$store.pid"; } 2>/dev/null || { plain "$state/run/$name.pid" && cat -- "$state/run/$name.pid"; } 2>/dev/null); set +f
wp=${1:-}; [ -z "$store" ] || [ "${3:-}" = "$store" ] || wp=""
[ $# -lt 4 ] && wt="" || { shift 3; wt="$*"; }
case "$wp" in (''|*[!0-9]*) ;; ("$({ plain "$run/child" && cat -- "$run/child"; } 2>/dev/null)") ;; (*)
  if live "$wp" && { [ -z "$wt" ] || same_start "$(proc_started "$wp")" "$wt"; }; then
    case "$(args "$wp")" in (*agent-mailbox*watch*) exit 0 ;; esac
  fi ;;
esac
# the lock: checked and taken while holding a short mutex, so two hooks starting together, a stale lock between them,
# can't both take it. The mutex is a file the shell creates with noclobber, an exclusive create (mkdir isn't exclusive
# everywhere: some coreutils check, then create). One left by a hook that died while holding it goes after a minute,
# and so does the folder an older version used. ceiling: two hooks clearing the same stale one at once can both get
# in (one removes the other's fresh claim); that needs a hook killed while holding it, then two starting together
# (anything already there is a claim that's taken: noclobber alone would open a FIFO, and wait on it. It holds its
# owner's pid, written as it's created, so a stop at any point can tell whether the mutex is this hook's. An empty
# file needs no room, so on a full disk the claim still stands, without the pid: there a stop before the unclaim
# leaves it for the next hook to clear after a minute. A stop sent to the whole process group doesn't end the claim
# halfway. The subshell's own output goes nowhere: macOS's bash prints there, as it exits, a pid it couldn't write)
claim() { [ ! -e "$run/claiming" ] && [ ! -L "$run/claiming" ] &&
  ( trap '' XFSZ TERM INT HUP; set -C; { printf '%s\n' $$ || :; } > "$run/claiming" ) > /dev/null 2>&1; }
holding() { hp=""; { plain "$run/claiming" && read -r hp < "$run/claiming"; } 2>/dev/null; [ "$hp" = $$ ]; }
unclaim() { rm -f "$run/claiming" 2>/dev/null; }
# note <name>: a note for the guard naming the latest stop's key (a hook can run on through several stops)
note() { k=$({ plain "$run/key" && cat -- "$run/key"; } 2>/dev/null); printf '%s\n' "${k:-$key}" | state_replace "$run/$1" || :; }
# (ours: this hook may have a pid file to clear; until then cleanup never takes the mutex, so a hook that loses the
# claim and exits doesn't keep it, even for a moment, from one starting just then. Cleared once cleanup has run under
# the mutex, so the EXIT trap's pass after a stop's doesn't take it again, from a hook starting just then)
child="" dog="" ours=""
# cleanup: the watcher and the watchdog, and everything under them (a sleep, a git fetch and its ssh), deepest first,
# so none outlives the lock
stop() { for k in $(pgrep -P "$1" 2>/dev/null); do stop "$k"; done; kill "$1" 2>/dev/null; }
# (the lock goes only under the mutex that guards replacing it, so a hook that has just taken it over keeps it; when
# the mutex is busy, the lock stays, and reads as stale once this hook is gone. Ignore further stop signals once
# cleanup starts so a second TERM/INT/HUP cannot re-enter cleanup while it holds the mutex or turn an EXIT pass after
# exit 2 into exit 0)
cleanup() { trap '' TERM INT HUP; sr_ign=1
  [ -z "$child" ] || stop "$child"; [ -z "$dog" ] || stop "$dog"
  if holding || { [ -n "$ours" ] && claim; }; then
    [ "$({ plain "$run/pid" && cut -d' ' -f1 -- "$run/pid"; } 2>/dev/null)" != $$ ] || rm -f -- "$run/pid" "$run/started" 2>/dev/null; ours=""; unclaim
  fi; }
# commit_wake: ignore stop signals and mark this run's commit point (both for a multi-store parent and for a later
# turn's hook considering a hand-off) before writing notes/notice
commit_wake() { trap '' TERM INT HUP; sr_ign=1; state_touch "$run/committed.$$" || :; [ -z "$commit" ] || ( : > "$commit" ) 2>/dev/null || :; }
# takeover: stop an older live hook ($mp, verified by mine) before its commit point and wait briefly (by wall clock,
# well under the mutex's 1-minute stale limit; a normal hand-off finishes well within the Stop guard's 15 s wait,
# though the forced timeout path of up to 8 + 2 + 2 s after a slow --version can run past it when an old hook is stuck)
# for it and its verified watcher child to exit before taking the lock with a fresh budget. Once TERM is sent, step
# aside only if committed.$mp appears: if the old hook or its watcher is still alive at the deadline, take over anyway
# so the session is never left without a hook (the old hook's later cleanup sees a pid file that isn't its own and
# leaves the new lock alone).
takeover() {
  hook_old "$mp" && ! plain "$run/committed.$mp" || return 1
  # count $run/child only when its parent is $mp, checked before TERM, so a dead child pid reused by another
  # session's or hand-started watcher is never stopped
  to_w=$({ plain "$run/child" && cat -- "$run/child"; } 2>/dev/null) to_ws=""
  case "$to_w" in (''|*[!0-9]*) to_w="" ;; (*)
    if [ "$(ppid "$to_w")" = "$mp" ]; then to_ws=$(proc_started "$to_w"); else to_w=""; fi ;;
  esac
  kill -TERM "$mp" 2>/dev/null
  to_end=$(( $(date +%s) + 8 ))
  while [ "$(date +%s)" -lt "$to_end" ]; do
    ! plain "$run/committed.$mp" || return 1
    live "$mp" || break
    sleep 0.1 2>/dev/null || sleep 1
  done
  ! plain "$run/committed.$mp" || return 1
  if [ -n "$to_w" ] && ! live "$mp" && live "$to_w" && { [ -z "$to_ws" ] || same_start "$(proc_started "$to_w")" "$to_ws"; }; then
    case "$(args "$to_w")" in (*agent-mailbox*watch*)
      to_end=$(( $(date +%s) + 2 ))
      while [ "$(date +%s)" -lt "$to_end" ] && live "$to_w"; do
        { [ -z "$to_ws" ] || same_start "$(proc_started "$to_w")" "$to_ws"; } || break
        case "$(args "$to_w")" in (*agent-mailbox*watch*) ;; (*) break ;; esac
        sleep 0.1 2>/dev/null || sleep 1
      done
      if live "$to_w" && { [ -z "$to_ws" ] || same_start "$(proc_started "$to_w")" "$to_ws"; }; then
        case "$(args "$to_w")" in (*agent-mailbox*watch*)
          stop "$to_w"
          to_end=$(( $(date +%s) + 2 ))
          while [ "$(date +%s)" -lt "$to_end" ] && live "$to_w"; do sleep 0.1 2>/dev/null || sleep 1; done ;;
        esac
      fi ;;
    esac
  fi
  return 0
}
# (a deadline or committed file of this pid's, an earlier hook's that had it, is cleared before the traps are set, as
# they read it as this run's: no live hook has this pid, so it needs no mutex)
rm -f "$run/deadline.$$" "$run/committed.$$" 2>/dev/null
# (this hook's start time and epoch, taken before any takeover wait so the deadline stays well under Claude Code's
# 86400 s timeout, recorded in run/pid and run/started below)
hs=$(proc_started $$); start=$(date +%s)
# (the traps are set before the mutex is taken, so a stop at any point from there releases it, and removes the pid file
# once it names this hook. A stop at the watchdog's deadline, below, is the day's end, and the session hears so, as at
# the limit: the watchdog writes deadline.<this hook's pid>, so a deadline file an earlier run's watchdog wrote, even
# one landing after this run started, is never read as this run's)
trap 'trap "" TERM INT HUP
  if plain "$run/deadline.$$"; then commit_wake; rm -f -- "$run/deadline.$$" 2>/dev/null; cleanup; note last
    printf "%s\\n" "agent-mailbox: the watcher for $name reached its daily limit; nothing to do: end this turn and a new watcher starts." >&2; exit 2; fi
  cleanup; exit 0' TERM INT HUP
trap cleanup EXIT
if claim; then :; else
  [ -n "$(find "$run/claiming" -prune -mmin +1 2>/dev/null)" ] &&
    { rm -f "$run/claiming" 2>/dev/null; rmdir "$run/claiming" 2>/dev/null; claim; } || exit 0
fi
# (if stepping aside because the older hook committed a wake meanwhile, rewrite `last` for this stop in case the
# earlier `rm -f "$run/last"` raced with its `note last`)
if mine; then takeover || { ! plain "$run/committed.$mp" || note last; unclaim; exit 0; }; fi
# (a deadline file an older version wrote, under the shared name, is no deadline of this run's; it goes only once no
# live hook holds the lock, as it may be that hook's; old committed markers go too)
rm -f "$run/deadline" "$run"/committed.* 2>/dev/null
printf '%s %s\n' $$ "$start" | state_replace "$run/started" || :
# (with no room for the pid file, the hook would hold no lock and each later stop would start another: it steps aside,
# the mutex given up first, as it may hold the room the note needs)
ours=1
printf '%s %s %s%s\n' $$ "$sid" "${ccpid:--}" "${hs:+ $hs}" | state_replace "$run/pid" ||
  { ours=""; unclaim; printf '%s\n' "$key" | state_replace "$run/declined" || :; exit 0; }
unclaim
set -- --as "$name"; [ -z "$conf" ] || set -- --config "$conf" "$@"
# word <text>: <text> as one shell word, quoted unless it's only characters the shell reads literally
word() { case "$1" in (*[!A-Za-z0-9_./@%+:,-]*|'') printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")" ;; (*) printf '%s' "$1" ;; esac; }
# cmd: the CLI, with this store's config when it has its own, and this name, quoted for a shell
cmd() { c="${cli_sh:+$cli_sh }$(word "$cli")"; [ -z "$conf" ] || c="$c --config $(word "$conf")"; printf '%s --as %s' "$c" "$name"; }
# the interval (1 s to an hour) and the day's limit: whole seconds, the limit kept under the hook's timeout (86400 s) by
# an interval and a minute, since Claude Code kills a hook at its timeout without a word, and the session would hear
# nothing
iv=${AGENT_MAILBOX_REWAKE_INTERVAL:-120} max=${AGENT_MAILBOX_REWAKE_MAX:-86100}
iv=${iv#"${iv%%[!0]*}"} max=${max#"${max%%[!0]*}"}
case "$iv" in (''|*[!0-9]*) iv=120 ;; esac; { [ "${#iv}" -le 4 ] && [ "$iv" -ge 1 ] && [ "$iv" -le 3600 ]; } || iv=120
case "$max" in (''|*[!0-9]*) max=86100 ;; esac; { [ "${#max}" -le 6 ] && [ "$max" -ge 1 ]; } || max=86100
[ "$max" -le $((86340 - iv)) ] || max=$((86340 - iv))
# Claude Code may stop this hook by killing only the shell it started it through, or end (or crash) without stopping
# it: a hook left running would hold the lock, and its wake would reach no session. So it stops itself once that shell
# or Claude Code (when its pid is known) is gone, and it doesn't record mail it would wake no one for. It also keeps a
# deadline, the day's limit plus an interval and a little more, so a command that hangs (a git fetch over a dead
# connection) can't run the hook into Claude Code's timeout, which would end it without a word.
top=$PPID
here() { live "$top" && { [ -z "$ccpid" ] || live "$ccpid"; }; }
hook=$$
ck=${AGENT_MAILBOX_REWAKE_CHECK:-15}; case "$ck" in ([1-9]|1[0-5]) ;; (*) ck=15 ;; esac
dl=$((start + max + iv + ck))
# (it checks every ck seconds, and sleeps only until the deadline when that's sooner, so a hang ends at the deadline)
( while here && live "$hook"; do
    # (the note written in a subshell: under dash a failed write would end this one before it stops the hook)
    now=$(date +%s); [ "$now" -lt "$dl" ] || { state_touch "$run/deadline.$hook" || :; break; }
    ds=$((dl - now)); [ "$ds" -le "$ck" ] || ds=$ck; sleep "$ds"; done
  kill -TERM "$hook" 2>/dev/null ) < /dev/null > /dev/null 2>&1 &
dog=$!

# the mail it already woke the session for, kept only while it's still in the inbox (when the inbox can't be read,
# the list is kept as it is)
if { { plain "$run/woke" && [ -s "$run/woke" ]; } || { plain "$run/retry" && [ -s "$run/retry" ]; }; } && state_touch "$run/list"; then
  # (in the background, so a stop can end it too)
  ${cli_sh:+"$cli_sh"} "$cli" "$@" list > "$run/list" 2>/dev/null & child=$!; wait "$child"; lrc=$?; child=""
  inbox=$(cat -- "$run/list" 2>/dev/null) || lrc=1
  if [ $lrc = 0 ] || [ $lrc = 3 ]; then
    inbox=$(printf '%s\n' "$inbox" | sed 's#.*/##')
    for pf in woke retry; do
      if plain "$run/$pf" && [ -s "$run/$pf" ]; then
        while IFS= read -r f; do
          [ -n "$f" ] && printf '%s\n' "$inbox" | grep -qxF -- "$f" && printf '%s\n' "$f"
        done < "$run/$pf" | awk '!seen[$0]++' | state_replace "$run/$pf" || :
      fi
    done
  fi
fi
# a message's file name holds only these characters (the CLI's own rule is narrower), so the list splits safely
ex_args() {
  plain "$run/woke" && [ -s "$run/woke" ] || return 0
  ea_s=${1:-}; ea_o=""
  while IFS= read -r ea_f; do
    case "$ea_f" in (*[!A-Za-z0-9._-]*|'') continue ;; esac
    [ -z "$ea_s" ] || ! plain "$ea_s" || ! grep -qxF -- "$ea_f" "$ea_s" || continue
    case " $ea_o " in (*" --except $ea_f "*) continue ;; esac
    ea_o="$ea_o --except $ea_f"
  done < "$run/woke"
  printf '%s' "$ea_o"
}
ex=$(ex_args)
# the next retry, if one is set (more than a day ahead means the clock was moved: now)
due=""
if plain "$run/retry" && [ -s "$run/retry" ] && plain "$run/due"; then
  due=$(awk '/^[1-9][0-9]*$/ && length($0) <= 12 { print; exit }' < "$run/due" 2>/dev/null)
  [ -z "$due" ] || [ $((due - $(date +%s))) -le 86400 ] || due=0
fi

while :; do
  # what's left of the day's limit
  left=$(( max - ($(date +%s) - start) ))
  [ "$left" -ge 1 ] || { commit_wake; note last
    printf '%s\n' "agent-mailbox: the watcher for $name reached its daily limit; nothing to do: end this turn and a new watcher starts." >&2; exit 2; }
  wiv=$iv wmax=$left
  if [ -n "$due" ]; then
    rw=$(( due - $(date +%s) ))
    if [ "$rw" -le 0 ]; then
      due=""
      ex=$(ex_args "$run/retry")
    elif [ "$rw" -lt "$wmax" ]; then
      wmax=$rw
      [ "$wiv" -le "$wmax" ] || wiv=$wmax
    fi
  fi
  # the watcher in the background, so a stop (TERM) can end it too
  # shellcheck disable=SC2086
  # (with no session: a watcher this hook starts isn't the agent registering, so it changes none of the session's
  # records, nor the stores the session watches. But a session a CLI from before store lines registered gets this
  # store's line once, with --also, which drops none, so a store the agent adds with --also later keeps this one.
  # ceiling: an --also the agent runs before this hook's first watcher in the session still replaces it; the
  # CHANGELOG says to add stores in a session started after updating)
  out="$run/out"; state_touch "$out" || out=/dev/null
  if [ -n "$legacy" ] && { ! plain "$state/session-stores/$sid" || [ ! -s "$state/session-stores/$sid" ]; }; then
    AGENT_MAILBOX_SESSION=$sid CLAUDE_CODE_SESSION_ID= ${cli_sh:+"$cli_sh"} "$cli" "$@" watch "$wiv" "$wmax" $ex --also > "$out" 2>&1 &
  else AGENT_MAILBOX_SESSION= CLAUDE_CODE_SESSION_ID= ${cli_sh:+"$cli_sh"} "$cli" "$@" watch "$wiv" "$wmax" $ex > "$out" 2>&1 & fi
  child=$!; printf '%s\n' "$child" | state_replace "$run/child" || :
  wait "$child"; rc=$?; child=""
  case $rc in
    0)
      here || exit 0
      # the new files: the lines after watch's "mail for <name>:" (its output also holds any warning it printed first).
      # The store's own text, file names included, never goes into the notice: it's read as mail, by `read`
      new=$({ plain "$out" && sed -n "/^mail for $name:\$/,\${/^mail for /d;s#.*/##p;}" < "$out"; } 2>/dev/null)
      nm=$(printf '%s\n' "$new" | grep -c .)
      case $nm in (0) m="" ;; (1) m=" (1 new message)" ;; (*) m=" ($nm new messages)" ;; esac
      # (commit point: ignore stop signals once the notice/record begins so a TERM/INT/HUP cannot turn exit 2 into exit 0
      # and drop the wake; a stop before this point still exits 0 with nothing recorded, so the next run wakes. Said
      # first, then recorded as woken for: KILL can't be ignored, so recording first would drop mail if killed then)
      commit_wake
      note last
      rm -f -- "$run/error" 2>/dev/null; state_touch "$run/error.cleared" || :
      printf '%s\n' "agent-mailbox: new mail for $name$m. Read it: $(cmd) read" >&2
      # (a run for one of several stores stages its list beside its wake marker in the parent's temp folder, so hooks
      # never step on each other's pending mail and the parent records it only after passing the wake on)
      # (no names in the watcher's output: it couldn't be kept, as on a full disk, so there's nothing to record)
      if [ "$nm" = 0 ]; then unsaved "$run/out"
      elif [ -n "$kid" ] && [ -n "$commit" ]; then printf '%s\n' "$new" | stage "$commit.pending" || unsaved "${commit%/*}"
      else
        printf '%s\n' "$new" | state_append "$run/woke" || unsaved "$run/woke"
        printf '%s\n' "$new" | state_append "$run/retry" || :; rm -f -- "$run/due" 2>/dev/null
      fi
      exit 2 ;;
    2)
      [ -z "$due" ] || [ $(( max - ($(date +%s) - start) )) -lt 1 ] || continue
      commit_wake
      note last
      rm -f -- "$run/error" 2>/dev/null; state_touch "$run/error.cleared" || :
      printf '%s\n' "agent-mailbox: the watcher for $name reached its daily limit with no new mail; nothing to do: end this turn and a new watcher starts." >&2
      exit 2 ;;
  esac
  # a signal ended the watcher (the system, or someone stopping it) while this hook and its session go on: start it
  # again after an interval, quietly; and it can't go on: say so once per distinct error, then retry quietly
  here || exit 0
  # (the error is compared without its counts and times, so a try count or a time in it isn't a new error, while an
  # exit code or an HTTP status still is. Its text comes from the store or its host, so it never goes into the notice:
  # the notice names the command that shows it)
  err="exit $rc: $({ plain "$out" && tail -n 3 -- "$out"; } 2>/dev/null | tr '\n' ' ' | LC_ALL=C tr -c '[:print:]' '?')"
  ek=$(printf '%s' "$err" | sed -E 's/[0-9]+([.:][0-9]+)* ?(tries|try|ms|milliseconds?|seconds?|s|minutes?|m)([^A-Za-z]|$)/N \2\3/g')
  if [ "$rc" -le 128 ] && [ "$ek" != "$({ plain "$run/error" && cat -- "$run/error"; } 2>/dev/null)" ]; then
    commit_wake
    note last
    printf '%s\n' "agent-mailbox: the watcher for $name can't go on (exit $rc). See why: $(cmd) agents, or the watcher's last output in $(word "$run/out"). It keeps retrying quietly; tell your human." >&2
    # (a run for one of several stores stages the error beside its wake marker in the parent's temp folder, so hooks
    # never step on each other's pending error and the parent records it only after passing the wake on)
    if [ -n "$kid" ] && [ -n "$commit" ]; then printf '%s' "$ek" | stage "$commit.err" || unsaved "${commit%/*}"; else printf '%s' "$ek" | state_replace "$run/error" || unsaved "$run/error"; fi
    exit 2
  fi
  [ $(( $(date +%s) - start )) -lt "$max" ] || { commit_wake; note last
    printf '%s\n' "agent-mailbox: the watcher for $name reached its daily limit, still failing (exit $rc; see why: $(cmd) agents, or the watcher's last output in $(word "$run/out")); it starts again at this turn's end." >&2
    exit 2; }
  sleep "$iv" & child=$!; wait "$child"; child=""
done
