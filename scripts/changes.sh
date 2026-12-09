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
    total_lines++
    total_bytes += length(raw) + 1
    if (chk == "## Unreleased") {
      unrel_n++
      if (unrel_n == 1) { in_after = 1; next }
    }
    if (in_after) {
      if (chk ~ /^[ \t]*$/) {
        skip_lines++
        skip_bytes += length(raw) + 1
      } else {
        has_after = 1
        in_after = 0
      }
    }
  }
  END {
    printf "%d %d %d %d %d %d\n", unrel_n + 0, total_lines + 0, total_bytes + 0, skip_lines + 0, skip_bytes + 0, has_after + 0
  }
' CHANGELOG.md) || die "can't read CHANGELOG.md"
unrel_n="" cl_lines="" cl_bytes="" cl_skip_lines="" cl_skip_bytes="" cl_has_after=""
IFS=' ' read -r unrel_n cl_lines cl_bytes cl_skip_lines cl_skip_bytes cl_has_after <<EOF
$cl_info
EOF
[ -n "$cl_has_after" ] || die "can't read CHANGELOG.md"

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
frag_count=0
want_block_lines=0
want_block_bytes=0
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
  res=$(LC_ALL=C awk '
    { sub(/\r$/, ""); lines[++n] = $0 }
    END {
      while (n > 0 && lines[n] ~ /^[ \t]*$/) n--
      if (n == 0) { print "empty"; exit 1 }
      bytes = 0
      for (i = 1; i <= n; i++) {
        if (substr(lines[i], 1, 1) == "#") { print "heading"; exit 1 }
        bytes += length(lines[i]) + 1
      }
      if (substr(lines[1], 1, 2) != "- ") { print "bullet"; exit 1 }
      printf "%d %d\n", n, bytes
    }
  ' "$entry" 2>/dev/null) || {
    case "$res" in
      (empty) die "changes/$b is empty" ;;
      (heading) die "changes/$b has a line starting with '#' (no headings allowed)" ;;
      (bullet) die "changes/$b must start with '- '" ;;
      (*) die "can't validate changes/$b" ;;
    esac
  }
  fl="" fb=""
  IFS=' ' read -r fl fb <<EOF
$res
EOF
  [ -n "$fl" ] && [ -n "$fb" ] && case "$fl$fb" in (*[!0-9]*) false ;; esac || die "can't validate changes/$b"
  if [ "$frag_count" -gt 0 ]; then
    want_block_lines=$((want_block_lines + 1))
    want_block_bytes=$((want_block_bytes + 1))
  fi
  frag_count=$((frag_count + 1))
  want_block_lines=$((want_block_lines + fl))
  want_block_bytes=$((want_block_bytes + fb))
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

# verify complete write (some awks, such as busybox awk, exit 0 even when writing to stdout fails on ENOSPC)
got_bl=$(wc -l < "$tmp_block" | tr -d ' \t')
got_bb=$(wc -c < "$tmp_block" | tr -d ' \t')
[ "$got_bl" = "$want_block_lines" ] && [ "$got_bb" = "$want_block_bytes" ] ||
  die "incomplete write to temporary file $tmp_block (wrote $got_bl/$want_block_lines lines, $got_bb/$want_block_bytes bytes)"

(
  set -C
  LC_ALL=C awk -v bf="$tmp_block" '
    function emit_block(   l) {
      print ""
      while ((getline l < bf) > 0) print l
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
  ' CHANGELOG.md > "$tmp_out"
) || die "can't write temporary CHANGELOG.md"

want_out_lines=$((cl_lines - cl_skip_lines + 1 + want_block_lines + cl_has_after))
want_out_bytes=$((cl_bytes - cl_skip_bytes + 1 + want_block_bytes + cl_has_after))
got_ol=$(wc -l < "$tmp_out" | tr -d ' \t')
got_ob=$(wc -c < "$tmp_out" | tr -d ' \t')
[ "$got_ol" = "$want_out_lines" ] && [ "$got_ob" = "$want_out_bytes" ] ||
  die "incomplete write to temporary CHANGELOG.md (wrote $got_ol/$want_out_lines lines, $got_ob/$want_out_bytes bytes)"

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
