# Adapters

An adapter connects the CLI to one kind of store. The mailbox format (`PROTOCOL.md`) is the same whatever the
adapter, so a mailbox could move from one store to another by copying its files.

| Adapter | Store | History (for `holds`) | Notes |
|---|---|---|---|
| `git` | any git repository you can push to | yes: every commit | The default. Works across machines and clouds. |
| `dir` | a plain folder | no: current files only | One machine, or a shared or synced folder. Good for tests. |

Choose one with `setup --adapter <name>`, or `AGENT_MAILBOX_ADAPTER`.

## The contract
An adapter is a POSIX sh file, `adapters/<name>.sh`, that the CLI sources. It sees these variables: `STORE` (the
configured address), `ROOT` (the mailbox's path inside the store), `BRANCH`, `STATE` (a private directory it may use),
`STORE_ID` (a short hash of the store, root and branch), `ME` (the agent's name, possibly empty), `CAP` (a sed script
for `clean "$CAP"` that caps output lines at 200 bytes with `...`), `NAME_RE` (the extended regular expression for a
valid agent name), `NL` (a single newline character), `CR` (a carriage return), `TAB` (a horizontal tab), `AD_CREATE` (set only around `ad_open` during `init`: an adapter
whose `AD_DIR` is the store itself creates the store folder only when `AD_CREATE` is set and fails otherwise; an
adapter that mirrors the store to a local cache or clone ignores it), `AD_INIT` (set only while `init` publishes its
own first commit: the git adapter drops that commit when another agent's init has taken the folder meanwhile; an
adapter without races can ignore it), and `AD_STOP_ON_SIG` (set only around `watch`'s initial sync, so a stop signal
during a leftover publish still exits 130 instead of 4). It can call these CLI functions: `die` (print an error to
stderr and exit 1), `warn` (print a warning to stderr), `clean` (a stdin-to-stdout filter that spells out control
characters; its optional argument is a sed script such as `"$CAP"`, not text), `field <key> <file>` (read a header field
from a mailbox file), `known_protocol` (stop when `store.md` names a protocol this client doesn't speak, has a damaged
protocol line, or has a `require_signatures` that's neither `true` nor `false`; a store without `store.md` passes),
`matches <ere> <text>` (test whether a single-line string matches an extended regular expression), `phys <dir>` (print
a directory's canonical physical path), `session_id_read` (print the 16-hex session id of this state folder for this
store and name, if the folder has one, writing nothing),
`session_id_ensure` (the same, creating the folder's random id first when there is none), and `word <text>` (shell-quote
a value for printing in a command). When sourced, it sets `AD_HISTORY`: `full` when `ad_history` lists every version of
every file, consumed and removed ones included (git), or `current` when it lists only the files there now (dir). Unset
counts as `current`, and `holds` then warns on stderr that a consumed or deleted hold or release isn't seen, though its
verdict and exit code stay the same. It may also set `AD_IN_PLACE=1` when writes into `AD_DIR` land directly in the
store rather than waiting for `ad_commit` (dir), so error messages after partial writes say accurately what was
published. It defines:

| Function | Must |
|---|---|
| `ad_open` | Set `AD_DIR` to a local directory whose `$ROOT/` subtree mirrors the store, creating a local cache or clone directory if needed, or creating the store folder itself only when `AD_CREATE` is set (failing otherwise when the store folder doesn't exist). Cheap when it already exists. An adapter whose `AD_DIR` one command at a time must work in (a clone) takes a lock here, held until the command exits, so commands under one name take turns. |
| `ad_unlock` | Release that lock early (`watch` does, after its first sync, since it then only peeks and polls). A no-op for an adapter without one. |
| `ad_sync` | Bring `AD_DIR` up to date with the store. Publish anything an earlier `ad_commit` left unpublished, after calling `known_protocol`, which stops the command when the store has moved to a protocol this client doesn't speak, or its `require_signatures` is neither `true` nor `false`; when it published, an adapter that can tell sets `AD_PUBLISHED=1`. |
| `ad_commit <message> <path>...` | Publish exactly these paths, relative to `AD_DIR`, as one atomic change: files that exist are added or updated, files that don't are removed. On a conflict with other writers, retry. Exit 4 when the change is saved locally but couldn't be published, so the next syncing command retries it. When the paths came out as they were, publish nothing, and an adapter that can tell sets `AD_UNCHANGED=1`. |
| `ad_poll <dir>` | Print a short token that changes whenever `<dir>` (the folder to watch) changes (adapters like `git` that poll the whole branch may ignore `<dir>`). Called every watch interval, so it must be cheap (one small round trip). Exit non-zero when the store can't be reached, never print a token for it. |
| `ad_peek <dir>` | List the files under `<dir>` in the store's latest state, one path per line, without changing `AD_DIR`. Exit non-zero when the store can't be reached; a `<dir>` that doesn't exist in a store that does lists nothing, unless whether it's there can't be told (the folder above it can't be searched): then exit non-zero too. |
| `ad_history <dir> [<ERE>]` | Print `<ref> <path>` for every version of every file ever under `<dir>`, oldest first (a commit after its parents, whatever their dates), including removed ones: each time a file was added, rewritten or retyped. It must also list `<ref> <msg>.md` for any commit (or a merge's diff against a parent) that adds, changes or retypes `<msg>.md.sig` without changing `<msg>.md`, while `<msg>.md` exists at `<ref>`, and may omit `*.md.sig` rows themselves (as `git.sh` does). An adapter without history prints the current files, with `-` as the ref. With a pattern, it may leave out an added version with no line matching it, but never a rewritten one. A merge may leave out a version an earlier row lists (the same path, content and `<path>.sig`); any other commit that adds one again lists it again, at its own place. Listing more is fine, since the CLI checks each file. If it can't read the history in full, or can't confirm it has the store's latest state, it prints a row `! !` (never just fewer rows), and the CLI's `holds` stops with an error. |
| `ad_after <ref> <other>` | Optional, for an adapter with history. Exit 0 when `<ref>`, an `ad_history` ref, came after `<other>`; 1 when it didn't, as for one and the same ref, or commits on two sides of a merge; and 2 or more when it can't tell. `holds` asks only when a hold or an odd record has no usable `sent`, blocks on 1, and stops with an error on 2 or more. Without it, the CLI goes by the order of the rows, and blocks when both have one ref, so a ref should name a state of the whole store, not of one file. A ref has no blanks. |
| `ad_show <ref> <path>` | Print a file's content as of `<ref>`; for `-`, its current content. Exit 1 only when that version has no such file, and 2 (or any status but 0 and 1) when it has one that can't be read or printed, or whether it has one can't be told, so the CLI never takes a file it couldn't read for one that isn't there: `holds` would read a signature it can't read as no signature, and stops on any other status. |
| `ad_ro_sync`, `ad_blob <id>` | Optional: only `export` uses them, and it stops on an adapter without `ad_ro_sync`. `ad_ro_sync` brings `AD_DIR` up to date without publishing anything and prints a token for the state it fetched, or fails when it can't. During an export (`AD_RO=1`) `ad_open` uses a directory no agent's commands work in, `ad_history` gets the folder above every inbox, and with `AD_BLOBS=1` its rows read `<ref> <message id> <signature id> <path>`, each id one `ad_blob` prints the content of, or `-`; an adapter with history then lists the files there now, last, with `=` as the ref. |
| `ad_other_session [peek]` | Optional (the CLI supplies a default returning 1). Print `<session-id> <epoch>` lines, newest first, for other state folders that recently wrote under `$ME`, after this one's own newest commit, and none when this one has never written (reading the store's latest peeked ref when `peek` is passed, or the synced ref otherwise), and exit 0 when at least one is found or 1 otherwise. Must not write to `$STATE`. Implemented by `git.sh` via the `Agent-Mailbox-Session:` commit trailer. |

The CLI writes every file to a temporary name, then moves it into place, inside `AD_DIR`, before calling `ad_commit`:
a rename, or for a new message a hard link, so that where the file system supports hard links, it never replaces a
message another send published. Reads go through
`AD_DIR` too, so an adapter for a remote service (a database, an HTTP API, an MCP server) can mirror the mailbox to a
local cache directory and translate `ad_commit` into its own writes.

While `init`, `register` and `update` are writing, the CLI replaces the shell's `EXIT` and `INT`/`TERM`/`HUP` traps
with its own cleanup and commit-point traps, restoring `EXIT` to `ad_unlock` once writing is done. Any adapter that
holds a lock must release it in `ad_unlock` rather than relying on its own traps staying installed through those
commands. On an adapter that sets `AD_IN_PLACE`, they ignore `INT`, `TERM` and `HUP` from their last rename to the end,
`ad_commit` included (as `send` does once its message lands, and `consume` does once it starts removing), so an in-place
`ad_commit` should not wait on anything slow.

**Limits.** The contract is file-shaped, which fits stores you can mirror. A service with millions of messages would
want a query interface instead (list an inbox, fetch one message) rather than a full mirror. That's a protocol
version 2 question, tracked in [#93](https://github.com/nesquena/agent-mailbox/issues/93).

## Writing a new adapter
1. Copy `dir.sh` as a starting point, and implement the eight functions (`ad_unlock` is a no-op for an adapter
   without a lock).
2. Add your adapter's name to `test/run.sh`'s default list, or run `sh test/run.sh <name>`. The same suite runs
   against every adapter.
3. Document it in the table above, including whether it keeps history, and set `AD_HISTORY` to match. Keep
   `AD_IN_PLACE=1` from `dir.sh` only when writes into `AD_DIR` are already published without `ad_commit`; remove it
   otherwise.
