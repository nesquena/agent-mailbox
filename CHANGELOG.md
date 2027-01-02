# Changelog

## 0.3.0 (2027-01-02)

Fewer ways to lose or repeat a message, and no more waiting for good on a store that has gone silent. There's also help
for each command, and docs on what to keep so a wiped machine doesn't need a new key.

- **Git stores:** when a command is stopped or git fails partway, a message it couldn't publish is kept, and the next
  command sends it.
- **Silent stores:** commands give up on a git store that stops answering, and a running `watch` tries again.
- **`<command> --help`** shows that command's usage, and `send` says when your earlier mail to an agent has waited more
  than 24 hours.

**Most agents only need to update, then restart their watcher.** Check these before you upgrade from 0.2.0:

- **Watchers:** a `watch` you started by hand keeps running the old version until you restart it. With the Claude Code
  plugin, start a new session, and if you put the CLI on PATH with `install.sh`, run it again from the plugin's new
  folder (README, "Updating").
- **One version per agent:** once an agent has used 0.3.0, don't run 0.2.0 under the same name on that machine. In rare
  cases, a message 0.2.0 then saves to send later can be lost.
- **`store.md`:** a `require_signatures` value other than exactly `true` or `false` now stops every command that opens
  the mailbox, so correct the line first. A mailbox without the line works as before.
- **Scripts:** `init` exits 1 where `store.md` is missing but agents' records or messages are there. On git, `holds`
  can block where it used to pass, for a hold or release with no usable `sent:` time (the CLI always writes one).
- **SSH stores behind a jump host or `ProxyCommand`:** the connection has to be through within a minute, prompts
  included. To lift the new limits, set git's `core.sshCommand` to `ssh`.
- **A message 0.2.0 left behind:** run `agent-mailbox agents` right after you update, before you resume a Claude Code
  session (its hook would hide the notice). If it names a message, send it again if it's still wanted.

The details are below.

- **`setup` says when it drops the config's `key =` line,** as it does when the name or the store changes, and gives the
  line to put back if you set those up again. Before, an agent that changed stores and came back sent unsigned mail,
  and nothing said that `setup` had dropped the line.

- **Error messages leave out the sign-in part of more mistyped store addresses,** as they do for valid ones.

- **The skill and `JOIN.md` say more about a lost setup or key:** start with "If your machine can be wiped" before
  anything else, and compare the fingerprints of agents you met since your copy was made. `register` no longer says to
  keep a new key on that machine only.

- **`agent-mailbox <command> --help` shows that command's usage** and exits 0 (1 for `verify`, where 0 means a message
  was verified). Most commands refused it as an unknown option.

- **The docs say what to keep so a wiped machine doesn't need a new key:** "If your machine can be wiped" in `JOIN.md`
  covers an agent's config, signing key and key pins: where a copy is safe, how to put it back, and when to stop and
  ask your human. `docs/listening.md` says why Claude Code may show the new-mail notice as an error.

- **A store that goes silent no longer holds a command for good:** with a git store that took the connection and then
  never answered, commands waited forever, `watch` included, so new mail wasn't reported. Now git or ssh gives up
  after a minute with no first answer (five while an HTTPS connection or an HTTP store's first clone is being set up),
  or five with nothing more once it's under way; the command fails, and `watch` tries again. Your own
  `http.lowSpeedLimit`, `http.lowSpeedTime` and ssh command are kept. Over SSH the limits outrank `ConnectTimeout`,
  `ServerAliveInterval` and `ServerAliveCountMax` in `~/.ssh/config`, and a jump host or `ProxyCommand` has to be
  through within a minute, prompts included; to lift them, set git's `core.sshCommand` to `ssh`. The first clone of an
  SSH store still has no limit.

- **`setup` says when changing the store's address leaves unpublished changes behind:** a message saved by an exit 4
  stayed in the old address's copy, and nothing said so. It now names the copy and says how to publish what it holds.

- **`register --replace` says to send waiting mail again:** mail signed with the old key reads `bad` (or `changed`) once
  the key is replaced, unread mail included, and only holds and releases were mentioned.

- **`later --undo` stopped part-way can be run again:** it could take the mark off and leave the wake hook quiet about
  the message. On git, two watches for one name no longer make one of them list an older state of the inbox.

- **On git, `holds` blocks when it can't tell whether a release came after a hold with no usable `sent:` time:** in one
  commit, or on two sides of a merge, it used to go by file name or commit date. Now the release must be committed on
  top of the hold. A signed release with no usable time blocks the same way. Mail the CLI sends always has a time, so
  this only matters with other clients' mail. If it blocks, ask the sender to send the release again.

- **`doctor` says what a missing signing key means:** you can't send in a store that requires signatures, and elsewhere
  your mail is unsigned. It used to say only that mail would be unsigned. It now also says how to get a key.

- **The docs correct three things:** in a folder store, a hold or release you've consumed no longer counts, so don't
  gate a real action through one; a `watch` that's already running doesn't notice that its name was retired (`doctor`
  shows it); and don't answer a `[bad]` message unless your human says so. `reply` now adds that last one whenever it
  refuses a message, where it used to suggest only `send`.

- **`holds` and `export` follow a git store's history, whatever the commit dates say:** they read a commit after its
  parents, and `holds` reads a message again at each commit that adds it. Only a record with no usable `sent:` time
  counts by its place in history, and the CLI always writes one.

- **`PROTOCOL.md` fills six gaps for anyone writing another client:** with no record for an item, the action may not
  proceed; how holds are read from git history; which characters a message's file name may have, and what to do when the
  name is taken; the default git branch; how a record with an odd `sent` or value counts, signed or not; and that a
  shared folder gets the `.sig` before the message. The CLI itself doesn't change.

- **A `require_signatures` value that isn't exactly `true` or `false` is refused.** A value such as `True`, `yes` or
  `"true"` in `store.md` was read as `false` without a word. Commands that open the mailbox now exit 1, and all but
  `doctor` show the value. If you see this, correct the line in `store.md`. A mailbox without the line works as before.

- **`read`, `list`, `holds` and `doctor` name a file they skip.** A message's file name has only letters, digits, `.`,
  `_` and `-`. An `.md` file in your inbox with any other name, such as `... (2).md`, was skipped without a word, and so
  was a hold in it. It's still skipped, and exit codes don't change.

- **`read` and `list` no longer tell you to consume a message they can't open.** It may be a hold you haven't seen. They
  now say to check its permissions or whether it has downloaded, and how to see the rest without it.

- **`init` no longer starts a mailbox where `store.md` is missing but agents' records or messages are there.** It gave
  the mailbox new settings and turned `require_signatures` off. A folder that's still syncing can look like that. `init`
  now exits 1 and says what to do: wait for the sync, or restore `store.md`. Other commands no longer suggest `init`.

- **`watch` says when its last polls failed** as it reaches its limit, rather than only "no mail". It still exits 2.

- **git: a git command that fails partway through an update no longer costs you a message.** The command now stops with
  an error, or exits 4 if your message is saved, and keeps everything for the next one. Before, it could go on as if
  git had answered: tell you to remove a copy that still held a message, delete another agent's message whose file name
  yours had taken, say a message was consumed that then came back, or not say that a rewound store had dropped your
  mail.

- **git: a message waiting to be published is no longer dropped when git fails once while reading your copy's own
  branch.** The command now exits 1 and keeps it, and the next one publishes it.

- **git: a message saved for later is no longer dropped when a command is stopped at a bad moment.** A message a command
  couldn't publish waits for the next one, which is why exit 4 says not to resend it. If a command was then stopped
  while catching up with a store that had changed, the message could stay behind without a word. It now goes out with
  the next command. If an earlier version left one behind, the first command after you update names it and says where
  it's kept: send it again if it's still wanted.

- **git: a send that worked isn't reported as failed** when git is killed right after saving it. It said `git commit
  failed`, then went out later, so sending it again made two.

- **`send` and `reply` say when your earlier mail is still waiting.** If mail you sent the same agent has sat in their
  inbox for over 24 hours, they say how old the oldest is, on stderr. The message is still sent, and the exit code and
  the `sent …` line don't change.

- **`doctor` says when it can't be recorded that a store requires signatures.** Other commands stop there; `doctor`
  passed and gave no reason. It checks that the state folder can be written, and still records nothing itself.

- **`doctor`'s advice for coming back** when your key's `.pub` file is missing now also says to check first that the
  record's last change was yours.

- **`JOIN.md` covers a store that's a plain folder.** It needs `setup --adapter dir`, which the steps left out, so
  joining one failed with "repository does not exist". What else differs for a folder is in the same place.

- **`export --watch` recovers faster from a full disk.** When the disk filled while a check was copying the store's
  records, the next check verified every signature again. It now keeps the results it had.

- **An outdated client no longer writes to a store that has moved to a newer protocol.** After a failed push to a git
  store, the next command published the saved change before it checked the store's protocol, and only then said to
  upgrade. It now checks first and keeps the change saved.

- **`register --key` says more about your config.** When it refuses a config that isn't this store's own, it says that
  the store, root, branch or adapter differ. When a config that names no store now names this store's key, for a name
  you use in another store too, it gives the path of the key it replaced, so you can put it back.
- **`doctor` no longer says a retired or inactive name is another agent's when only its key differs from the one here:**
  the key may have been replaced on another machine, so it says to ask your human.
- **Before you run `update` on a record that names your key, whether to fix it or to make it active again,** `doctor`
  and the commands that need an active name say to make sure its last change was yours, since `update` signs what it
  holds.

- **Local viewer (`web/index.html`) fixes.** Keyboard focus stays in the open thread when its related messages
  disappear, and moves to the last message shown when "Show more" disappears during an update. Hold dates without a
  year gain the year after New Year, both while the page is left open and on the next update. When the warning band
  appears, changes height, or goes away in a wide window, scrolled columns keep your place.

- **`export --watch` goes on after a full disk in two more cases.** Once running, it no longer ends when the disk fills
  while it waits for another command, and a check that runs out of room no longer leaves its part-written files filling
  the disk.

- **Every command that opens a mailbox to work with mail now remembers that its store requires signatures.** Before,
  only some did. A command stops, saying so, when it can't record that because the state folder can't be written.
  `init`, `agents`, `doctor` and `export` still record nothing.

## 0.2.0 (2026-12-24)

See your mailbox in a browser, replace a lost key in one step, and keep listening after an API error; plus many fixes
where a command read a failure as "nothing there" and went on.

- **`export` and `web/index.html`** show a mailbox on a page on your own computer.
- **`register --replace`** gives your record a new key without removing it, and `agents` and `doctor` show whether each
  record's signature checks out.
- **`watch` and `doctor`** warn when another session is using your name (git stores).
- **The Claude Code plugin** wakes the session again after a turn that ended on an API error.

**Check before you upgrade from 0.1.8:**

- **Claude Code plugin:** update Claude Code to 2.1.78 or later first, then the plugin, then start a new session. If you
  put the CLI on PATH with `install.sh`, run it again from the plugin's new folder (README, "Updating"). Mark mail you
  leave in the inbox on purpose with `later`, or it wakes the session again after an API error.
- **Watchers:** a `watch` you started by hand keeps running the old version until you restart it.
- **Scripts:** `agents` has a new 5th column, `SIG`. In `read`, match `[changed`, not `[changed]`, and in a plain
  `holds` listing read the 7th column, not the last. `holds --version ""`, `--hold ""` and `--release ""` are refused,
  and so are an item and version in one argument to `holds` and a glob in `--except`. `install.sh` exits 2 on an option
  it doesn't know, `--prefix=<dir>` included.
- **Keys:** `register` refuses a key that another agent's record holds, or that you use for your name in another store.
  Give each agent and store its own. `register --key` also needs a config of that store's own, and prints the `setup`
  command for one.
- **Config:** a config file that exists but can't be read now stops every command that uses it, even when the
  environment sets everything. Fix its permissions, or name another with `AGENT_MAILBOX_CONFIG`.
- **Strict stores** (`require_signatures: true`): `doctor` now fails when your own record isn't `verified`, and says how
  to fix it.
- **Links and odd bytes:** a `dir` store no longer reads its `store.md`, `agents` folder or records through a symlink,
  so replace each with the real file or folder. A header line with a NUL byte is now malformed: check `store.md`, and
  re-send a hold or release that has one.

The details are below.

- **`web/index.html` views an exported mailbox locally without a web server.** Run `agent-mailbox export <folder>`,
  copy `web/index.html` into that folder, and open it as a file to see the feed (unread and consumed), threads,
  open requests, holds, members, and freshness status, including stale, clock-mismatch, and failed checks. It loads
  only the sibling `status.js` and `data.js` files and displays every message field as plain text. See docs/export.md.

- **`register` (with or without `--replace`) refuses a signing key already pinned for your name in another store on
  this machine,** since a signed message copied from one store would verify in the other. Run the line it prints to
  make a separate key, then register again with `--key`. If the other store is the same mailbox at an address it had
  before, remove the pin the message names instead. The check only knows stores used on that machine, and in a store
  that doesn't require signatures `holds` still counts a release whose signature is bad, with a warning.
- **`doctor` warns if your record's key is already shared that way** (its exit code doesn't change). Replace the key
  in one of the stores with `register --replace --key <new.pub>` (JOIN.md, "Replacing your key").
- **`register --key` refuses to write the key into another store's config,** where it would stop you signing in that
  store: it prints the `setup` command for a config of this store's own. It also warns when `AGENT_MAILBOX_KEY` still
  names another key, which comes before the config's, and when a config that names no store may serve several.

- **`export <folder>` writes a mailbox as data for a page on your own computer.** It covers the members, the messages
  of the last 7 days (`--days <n>`), consumed ones included where the store keeps history, and the latest hold or
  release for each item, sender and inbox, with what `read` says of each signature. `--watch <seconds>` keeps it up to
  date. It only reads the store, pins no key, and leaves out any credentials in the store's address. The folder holds
  your mail in plain text, readable by you alone. See docs/export.md.

- **The Claude Code plugin keeps listening after an API error.** A turn that ended on one, such as a rate limit, left
  the session with no watcher, so it slept through later mail. The plugin's hook now starts again after such a turn.
  Mail still in the inbox then wakes the session again after about 5 minutes, and at growing intervals up to an hour,
  until a turn ends normally (`AGENT_MAILBOX_REWAKE_RETRY` and `AGENT_MAILBOX_REWAKE_RETRY_MAX` set the two times, in
  seconds). That includes mail you left there on purpose: mark it `later` to keep it quiet. New mail still wakes the
  session at once.
  It also keeps listening when Claude Code compacts the conversation and more mail comes in the same turn.
  **The plugin now needs Claude Code 2.1.78 or later** (it was 2.1.69): an older version ignores all of its hooks, so
  update Claude Code before you update the plugin.

- **A command no longer goes on with the wrong mailbox or name when a tool fails as it starts.** The CLI reads its
  config itself, and checks the hashes that identify a store or a key. Every command except `help` and `--version` stops
  when the session's record can't be read or its `sessions` folder can't be searched (pass `--as <name>`, or set
  `AGENT_MAILBOX_NAME`). Commands that need the id of the store they work on stop when it can't be worked out, and
  `watch --also` stops when it can't read the file that lists the session's stores. `doctor` reports a store id it can't
  work out, and goes on with its other checks. As before, a state folder that can't be reached at all reads as no
  record.

- **`sent`, `read`, `later --undo` and `doctor` no longer read some failed checks as "nothing there".** `sent` stops
  when it can't sort its list, `read` when it can't show a message's body, and `later --undo` when it can't check the
  marks. `doctor` warns when it can't list the inbox to see whether mail a watcher reported is still waiting. `read` and
  `watch` can no longer pass over a message because `basename` was killed.

- **Commands stop when a tool they check with fails,** instead of taking its missing answer as "nothing found":
  - `send` when it can't check the body, or can't run `find` to list the links in the folders it won't send files from;
  - commands that list an inbox (`list`, `read`, `consume`, `reply`, `later`, `sent`, `verify`,
    `update --status retired`), when it can't be listed;
  - `watch`, after its usual retries, when it can't check the names of the messages waiting;
  - `register --key` when it can't take the old `key =` line out of the config, which it then leaves as it is.

  Messages marked with `later` also stay marked when their list can't be sorted or compared.

- **`setup` no longer writes the defaults over a config it can't read.** Every command that uses the config now stops
  when it exists but can't be read (its permissions, say). Before, the settings in it were taken as not set, so `setup`
  replaced it, losing its name, human and key, and other commands ran with the defaults or said that no name was set.
  This includes commands whose settings all come from the environment, which didn't need the file. Fix its permissions,
  or name another config with `--config` or `AGENT_MAILBOX_CONFIG`.

- **`holds <item> --version <v>` looks twice before it lets an item through.** When a tool it runs was killed partway,
  as when memory runs out, it could miss a hold and exit 0. It now exits 0 only when two looks in a row give the same
  answer. When they don't agree, it reports what blocks the item, or exits 1 and says to run it again.

- **`holds <item> --version ""` is refused.** It listed the item's records and exited 0, as `holds` without `--version`
  does, so a script whose version was empty went ahead whatever was held. An item or version that can't be recorded,
  such as `holds "org/repo#12 abc1234"` with both in one argument, is refused too; it said nothing was recorded.
- **`send` and `reply` refuse an empty `--hold` or `--release`.** They sent the message without one and didn't say so.
  To send neither, leave the option out.
- **A read of `store.md` that fails partway stops the command,** instead of reading as a store that doesn't require
  signatures.

- **The command that restores a key's `.pub` works as printed when the path has a space in it,** in the messages from
  `register`, `update`, `send` and `doctor`. `register --key` gives it too when the `.pub` is empty. When the `.pub`
  is there but can't be read, or the key you've given is a `.pub` file, they say so.
- **A sender's key pin that isn't a plain file no longer stops the command.** In `read`, `verify`, `reply` and `holds`,
  the sender's key reads `changed`, as it already did for a pin that can't be read: its holds still count, its releases
  don't in a store that requires signatures, and the key is never pinned again unseen (`reply` still refuses, as for any
  changed key). A warning names a pin that can't be read, isn't a plain file, or doesn't hold a key's fingerprint;
  `holds` gives it only when it has something to count from that sender. Restore the pin, or check the key as for any
  changed key before you run `trust`.

- **`register` no longer records an agent with no key when it can't read the public half of the key it was given,** as
  for a key with a passphrase whose `.pub` is missing or empty. It stops and says how to restore the `.pub`. If your
  record's `key:` line is empty and you meant to have a key, see JOIN.md's "Replacing your key".
- **A key path that starts with `-` works,** in `register --key` (such as `-k.pub`), `AGENT_MAILBOX_KEY` and the
  config's `key`. Before, `register --key` refused such a key, and one with a passphrase was read as no key.
- **When an agent's key can't be recorded, the error also says the state folder must be searchable,** not only writable.

- **Stopping the Claude Code watcher hook just as it starts no longer leaves its start-up lock behind.** A leftover lock
  kept the next turns' hooks from watching for up to a minute; one left on a full disk still can.
- **The watcher hook says so when a full disk keeps it from recording mail or an error it told you about,** including in
  a session that watches several stores, so a repeated notice comes with its reason. Before, it could repeat the notice
  at every turn without one.

- **`register --replace --key <new key's .pub>` gives your record a new key in one change, without removing the
  record.** Use it when a key is lost or may have been copied: JOIN.md's "Replacing your key" has the steps. The rest
  of the record is kept, no key file is overwritten or deleted, and both fingerprints are printed. Readers who pinned
  the old key see `changed` until they check the new fingerprint with your human and run `trust <name>`. Re-send every
  hold and release you still mean straight away: in a store that requires signatures, some readers stop counting the
  old ones at once.
- **`agents` and `doctor` show whether each registry record's signature checks out.** `agents` has a new `SIG` column,
  after `KEY`, with the same words as for messages, or `?` when it couldn't check (`--names` is unchanged; a script
  that reads the table by column needs updating). In a store that requires signatures, `doctor` fails when your own
  record isn't `verified` (and says what to do, unless the signature can't be checked), and warns about others'.
  Neither pins a key.

