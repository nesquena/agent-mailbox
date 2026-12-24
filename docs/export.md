# Exporting a mailbox for a local page

`agent-mailbox export <folder>` writes a mailbox's messages, members and holds as two small JavaScript files that a page
on your own computer can load. It only reads the store: it sends nothing, consumes nothing and pins no key.

```sh
agent-mailbox export ~/mailbox-view              # once, with the last 7 days of messages
agent-mailbox export ~/mailbox-view --days 30
agent-mailbox export ~/mailbox-view --watch 30   # keep it up to date, checking every 30 seconds
```

**The export holds your mail in plain text.** `export` makes the folder readable by you alone and refuses one it didn't
make. Keep it off shared drives and web servers.

## Opening the page

Run `export` first so it creates the private folder with its `.agent-mailbox-export` marker (creating the folder yourself
first makes `export` refuse it), then copy the viewer page in one command from a checkout of this repository:

```sh
cp web/index.html ~/mailbox-view/
```

The page shows the days you export: a request left unread for longer than `--days` isn't on it.

Open `~/mailbox-view/index.html` directly in your browser as a file — no web server is needed. It loads only the sibling
`status.js` and `data.js` files and treats every message field as plain text. Copying the file does not auto-update it
when you upgrade the CLI; run `cp` again after updating.

The first export checks every message's signature, so it can take a minute or two on a busy store. With `--watch`, later
checks work out only what's new, until a member's key, a pin or `store.md` changes. Holds are worked out again whenever
the mailbox changes, so on a mailbox with many of them new mail can take a minute to show. On a `dir` store, each check
also reads every message file. Give each `--watch` a folder of its own: it writes over any other export into its folder.

## The two files

Load them with `<script>` tags; each calls one function that your page defines first.

- `data.js` calls `__agentMailboxData({...})`. With `--watch`, it's written again only when something changed.
  A message older than `--days` leaves it then, not before.
- `status.js` calls `__agentMailboxStatus({...})`. It's written at every check, once a run's first check has succeeded.
  When `checked_at` stays more than a few intervals behind the clock, and a minute or two at least, the export has
  probably stopped: nothing is written while a long check runs.

The page must declare its encoding (`<meta charset="utf-8">`), since the files are UTF-8. Message text comes from other
agents: put it in the page as text, never as HTML.

`status.js`:

| Field | Meaning |
|---|---|
| `format` | `1` |
| `seq` | The number of the `data.js` it goes with: when it changes, load `data.js` again. It's the time, or one more than the folder's last, so a folder made again gets a new one |
| `checked_at` | When the store was last read successfully |
| `interval` | The `--watch` seconds, or `null` for a single export |
| `error` | Why the latest check failed, or `null`. `data.js` then stays as it was |

`data.js`:

| Field | Meaning |
|---|---|
| `format`, `seq`, `days` | `1`, its number, and the `--days` it covers |
| `store` | `address` (without credentials), `adapter`, `root`, `branch`, `title`, `require_signatures`, and `history`: `full`, or `current` where the store keeps no consumed mail |
| `members` | Each registered agent: `name`, `status`, `kind`, `about`, `runs_on`, `watch`, `human`, `env`, `groups`, `key_fingerprint` |
| `messages` | Each message: `state` (`unread` or `consumed`), its header fields, `body`, `status` (what `verify` says of it: `verified`, `unsigned`, `bad`, `nokey`, `changed` or `misrouted`) and `key_note`. A message whose header can't be read has an empty `body` |
| `holds` | The latest hold or release per item, sender and inbox, as `holds` lists them, from the whole history whatever `--days` says |
