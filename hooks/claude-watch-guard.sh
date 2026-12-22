#!/bin/sh
# claude-watch-guard.sh: a Claude Code Stop hook that keeps a session's mailbox watcher armed.
#
# `agent-mailbox watch` exits as soon as mail arrives (a background command's exit is what wakes the session), and
# harnesses cap how long a background command may run. A watcher that isn't re-armed leaves mail unnoticed. This
# hook blocks a turn from ending while the session's watcher is down, and says how to re-arm it.
#
# It acts only in a session that has run `agent-mailbox watch`: that records the session's agent name under
# <state>/sessions/<session id> and the watcher's pid under <state>/run/<name>.pid (and <name>@<store id>.pid, for a
# session on several stores, where each store's watcher counts for that store). A pid counts as alive only if
# that process is still an agent-mailbox watcher, so a reused pid can't fool it. stop_hook_active (a stop that a
# hook already continued) lets the stop through, so it never loops. It fails open: without jq, a session id, or a
# record of a watcher, it allows the stop. It finds the records through the same state path the CLI uses
# (AGENT_MAILBOX_STATE, else XDG_STATE_HOME, else ~/.local/state): a watcher started with a custom state path needs
# the same variable in the hook's environment, or the hook can't see it and allows the stop. `watch` also records the
# config it ran with, under <state>/session-configs/<session id>, and both commands the hook prints carry
# --config <that path>, even when it's the default: the default worked out here could differ from the agent's shell.
# A record from before that (only the name) gets the commands without it. A session id that could name another
# folder (empty, `.`, `..`, or holding a `/`) is refused, and the stop allowed. A session that ran `watch` on several
# stores (session-stores/<session id>, a line per store and name) needs each of them watched; the stop is blocked for
# the first that isn't, with that store's name and config.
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
command -v jq >/dev/null 2>&1 || exit 0
input=$(cat)
[ "$(printf '%s' "$input" | jq -r '.stop_hook_active // false' 2>/dev/null)" = true ] && exit 0
sid=$(printf '%s' "$input" | jq -r '.session_id // empty' 2>/dev/null)
[ -n "$sid" ] || sid="${CLAUDE_CODE_SESSION_ID:-}"
case "$sid" in (''|.|..|*/*) exit 0 ;; esac
state="${AGENT_MAILBOX_STATE:-${XDG_STATE_HOME:-$HOME/.local/state}/agent-mailbox}"
# what to check, as claude-rewake.sh reads it: each of the session's stores (session-stores/<id>, a log `watch`
# appends to: a line per store and name, its latest config or -, retired, counting) or, before store lines, the name
# and config `watch` recorded; as "<store id or -> <name> <config>"
# a state file is read only when it is a regular file and not a link: a link can name a file outside the state
# folder, and a FIFO can block the hook
plain() { [ -f "$1" ] && [ ! -L "$1" ]; }
# clear_way <path>: as in claude-rewake.sh, remove what is at <path> unless it's a regular file; a folder stays, and it fails
clear_way() { if [ -L "$1" ] || { [ -e "$1" ] && [ ! -f "$1" ]; }; then rm -f -- "$1" 2>/dev/null; fi; }
# state_replace <path>: replace <path> with stdin, unless a folder is there
state_replace() ( sr_f=$1; sr_d=${sr_f%/*}; sr_t="$sr_d/.${sr_f##*/}.tmp.$$"
  trap 'rm -f -- "$sr_t" 2>/dev/null; exit 130' INT TERM HUP
  clear_way "$sr_f" || exit 1
  rm -f -- "$sr_t" 2>/dev/null || exit 1
  [ ! -e "$sr_t" ] && [ ! -L "$sr_t" ] || exit 1
  ( trap '' XFSZ; set -C; cat > "$sr_t" ) 2>/dev/null && [ -f "$sr_t" ] && [ ! -L "$sr_t" ] && mv -f -- "$sr_t" "$sr_f" 2>/dev/null ||
    { rm -f -- "$sr_t" 2>/dev/null; exit 1; } )