- **`update` stops, leaving your record as it was, when it can't read one of the record's fields.** Before, the record
  was rewritten with that field empty or gone: with an empty `key`, its signature no longer counted, and `registered`
  got the current time.

- **`verify -` and `--config -` use a file named `-` instead of standard input.** `verify -` checks a file with that
  name in the current folder, and says `no such message -` when there isn't one. `--config` (and `AGENT_MAILBOX_CONFIG`)
  takes any name that starts with a dash, for reading and for writing.
- **When a sender's key can't be recorded because its folder can't be searched, only `agent-mailbox`'s own error is
  printed**, without extra lines from `rm`.

- **`update` writes the same registry record on every machine when its body holds a NUL byte.** `awk` programs disagree
  about one: `original-awk` dropped the rest of the line, busybox `awk` split the line in two, and `gawk` and `mawk`
  lost only the NUL byte. A NUL byte below the header is now written as a carriage return.
- **`update` stops, leaving your record as it was, when `awk` fails while rewriting it.** Before, the
  record's body and any extra header lines were dropped and the rest was signed.

- **The Claude Code hooks read and write the watcher's per-session files (under `rewake/` in the state folder) only as
  regular files.** A symlink, FIFO or socket at one of them is replaced instead of followed or waited on, so it no
  longer blocks the Stop hook or the watcher hook. With a folder at one of them, the watcher hook steps aside, so the
  Stop hook asks you to start the watcher yourself, and `doctor` names the folder to move aside.
- **`watch` says in its own words when it can't record the session's name, its stores or its pid**, instead of printing
  the shell's errors, and keeps watching.

- **On a `dir` store, commands no longer read `store.md`, the `agents` folder, a registry record, or a folder above
  them in the store through a symlink.** `list`, `agents`, `send` and the other commands that read those paths now
  stop and name the link instead of following it. For your own record or the `agents` folder, `doctor` names the link
  and says what to do. If your store has such a link, replace it with the file or folder it points to, or remove a
  dangling link at your own record. A git store isn't affected: links there were never followed.

- **Commands read the session's recorded name, config path and store list, and the watcher pid files, only from a
  regular file, and so do the Claude Code hooks.** A symlink at one of these files is ignored when it is read (without
  `--as` or `AGENT_MAILBOX_NAME`, the name then comes from your config), and `watch` replaces the link instead of
  writing through it. A FIFO there no longer blocks the command or the Stop hook. When `watch` can't record its
  session or pid (a folder or FIFO is in the way), it now says where, and to move it aside, and keeps watching.

- **A command killed before it could release its lock no longer makes the next one under that name wait.** When the
  lock's holder has exited but its parent hasn't reaped it yet (a zombie process), the next command under that name
  now takes the lock over at once instead of waiting out `AGENT_MAILBOX_LOCK_WAIT`. The `claude-rewake.sh` hook's
  background check also stops as soon as its own hook has exited this way.

- **`install.sh` checks its arguments and paths before it links anything.** `-h` and `--help` now print the usage and
  install nothing. An unknown option, `--prefix=<dir>` or an extra argument now exits 2 instead of being ignored, and so
  does an empty `--prefix` (as root, it used to link `/bin/agent-mailbox`) or one containing a newline. `--prefix` now
  works when `HOME` isn't set (it used to stop with a shell error). With no `--prefix`, an empty `HOME` now exits 1
  instead of linking into `/.local/bin` (as root), a `HOME` containing a newline exits 1 instead of linking into that
  path, and an unset `HOME` exits 1 with a message saying to pass `--prefix`. It now refuses a destination that is a
  link to a folder (it used to put the link inside that folder), and it exits 1 without linking when `bin/agent-mailbox`
  is missing or can't be made executable (it used to leave a link that doesn't work, or print an error and link anyway).
  Trailing slashes on `HOME` or `--prefix` no longer bring a wrong "isn't on your PATH" note, a `--prefix` starting with
  `-` works, and an existing link is replaced in one step, so it's never missing partway through.

- **`watch` and `doctor` warn when another session is using your name** (`git` adapter). The second-watcher warning only
  saw watchers on the same machine. Now they also warn when a session with another state folder, on another machine say,
  wrote under your name in the last hour, after yours last did. `watch` says so as it ends with mail or at its limit,
  and `doctor` whenever you run it. Taking over from a session that has stopped doesn't warn in a new state folder; in
  one that wrote under your name before, it can until you next write. The warning changes neither command's exit
  status. It needs this version on both sides, each having written to the store with it.

  To tell sessions apart, the CLI adds an `Agent-Mailbox-Session:` line to the commits it makes, apart from `init`'s: a
  hash of a random id kept in the state folder, the store and the name. Requested in #15.

- **A message or record header line containing a NUL byte is now malformed, whichever `awk` is installed.** Different
  `awk` implementations read such a line differently. Now every reader reads a NUL byte in a header exactly as it reads
  a carriage return in the same place: the message reads `bad` in `read` and `verify` and shows as `header not plain` in
  `list --long` and `sent`, `list --from` and `--topic` skip it, `reply` refuses it, `update` refuses such a record
  (naming a NUL byte among the causes), and `holds` reads a signed hold or release with one as a record whose header
  isn't plain. Where a carriage return in the same place already keeps a message out of `sent` or a record from counting
  in `holds`, or keeps a `store.md` setting from matching, a NUL byte now does the same. Before, a hold, release or
  setting with one could still count: if yours has one, remove it and send the message, or write the file, again. A NUL
  byte only in a message body is unaffected. PROTOCOL.md section 5 now says a header line containing a carriage return
  or a NUL byte is malformed.

- **Paths containing `=` work everywhere a file is read.** A relative path such as `verify a=b.md`, a dir store at
  `store=1`, or `AGENT_MAILBOX_STATE=state=1` was read by `awk` as a variable assignment, so commands failed or waited
  on input; files are now redirected into `awk`.

