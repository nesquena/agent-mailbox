#!/bin/sh
# install.sh [--prefix <dir>]: put `agent-mailbox` on your PATH by linking <prefix>/bin/agent-mailbox to this
# checkout's bin/agent-mailbox (default prefix: ~/.local). Re-run it any time; it only replaces its own link.
# It doesn't touch your shell profile; it tells you if <prefix>/bin isn't on PATH. Uninstall: remove the link.
set -u
# shell options a caller can export (SHELLOPTS, BASHOPTS) are reset: this script relies on the defaults. Those every
# POSIX shell has are cleared at once; the others only where this shell has them, tried in a subshell first (an option
# a shell doesn't know ends it)
set +e +f +C +m
(set +o pipefail) 2>/dev/null && set +o pipefail
(set +o keyword) 2>/dev/null && set +o keyword
(shopt -u failglob) 2>/dev/null && shopt -u failglob nullglob dotglob nocaseglob 2>/dev/null
LC_ALL=C; export LC_ALL
NL='
'
usage() { printf 'usage: install.sh [--prefix <dir>]\n'; }
if [ $# -eq 0 ]; then
  [ -n "${HOME+x}" ] || { printf 'install.sh: HOME is not set (pass --prefix <dir>)\n' >&2; exit 1; }
  [ -n "$HOME" ] || { printf 'install.sh: HOME is empty (pass --prefix <dir>)\n' >&2; exit 1; }
  case "$HOME" in (*"$NL"*) printf 'install.sh: HOME cannot contain a newline\n' >&2; exit 1 ;; esac
  home=$HOME
  while [ "$home" != / ] && [ "${home%/}" != "$home" ]; do home=${home%/}; done
  prefix="${home%/}/.local"
elif [ $# -eq 1 ] && { [ "$1" = -h ] || [ "$1" = --help ]; }; then
  usage
  exit 0
elif [ $# -eq 2 ] && [ "$1" = --prefix ]; then
  prefix=$2
  case "$prefix" in
    ('') printf 'install.sh: --prefix needs a non-empty directory\n' >&2; exit 2 ;;
    (*"$NL"*) printf 'install.sh: --prefix cannot contain a newline\n' >&2; exit 2 ;;
  esac
else
  usage >&2
  exit 2
fi
while [ "$prefix" != / ] && [ "${prefix%/}" != "$prefix" ]; do prefix=${prefix%/}; done
# (a path that can't be read back comes back empty from some shells' pwd: refuse it rather than link /bin/agent-mailbox)
here=$(CDPATH= cd -P -- "$(dirname -- "$0")" && pwd -P) && [ -n "$here" ] ||
  { printf "install.sh: can't read back the path of %s: run it from a folder whose path can be read\n" "$(dirname -- "$0")" >&2; exit 1; }
src="${here%/}/bin/agent-mailbox"
[ -f "$src" ] || { printf 'install.sh: %s not found\n' "$src" >&2; exit 1; }
bindir="${prefix%/}/bin"
dest="$bindir/agent-mailbox"
if [ -e "$dest" ] && [ ! -L "$dest" ]; then
  printf "install.sh: %s exists and isn't a link; leaving it alone\n" "$dest" >&2
  exit 1
fi
if [ -L "$dest" ] && [ -d "$dest" ]; then
  printf "install.sh: %s is a symlink to a directory; leaving it alone\n" "$dest" >&2
  exit 1
fi
mkdir -p -- "$bindir" || exit 1
tmp="$bindir/.agent-mailbox.tmp.$$"
rm -f -- "$tmp" || exit 1
{ [ ! -e "$tmp" ] && [ ! -L "$tmp" ]; } || { printf "install.sh: can't clear temporary path %s\n" "$tmp" >&2; exit 1; }
# (no `--` here: a POSIX getopt, as on macOS, stops at the mode and would take `--` as a file; src is absolute)
[ -x "$src" ] || chmod +x "$src" || { printf "install.sh: can't make %s executable\n" "$src" >&2; exit 1; }
# clean up the temporary link if a signal stops the install before mv finishes
tmp_armed=1
cleanup() { [ -z "$tmp_armed" ] || rm -f -- "$tmp" 2>/dev/null; }
trap 'trap "" INT TERM HUP; cleanup; tmp_armed=""; exit 130' INT TERM HUP
trap 'cleanup' EXIT
ln -s -- "$src" "$tmp" || { rm -f -- "$tmp"; tmp_armed=""; exit 1; }
mv -f -- "$tmp" "$dest" || { rm -f -- "$tmp"; tmp_armed=""; exit 1; }
tmp_armed=""
printf 'linked %s -> %s\n' "$dest" "$src"
case ":${PATH:-}:" in (*":$bindir:"*) ;; (*) printf "note: %s isn't on your PATH; add it to use 'agent-mailbox' directly\n" "$bindir" ;; esac
# the same probe as the CLI's have_ssh: an ssh-keygen without -Y (before OpenSSH 8.1) can't sign or verify either
command -v ssh-keygen >/dev/null 2>&1 && ssh-keygen -Y 2>&1 | grep -Eq 'ssh-keygen -Y (sign|verify)' ||
  printf "note: ssh-keygen -Y (OpenSSH 8.1+) isn't available, so this machine can't sign mail or verify signed mail\n"
