- **`send --in-reply-to` now refuses cleanly when the referenced inbox message can't be read, and unsigned sends no
  longer land beside an orphan `.sig` file.** Before, replying without `--context` to an unreadable message in your
  inbox leaked `awk`'s error and silently fell back to `context: general`, and an unsigned send could attach itself to a
  stale `<name>.md.sig` (making the recipient read it as `[bad]` or `[nokey]`); now `send` refuses unreadable/non-file
  reply targets unless `--context` is given, and avoids or refuses a target name whose `.sig` already exists without
  modifying the recipient's inbox.