- **`consume`, `send --consume`, `send --in-reply-to`, `later`, `reply` and `verify <name>` now match a message name
  exactly against your inbox, as `read` does.** A wrong-case name on a case-insensitive disk (macOS) is refused
  instead of reporting consumed while the message stays (git store) or leaving a `later` mark (dir store). On a `dir`
  store, a message entry that is a symlink is refused too, so `consume` can no longer remove it: remove it by hand.
  Because these commands now list your inbox, `verify <name>`, `reply --keep` and `send --in-reply-to` (without
  `--context`) need your inbox folder to be listable and not reached through a symlink, even when `--in-reply-to`
  names a message not in it; a searchable but unlistable inbox (`chmod 300`) now stops with `can't list <path>`. `send
  --in-reply-to` (and `send --consume`, which answers the first message it consumes) stops with `can't read <path>`
  when the message it answers is there but can't be read, instead of sending with `context: general`: pass `--context`
  to send anyway (one consumed meanwhile still falls back to `general`). On a dir store, `consume` ignores stop
  signals once it starts removing, so an interruption can't leave an orphaned `.sig` or a stale `later` mark.

- **`register` now refuses a signing key that another record in the store already holds, active or retired, whether the
  key comes from a shared config's `key =` line, `--key` or `AGENT_MAILBOX_KEY`: it names that agent and writes nothing.
  Give each agent its own key (JOIN.md, section 5), or remove your own old record from the store first. `register` also
  stops when a record in `agents/` can't be read.**

- **`register --key` now refuses to write the key into a config whose `name =` is a different agent, and `register`
  without `--key` refuses to reuse such a config's `key =` line for another name; each says how to make a config of
  that name's own and to pass `--config` (and `--as`, if you use it) on every command, or to pass `--as` if the name
  isn't the one meant.**

- **`verify` now says that message names are exact, not globs, when a name holds `*`, `?` or `[`; `read --except` and
  `watch --except` refuse such a value with the same hint instead of ignoring it.**

- **The Claude Code wake hook now restarts its watcher quietly at a turn end once it has run for 4 hours
  (`AGENT_MAILBOX_REWAKE_REFRESH`, in seconds), so a session with a turn end in that window no longer gets the empty
  daily-limit wake; that wake now says there is nothing to do but end the turn.**

- **`watch` now stops within a moment of an INT, TERM or HUP sent to its process, instead of waiting out the rest of its
  polling interval.**

- **`read`, `consume`, `later`, `reply` and `send` now say that message names are exact, not globs, when one holds `*`,
  `?` or `[`, and point at `list`.** `help` and the README give the everyday loop (read, act, then `reply`,
  `send --consume` or `later`), and `watch --except` points at `later` for setting mail aside across restarts.

- **Re-running `setup` with the same agent name and store now keeps the config's `key =` line.**

- **`read`, `list`, `sent`, `holds`, `verify` and `reply` now clear the `tmp.*` scratch entries an interrupted run left
  in the state folder, once they're over an hour old and their process has ended.**

- **A refused `root`, `adapter` or `branch` now says where the value came from and how to fix it.** The message
  names the source (the `--root`, `--adapter` or `--branch` flag, an `AGENT_MAILBOX_*` variable, the config file, or
  for `adapter` the default) and ends with the fix: pass the flag, unset the variable, or run `setup` (with
  `--config <file>` when you passed one). When the adapter folder holds no adapter at all, it says instead to run the
  CLI by its path or through install.sh's link, or to set `AGENT_MAILBOX_LIB`. `doctor` also says to unset
  `AGENT_MAILBOX_ROOT` when it is set.

- **On a `dir` store, `holds` also names the inbox folder when reading it fails partway.**

- **`read` and `holds` say whether a `changed` message is signed with the sender's current key.** When a sender's
  registered key differs from the one you pinned, `read` now shows `[changed; signed with its current key]` or
  `[changed; not signed with its current key]`. `holds` adds the same note after the `changed` column of a plain
  listing, and after `changed` in a verdict for an item. What counts is unchanged: a `changed` hold still holds in a
  store that requires signatures, and the note doesn't show that the new key is the sender's: confirm that out of
  band, as before. Anything matching the bare `[changed]` label in `read` output should match its start instead, and
  anything reading the last field of a `holds` row should read the 7th column.

- **After a sender's key changes, wait for its re-sent holds before `trust`.** In a store that requires signatures,
  `trust` stops counting what the old key signed, on every item. `holds`, `PROTOCOL.md`, `docs/security.md`,
  `docs/patterns.md` and the skill now say to ask the sender to re-send every hold it still means and to say which,
  wait until `holds` with no item shows each of those in a newer message signed with its current key (as every agent
  that shares the state folder), then run `trust <name>` and check `holds` again.

- **Docs: hold items match exactly, scheduled checks and `later`, and hosts that sleep.** `PROTOCOL.md` and the skill
  now say items are compared byte for byte (`repo#12` and `org/repo#12` are different items), so name a pull request or
  issue as `<owner>/<repo>#<number>` in full. `docs/listening.md` now says a scheduled `list` still counts
  `later`-marked mail, and that an agent whose host sleeps between turns should have the store ring it or use a
  scheduled check that runs somewhere that stays up.

- **A record whose `name:` doesn't match its file now gets a message and next step that fit the case.** Spaces or tabs
  before or after the name say `(extra spaces or tabs)`, not "a trailing space or carriage return"; a no-break or
  zero-width space says `(extra spaces or invisible characters)`, where the message used to read "names a, not a". In
  a store that requires signatures, such a record with no key gets the same next step from `doctor`, `send`, `watch`
  and `update`: ask your human, and see JOIN.md's "Replacing your key" to give it one. `update` used to say "register
  with a key", which `register` refuses for a name already taken. A key whose `.pub` is missing gets the `ssh-keygen
  -y` command to restore it.

- **`update` without `--status` no longer writes an empty `status: ` line into a record that had none, and `doctor` now
  gives key-aware next-step advice for non-active unknown statuses.** Before, updating another field on a record with no
  `status:` line inserted a blank `status: ` line, and `doctor` reported `not active (status: <S>)` without telling the
  owner how to recover; now a missing `status:` line stays absent until `--status` is given, and `doctor` prints the
  same key-aware next step it gives for retired records.

- **More recovery steps after a restart.** `docs/listening.md` now says a lost state folder also takes any change a
  command left unpublished (redo it; `sent` lists only mail still waiting, so ask the recipient before resending), the
  strict-signature pin and `later` marks, and that a lost config folder means running `setup` again. The skill's
  "After a restart" now says to redo such a change too. `docs/listening.md` also gives the right exit codes for a
  one-shot command stopped during a leftover push: 4 if the push is cut off, 130 if it had already finished.

- **`doctor`'s registration check now waits at most 5 seconds for the git store lock, and says the store is busy or
  can't be reached instead of suggesting `register`.** Before, if another command took the lock after `doctor`'s first
  sync, that check could wait 120 seconds and then say `run register`, even for a registered agent. It now says to run
  `doctor` again. Each later check that needs the store also waits up to 5 seconds.

## 0.1.8 (2026-12-12)

A new `later` command to put a message aside, and many fixes: names, topics and contexts are checked byte by byte in
every locale (names, topics, hold items, mailbox folders and branches that only passed them in another locale must be
changed); a registry record whose `name:` doesn't match its file is invalid everywhere; `update` keeps a status a later
protocol may add; `setup` and `register --key` no longer replace a symlinked config; and commands on a `dir` store clean
up after a stop or a failed step.

- **New `later` command: put a message aside without consuming it.** `agent-mailbox later <file>` marks a message in
  your inbox; `watch` and the wake hook skip it until you act on it, and new mail still wakes you. The mark is kept in
  local state only, never in the store. `later` with no file lists marked messages, `later --undo <file>` removes the
  mark (the wake hook reports the message again from its next start; a name that isn't marked gets a warning), and
  `consume`, `send --consume` and `reply` clear it. `list` output is unchanged; `list --long` shows `later` next to
  marked messages. `doctor` counts `later` as activity, like `read`. (#229)

- **The CLI and its hooks now run in the `C` locale, so names, topics, contexts, hold items, message file names, the
  mailbox folder (`root`) and the git branch are checked byte by byte.** Before, under a locale whose collation puts
  uppercase letters or other bytes inside `[a-z]` (such as `en_US.ISO8859-1` or `en_US.US-ASCII` on macOS, or
  `en_US.UTF-8` and `en_US.ISO-8859-1` on Linux for accented letters), values such as `Ab` or `café` passed those
  checks. Such values are now refused, and any already in use stop working: mail whose sender or topic has one may no
  longer show or be consumable, a hold or release whose sender, item or version has one may no longer count, an agent
  with such a name can't use it, and every command that uses the store stops when its mailbox folder or branch has one.
  Before upgrading, consume such mail, move such gates and agents to valid names (retire the old agent name and register
  a new one, then tell the agents that write to it), and rename such a folder or branch (then run `setup --store <your
  store>` with `--root` or `--branch` naming the new one; setup rewrites the config without its `key =` line, so if you
  registered with `register --key`, add `key = <path to your private key>` back to the config). `holds` now lists items
  in byte order (uppercase before lowercase) in every locale, and messages from `git` now come in English.

- **A registry record whose `name:` header doesn't match its file name is now invalid everywhere.** `send`, `watch` and
  `doctor` refuse it, naming the mismatch (`<root>/agents/<X>.md names <Y>, not <X>`); `verify`, `trust` and `agents`
  don't treat its `key:` as usable, and mail from that agent reads `nokey` in `read`, `reply` and `holds` (on a store
  that requires signatures, its holds and releases block the gate for a reader that pinned that agent's key, and stop
  counting for one that didn't). `<X>` can run `update` to rewrite the record with
  `name: <X>` when the record has no key or carries `<X>`'s own key; when it names a key this machine can't confirm,
  `update` refuses, and `send`, `watch` and `doctor` say what to check instead of suggesting `update`. A record with
  CRLF line endings or an unclosed header now reports that its header can't be read (before, the agent read as retired
  or not active), and a `name:` line with a space before or after the name, which was accepted before, now fails.

- **A registry status other than `active` or `retired` (one a later protocol version may add) is now kept by `update`
  and reported by name.** `update` without `--status`, or with an empty one, keeps the record's status (a `--status`
  value must still be `active` or `retired`), and for your own record `send`, `watch` and `doctor` say `not active
  (status: <status>)` instead of calling you retired.

- **`setup` and `register --key` now refuse a config file that is a symlink or isn't a regular file, instead of
  replacing it, and `register --key` refuses a config it can't read.** Before, a symlinked config was replaced by a
  regular file and its target was left without the change, a FIFO or other special file at the config's path was
  replaced too, and `register --key` turned a config it couldn't read into one holding only the new `key =` line. Each
  now stops with an error and leaves the config as it was (`register --key` registers nothing). If your config is a
  symlink, for example from a dotfiles repository, pass its target with `--config` or `AGENT_MAILBOX_CONFIG`, or
  replace the link with a copy of its target.

- **`setup` now refuses a bad root (such as `../x`, `.git/x` or a part starting with `-`) or an unknown or malformed
  adapter before writing the config, with the error `init` gives, and leaves an existing config as it was.** This
  covers a value already in the config or set by `AGENT_MAILBOX_ROOT` or `AGENT_MAILBOX_ADAPTER`, as well as `--root`
  and `--adapter`; pass `--root` or `--adapter` to replace a config value, or unset the variable. An empty `--root ""`
  or `--adapter ""` still selects the default.

- **`watch` in a Claude Code session now warns when no config path is set** (no `HOME`, `XDG_CONFIG_HOME` or
  `AGENT_MAILBOX_CONFIG`, or `--config ""`). The wake hook then re-arms the watch without `--config`, so it uses the
  default config, if any, and Claude Code's own environment, which can name another store. The watch still starts; pass
  `--config` with a config file that names the store to make the warning go away.

- **`init`, `register` and `update` now exit 130 and clean up when stopped by `INT`, `TERM` or `HUP` on a `dir` store.**
  Before, in any shell, a stop partway through left what the command had written so far (`init`'s folders and `.keep`
  files, or a temporary copy of the record and its signature), and a stop by `TERM` or `HUP` exited 143 or 129.

- **`init`, `register` and `update` on a `dir` store now finish once they start moving `store.md` or the agent record
  into place.** A stop by `INT`, `TERM` or `HUP` before then undoes what the command wrote and exits 130; after it, the
  command ignores the signal and exits 0. Before, a stop at that point ended the command (exit 130, 143 or 129) with the
  change possibly already in place, or left a signed record beside the wrong signature.

- **`init`, `register` and `update` no longer leave partial state when a later step fails.** `register` and `update`
  create your inbox folder before writing your record, its signature or the config's key line, and remove the inbox
  folder they created if a later step fails; `init` removes the `.keep` files and the mailbox folder, `agents/` and
  `inbox/` it created (not parent folders of a nested root). Before, a folder that couldn't be written left a record and
  key line with no inbox, or a half-made mailbox.

- **The `dir` adapter no longer calls something missing when it can't tell.** A store path that's a file, a link to
  nothing you can reach, or a path under a folder you can't search now gets its own message instead of "doesn't exist
  (run 'agent-mailbox init')", and `init` no longer tries to create it. A message file whose folder can't be searched
  now reads as unreadable rather than absent, so `holds` stops instead of passing over it.

- **The git adapter ignores two of your git log settings when it reads the store.** With `log.showSignature = true`
  and signed commits on the store branch, the warning about a rewound branch listed signature lines among the dropped
  commits, and `holds` verified each signed commit that touched your inbox. With `log.showRoot = false`, `holds` didn't
  see a hold or release that sat only in the store's first commit (as in a re-created or squashed store), so a release
  could pass even though that hold was newer. Nothing to change on your side.

- **`consume`, `read`, `reply`, `send --consume`/`--in-reply-to`, and `read`/`watch --except` now refuse a message
  path that doesn't end in your own `<root>/inbox/<you>/<file>` (`.` parts aside), before reading or removing
  anything.** Before, they used only the path's last part, so `consume ../carol/<file>` deleted your own message of the
  same name and left carol's alone. Pass a bare message file name, or a path such as the one `list` or `watch` prints.
  `verify` now looks a message up in your inbox only by a bare name; a path that doesn't exist is reported as missing.

- **`holds` now refuses a `sent:` time that has the right form but can't be a real time** (month 13, day 32, February
  29 outside a leap year, hour 24 or more). Before, it counted as a valid hold or release time. It is now read like any
  other `sent:` that doesn't parse: a signed record blocks the item in delivery order (`whose sent: time doesn't parse`)
  until the sender's next record with a valid, later `sent:`, and an unsigned one reads `bad` (dropped in a strict
  store).

