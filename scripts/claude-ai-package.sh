#!/bin/sh
# scripts/claude-ai-package.sh <git ref> <out dir>: build the claude.ai ("My Uploads") plugin zip
# (agent-mailbox-<VERSION>-claude-ai.zip) from a git commit, with bin/ renamed to cli/ and test/, .github/, scripts/,
# changes/ and install.sh excluded. Prints "<sha256>  <path>".
set -u
# shell options a caller can export (SHELLOPTS, BASHOPTS) are reset: this script relies on the defaults. Those every
# POSIX shell has are cleared at once; the others only where this shell has them, tried in a subshell first (an option
# a shell doesn't know ends it)
set +e +f +C +m
(set +o pipefail) 2>/dev/null && set +o pipefail
(set +o keyword) 2>/dev/null && set +o keyword
(shopt -u failglob) 2>/dev/null && shopt -u failglob nullglob dotglob nocaseglob 2>/dev/null

die() { printf 'claude-ai-package.sh: %s\n' "$*" >&2; exit 1; }

[ $# -eq 2 ] && [ -n "$1" ] && [ -n "$2" ] || { printf 'usage: scripts/claude-ai-package.sh <git ref> <out dir>\n' >&2; exit 2; }
ref=$1 out=$2
case "$ref" in (-*) die "ref must not start with '-': $ref" ;; esac

command -v git >/dev/null 2>&1 || die "git is required but not installed"
command -v zip >/dev/null 2>&1 || die "zip is required but not installed"
command -v unzip >/dev/null 2>&1 || die "unzip is required but not installed"
command -v tar >/dev/null 2>&1 || die "tar is required but not installed"
command -v sha256sum >/dev/null 2>&1 || command -v shasum >/dev/null 2>&1 ||
  die "sha256sum or shasum is required but neither is installed"

repo=$(CDPATH= cd -P -- "$(dirname "$0")/.." && pwd -P) && [ -n "$repo" ] ||
  die "can't read back the repository path from $(dirname "$0")"

# never inherit a caller's GIT_DIR / GIT_WORK_TREE
# shellcheck disable=SC2046
unset $(git rev-parse --local-env-vars 2>/dev/null)
# nor tar's, zip's or unzip's default options, nor the repository's replace refs
unset TAR_OPTIONS ZIPOPT ZIP UNZIP UNZIPOPT
GIT_NO_REPLACE_OBJECTS=1; export GIT_NO_REPLACE_OBJECTS

commit=$(git -C "$repo" rev-parse --verify "${ref}^{commit}" 2>/dev/null) ||
  die "can't resolve commit for '$ref'"

# a commit from before this script has hooks that only look for bin/, so its zip would never wake
git -C "$repo" cat-file -e "$commit:scripts/claude-ai-package.sh" 2>/dev/null ||
  die "$commit predates the claude.ai package: build from a commit that has scripts/claude-ai-package.sh"

ver=$(git -C "$repo" show "$commit:bin/agent-mailbox" 2>/dev/null |
  sed -n 's/^VERSION=\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)$/\1/p' | head -n 1)
[ -n "$ver" ] || die "can't read VERSION from $commit:bin/agent-mailbox"

mkdir -p -- "$out" || die "can't create output folder: $out"
out_abs=$(CDPATH= cd -P -- "$out" && pwd -P) && [ -n "$out_abs" ] ||
  die "can't resolve output folder: $out"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/agent-mailbox-claude-ai.XXXXXX") && [ -n "$tmp" ] && [ -d "$tmp" ] ||
  die "can't create temporary folder under ${TMPDIR:-/tmp}"
tmp=$(CDPATH= cd -P -- "$tmp" && pwd -P) && [ -n "$tmp" ] || die "can't resolve temporary folder"
trap 'rm -rf "$tmp"' EXIT
trap 'exit 130' INT TERM HUP

# the builder's line-end settings don't apply (the check below refuses any other change to the files)
git -c core.autocrlf=false -c core.eol=lf -C "$repo" archive --format=tar -o "$tmp/tree.tar" "${commit}^{commit}" ||
  die "git archive failed for $commit"
mkdir -p "$tmp/stage" || die "can't create staging folder"
tar -xf "$tmp/tree.tar" -C "$tmp/stage" || die "tar extract failed"

[ -d "$tmp/stage/bin" ] || die "archived commit $commit has no top-level bin/ folder"
[ ! -e "$tmp/stage/cli" ] || die "archived commit $commit already has a top-level cli/ folder"
mv "$tmp/stage/bin" "$tmp/stage/cli" || die "can't rename bin/ to cli/"

# keep .claude-plugin/, cli/, hooks/, skills/, adapters/, docs/, top-level docs and LICENSE; drop tests, CI, build
# helpers and changelog fragments
rm -rf "$tmp/stage/test" "$tmp/stage/.github" "$tmp/stage/scripts" "$tmp/stage/changes" "$tmp/stage/install.sh"

zip_name="agent-mailbox-$ver-claude-ai.zip"
zip_tmp="$tmp/$zip_name"
out_zip="${out_abs%/}/$zip_name"

(cd "$tmp/stage" && zip -q -r "$zip_tmp" .) || die "zip failed"

# the zip must hold exactly the commit's files, byte for byte (bin/ as cli/, without what's dropped above), so that
# common builder settings (a git attribute such as eol=crlf or export-ignore, a tar or zip setting) fail the build
# rather than ship. Links and submodules are refused
# ceiling: the check runs the builder's own tools, so a setup that changes them (a wrapper on PATH, an exported shell
# function) isn't caught, and file modes aren't compared; releases are built on a clean runner
gd=$(git -C "$repo" rev-parse --absolute-git-dir) && [ -n "$gd" ] || die "can't find the git folder of $repo"
git -c core.quotePath=false -C "$repo" ls-tree -r "$commit" > "$tmp/tree.txt" || die "git ls-tree failed for $commit"
awk -F '\t' '{ split($1, m, " ") }
  $2 ~ /^(test|\.github|scripts|changes)\// || $2 == "install.sh" { next }
  m[1] != "100644" && m[1] != "100755" { bad = 1 }
  { p = $2; sub(/^bin\//, "cli/", p); print p " " m[3] }
  END { exit bad }' "$tmp/tree.txt" > "$tmp/want.raw" || die "$commit has a link or submodule, which the zip can't hold"
mkdir "$tmp/check" && (cd "$tmp/check" && unzip -q "$zip_tmp") || die "can't unzip the built zip to check it"
(cd "$tmp/check" && find . ! -type d -print) | sed 's|^\./||' > "$tmp/have.names" &&
  (cd "$tmp/check" && git --git-dir="$gd" hash-object --no-filters --stdin-paths) < "$tmp/have.names" > "$tmp/have.sha" &&
  paste -d ' ' "$tmp/have.names" "$tmp/have.sha" | LC_ALL=C sort > "$tmp/have.txt" &&
  LC_ALL=C sort "$tmp/want.raw" > "$tmp/want.txt" || die "can't check the built zip"
cmp -s "$tmp/want.txt" "$tmp/have.txt" ||
  die "the zip doesn't match the files of $commit (first difference: $(LC_ALL=C comm -3 "$tmp/want.txt" "$tmp/have.txt" |
    head -n 1 | tr -d '\t' | cut -d ' ' -f 1)): a git attribute or a tar or zip setting changed them; build from a clone without it"
mv -f -- "$zip_tmp" "$out_zip" || die "can't move zip to $out_zip"

sum=$(if command -v sha256sum >/dev/null 2>&1; then sha256sum < "$out_zip"; else shasum -a 256 < "$out_zip"; fi | awk '{ print $1 }')
case "$sum" in (*[!0-9a-fA-F]*|'') sum="" ;; esac
[ "${#sum}" -eq 64 ] || die "can't compute sha256 for $out_zip"

printf '%s  %s\n' "$sum" "$out_zip"