list=""
plain "$state/session-stores/$sid" && list=$({ awk 'NF >= 3 && $1 ~ /^[A-Za-z0-9]+$/ && length($1) <= 64 && $2 ~ /^[a-z0-9][a-z0-9.-]*$/ && length($2) <= 63 {
    k = $1 " " $2; c = $0; sub(/^[^ ]+ [^ ]+ /, "", c); if (!(k in cf)) o[++n] = k; cf[k] = c }
  END { for (i = 1; i <= n; i++) if (cf[o[i]] != "-") print o[i] " " cf[o[i]] }' < "$state/session-stores/$sid"; } 2>/dev/null)
[ -n "$list" ] || list="- $(plain "$state/sessions/$sid" && tr -d ' \n' 2>/dev/null < "$state/sessions/$sid") $(plain "$state/session-configs/$sid" && cat -- "$state/session-configs/$sid" 2>/dev/null)"
# pick <line>: set store, name, conf and the folder claude-rewake.sh keeps for it
pick() { store=${1%% *}; r=${1#* }; name=${r%% *}; conf=${r#"$name" }
  [ "$store" != - ] || store=""; dir="$state/rewake/$name/$sid${store:+@$store}"; }
pick "$(printf '%s\n' "$list" | head -n 1)"
printf '%s\n' "$name" | grep -Eq '^[a-z0-9][a-z0-9.-]{0,62}$' || exit 0
# proc_started / same_start: match a pid's start time against what `watch` wrote in its pid file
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
# live <pid>: that process exists and isn't a zombie (an unreaped zombie still answers kill -0)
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
# (for a store, only a watcher on that store counts: its own pid file, or the name's when it names the store, as an
# older CLI's watcher writes only that; the recorded start time, when present, rejects a reused pid)
alive() {
  set -f; set -- $({ plain "$state/run/$name@$store.pid" && cat -- "$state/run/$name@$store.pid"; } 2>/dev/null || { plain "$state/run/$name.pid" && cat -- "$state/run/$name.pid"; } 2>/dev/null); set +f
  pid=${1:-}
  [ -z "$store" ] || [ "${3:-}" = "$store" ] || return 1
  [ $# -lt 4 ] && pst="" || { shift 3; pst="$*"; }
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  live "$pid" || return 1
  [ -z "$pst" ] || same_start "$(proc_started "$pid")" "$pst" || return 1
  if [ -r "/proc/$pid/cmdline" ]; then args=$(tr '\0' ' ' < "/proc/$pid/cmdline"); else args=$(ps -p "$pid" -o args= 2>/dev/null); fi
  case "$args" in *agent-mailbox*watch*) return 0 ;; *) return 1 ;; esac
}
# claude-rewake.sh, the watcher as an asyncRewake hook, starts at this same turn end: give it a moment (it, for this
# session, or the watcher it starts, counts) before asking for a re-arm. Where it has declined (a Claude Code too old
# for it or headless, or one whose version it can't find) it leaves a `declined` note, and this blocks at once
rewaking() {
  set -f; set -- $({ plain "$dir/pid" && cat -- "$dir/pid"; } 2>/dev/null); set +f
  rp=${1:-} rs=${2:-} rc=${3:-}; [ $# -lt 4 ] && rt="" || { shift 3; rt="$*"; }
  case "$rp" in ''|*[!0-9]*) return 1 ;; esac
  [ "$rs" = "$sid" ] || return 1
  [ -z "$rc" ] || [ "$rc" = - ] || live "$rc" || return 1
  live "$rp" || return 1
  [ -z "$rt" ] || same_start "$(proc_started "$rp")" "$rt" || return 1
  if [ -r "/proc/$rp/cmdline" ]; then a=$(tr '\0' ' ' < "/proc/$rp/cmdline"); else a=$(ps -p "$rp" -o args= 2>/dev/null); fi
  case "$a" in *claude-rewake.sh*) return 0 ;; *) return 1 ;; esac
}
# It also counts that hook waking the session at this turn end (mail already waiting), which leaves a `last` note
# naming this stop's prompt id (or, from a Claude Code that sends none, the time); a `declined` note for this stop means
# it isn't coming
key=$(printf '%s' "$input" | jq -r '.prompt_id // empty' 2>/dev/null); t0=$(date +%s)
this() { n1=$({ plain "$dir/$1" && cat -- "$dir/$1"; } 2>/dev/null)
  if [ -n "$key" ]; then [ "$n1" = "$key" ]; else case "$n1" in (@*[!0-9]*|@) return 1 ;; (@*) [ "${n1#@}" -ge $((t0 - 2)) ] ;; (*) return 1 ;; esac; fi; }