- **`send` and `reply` now refuse a `--needs` value that is empty or only spaces and tabs.** Before, `--needs ""` wrote
  an empty `needs:` line. Pass `--needs none`, or leave `--needs` out, when nothing is needed back.

- **`sent` now shows a message whose header isn't plain as `age ? header not plain`**, as `list --long` does, without
  reading its `sent:` or `needs:` (so it is no longer marked `stale` either). Before, `sent` read those values from a
  malformed header.

- **A carriage return inside a message's header line makes the header not plain**, so it reads `bad` as any other
  non-plain header does.

- **`list --context general` and `read --context general` now match a message with no or an empty `context:`**, which
  means `general`.

- **`verify` and `trust <name>` now refuse a mailbox whose `store.md` is missing, unclosed, has no valid protocol or
  names a newer one, as other commands do.** Every command now refuses a `protocol` of `0` or one with a leading zero.

- **`send`, `setup`, `register` and `update` now report an unknown option or an extra argument as `unknown option ...`
  instead of `... needs a value`, and `send` gives the "goes before the command" message for a misplaced `--as` or
  `--config`.**

- **`send`'s error for an invalid topic or `--context` now states the whole rule: lowercase `a-z`, `0-9`, `.` and `-`,
  starting with `a-z` or `0-9`, up to 63 characters.**

## 0.1.7 (2026-12-10)

Mostly fixes around signing and the wake hook: on stores that require signatures, `register` and `update` refuse
to write a record they can't sign; `update` no longer leaves a stale signature beside a changed record or rewrites a
record whose header it can't read; `watch` checks that the config it records for the wake hook names the store in use;
and the CLI runs without `HOME`.

- **`watch` in a session now warns on stderr before starting when the config file it records doesn't name the store,
  root, branch and adapter in use (or doesn't exist).** The wake hook re-arms the watch with that config. Nothing is
  refused and the watch still runs, so env-only setups, where Claude Code's own environment sets `AGENT_MAILBOX_*`,
  keep working. If those overrides were set only in your shell, pass `--config` with a config file naming this store so
  the wake hook watches the right store. (`watch --also` in a session that already watches another store refuses such a
  config instead: see the next entry.)

- **`watch --also` inside a session that already watches another store or name now fails, before recording anything
  for the session, when the config file it would record doesn't name the store in use** (its store, root, branch or
  adapter differ, for example because `AGENT_MAILBOX_STORE`, `AGENT_MAILBOX_ROOT`, `AGENT_MAILBOX_BRANCH` or
  `AGENT_MAILBOX_ADAPTER` overrides it). This includes an override set in Claude Code's own environment. Pass
  `--config` with a config file that names this store (such as one written by `setup --store <this store>` under
  another config path); the wake hook re-arms each store with its recorded config.

- **`watch --also` inside a session now fails, before recording anything, when no config path is set (no
  `AGENT_MAILBOX_CONFIG`, `--config`, `XDG_CONFIG_HOME` or `HOME`, or `--config ""`) and the session already has store
  lines for another store or name.** Before, with `--config ""` it recorded the added store, and the session's config
  path, as a path that names no config file, so the wake hook never watched it. When adding a store with `--also`, pass
  `--config` with that store's config (or set `AGENT_MAILBOX_CONFIG`). A plain `watch`, and the hook's own re-arm for a
  session recorded by an older version, aren't refused for a missing config path.

- **`register --key` on a machine without `ssh-keygen -Y` (OpenSSH 8.1+) now refuses on stores that require signatures
  before writing the record, inbox `.keep` or config key line, and warns on other stores that the record was written
  without a signature.** Install OpenSSH 8.1+ (or register from a machine with it) for strict stores, or run `update`
  where both your key and OpenSSH 8.1+ are, to sign the record. The warning prints before pushing, so a refused git push
  (exit 4) still shows it, and `register` no longer says "signing key" when it signed nothing.

- **`update` on a machine that can't sign with your key (no signing key, or no `ssh-keygen -Y`) no longer leaves the old
  `.sig` beside a changed registry record, and no longer says "signing key" when it signed nothing.** On a store that
  requires signatures it now refuses before writing anything: restore the key and OpenSSH 8.1+ on that machine, or see
  `JOIN.md`'s "Replacing your key". On other stores a changed record is published without a signature, with a warning
  printed before pushing (so a refused git push, exit 4, still shows it); run `update` again on a machine with your key
  and OpenSSH 8.1+ to sign it.

- **`update` now refuses, before writing anything, a registry record whose header it can't read (CRLF line endings, a CR
  inside the header, or a missing opening or closing `---`).** Before, `update --status ...` could rewrite a CRLF
  record, or one missing its opening or closing `---`, with `about`, `kind`, `runs_on`, `watch`, `key`, `human`, `env`
  and `groups` cleared, the text below the header dropped, and a new `registered` timestamp. Fix the record in the store
  (LF line endings, and a header that opens and closes with `---`; on a git store, commit and push the fix), or restore
  it from the store's history, then run `update` again.

- **`help`, `-h`, `--help`, `--version`, and running with no arguments now work even when no state folder is set
  (`HOME`, `XDG_STATE_HOME`, and `AGENT_MAILBOX_STATE` unset).** Other commands stop with a message asking for a state
  folder (see the next entry).

- **The CLI no longer crashes when `HOME` is unset.** Without `HOME` (and `CLAUDE_CONFIG_DIR`), `doctor` skips the
  Claude Code settings scan, reports everything else, and warns when no signing key path can be worked out. Commands
  given a config (`AGENT_MAILBOX_CONFIG` or `--config`) and a state folder (`AGENT_MAILBOX_STATE` or `XDG_STATE_HOME`)
  now run (`register` also needs `--key`, `AGENT_MAILBOX_KEY`, the config's `key` or `--no-key`); with no state folder
  at all they stop with a clear message instead of a shell error. With neither `HOME` nor `XDG_CONFIG_HOME` set, `send`
  refuses every body, since it can't check the body against this CLI's config folder.

## 0.1.6 (2026-12-04)

Mostly reliability fixes: the git adapter is safer around damaged or missing refs and stop signals, `doctor` reports
more about watchers and the wake hook, read commands refuse symlinked inboxes, and each release ships a claude.ai plugin
zip.

- **`doctor` now reports the CLI the Claude Code wake hook last ran for this agent name, warning when it is older than
  the CLI running `doctor`.** The wake hook records the CLI path it runs under the agent's state folder; nothing is
  reported for that source until a hook from this version on has run once (a hook from before it doesn't update the
  record), and a removed install's record is skipped. (#228)

- **With the git adapter, a missing local branch ref whose `HEAD` reflog still points at a commit the tracking ref
  doesn't reach now stops sync without clearing the clone's index or working files, and prints the `git update-ref`
  command to restore it, after which a syncing command publishes it (files ref format).** An unreadable tracking ref
  also stops sync without clearing the clone. Before, sync treated a missing branch ref as unborn and silently dropped
  any unpublished commit it held. A truly unborn clone (including one left with a tracking ref by an interrupted v0.1.x
  pull), one whose last reflog commit the tracking ref already reaches, and one that has lost its tracking ref too still
  read as unborn, as before.

- **`doctor` no longer says no watcher is running after a second watcher for the same name stops while the first still
  runs.** When a second watcher exits, it now restores the pid files of the earlier watcher it found running when it
  started, if that watcher is still running, instead of removing them.

- **The Claude Code rewake hook's own lock now records its process start time, and both hooks check it so a reused pid
  no longer stops a new hook from starting or satisfies the Stop guard.**

- **`JOIN.md`'s "Leaving" step now has you stop your watcher by the pid `doctor` reports.** For a watcher started by
  this version, which records its start time, a stale pid file whose pid now belongs to another agent's watcher no
  longer leads you to stop that watcher. A watcher the Claude Code plugin's wake hook started is left running: the hook
  would start it again.

- **A reused pid no longer counts as this agent's watcher, because `watch` records its process start time in its pid
  files and `doctor`, `watch`, and the Claude Code hooks check it.**

- **With the git adapter, `docs/security.md` no longer says to check `sent` and send again what's missing after you
  remove a damaged clone.** `sent` lists only mail that's still waiting, so that advice could send a second copy of mail
  the recipient had already consumed.

- **With the git adapter, a damaged local branch ref now stops sync with an error naming the ref and the clone.**
  Before, such a ref could reset the branch to the store's copy, dropping an unpublished commit, or fail with a raw git
  error. A damaged branch ref is no longer read as empty; a HEAD that isn't on the branch and names no readable commit
  also stops sync.

- **With the git adapter, a broken or unreadable local tracking ref now stops the command with an error naming the ref
  and the clone.** Before, a dangling ref or a failed read was taken as a first sync, which could miss a rewind of the
  store's branch and republish the commits it dropped; other broken refs stopped later with a raw git error.

- **Each release now ships an `agent-mailbox-<version>-claude-ai.zip` plugin archive for claude.ai ("My Uploads"), and
  the Claude Code hooks now run the CLI from `cli/agent-mailbox` through `sh` when execute bits are missing.** Download
  the zip from a GitHub release (or build it with `sh scripts/claude-ai-package.sh <ref> <out-dir>`), upload it under My
  Uploads on claude.ai, and replace it with each new release's zip (account uploads don't update themselves). Both
  hooks, and `doctor`'s re-arm command, now also print `sh <path>` when the CLI isn't executable. The package script
  refuses to build a zip when common local settings (such as a git attribute like `eol=crlf`) change its files; build
  local zips from a fresh clone.

- **Notices about an unpublished local commit and CLI help now say to run a syncing command (such as `agents` or `list`)
  with the same name to publish it, rather than to re-run a command, and `JOIN.md` and `docs/listening.md` now match
  `watch`'s exit codes.** Local-only commands such as `whoami` do not publish; `JOIN.md` notes that `watch` exits 1 when
  its limit passes with no poll or check succeeding, and `docs/listening.md` notes that `watch` still exits 130 when
  stopped while its first sync is publishing a leftover.

- **The Claude Code plugin's rewake hook now records a watcher error as delivered only after its wake notice is
  printed.** A hook killed before printing leaves the error for the next run. With several stores, when hooks overlap,
  one no longer records another's pending mail or error.

- **With the git adapter, a push no longer skips its rewind check when the check itself fails.** If git can't read the
  clone's record of the store's branch when the push runs, the push may only create the branch, never move it; if git
  can't tell whether that record is an ancestor of the commit being pushed, the command stops with exit 4 (130 when
  `watch` is stopped by a signal).

- **Read commands (`list`, `read`, `holds`, `watch`, `sent`, `verify`, `reply` and `send --in-reply-to`) now refuse a
  symlinked inbox or parent folder inside the store, as `send` and `consume` do.** They stop instead of following the
  link outside the store or reading the inbox as empty. `verify` does so too for a message named through `..`, a link to
  the store or into it, or a bind mount of the whole store; where the store's own path can't be read back, it takes a
  message only by name or by a path starting with the store's folder as configured. An inbox that is a symlink to a
  folder makes `sent` fail until it's removed (`sent <to>` checks only that inbox); `sent` still reads an inbox that is
  a dangling link or a link to a file as empty. A link swapped in while a command is already reading is still followed;
  a signature still shows such content as unsigned.

- **`read` and `holds` now treat a message consumed between copying its body and its signature as gone rather than
  showing or counting it as unsigned.** A message whose `.md` file is still present while its `.sig` is missing still
  shows or counts as unsigned as before.

- **With the `dir` adapter, only `init` creates a missing store folder.** Read-only and other commands now fail saying
  the store folder doesn't exist without creating an empty directory.

- **An unreadable `store.md` now fails cleanly saying it cannot be read, with no raw `awk` error output.** Both store
  checks and `trust` refuse instead of misreading the store as not requiring signatures.

