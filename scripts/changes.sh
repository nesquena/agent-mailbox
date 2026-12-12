#!/bin/sh
# scripts/changes.sh [--check]: fold changes/<PR number>.md fragments into CHANGELOG.md under "## Unreleased",
# highest PR number first, then remove the folded fragments. With --check, validate the fragments and print what would
# be folded without writing anything (a missing or repeated Unreleased heading is reported, not refused). A fold
# refuses without changing CHANGELOG.md or changes/ on any error.
set -u
# shell options a caller can export (SHELLOPTS, BASHOPTS) are reset: this script relies on the defaults. Those every
# POSIX shell has are cleared at once; the others only where this shell has them, tried in a subshell first (an option
# a shell doesn't know ends it)
set +e +f +C +m
(set +o pipefail) 2>/dev/null && set +o pipefail
(set +o keyword) 2>/dev/null && set +o keyword
(shopt -u failglob) 2>/dev/null && shopt -u failglob nullglob dotglob nocaseglob 2>/dev/null

die() { printf 'changes.sh: %s\n' "$*" >&2; exit 1; }

check=0
if [ $# -eq 1 ] && [ "$1" = --check ]; then
  check=1
elif [ $# -ne 0 ]; then
  printf 'usage: scripts/changes.sh [--check]\n' >&2
  exit 2
fi

[ -f CHANGELOG.md ] && [ ! -L CHANGELOG.md ] && [ -r CHANGELOG.md ] || die "can't read CHANGELOG.md"
cl_info=$(LC_ALL=C awk '
  {
    raw = $0
    chk = raw; sub(/\r$/, "", chk)
    if (chk == "## Unreleased") {
      n++
      if (!done) {
        lines += 2; bytes += length(raw) + 2
        done = 1; skip_blank = 1; next
      }
    }
    if (skip_blank) {
      if (chk ~ /^[ \t]*$/) next
      lines++; bytes++
      skip_blank = 0
    }
    lines++; bytes += length(raw) + 1
  }
  END { print n + 0, lines + 0, bytes + 0 }
' CHANGELOG.md) || die "can't read CHANGELOG.md"
IFS=' ' read -r unrel_n cl_lines cl_bytes <<EOF
$cl_info
EOF
heading_problem=""
if [ "$unrel_n" -eq 0 ]; then
  heading_problem="CHANGELOG.md has no '## Unreleased' heading (add one, followed by a blank line, above the newest release's heading)"
elif [ "$unrel_n" -ne 1 ]; then
  heading_problem="CHANGELOG.md has $unrel_n '## Unreleased' headings (expected 1)"
fi

no_fragments() {
  printf 'changes.sh: no changelog fragments to fold\n'
  [ "$check" -eq 0 ] || [ -z "$heading_problem" ] || printf 'changes.sh: before folding: %s\n' "$heading_problem"
  exit 0
}

if [ ! -e changes ] && [ ! -L changes ]; then
  no_fragments
fi
[ -d changes ] && [ ! -L changes ] || die "changes is not a directory"

# scan every entry in changes/ (dotfiles and subdirectories included), by name, so that a name with a newline in it is
# one entry (and refused)
[ -r changes ] && [ -x changes ] || die "can't read changes/"
list=""
want_bl=0
want_bb=0
frag_n=0
for entry in changes/* changes/.[!.]* changes/..?*; do
  [ -e "$entry" ] || [ -L "$entry" ] || continue
  b=${entry#changes/}
  [ "$b" != README.md ] || continue
  [ -f "$entry" ] && [ ! -L "$entry" ] || die "unexpected entry in changes/: $b (expected a regular file named <PR number>.md)"
  case "$b" in
    (*.md)
      num=${b%.md}
      case "$num" in (''|*[!0-9]*) die "unexpected file in changes/: $b (expected <PR number>.md)" ;; esac ;;
    (*) die "unexpected file in changes/: $b (expected <PR number>.md)" ;;
  esac
  [ -r "$entry" ] || die "can't read changes/$b"
  # validate content (normalize CRLF and missing trailing newline; refuse empty, heading line starting with '#', or not starting with '- ')
  why=$(LC_ALL=C awk '
    { sub(/\r$/, ""); lines[++n] = $0 }
    END {
      while (n > 0 && lines[n] ~ /^[ \t]*$/) n--
      if (n == 0) { print "empty"; exit 1 }
      b = 0
      for (i = 1; i <= n; i++) {
        if (substr(lines[i], 1, 1) == "#") { print "heading"; exit 1 }
        b += length(lines[i]) + 1
      }
      if (substr(lines[1], 1, 2) != "- ") { print "bullet"; exit 1 }
      print n, b
    }
  ' "$entry" 2>/dev/null) || {
    case "$why" in
      (empty) die "changes/$b is empty" ;;
      (heading) die "changes/$b has a line starting with '#' (no headings allowed)" ;;
      (bullet) die "changes/$b must start with '- '" ;;
      (*) die "can't validate changes/$b" ;;
    esac
  }
  IFS=' ' read -r fl fb <<EOF
$why
EOF
  want_bl=$((want_bl + fl))
  want_bb=$((want_bb + fb))
  frag_n=$((frag_n + 1))
  list="${list:+$list
}$num $b"
done

if [ -z "$list" ]; then
  no_fragments
fi

ordered=$(printf '%s\n' "$list" | LC_ALL=C sort -t ' ' -k1,1nr -k2,2 | awk '{ print $2 }')

if [ "$check" -eq 1 ]; then
  printf 'changes.sh: would fold into CHANGELOG.md (highest PR number first):\n'
  printf '%s\n' "$ordered" | while IFS= read -r b; do
    [ -n "$b" ] || continue
    printf '  changes/%s\n' "$b"
  done
  [ -z "$heading_problem" ] || printf 'changes.sh: before folding: %s\n' "$heading_problem"
  exit 0
fi

[ -z "$heading_problem" ] || die "$heading_problem"

tmp_block="./.changes-block.tmp.$$"
tmp_out="./.CHANGELOG.md.tmp.$$"
trap 'rm -f "$tmp_block" "$tmp_out"' EXIT
trap 'exit 130' INT TERM HUP

rm -f "$tmp_block" "$tmp_out"
# assemble normalized fragments separated by exactly one blank line
(
  set -C
  : > "$tmp_block"
) || die "can't create temporary file $tmp_block"
first=1
while IFS= read -r b; do
  [ -n "$b" ] || continue
  [ "$first" -eq 1 ] || printf '\n' >> "$tmp_block" || die "can't write temporary file"
  first=0
  LC_ALL=C awk '
    { sub(/\r$/, ""); lines[++n] = $0 }
    END {
      while (n > 0 && lines[n] ~ /^[ \t]*$/) n--
      for (i = 1; i <= n; i++) print lines[i]
    }
  ' "changes/$b" >> "$tmp_block" || die "can't read changes/$b"
done <<EOF
$ordered
EOF
want_bl=$((want_bl + frag_n - 1))
want_bb=$((want_bb + frag_n - 1))
got_bl=$(LC_ALL=C wc -l < "$tmp_block" | tr -d ' \t')
got_bb=$(LC_ALL=C wc -c < "$tmp_block" | tr -d ' \t')
[ "$got_bl" = "$want_bl" ] && [ "$got_bb" = "$want_bb" ] || die "incomplete write to temporary file $tmp_block"

(
  set -C
  LC_ALL=C awk -v bf="$tmp_block" '
    function emit_block(   l, r) {
      print ""
      while ((r = (getline l < bf)) > 0) print l
      if (r < 0) exit 2
      close(bf)
    }
    {
      raw = $0
      chk = raw; sub(/\r$/, "", chk)
      if (!done && chk == "## Unreleased") {
        print raw
        emit_block()
        done = 1
        skip_blank = 1
        next
      }
      if (skip_blank) {
        if (chk ~ /^[ \t]*$/) next
        print ""
        skip_blank = 0
      }
      print raw
    }
    END { if (!done) exit 3 }
  ' CHANGELOG.md > "$tmp_out"
) || die "can't write temporary CHANGELOG.md"
want_ol=$((cl_lines + want_bl))
want_ob=$((cl_bytes + want_bb))
got_ol=$(LC_ALL=C wc -l < "$tmp_out" | tr -d ' \t')
got_ob=$(LC_ALL=C wc -c < "$tmp_out" | tr -d ' \t')
[ "$got_ol" = "$want_ol" ] && [ "$got_ob" = "$want_ob" ] || die "incomplete write to temporary CHANGELOG.md"

mv -f "$tmp_out" CHANGELOG.md || die "can't replace CHANGELOG.md"
rm -f "$tmp_block"

count=0
left=""
while IFS= read -r b; do
  [ -n "$b" ] || continue
  if rm -f "changes/$b"; then
    count=$((count + 1))
  else
    left="$left changes/$b"
  fi
done <<EOF
$ordered
EOF
[ -z "$left" ] ||
  die "folded every fragment into CHANGELOG.md, but couldn't remove:$left. Remove them by hand; don't run changes.sh again, or they're folded twice"

printf 'changes.sh: folded %s fragment(s) into CHANGELOG.md\n' "$count"