# A store is covered when its watcher runs, or its hook does or has woken the session at this stop; and once any
# store's hook has woken it at this stop, every store is (that wake stopped the others' runs, and the next turn's end
# starts them all again). The stop is blocked for the first store that isn't: at once when its hook declined, else
# after the wait (3 s, or 15 s once a hook has said it's starting at this stop)
n=0 lim=3; while :; do
  miss="" dec="" woke=""; while IFS= read -r l; do pick "$l"; ! this last || woke=1; alive && continue
    this declined && { miss=$l dec=1; break; }
    rewaking || this last || { [ -n "$miss" ] || miss=$l; ! this start || lim=15; }; done <<LIST
$list
LIST
  [ -n "$dec" ] || [ -z "$woke" ] || exit 0
  [ -n "$miss" ] || exit 0; [ -z "$dec" ] && [ $n -lt $lim ] || break; sleep 1; n=$((n+1)); done
# (noted in each store's folder, so claude-rewake.sh can tell a stop this kept going from one Claude Code waited on it at)
[ -z "$key" ] || while IFS= read -r l; do pick "$l"; mkdir -p "$dir" 2>/dev/null && printf '%s\n' "$key" | state_replace "$dir/blocked"; done <<LIST
$list
LIST
pick "$miss"
# word <text>: <text> as one shell word, quoted unless it's only characters the shell reads literally
word() { case "$1" in (*[!A-Za-z0-9_./@%+:,-]*|'') printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")" ;; (*) printf '%s' "$1" ;; esac; }
# (a plugin folder whose path can't be read back comes back empty from some shells' pwd: then name the CLI plainly.
# claude.ai plugin uploads rename bin/ to cli/ and arrive without execute bits: fall back to cli/, and prefix sh when
# the CLI isn't executable)
cli=agent-mailbox cli_sh=""
if ! command -v agent-mailbox >/dev/null 2>&1; then
  pd=$(CDPATH= cd -P -- "$(dirname "$0")/.." && pwd -P) || pd=""
  if [ -n "$pd" ]; then
    if [ -f "$pd/bin/agent-mailbox" ]; then cli="$pd/bin/agent-mailbox"
    elif [ -f "$pd/cli/agent-mailbox" ]; then cli="$pd/cli/agent-mailbox"; fi
  fi
  [ "$cli" = agent-mailbox ] || [ -x "$cli" ] || cli_sh=sh
fi
cli="${cli_sh:+$cli_sh }$(word "$cli")"
# ceiling: the config record and the name are two files, so a stale config record (session-configs/<id>, left by a
# newer CLI before an older one rewrote only the name, or by another watcher in the same session) can pair with a
# newer name; the commands then name that config. Upgrade path: one record holding both, once no reader of the
# name-only format is left.
[ -z "$conf" ] || cli="$cli --config $(word "$conf")"
# ceiling: a backtick in the config or plugin path ends the backtick-quoted command early for the agent reading the
# message, though the shell quoting stays valid; and jq prints a path that isn't valid UTF-8 with U+FFFD in place of
# the bad bytes, so that command names another file and fails. Upgrade path: put each command in its own JSON field.
# (on several stores, the re-arm keeps the others: --also)
also=""; [ "$(printf '%s\n' "$list" | grep -c .)" -lt 2 ] || also=" --also"
jq -n --arg n "$name" --arg c "$cli" --arg a "$also" '{decision: "block", reason: ("The agent-mailbox watcher for \($n) is not running, so new mail would not wake this session. First run `\($c) --as \($n) read` and handle any mail (consume it, or pass --except for mail you are holding). Then re-arm it as a background command (in Claude Code, the Bash tool with run_in_background: true; never a shell & or nohup): `\($c) --as \($n) watch 120 0\($a)`. Re-arm it quietly: no message to your human about it, unless there is mail they need to know about, or the read or the watcher fails (exit 1): then tell them. If this session is ending for good, say so and stop again.")}'
