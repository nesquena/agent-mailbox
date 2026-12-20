#!/usr/bin/env bats
# test/zombie-lock.bats: unreaped zombie processes are not treated as live lock holders or live watchers.
# Run with bats-core: `bats test/zombie-lock.bats` (also picked up by `test/run.sh`'s bats section).

load helpers

setup_file() {
  export BATS_NO_PARALLELIZE_WITHIN_FILE=true
  T=$(workdir)
  STORE="$T/store.git"
  HOME_A="$T/home-a"
  mkdir -p "$HOME_A"
  git init -q --bare -b main "$STORE"
  HOME="$HOME_A" "$SH" "$CLI" setup --store "$STORE" --name alice >/dev/null
  HOME="$HOME_A" "$SH" "$CLI" init >/dev/null
  HOME="$HOME_A" "$SH" "$CLI" register --kind test --about a --no-key >/dev/null
  LOCK_DIR=$(ls -d "$HOME_A/.local/state/agent-mailbox/locks/"*-alice)
  LOCK_FILE="$LOCK_DIR/lock"
  HOST=$(uname -n 2>/dev/null | tr -cd 'A-Za-z0-9._-')
  HOST=${HOST:-unknown}
  export T STORE HOME_A LOCK_DIR LOCK_FILE HOST
}

setup() {
  PARENT_PID=""
}

teardown() {
  rm -f "$LOCK_FILE"
  if [ -n "${PARENT_PID:-}" ]; then
    kill "$PARENT_PID" 2>/dev/null || true
    wait "$PARENT_PID" 2>/dev/null || true
    PARENT_PID=""
  fi
}

ad_started_of() {
  BRANCH=main "$SH" -c '. "$1"; ad_started "$2"' x "$ROOTDIR/adapters/git.sh" "$1"
}

spawn_zombie() {
  local pf="$T/zpid.$$"
  rm -f "$pf"
  sh -c '(sleep 0.2) & echo $!; exec sleep 30' >"$pf" 3>&- &
  PARENT_PID=$!
  local i=0
  while [ $i -lt 50 ] && [ ! -s "$pf" ]; do sleep 0.1; i=$((i + 1)); done
  ZP=$(cat "$pf")
  rm -f "$pf"
  i=0
  while [ $i -lt 50 ]; do
    if [ -r "/proc/$ZP/stat" ]; then
      local st
      st=$(cat "/proc/$ZP/stat" 2>/dev/null || true)
      st=${st##*') '}
      case "$st" in (Z*) return 0 ;; esac
    else
      case "$(ps -o stat= -p "$ZP" 2>/dev/null | tr -d ' ')" in (Z*) return 0 ;; esac
    fi
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

@test "ad_lock breaks a lock held by an unreaped zombie at once" {
  spawn_zombie
  local zs t0 elapsed
  zs=$(ad_started_of "$ZP")
  printf '%s %s %s %s\n' "$ZP" "$(date +%s)" "$HOST" "$zs" > "$LOCK_FILE"
  t0=$(date +%s)
  expect 3 'no mail for alice' env HOME="$HOME_A" AGENT_MAILBOX_LOCK_WAIT=8 "$SH" "$CLI" list
  elapsed=$(( $(date +%s) - t0 ))
  [ "$elapsed" -lt 6 ]
  [ ! -e "$LOCK_FILE" ]
}

@test "ad_lock still waits on a genuinely live lock holder" {
  sleep 30 3>&- &
  PARENT_PID=$!
  local ls_t
  ls_t=$(ad_started_of "$PARENT_PID")
  printf '%s %s %s %s\n' "$PARENT_PID" "$(date +%s)" "$HOST" "$ls_t" > "$LOCK_FILE"
  expect 1 "pid $PARENT_PID\\) has been working in this name's copy of the store" \
    env HOME="$HOME_A" AGENT_MAILBOX_LOCK_WAIT=2 "$SH" "$CLI" list
}

@test "doctor and watch do not treat an unreaped zombie pid file as a live watcher" {
  spawn_zombie
  local st_dir="$HOME_A/.local/state/agent-mailbox"
  local store_id
  store_id=$(printf '%s' "$STORE|mailbox|main" | (sha256sum 2>/dev/null || shasum -a 256) | cut -c1-16)
  local zs
  zs=$(ad_started_of "$ZP")
  mkdir -p "$st_dir/run"
  printf '%s %s %s %s\n' "$ZP" alice "$store_id" "$zs" > "$st_dir/run/alice@$store_id.pid"
  printf '%s %s %s %s\n' "$ZP" alice "$store_id" "$zs" > "$st_dir/run/alice.pid"
  expect 0 'info no watcher for alice is running on this store' env HOME="$HOME_A" "$SH" "$CLI" doctor
  expect 2 'no mail for alice' env HOME="$HOME_A" "$SH" "$CLI" watch 1 1
  if printf '%s\n' "$output" | grep -q 'another watcher for alice is running'; then
    printf 'watch unexpectedly warned about zombie pid:\n%s\n' "$output" >&2
    return 1
  fi
  rm -f "$st_dir/run/alice@$store_id.pid" "$st_dir/run/alice.pid"
}

@test "ps fallback in ad_live, proc_live, watch-guard live, and rewake live rejects leading-space Z states and keeps S+" {
  local shims="$T/ps-shims"
  mkdir -p "$shims"
  cat > "$shims/ps" <<'EOF'
#!/bin/sh
printf '%s\n' "${FAKE_PS_STAT:-}"
exit "${FAKE_PS_RC:-0}"
EOF
  chmod +x "$shims/ps"
  # Rewrite /proc/$1/stat in each extracted function so the ps fallback runs deterministically on Linux too.
  for spec in \
    "adapters/git.sh:ad_live" \
    "bin/agent-mailbox:proc_live" \
    "hooks/claude-watch-guard.sh:live" \
    "hooks/claude-rewake.sh:live"
  do
    local file=${spec%%:*} fn=${spec#*:}
    local body
    body=$(awk -v f="$fn" '$0 ~ "^" f "\\(\\) \\{" { p = 1 } p { print } p && $0 == "}" { exit }' "$ROOTDIR/$file" |
      sed 's|/proc/\$1/stat|/nonexistent/proc/$1/stat|g')
    [ -n "$body" ]
    for bad in "Z" " Z" "  Z+" "	Z"; do
      run env PATH="$shims:$PATH" FAKE_PS_STAT="$bad" "$SH" -c "$body; $fn \$\$"
      if [ "$status" -eq 0 ]; then
        printf '%s:%s accepted zombie stat [%s]\n' "$file" "$fn" "$bad" >&2
        return 1
      fi
    done
    for good in "S+" "  R" ""; do
      run env PATH="$shims:$PATH" FAKE_PS_STAT="$good" "$SH" -c "$body; $fn \$\$"
      if [ "$status" -ne 0 ]; then
        printf '%s:%s rejected live stat [%s]\n' "$file" "$fn" "$good" >&2
        return 1
      fi
    done
    # ps missing/failing falls back to kill -0 (still 0 for $$)
    run env PATH="$shims:$PATH" FAKE_PS_RC=1 "$SH" -c "$body; $fn \$\$"
    if [ "$status" -ne 0 ]; then
      printf '%s:%s failed when ps exited 1\n' "$file" "$fn" >&2
      return 1
    fi
  done
}
