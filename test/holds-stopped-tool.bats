#!/usr/bin/env bats
# test/holds-stopped-tool.bats: a tool that's killed partway never makes `holds` pass over a hold.
# Run with bats-core: `bats test/holds-stopped-tool.bats` (also picked up by `test/run.sh`'s bats section).

load helpers

setup_file() {
  export T SSH=""; T=$(workdir); STORE="$T/store"
  ssh-keygen -Y 2>&1 | grep -Eq 'ssh-keygen -Y (sign|verify)' || return 0
  SSH=1
  local a; for a in reader rel hld; do
    mkdir "$T/$a"; ssh-keygen -q -t ed25519 -N '' -C "$a" -f "$T/$a/key"
    as "$a" setup --store "$STORE" --adapter dir --name "$a"
  done
  as reader init --require-signatures
  for a in reader rel hld; do as "$a" register --kind test --about "$a"; done
  echo hello > "$T/msg.md"
  as rel send reader rel "$T/msg.md" --release "o/r#1 v1"
  as hld send reader hld "$T/msg.md" --hold "o/r#1 v1"
}

as() { local a=$1; shift; HOME="$T/$a" AGENT_MAILBOX_KEY="$T/$a/key" "$SH" "$CLI" "$@"; }

# killed_at_each_call <tool> [cut]: run holds with that tool killed at its first call, then its second, and so on: as it
# starts, or with cut, once half of its output is out. The reader's state is cleared each time, so it has seen no sender
killed_at_each_call() {
  [ -n "$SSH" ] || skip "needs ssh-keygen -Y (OpenSSH 8.1+)"
  expect 5 'o/r#1 is held by hld at v1' as reader holds "o/r#1" --version v1
  local bin="$T/bin-$1$2" log="$T/$1$2.log" out="$T/$1$2.out" n=0 rc; mkdir "$bin"
  export TOOL_REAL TOOL_CUT="$2"; TOOL_REAL=$(command -v "$1")
  cat > "$bin/$1" <<'TOOL'
#!/bin/sh
echo x >> "$TOOL_LOG"
[ "$(wc -l < "$TOOL_LOG")" -eq "$TOOL_N" ] || exec "$TOOL_REAL" "$@"
[ -z "$TOOL_CUT" ] || { "$TOOL_REAL" "$@" > "$TOOL_LOG.all"; head -c "$(($(wc -c < "$TOOL_LOG.all") / 2))" "$TOOL_LOG.all"; }
kill -9 $$
TOOL
  chmod +x "$bin/$1"
  while n=$((n + 1)); do
    : > "$log"; rm -rf "$T/reader/.local/state/agent-mailbox"; rc=0
    TOOL_LOG="$log" TOOL_N="$n" PATH="$bin:$PATH" as reader holds "o/r#1" --version v1 > "$out" 2>&1 || rc=$?
    [ "$rc" -ne 0 ] || { printf 'call %s of %s killed, and holds passed:\n%s\n' "$n" "$1" "$(cat "$out")" >&2; return 1; }
    [ "$(wc -l < "$log")" -ge "$n" ] || break
  done
  [ "$n" -gt 2 ]
}

@test "holds never passes a held item when tr is killed" { killed_at_each_call tr; }
@test "holds never passes a held item when awk is killed" { killed_at_each_call awk; }
@test "holds never passes a held item when awk is killed partway through its output" { killed_at_each_call awk cut; }
@test "holds never passes a held item when grep is killed" { killed_at_each_call grep; }
@test "holds never passes a held item when ssh-keygen is killed" { killed_at_each_call ssh-keygen; }

@test "holds passes a released item, and says so once" {
  [ -n "$SSH" ] || skip "needs ssh-keygen -Y (OpenSSH 8.1+)"
  as rel send reader rel2 "$T/msg.md" --release "o/r#2 v1"
  expect 0 'o/r#2 released by rel at v1 .*verified' as reader holds "o/r#2" --version v1
  [ "$(printf '%s\n' "$output" | grep -c 'released by rel')" -eq 1 ]
}

@test "holds never passes a held item when its shell can't open another file" {
  [ -n "$SSH" ] || skip "needs ssh-keygen -Y (OpenSSH 8.1+)"
  command -v prlimit >/dev/null || skip "needs prlimit"
  # ls runs last before the records are read: from there on, the shell running the CLI can open nothing (in bash, a
  # $(...) it can't make a pipe for gives nothing, and 0)
  mkdir "$T/bin-ls"
  printf '#!/bin/sh\nprlimit --pid "$(cat "%s")" --nofile=3:3 && : > "%s"\nexec "%s" "$@"\n' "$T/cli.pid" "$T/limited" "$(command -v ls)" > "$T/bin-ls/ls"
  chmod +x "$T/bin-ls/ls"
  run env PATH="$T/bin-ls:$PATH" HOME="$T/reader" AGENT_MAILBOX_KEY="$T/reader/key" sh -c 'echo $$ > "$1"; shift; exec "$@"' sh \
    "$T/cli.pid" "$SH" "$CLI" holds "o/r#1" --version v1
  [ -e "$T/limited" ] || skip "can't lower another process's limit here"
  # (5 would mean that it read the records, so the limit came too late to test anything)
  case $status in (0|5) printf 'exit %s:\n%s\n' "$status" "$output" >&2; return 1 ;; esac
}

# mail_between_looks <topic> <send option> <value>: run holds on o/r#3, which rel released at v1, with that mail from hld
# arriving during the first look, after it has listed the records (at its first rm in its temp folder)
mail_between_looks() {
  local bin="$T/bin-rm-$1"; mkdir "$bin"
  cat > "$bin/rm" <<TOOL
#!/bin/sh
"$(command -v rm)" "\$@" || exit
case "\$*" in (*tmp.holds.*) ;; (*) exit 0 ;; esac
[ ! -e "$bin/sent" ] || exit 0
: > "$bin/sent"
PATH="$PATH" HOME="$T/hld" AGENT_MAILBOX_KEY="$T/hld/key" "$SH" "$CLI" send reader "$1" "$T/msg.md" "$2" "$3" >/dev/null 2>&1
TOOL
  chmod +x "$bin/rm"
  PATH="$bin:$PATH" as reader holds "o/r#3" --version v1
}

@test "holds goes by the second look when it finds a hold, and stops when the looks don't agree" {
  [ -n "$SSH" ] || skip "needs ssh-keygen -Y (OpenSSH 8.1+)"
  as rel send reader rel3 "$T/msg.md" --release "o/r#3 v1"
  expect 1 "didn't agree .*run holds again" mail_between_looks hld3a --release "o/r#3 v1"
  expect 5 'o/r#3 is held by hld at v1' mail_between_looks hld3b --hold "o/r#3 v1"
}