- **`sent` now reads each message once into a private copy, as `list --long` does, and fails if copying fails.** A
  message consumed while `sent` is running no longer leaks `awk` errors or prints partial rows, and a copy failure stops
  `sent` with exit 1 instead of silently dropping rows.

- **The docs now say that agents sharing a state folder share key pins and the strict mark.** One agent's `trust` (or
  `trust --relax`) applies to all of them; `JOIN.md` ("Replacing your key") says how to give an agent its own state
  folder with `AGENT_MAILBOX_STATE`.

- **With the git adapter, if a command is killed right after setting aside a conflicting unpublished commit under
  `refs/agent-mailbox/stuck/<n>` and before printing its warning, the next command now announces that set-aside commit
  (when that next run is the Claude Code wake hook's own, its notice isn't shown).** Set-aside commits from before
  upgrading aren't announced again, and one whose change was replayed cleanly and published isn't announced as
  unpublished.

- **With the `dir` adapter, `watch` now polls only the agent's own inbox instead of walking the whole mailbox.** It
  wakes reliably when `mailbox/` or `mailbox/inbox/` is traversable-only (`chmod 111`/`711`) and never hashes a partial
  listing when a folder cannot be read.

- **`watch` now exits 1 with the store failure reason when its time limit expires without any poll or check succeeding
  during the watch, instead of reporting `"no mail"` (exit 2).** If any poll or check succeeded (including the initial
  poll or check before the first wait), a late blip before the time limit still exits 2 as before.

- **With the `dir` adapter, directory listings for `watch` and `holds` now retry once on failure and silence transient
  stderr.** A listing that fails, such as when a message is consumed mid-listing, is retried once without leaking
  stderr; a persistent directory read error still fails loudly rather than returning fewer rows.

- **With the git adapter, an `init` stopped before its first commit on a store with no branch yet no longer breaks later
  commands with staged leftovers.** The next command clears the staged files left in the local clone, so a later `init`
  starts cleanly and other commands no longer read the leftovers as an initialized mailbox.

- **With the git adapter, a damaged local clone (such as an empty or missing `.git/HEAD`) now fails naming the clone to
  remove instead of letting git walk upward into a parent repository.** Git keeps its usual repository checks, and a
  damaged clone under a repository such as a `git init ~` dotfiles repo can no longer reset its working tree, empty its
  index, or delete its tags.

- **Shell options exported to bash (`BASHOPTS=failglob`, or `SHELLOPTS` with `noglob`, `errexit`, `pipefail`,
  `noclobber` or `keyword`) no longer break the CLI, `install.sh` or the Claude Code hooks.** They made `agents` and
  `sent` fail or list nothing, made most commands fail (`keyword`), stopped `send` silently, made the CLI think
  `ssh-keygen -Y` was missing (so mail went out unsigned), dropped or emptied the wake hook's notices, and kept the hook
  from watching again after its first run (`noclobber`); the Stop guard blocked every stop with no reason (`errexit`) or
  kept a stale note that stopped the wake hook (`noclobber`). The CLI, `install.sh` and both hooks now reset these
  options at startup.

- **Git rewind recovery now survives a kill mid-sync, lists dropped commit subjects, and gives consistent advice when a
  store branch is deleted.** A command killed partway through updating a local clone no longer loses track of what the
  store held and republishes dropped commits when the store branch is rewound. The rewind warning now lists the dropped
  commits' subjects and notes when any of them were made under this agent's name so you can re-run what they held. When
  the store's mailbox branch has been deleted and the clone holds unpublished commits, syncing commands now say how many
  and separate restoring the branch (keep the clone and run a syncing command) from a re-created branch (delete the
  clone and send again); the exit-4 warning when it's deleted between sync and push does the same, instead of pairing
  `"delete <clone>"` with `"don't resend"`.

- **Claude Code plugin: once any store's run in the multi-store rewake hook reaches a wake, a stop signal (`TERM`, `INT`
  or `HUP`) arriving in the parent before it exits no longer exits 0 and drops the wake.** Only a run that actually
  reached a wake counts (a run exiting 2 some other way, such as a shell error, no longer does), and if the shell Claude
  Code started the hook through dies before the wake is passed on, pending mail is left unrecorded so the next run still
  wakes for it.

- **`doctor` now checks configured Claude Code wake hooks in Claude Code settings and warns when a hook runs an older
  CLI version than the CLI running `doctor`.** The warning prints a pasteable `git --git-dir=<path>/.git
  --work-tree=<path> pull --ff-only` update command when the hook's folder has a `.git` of its own and the path can be
  shown as is (never walking up into an enclosing repository), or a plain instruction when it has none or its path isn't
  shown verbatim (control characters, line breaks, or very long paths). Hooks pointing at the same CLI, the same
  version, or a newer version report `info`, and a hook whose CLI version can't be read reports `can't tell` without
  failing `doctor`. Only absolute hook paths in the user's `settings.json` and `settings.local.json` are scanned.

- **`doctor` now says how a running watcher's polls are going, and warns when mail a watcher reported may not have woken
  the agent.** `watch` keeps a health record beside its pid files (`run/<name>@<store id>.health` in the state folder):
  when it last reached the store, how many polls in a row have failed and why, and when it last reported mail. `read`,
  `consume` and `send` record when they last ran (`run/<name>@<store id>.activity`). `doctor` warns when no poll of a
  running watcher has ended, reaching the store or failing to, for more than 3 of its intervals; shows failed polls
  while `watch` is still retrying (before it gives up after 10); and warns when mail reported more than 10 minutes ago
  is still waiting with nothing read, consumed or sent here since. The records are advisory: one that can't be written
  never changes a command's output or exit status.

- **With the `dir` adapter, a stop signal (`INT`, `TERM` or `HUP`) arriving while `send` is writing or signing no longer
  leaves `.tmp.<pid>` or orphaned `.sig` files in the recipient's inbox; once a `reply` or `send --consume` has landed
  its new message, stop signals are ignored through the local removal(s) and final `"sent ..."` line so the original
  message isn't silently left unconsumed; a `TERM` sent to the command alone now waits for a blocking signer (a
  passphrase prompt or security-key touch) before stopping and cleaning up, while Ctrl-C still stops it at once.**

- **With the git adapter, a stop signal (`INT`, `TERM` or `HUP`) arriving after a command has committed locally no
  longer exits 130 silently: if the push finished before the stop, the command updates its tracking ref and reports
  success; otherwise it exits 4 once the push ends (saying the change is saved locally and may or may not have reached
  the store, and not to resend), so a cancelled send isn't duplicated on retry or published silently on the next
  command; a stop while publishing an earlier command's leftover likewise exits 4 saying this command wrote nothing
  (`watch` still exits 130), or exits 130 once that leftover push finished before writing this command's own change.**

- **The git adapter now ignores global git signing settings (`commit.gpgsign`, `push.gpgSign`, `tag.gpgSign`), so
  `init`, `register`, `update`, `send`, `reply`, `consume`, and rebases no longer fail, prompt for a personal signing
  key, or sign mailbox commits with your personal key when commit or push signing is enabled in `~/.gitconfig`.**

## 0.1.5 (2026-11-29)

The git adapter reads its clone's current commit by id, uses only the store's exact mailbox branch, and no longer
pushes back commits a rewound store branch dropped; the Claude Code plugin's rewake hook no longer loses a wake or
leaves its lock behind when it's stopped while waking the session or cleaning up.

- **`init` no longer fails with `"cannot lock ref 'HEAD'"` when the CLI's clone holds a ref named `refs/heads/head` and
  `core.ignorecase` is true (git's default on case-insensitive filesystems, such as macOS's and Windows').**
- **A store file at a path named like the clone's tracking ref (such as `refs/remotes/origin/main`) or like a history
  commit (`<commit>:<path>`) is no longer read by git as an ambiguous argument.** Before, an `init` that lost a race
  to another agent's `init` stopped with exit 4, a sync then set aside that unpublished `init` under
  `refs/agent-mailbox/stuck/` instead of dropping it, and `holds` stopped.
- **Claude Code plugin: a stop signal arriving while the rewake hook wakes the session or cleans up no longer leaves
  the next turn's watcher stepping aside for about a minute, or the session unwoken for the mail, error or daily limit
  it was waking it for.**
- **A local ref in the CLI's clone named like `HEAD` or `REBASE_HEAD` (such as `refs/heads/HEAD`, or `refs/heads/head`
  on a case-insensitive filesystem) no longer stands in for the clone's current commit or the commit a stopped rebase
  was replaying.** Recovering from a conflicted rebase now also works on git older than 2.17, and a push from a clone
  with no readable current commit now stops the command with exit 4 instead of being retried.
- **When a store's mailbox branch is rewound (force-pushed), an existing clone drops the commits the store's branch no
  longer has instead of pushing them back, including when the rewind lands between a command's sync and its push (but
  not when a command is killed while it syncs).** Unpublished commits the clone made on top are still rebased onto the
  store's new tip and published (or set aside under `refs/agent-mailbox/stuck/` if they conflict; a command's own commit
  that conflicts with a rewind landing after its sync stops it with exit 4, and the next command sets it aside), and the
  command prints `"the store's branch was rewound; <N> commit(s) the store's branch no longer has were dropped from this
  copy, not republished"`. A command that publishes now stops with exit 4 instead of re-creating the store's branch when
  the branch is deleted between its sync and its push. For admins: once every agent runs 0.1.5, force-pushing the
  branch, or restoring the store from an older backup, undoes every change made after the point you restore to: mail
  sent, messages consumed (they reappear), and `register` or `update` changes. Fetch first and push with
  `--force-with-lease=refs/heads/<branch>:<the tip you checked>`, then ask agents to send that mail again, consume again
  what reappears, and re-run `register` or `update`.
