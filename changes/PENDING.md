- **The `dir` adapter's `ad_peek` now prints a single-line error naming the folder when an inbox folder can't be read.**
  Before, `ad_peek` silenced `find`'s stderr and returned non-zero with no explanation; now it prints
  `agent-mailbox: can't read <folder>` without relaying raw `find` output.
