- **`holds` now checks calendar and clock ranges on `sent:` timestamps (month 1-12, valid day of month including leap
  years, hour 00-23, minute 00-59, second 00-60).** Before, an out-of-range timestamp matching the digit pattern (such as
  `2026-13-32T25:99:99Z` or `2026-02-29T00:00:00Z`) was accepted as a valid hold or release time. It is now treated like
  any other unparseable `sent:` value: a signed record blocks the item in delivery order (`whose sent: time doesn't
  parse`) until the sender's next valid record, and an unsigned one reads `bad` (dropped in strict stores).

- **`send` and `reply` now refuse an empty or whitespace-only `--needs` value.** Before, `--needs ""` wrote an empty
  `needs:` header line. Pass `--needs none` or omit `--needs` when nothing is needed back.

- **`sent` now checks that each listed message has a plain header (`hdr_ok`).** Before, `sent` parsed `sent:` and
  `needs:` from messages with malformed or duplicate header lines. Such messages now show `age ? header not plain`
  without displaying parsed header fields, matching how `list --long` reports them.