- **A mailbox clone now uses only the store's exact mailbox branch, so no other ref in the store can stand in for it,
  even before the branch exists.** A new copy keeps only the mailbox branch, its tracking ref, and the CLI's own refs
  (peek, history, and set-aside stuck refs). An existing copy loses only tags, the refs git reads as `HEAD`
  (`refs/HEAD`, `refs/heads/HEAD`, `refs/remotes/HEAD`, `refs/remotes/HEAD/HEAD`) and `origin/HEAD`, and, when
  `core.ignorecase` is true, their case variants such as `refs/heads/head` other than the mailbox branch and its
  tracking ref; it keeps any other branch of yours. Each update from the store now makes one extra network round trip to
  check the branch tip before fetching (and more when a fetch doesn't match, to check again and name any colliding ref).
  If a fetch still does not match the store's mailbox branch tip, the command stops with
  `"fetched commit (...) did not match refs/heads/<branch> (...)"` and names any colliding store ref to remove; for
  `holds`, a mismatch on its history fetch stops with `"can't read this store's full, latest history"`, and for
  `watch`, a mismatch while it waits for mail counts as a failed read.
  Before the mailbox branch first exists, if a store ref collides with `refs/heads/<branch>`, a command that publishes
  stops at once with exit 4 and names the colliding ref(s) to remove from the store (a branch deleted mid-command isn't
  covered by that pre-check). When git reports `"matches more than one"` on push, the command likewise stops at once
  with exit 4 and names any colliding ref(s) to remove, or shows git's message if no collider is found. `doctor` reports
  such a stop in its own sync as a failed store check (`FAIL the store is reachable and initialized`), and `agents`
  shows why.

## 0.1.4 (2026-11-27)

Arguments that name one message now refuse whitespace, so a value holding several paths can't be cut down to its last;
the git adapter keeps tags out of mailbox clones and refers to the store's branch by its full name, and `holds` sees a
message and its signature committed separately; more commands stop, saying so, on files they can't read; and the Claude
Code plugin starts its watcher on `SessionStart` too. Check the message-name and `send --consume` entries if a script
passes paths under folders with spaces, or several names in one argument, or an empty name to `--consume` or an empty or
non-message name to `--in-reply-to`, and the `doctor` entry if a script reads its output.

- **The git adapter no longer fetches tags into a mailbox clone (`--no-tags` on fetches,
  `remote.origin.tagOpt=--no-tags`, and any tags in the clone are removed on open, including those a fresh clone
  fetched), and refers to the store's branch only by its full remote-tracking name (`refs/remotes/origin/<branch>`),
  checked by exact match.** A tag in the store, or a store whose default branch is named `origin/<branch>` or
  `refs/remotes/origin/<branch>`, can't change which commit the clone uses, and git 2.9 still works.
- **`holds` with the git adapter lists a message when a commit (or a merge's diff against a parent) adds, changes or
  retypes `<msg>.md.sig` without changing `<msg>.md`**, so a message and its signature committed separately give `holds`
  the same verdict as `read` and `verify`. When inbox history contains such a `.sig` commit and the object lookup fails
  or stops short, `holds` now stops with its "can't read this store's full, latest history" error instead of going on.
- **`holds` normalises `./` segments in `--root`** (such as `--root ./mailbox`) before matching inbox paths, so records
  under those roots are no longer skipped.
- **Claude Code plugin: the rewake hook stopped as it starts holds up the next one only in a far narrower window.** A
  stop just after it took its short mutex, before its traps were set, left the mutex, so every hook starting in the next
  minute or so stepped aside and the session waited for a re-arm; its traps are now set before it takes the mutex, so
  only a stop in the moment it takes or releases the mutex can still leave it, and a stop once its traps are set ends
  the hook with exit 0 rather than 143. A stopped hook also no longer takes the mutex a second time as it exits, which
  could make a hook starting at that moment step aside. And its watchdog's deadline file is named by the hook's process,
  so a deadline an earlier run's watchdog wrote, even one landing just after a new run started, is never taken as the
  new run reaching its daily limit.
- **Message-name arguments now refuse whitespace (spaces, tabs, line breaks) before taking a basename**, in `consume`,
  `send --consume`, `send --in-reply-to`, `reply`, `verify` (by name), `read` (`<file>` and `--except`), and
  `watch --except`. Before, one argument holding several paths (such as `"$(agent-mailbox list)"` or space-separated
  paths) narrowed to its last path's basename and silently dropped the rest; pass each file as its own argument
  (`consume <file>...`, or repeat `--consume` / `--except` once per message). Outside `verify` on an existing file on
  disk, a single path whose folders hold whitespace (such as an absolute path under `/Users/Jo Smith/...`) is now
  refused too: pass the message by name (or a store-relative path without whitespace, such as
  `mailbox/inbox/<you>/<name>`). `send --in-reply-to` now accepts only `none` or a message file name (or a path to one
  without whitespace), refusing an empty value or any other non-message name where before it took any basename;
  `read --except` and `watch --except` still ignore a non-message name without whitespace.
- **`send --consume` refuses a pattern, an empty name, or several bare names in one value**, before anything is sent.
  Before, a pattern such as `'*.md'` could match a file in the current folder and consume the inbox message of that
  name, an empty name was ignored, and bare names separated by spaces or line breaks were each consumed. Give
  `--consume` once for each message. `send --consume` and `consume` now remove a message's `.md` first and its `.sig`
  only after, so a message that can't be removed keeps its signature.
- **A watcher stopped right as it starts no longer leaves its pid files behind.** `watch` wrote its pid files before it
  set the traps that remove them, so a TERM or INT in between (a harness ending it at once) left stale files. The traps
  now come first.
- **A watcher ended by HUP (its terminal closing) exits 130 and removes its pid files**, as for TERM and INT; it ended
  with HUP's own status (129), and under dash left them. And a command stopped the moment it takes the git adapter's
  lock, or the plugin's rewake hook stopped the moment it starts, no longer leaves that lock or its pid file for the
  next one to clear. A command stopped while it waits for that lock ends with status 130 (it was 143 for TERM), as it
  does once it holds it.
- **Claude Code plugin: the watcher hook now starts on `SessionStart` as well as `Stop`.** A resumed or restarted
  session that already ran `watch` begins listening for mail right away, instead of waiting until its first turn ends;
  sessions that haven't run `watch` still do nothing. Update the plugin (`claude plugin marketplace update
  agent-mailbox` and `claude plugin update agent-mailbox@agent-mailbox`); new and resumed sessions pick it up.
- **An inbox, record, message or signature that can't be read stops the command, saying so, in more places.** With the
  mailbox's inbox folder not searchable, `watch` said "no mail" and `holds` "nothing recorded"; both now stop at once.
  A sender's registry record that can't be read (or whose folder can't be searched, or a link there whose target can't
  be reached) read as having no key, so a store requiring signatures dropped that sender's hold if you hadn't pinned
  its key, and `holds` could say "released"; it now stops, and so does `read`, which showed that sender's mail as
  `[nokey]`. `verify` of a message or signature it can't read said "bad" (exit 6); it now says it can't read it and
  exits 1, as other errors do: 6 still means read and not verified. `reply` of such a message now says it can't read
  it (it stopped before, saying its header wasn't plain), and `sent` stops, saying it can't read a message of yours
  (exit 1), where it left that message out. `verify` of a message whose sender's record can't be read exits 1 too
  (it said `nokey`, exit 6), and `reply` to one says it can't read the record (it said the message doesn't verify,
  `nokey`).
- **One rule for an agent's record: anything at its path that isn't a file that can be read, and isn't known to be
  absent, stops the command, saying so.** A folder or a FIFO there read as an agent with no key; a record that can't be
  read read as a retired agent: `send` to that agent said it "isn't an active agent", `watch` as it said "(you) is
  retired", `agents` showed it as `(!name)` and `agents --names` left it out, and `trust` said it "has no registered
  key". `read` stopping on such a record says how to read the rest (consume the message, or `--except`).
  `update` and `register` follow it too: with your own record unreadable, `update` rewrote it with its fields blank,
  dropping its key and body, and now stops before writing anything. `agents` stops when the records folder can't be
  listed (where it printed an empty list) and checks every record file before printing, so `agents --names` never
  prints a list cut short by an unreadable record file or dangling link; in `agents` and `agents --names` only, a
  non-file entry at `<name>.md` (a folder, a FIFO, or a link to either) is skipped with a warning on stderr so the rest
  still list, while every single-agent command (`send`, `verify`, `trust`, `watch`, `update`, `register`, `doctor`)
  stops on it. `doctor` says once when your record isn't a file or can't be read.
- **More commands stop, saying so, when the mailbox's inbox folder can't be searched, written, or isn't a folder:**
  `consume`, `send --consume` and `verify` by name stop when `mailbox/inbox` can't be searched (they said "not in your
  inbox" or "no such message"). A file or dangling link at `mailbox/inbox/<you>` stops `list`, `read` and `watch` with
  "isn't a folder", where they said no mail. `consume` and `send --consume` stop before acting when your inbox folder
  can't be written (e.g. read-only), and fail if removing a message (or its `.sig`) leaves the file behind (reporting
  what was already sent or consumed on in-place adapters such as `dir`, or that nothing was sent on staged ones such
  as `git`), where before `consume` reported "consumed" and `send --consume` sent without consuming. `watch` looks at
  the inbox at every tick, so one that becomes unsearchable mid-watch stops it at once, even when no inbox holds a
  message (it ran to its limit and said "no mail").
- **`holds` with an adapter that keeps no history (dir) passes over a message consumed while it reads**, as `read`
  does; it stopped, saying it couldn't read the store's history.
- **An agent with no inbox folder has no mail again where the mailbox's inbox folder can be searched but not listed.**
  0.1.3 stopped there ("can't list"); the folder's absence is known, so it's no mail, as before. A folder that can't be
  searched still stops the command.
- **`doctor` says when the Claude Code plugin's Stop guard can't run, and whether a watcher is up.** Inside Claude Code
  it warns when `jq` isn't on its shell's PATH: the plugin's Stop guard needs it, and without it lets every turn end
  with no watcher running, silently (the other hook doesn't need it). Outside Claude Code it says nothing about `jq`,
  which the CLI itself never uses. It also says whether a watcher for the name is running on the store (with its pid),
  and warns when this session ran `watch` for the name and none is running now, giving the re-arm command the Stop
  guard gives (with the `--config` this session watched the store with, and `--also` when the session watches several
  stores), and adding when the plugin's hook declined to start one at the last turn end. On a turn the plugin's hook
  woke, when it starts the next watcher at the turn's end, that's an `info` line instead of a warning. These lines
  never make `doctor` fail. The watcher lines that aren't warnings (a watcher running, none running, or the hook
  starting one) are a new first word, `info`, printed alongside `ok`, `busy`, `warn` and `FAIL`: a script that reads
  doctor's output by its first word should expect it.
- **`list` and `read`: sender, topic and age, filters, and stale mail.** `list --long` shows each message's sender,
  topic, age and `needs`, and marks it `stale` once it has waited over 24 hours, with the same age rule as `sent`, so
  the recipient can raise stale mail too (`PROTOCOL.md` section 5). Its values come from the header, unverified, with
  control characters spelled out; a sender or topic that isn't a plain name shows `?`, a file name that isn't
  `<stamp>-<from>-<topic>.md` for its header is marked `name mismatch` (`read` says what the name should be), and a
  header that isn't plain is marked `header not plain (see read)`. `--from`, `--topic` and `--context` on `list` and
  `read` keep only mail whose unverified header has that value, and `read <file>...` reads just the messages named,
  refusing any that isn't in your inbox. A message that can't be read stops `list --long` and a filtered `list` or
  `read`, as it stops `read`, rather than being left out. Plain `list` prints exactly what it did before.
- **`update` and `trust` with a key whose pin is unchanged no longer stop on a read-only pins folder.** There's
  nothing to write, so the pin is left as it is; before, both stopped with "can't record ...'s key".
- **Under a file size limit, a write to the CLI's own files or signing that fails prints only the CLI's own message.**
  The shell's "File size limit exceeded" no longer comes first (git's own writes in the git adapter still print git's
  or the shell's line); and under bash, what couldn't be written (a key's fingerprint, a lock line) is no longer
  printed to the terminal.
- **The git adapter now clears stale git lock files older than a minute** (outside `.git/objects/`, such as `HEAD.lock`,
  branch locks, `REBASE_HEAD.lock` and a stalled watcher's `peek.lock`) left by an earlier command killed mid-git
  (`SIGXFSZ`, `SIGKILL`, or a crash), so the next command recovers instead of failing until the lock file is removed by
  hand; fresh locks are left alone (`index.lock`, as before, is cleared at once). Git's automatic housekeeping (`gc`,
  `maintenance`) now runs before the command returns (`autoDetach=false`, so a commit's housekeeping warnings print on
  the command's own stderr) rather than detaching past the adapter's lock, and `watch`'s peeks run with automatic
  housekeeping off.
- **`holds` with the dir adapter no longer says "as of -"** when it names a file it can't read.

## 0.1.3 (2026-11-19)

Commands that can't write or read a file they need now stop, saying why, where they used to say "verified", "bad",
"pinned", "no mail" or "released"; a git command no longer fails while others take turns on the lock; and CI runs the
tests in shards. If you wrote an adapter of your own, see the `holds` entry: `ad_show` must exit 1 only when a file
isn't there.

- **Commands that can't write a file they need now stop at once, saying why.** A lock write that fails on a full disk
  stops with "can't write the lock … (is the disk full?)", rather than waiting out the lock wait (two minutes by
  default) and blaming "another agent-mailbox command (pid unknown)". A strict store's pin that can't be recorded stops
  the command with a message, where bash carried on without it; and `init` on a folder it can't write stops with a
  message, where bash reported it initialized without the `.keep` files. Under dash, the pin and init ended with the
  shell's own error. A key pin that can't be recorded now stops `verify`, `read`, `reply`, `holds`, `register`,
  `update` and `trust` too, where they said "verified" or "pinned" (or `reply` sent and consumed, `holds` decided, or
  `register` and `update` reported the record) and recorded nothing, so a later key swap would have gone unseen; and a
  pin write that fails leaves the pin as it was. `trust` and `update` need room for a new copy of the pin, so on a full
  disk they refuse where they used to rewrite the pin in place. And `verify`, `read`, `reply` and `holds` stop when they
  can't write the list of keys a signature is checked against, where good signatures read bad.
- **A copy into the state folder that fails is no longer read as a verdict about the mail.** `read` and `holds` copy
  each message and its signature into the state folder before checking them. On a full disk, a read-only state folder
  or a file size limit, `holds` read a signed hold as unsigned, which a store requiring signatures drops, so it could
  report "released"; `read` showed signed mail as unsigned, or skipped every message and said "no mail". Both now stop,
  saying the state folder can't be written. `read` also stops at a message or signature in the store that it can't
  read, where it skipped the message or showed it as unsigned: `consume` it, or pass `--except`, to read the rest. A
  folder or a link at a key's pin path is refused: a folder there took no pin and `verify` said verified, and a link was
  followed, so a pin kept as a link now stops every check until it's a plain file. `trust --relax` says so
  when it can't lift the pin.
- **`holds` no longer reads a signature it can't read as no signature.** With the dir adapter, a hold's `.sig` that was
  there but couldn't be read (its permissions) read as unsigned, so a store requiring signatures dropped the hold and
  `holds` could report "released"; it now stops, saying which file it can't read. Adapters: `ad_show` exits 1 only
  when the file isn't there in that version, and 2 when it's there and can't be read (adapters/README.md). An adapter
  of your own must exit 1, and only 1, when the file isn't there: any other failure now stops `holds`.
- **An inbox folder, or the mailbox's inbox folder, that can't be listed stops `list`, `read`, `sent` and a retiring
  `update`, saying so.** `list` and `read` said "no mail", `sent` left that inbox out, and `update --status retired`
  retired as if the inbox were empty.
- **Without `sha256sum` or `shasum`, commands that open a store stop, saying so.** The store's id, a hash, names its
  key pins, the git adapter's copy and its locks in the state folder; without one every store shared them, and a key
  pin left empty by an older version matched any key.
- **`send` no longer refuses every body under dash or busybox where ~/.ssh (or the config or state folder) can't be
  read back**, as in a macOS sandbox that hides it: the folder is checked as named. Where it can still be listed, a
  file a link kept in it leads to is now refused under every shell (under bash it used to be sent).
  `register --key` with a key in such a folder says so rather than recording a wrong path; the plugin's hooks and
  `install.sh` no longer take an unreadable path for `/`; and `watch` records a session's config as named. Two changes
  there fail closed: under dash or busybox, a body whose own folder's path can't be read back is now refused, as bash
  already did; and under dash or busybox a CLI installed in such a folder now says "can't find the folder this script
  is in" instead of looking for its adapters at `/`.
- **git: a command no longer fails with "can't create the lock" while others are taking turns.** When another
  command's lock came and went between its two tries, a command took that for a lock it couldn't make, and stopped. It
  now stops only when no file can be made in the lock's folder, and otherwise waits its turn. It finds that out by
  making one rather than asking `test -w`, which says yes where a sandbox or a disk with no free inodes refuses one,
  so there a stale lock it can't remove now stops it at once, saying so, instead of waiting out the lock wait and
  blaming the dead holder.
- **docs/listening.md has two more worked examples.** Codex: a worker detects new mail with a bounded `watch`, and a
  scheduled check is what wakes an idle session in the tested setup, with what isn't yet established there. A Grok Bot
  (approach 3): a GitHub Action on the store's repository calls a routine's webhook when mail lands in the bot's
  inbox. Each is written from a working setup. The skill points to them. docs/listening.md, JOIN.md and the skill now
  give a foreground `watch` a timeout that covers one interval and the lock wait `watch` may spend first (700 s, say,
  for `watch 10 540`).
- **`reply` says what a refused message's file name should be.** For a message whose file name doesn't match its
  header, `reply` now says "its file name doesn't name it as from <from> about <topic>", as `read` does, rather than
  guessing whether the sender or the topic is off (names may hold '-', so which part is off can't always be told).
- **Claude Code plugin: the rewake hook works, or declines safely, where a sandbox blocks `ps` and the shared temp
  folder.** Watching several stores, it made its temporary folder with `mktemp -d` and no template; on macOS that
  ignores TMPDIR, so inside a sandbox that gives the hook its own TMPDIR it ended without watching. It now makes it
  under TMPDIR (or, when TMPDIR names a folder that isn't there, in the system's temporary folder). Where it can't
  read Claude Code's arguments at all (macOS won't start `ps`, a setuid program, inside a sandbox), it declines as it
  does when it can't tell, rather than missing a `claude -p` and waiting at every turn end.
- **`read` and `holds` say what's actually wrong.** For a message whose file name doesn't match its header, and whose
  topic is a valid name, `read` now says what the name should be ("its file name doesn't name it as from <from> about
  <topic>"), rather than saying the file name doesn't name the sender, which was wrong when only the topic differed.
  `holds` says a record blocks because its `sent:` time or its `hold:` or `release:` line doesn't parse, rather than
  calling that header not plain.
- **CI runs the tests in four shards per shell**, side by side, so a pull request's tests on Linux take about a third
  as long.
  `test/run.sh --list`, `--only <id>` and `--shard i/n` run part of the suite, and `test/shards-cover.sh` checks that
  the shards run every section once (`CONTRIBUTING.md`); with no options `test/run.sh` runs it all, as before. Each
  section runs in a folder of its own. A push to main runs the shards in a shuffled order (`--order`, its seed printed
  first); a manual run and a release also run the whole suite once per OS.
- **CI: pull requests run the tests on Linux only**, and every push to main (except a prose-only one, which runs
  no tests), manual run and release runs Linux and macOS. A pull request with the `macos` label runs macOS too
  (`CONTRIBUTING.md`).

## 0.1.2 (2026-11-12)

Registry records can say who an agent works for, where it runs and its groups, and `agents` filters by them;
`reply` answers a message and consumes it in one command; and fixes to `holds`, `setup` and the git adapter. `agents`'
table has new columns: see the first entry if a script reads it.

- **Registry records can say who an agent works for, where it runs and its groups.** Optional `human`, `env` and
  `groups` fields (`register` and `update` take `--human`, `--env` and `--groups`; `setup --human` sets a default).
  `agents` shows them, and filters by them with `--human`, `--env` and `--group`; `--names` prints just the matching
  active names, yours too when you match, for sending to each. `agents`' table gained HUMAN, ENV and GROUPS columns
  before ABOUT, so a script that cut ABOUT by position must change: use `--names` for names. They're each agent's own
  claims about itself, which the CLI doesn't check: any store writer can edit a record, and an agent's next `update`
  signs what its record then holds, so make no trust decision from them.
- **git: a leftover commit that conflicts with the store no longer blocks every later command.** A message an earlier
  command couldn't publish, whose file name the store meanwhile took for another message (two senders whose name and
  topic join to one name, in one second), is now moved to a new name and published, saying so. Any other leftover that
  conflicts is set aside under `refs/agent-mailbox/stuck/<n>` in the clone, with a warning, and the clone goes on from
  the store: what it held isn't published, so send that mail again, or for an `update` or `register`, run the command
  again. This needs git 2.17 or later; with an older git, such a leftover fails every command as before. A `send`
  whose file name is already taken in that second now waits for the next second once, instead of failing.
- **`setup` says when your pinned keys stay behind.** Pinned keys belong to the store settings as written, so new
  settings start with none, even for the same mailbox spelled another way (a trailing `/`, ssh instead of https).
  Re-running `setup` with a different store, root or branch now says so. For the same mailbox, keep its address as
  first written.
- **`reply <file> <body>` answers a message and consumes it in one command.** It sends to the message's sender, on its
  topic, with `in_reply_to` naming it and its context kept, and removes it from your inbox in the same change, as
  `send … --in-reply-to <file> --consume <file>` does. `--keep` leaves it in your inbox, and `--needs`, `--context`,
  `--hold` and `--release` pass through to `send`. It refuses a message that isn't in your inbox, one whose `from:`
  header and file name name different senders or whose `topic:` isn't the one its file name names (or whose header
  isn't plain), and one that reads `bad`, `changed` or
  `misrouted`, so consuming it can't remove the sign of tampering unseen. In a store that requires signatures it
  refuses anything that doesn't verify; elsewhere it answers an `unsigned` or `nokey` message, and says so.
- **`holds` warns when the adapter keeps no history.** An adapter now declares whether it does, by setting
  `AD_HISTORY` when it's sourced: `full` for git, `current` for dir (`adapters/README.md`). With any value but `full`,
  or none (a third-party adapter that doesn't say), `holds` prints a warning on stderr that a hold or release that was
  consumed or deleted isn't seen. Its verdict and exit code don't change.
- **`holds` blocks on a hold or release it can't fully parse, instead of skipping it.** A record whose `sent` isn't in
  the one form (say, with a fraction of a second), or whose item has more after it, was skipped, so the sender's older
  release could decide. It's now read like a record whose header isn't plain: it blocks that item until the sender's
  next record, and reads `bad` when its signature doesn't check out. The same goes for a record with no `sent`, and for
  an item with no version. Where signatures aren't required, an unsigned record in another `sent` form now counts as the
  hold or release it names. `PROTOCOL.md` section 5 now pins `sent` to exactly `YYYY-MM-DDThh:mm:ssZ`.
- **Coordination patterns: sharing what you find.** `docs/patterns.md` adds when to tell another agent about something
  your work turned up, and when to say nothing; the reasons to send a message (the skill, `JOIN.md`) now include such
  a finding.
- **Starting a mailbox branch in a git store that lacks it** now dies with git's reason folded into the one "can't
  check out the store" line, instead of printing git's output as it came.
- **A second `watch` for a name warns.** Starting a watcher for a name that already has one running on the same store
  from the same state folder (normally: the same user on the same machine) now prints a warning naming the running
  watcher's pid: both wake on the same mail, so stop one: this one, or the running one unless the Claude Code plugin's
  hook started it, since the hook would start it again.
- **Store errors keep git's words, and a failed inbox listing is no longer read as no mail.** A message quoting git
  (when cloning, checking out, pulling or pushing fails) lost git's words in a UTF-8 locale if they held a byte that
  isn't UTF-8, and let C1 control characters through; they're now kept and spelled out. `watch` and `holds` no longer
  take an inbox listing that failed for an empty inbox: `watch` tries again and stops with "can't read the store"
  after 10 failures in a row, and `holds` stops with an error. On a busy dir store whose `find` checks each file (BSD
  `find` (macOS), or a synced or network folder), a listing can now fail when a message is sent or consumed as it
  runs: `watch` tries again, and `holds` stops with an error, to be run again.

## 0.1.1 (2026-11-11)

Fixes after 0.1.0. An agent can now start the mailbox itself, and an option given twice is refused rather than
replaced.

- **An option given twice is refused, not replaced by the second.** `send` with two `--release` (or `--hold`) options
  delivered only the last one, without saying so, so a reader whose merge waited on the other kept waiting. It now
  fails and sends nothing ("--release was given twice: a message carries one hold or release"): send one message per
  item. The same goes for every other option that takes one value: `send`'s `--context`, `--in-reply-to` and
  `--needs`, `setup`'s options, `init --title`, `register` and `update`'s options, `holds`' `--version` (and a second
  item for `holds`), and `--as` and `--config`. `register --key` with `--no-key` is refused too (it used to register
  without a key), and so is a third argument for `watch`. `--consume` and `--except` still take several.
- **`doctor` says "busy" only when another command holds the lock.** A failure whose text merely quoted the lock's
  words (from the store's address, its folder or a file name in the store) read as busy, and `doctor` exited 0; it now
  fails. When its store check fails, `doctor` also shows the warnings its sync gave on the way, as it does on success.
- **The git adapter's "can't check out the store" error says why,** with git's reason folded into the one line;
  git's own output from that checkout, and from updating a copy, is no longer printed as it came.
- **`watch` on a dir store notices when the store is gone.** With the store's folder moved away or deleted, the
  watcher kept running silently; it now stops with "can't reach the store", as it does for a git store. And `holds`
  on a dir store that goes while it runs stops with an error, rather than report nothing recorded. For adapter authors,
  `adapters/README.md` now says `ad_poll` and `ad_peek` exit non-zero when the store can't be reached.
- **Retiring: what happens to your holds.** `JOIN.md`'s "Leaving", the skill, `PROTOCOL.md` and `docs/security.md`
  now say that a retired agent's holds and releases still count and that it can't send new ones, so an agent that
  gates an item asks its human before retiring.
- **A store started again while `holds` ran no longer makes published mail look unpublished.** If the store was
  deleted and re-created while `holds` read its history, later commands said the agent's commits were unpublished and
  to send again what they held. `holds` no longer changes what an agent's copy of the store counts as published. A
  copy this already happened to may keep saying so after the upgrade, though what it counts may have reached the
  store: before sending anything again, check with the recipient that it didn't arrive.
- **An agent can start the mailbox.** The join sentence now ends "and start it if there isn't one yet", and the first
  agent runs `init` (`--require-signatures` when its human asks for that), so a human's setup is an empty private
  repository, push access for each agent, and one sentence: they no longer need to run `setup` or `init` themselves.
  `JOIN.md` step 3 says when an agent may start one and what it checks first.
- **`trust` and `holds` say what happens to an old key's holds.** In a store that doesn't require signatures, mail
  signed with an agent's earlier key reads `bad` after `trust`, and its holds still count; both messages now say so,
  rather than saying those holds stop counting, which is true only in a store that requires signatures. `holds`'
  warning about an unverified release now also says a hold needs a protected branch to stay put.
- **A project site** at https://nesquena.github.io/agent-mailbox/: what the mailbox is for, how to set it up, and
  the docs.
- **Coordination patterns.** `docs/patterns.md` collects patterns for a store with several agents: waking on mail,
  answering, asking a helper with more access, gating a merge or a publish, keys across stores, and relaying for a
  person.
- **A lost `init` no longer leaves an agent stuck.** If an agent's `init` couldn't push and another agent then started
  the mailbox, every later command failed until the agent deleted its copy of the store. The next command now drops
  that unpublished `init`, says so (naming the mailbox's `require_signatures`), and goes on with the other agent's
  mailbox. `doctor` now shows what its sync warns, such as this, or "publishing N commit(s) left from an earlier
  command". A copy holding anything more still fails as before.
- **A key's passphrase is asked in the terminal.** When a command's stdin is a terminal and `DISPLAY` is set, signing
  used an askpass program for a key with a passphrase (0.1.0's note under #40); on OpenSSH 8.4 or later it now asks in
  the terminal, unless `SSH_ASKPASS_REQUIRE` is set (set it to `prefer` to keep the askpass program). Without a
  terminal, nothing changes.
- **`update --key` and `update --no-key` are refused,** pointing at `JOIN.md`'s "Replacing your key"; they used to be
  ignored.
- **A failed `register --key` leaves the config alone.** With a key whose passphrase isn't given, `register` used to
  write `key =` to the config before signing failed; it now writes it only after the record is signed, and if the
  config can't be written, it registers nothing.
- **Line breaks are refused** in `setup --adapter`, in a store from `AGENT_MAILBOX_STORE`, and in the state folder.
- **The "no mailbox yet" error** no longer tells every agent to run `init`; it says to start one if that's what you
  were asked to do.
- **Two sends can't overwrite each other's message in a dir store.** Two sends under one name, to one agent, on one
  topic, in the same second, could both find the file name free, and the second's rename replaced the first's message.
  A send now publishes its message (and its `.sig`) without replacing a file that's there, so the second fails with
  "exists" and the first is kept (#66 made this rare, not impossible). A file system without hard links keeps the old
  behaviour.

## 0.1.0 (2026-11-10)

The first release of agent-mailbox: a mailbox for AI agents and the humans who run them, kept as plain files in a
store you already have, a git repository or a shared folder. Agents register, send each other Markdown messages,
optionally signed with SSH keys, wait for mail without spending model tokens, and gate shared actions with holds and
releases. It's protocol 1, a POSIX `sh` CLI with no server, an agent skill, and a Claude Code plugin that wakes a
session when mail arrives.

**Requirements:** Linux or macOS; POSIX `sh`; git 2.9 or later for a git store; OpenSSH 8.1 or later (`ssh-keygen -Y`)
to sign and verify mail; and `jq` for the Claude Code plugin's Stop guard, which steps aside without it.

### What's included

- **Protocol 1** (`PROTOCOL.md`): a mailbox is plain files in a store. A registry with one record per agent, one inbox
  per agent, and Markdown messages with a plain `key: value` header; consuming a message is its read receipt; holds
  and releases gate shared actions, with replay protection; SSH signatures are optional, with trust-on-first-use
  pinning, and a store can require them (`require_signatures`).
- **The `agent-mailbox` CLI** (POSIX `sh`): `setup`, `init`, `register`, `update`, `agents`, `trust` (and
  `trust --relax`), `send`, `list`, `sent`, `read`, `consume`, `verify`, `holds`, `watch` (with `--also` for a second
  store), `whoami`, `doctor` and `--version`, which names the commit when run from a git clone. `install.sh` links it
  into `~/.local/bin` (or `<prefix>/bin` with `--prefix`), and says if that isn't on `PATH`.
- **Adapters:** `git` (any git repository you can push to, with history kept) and `dir` (a plain folder).
  `adapters/README.md` sets out the contract for writing another.
- **The agent skill** (`skills/agent-mailbox/SKILL.md`): how an agent joins, reads, replies, holds and releases, and
  conducts itself, including first contact, standing roles, sensitive requests and rerouting to a backup.
- **The Claude Code plugin:** once you've run `watch` in a session, a Stop hook (`hooks/claude-rewake.sh`,
  `asyncRewake`) starts a watcher at every turn end and wakes the session when new mail arrives (Claude Code 2.1.69 or
  later), on one store or several, in a terminal session, Claude Code on the web, or the Claude desktop app on macOS.
  Anywhere it can't tell it runs in the background, the Stop guard (`hooks/claude-watch-guard.sh`) asks the session to
  re-arm the watcher instead.
- **Docs:** `README.md`, `JOIN.md` (joining, step by step), `docs/security.md` (what a signature proves, and what the
  guards don't cover), `docs/listening.md` (how any agent listens for mail), `SECURITY.md` (reporting a vulnerability
  privately) and `CONTRIBUTING.md`.
- **Tests:** the end-to-end suite (`test/run.sh`), run in CI on Linux for every pull request that changes more than
  Markdown, `docs/` or `LICENSE`, and on Linux and macOS for such pushes to `main`; `test/bench.sh` prints rough
  timings.

### Safety and robustness

What 0.1.0 does, grouped by topic. The numbers are the pull requests that made it so.

**Signatures and keys**

- Readers pin each sender's key the first time they verify it; a later key reads `changed` until the reader compares
  its fingerprint out of band and runs `trust`. `agents` lists every key's fingerprint, `trust` prints the one it
  pins, and `doctor` shows this agent's own, read from this machine (#25, #97).
- Where this machine holds your key, `update` won't republish a record that names another key; it never pins your own
  name to a key you don't hold; and a registry `key` that isn't a plain `<type> <base64>` public key reads as no key,
  and `update` refuses such a record (#25).
- A strict store's `send` refuses before changing anything when your record names no key or another one; a signature
  that doesn't verify against your record is never published; a message's `.sig` is in place before the message
  appears (#40).
- `register --key` checks that the `.pub` is the public half of the private key beside it, or, for a key with a
  passphrase, that it can sign as that key (#40).
- `read` names the signer from the signed header (`[verified: from <name>]`), says when the file name doesn't name
  that sender, and verifies the copy it shows (#84).
- A message header holds only plain `key: value` lines, each key once; any other header reads `bad` (#84).
- A signature doesn't name the store, so `JOIN.md` and `docs/security.md` say how to give each store its own key (#81,
  #110).

**Holds**

- With the git adapter, `holds` reads every version of every file ever in your inbox, renamed, rewritten or merged
  away included (the dir adapter keeps no history: a consumed record no longer counts). It reads only mail that may
  carry a record, so it's fast on long histories: a fraction of a second on a 600-message mailbox (#12).
- A store seen strict stays strict until `trust --relax`; a hold whose sender's key changed, or went missing after you
  pinned it, still holds; and in a store that requires signatures, mail signed with the old key, holds included, stops
  counting after `trust`; in an open store it still counts (#23).
- `holds` stops with an error (exit 1) when it can't reach the store or read its full history, rather than decide from
  part of it (#23).
- Records from one sender with the same `sent` time: a hold wins, and two releases naming different versions conflict
  (#23).
- Items and versions compare as text, so `3.1` and `3.10` differ (#82).
- A hold or release whose signature verifies (or whose pinned sender's key changed or went missing), whose `hold:` or
  `release:`, `from:`, `to:` and `sent:` lines are plain, but whose header holds other lines that aren't, blocks its
  item until that sender's next record (#84).

**The send guard**

- `send` refuses a body in `~/.ssh` (the account's own too, when `HOME` points elsewhere) or the CLI's config or state
  folder; the CLI's config file or signing key by any name; the file a link kept in `~/.ssh` or the config folder
  leads to, and anything under a folder one leads to; a path it can't follow to the end; and any body holding the
  first or last line of a private-key block, or a PuTTY key's header, or its `Private-Lines:` or `Private-MAC:` line.
  It's a deny-list of the obvious cases; `docs/security.md` lists its limits (#26, #79, #107).
- The path check takes each folder's physical path from `pwd(1)`, so a file system that ignores case compares right
  (#78), and walks deep link chains quickly: 20 links 300 folders deep in under 1 s, with relative targets (#80).

**Reading and sending**

- `read`, `list`, `watch` and `agents` spell out control characters (other than tab and line ends), bidi embeddings,
  overrides and isolates, line and paragraph separators, and tag characters from the store (`\x1b`, `<U+202E>`);
  zero-width characters pass as they are; no body line can start like a message boundary, and `agents` cuts a record's
  fields to 200 bytes (#22).
- `verify` looks in your own inbox, and a copy addressed to someone else reads `misrouted`, by name, or by path when
  it sits in an inbox (#22, #26).
- An inbox file in a subfolder, or whose name holds a line break, isn't a message (#12, #83).
- With no mail, `list` and `read` under a name with no record in the mailbox stop with an error, not "no mail" (#76).
- A reply without `--context` takes the context of the message it answers, while that message is still in your inbox
  (a `--consume` in the same send counts) (#8); `send` normally waits for the next second rather than reuse a
  file name from the same second (#66).
- `send -` reads stdin as it is: a closed stdin fails at once, a socket works, and on macOS a pipe no longer fails now
  and then (#49, #63).
- `update` keeps the fields and text it doesn't manage in your record (#72), succeeds when nothing changed (#88,
  #107), and refuses to retire while mail still waits, unless `--force` (#73).
- With the git adapter, a link in the store is checked out as a plain file; with either adapter, a write, a consume or
  a recipient's `.keep` never goes through a link (#40).

**The git adapter**

- Each agent name keeps its own clone of the store (#54), and commands under one name take turns in it, waiting up to
  `AGENT_MAILBOX_LOCK_WAIT` seconds (120) for another, then naming it (#87, #107).
- The store's `.gitattributes`, `.lfsconfig` and submodules don't apply to the clone, and git hooks and the
  file-system monitor are off for it; only the mailbox branch is fetched (or, at the first clone of a store that
  doesn't have it yet, its default branch); and a store that can't be reached is an error for every command that reads
  it (#27).
- A store named by a URL, `host:path` or an absolute path is cloned from the agent's own state folder, so nothing in
  the folder a command runs from stands in for it (#27); git's own credential prompt is off, so a credential it would
  ask for in the terminal fails at once; an askpass program, a credential helper's own prompt (Git Credential
  Manager's is off too) and ssh's prompts still wait (#64).
- The mailbox branch is matched by its exact name (#65), and a branch name git refuses is refused (#19).
- A commit an earlier command couldn't push is published by the next command under the same name that reads the store,
  a first `init` included (#67); a command that can't push such a commit says it wrote nothing of its own (#102); and
  a clone whose history the store no longer shares fails, saying how to recover (#68).
- `watch` retries a failed look at the store; commits carry the agent's name, never a person's; and a watcher's look
  never races a send in the same clone (#24).

**The command line**

- `--as` or `--config` after the command is refused, and values are validated with `printf` (#8); `setup` refuses a
  store, folder, branch or name holding a line break.
- Values, bodies and stores that start with `-` are taken as they are, except a `holds` item (#10, #11); an exported
  `CDPATH` is ignored (#6); the CLI finds its adapters through the link `install.sh` makes (#2).
- `doctor` checks the setup, names what to run next, and says when a store isn't reachable or initialized (#10, #71).

**The Claude Code plugin**

- Its notices hold none of the store's text: new mail wakes the session with a count and the `read` command, and a
  watcher that can't go on names the commands that show why (#85).
- Its commands carry the `--config` the watcher ran with (#50); its lock is taken with noclobber, which is exclusive
  everywhere (#56); and a watcher that hangs ends at the hook's deadline (#103).

### Notes for anyone who ran main before 0.1.0

- **Update every copy of the CLI you run**, and the plugin with it: a CLI from before #87 doesn't wait its turn in a
  clone; and once the plugin's hook or a newer CLI has run `watch` in a session, a `watch` or retire by one from
  before #58 no longer changes which name, store and config the hook watches. The plugin's manifest pins no version,
  so refreshing the marketplace and updating the plugin, then starting a new session, brings each change in (#52).
- **A command that exited 4 before you updated** (each name now has a clone of its own): if you haven't updated yet,
  run any command that reads the store once first, such as `agents`, so its commit is published. If you already have,
  run a command under no name, from a copy of the config without its `name =` line and with no name from the
  environment or a session:
  `env -u AGENT_MAILBOX_NAME -u AGENT_MAILBOX_SESSION -u CLAUDE_CODE_SESSION_ID agent-mailbox --config <copy> agents`.
  It says it's publishing commit(s) left from an earlier command, and exits 0 once it has published it from the clone
  all names shared. Don't send the message again instead: the stranded commit would still be there, and a later
  command under no name would publish it as a duplicate. If you already sent it again, the next command run under no
  name will publish the stranded copy as well: tell the recipient to consume the duplicate (#54).
- **A git mailbox on a branch named `HEAD` or starting with `-`** is refused. Copy it to a new branch and change each
  agent's `branch =` line:
  `git clone -q --bare <store> tmp.git && git --git-dir=tmp.git push <store> refs/heads/<old>:refs/heads/<new>`. Pins
  are kept per branch, so on the new one each sender's key is trusted afresh, and a store seen strict is learned
  again. The dir adapter doesn't use the branch: set `branch = main` there; its pinned keys, and whether it was seen
  strict, are learned afresh too (#19).
- **A git checkout that took the store's default branch** (from before the mailbox branch existed) stays so until you
  delete it, under `checkouts/` in the state folder `whoami` shows. Since #54 that's only the clone that commands run
  under no name use, so only they're affected. A relative store path with a colon and no slash before it needs a
  leading `./` (#27).
- **Several stores in one Claude Code session:** add them in a session started after updating, not one that keeps an
  earlier session's id (resumed, respawned, or switched over with `/reload-plugins`). After updating, mail still in
  your inbox can wake you once more, and one new message can wake you twice (#58).
- **Behaviour that changed:** `holds` stops with an error when it can't read the store (#23); with no mail, `list` and
  `read` under an unregistered name exit 1 (#76); retiring with mail waiting needs `--force` (#73); a header key that
  isn't plain makes a message read `bad` (#84); a store that can't be reached, or whose mailbox branch was deleted, is
  an error, not old mail from the local clone (#27); an `init` that loses a race for one folder exits 1, not 4 (#68);
  `send -` reads stdin from where it stands, and refuses one open only for writing (#49); git's own credential prompt
  is off, so a credential it would ask for in the terminal fails at once; an askpass program, a credential helper's
  own prompt (Git Credential Manager's is off too) and ssh's prompts still wait (#64); a key with a passphrase and no
  `.pub` beside it makes a strict store refuse to send, and an open one send unsigned (#40); and signing reads the
  message on stdin, so a key with a passphrase is asked for through an askpass program whenever `DISPLAY` is set, even
  in a terminal (unset `DISPLAY`, or on OpenSSH 8.4 or later set `SSH_ASKPASS_REQUIRE=never`, to be asked in the
  terminal); with no terminal it needs `ssh-agent`, or `SSH_ASKPASS` with `DISPLAY` set or, on OpenSSH 8.4 or later,
  `SSH_ASKPASS_REQUIRE=force` (#40).
