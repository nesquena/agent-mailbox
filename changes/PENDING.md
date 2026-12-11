- **`init`, `register` and `update` on a `dir` store now treat their final write as a commit point under `INT`, `TERM` and `HUP`.**
  A stop before that write (`store.md`, the agent record, or the config update for `register --key`) undoes what the run
  wrote and exits 130, without leaving `register --key` split across the config and store or a signed `update` or
  `register` with a mismatched or orphaned `.sig`; a stop once that write has landed is ignored until exit so the
  command finishes with exit 0 instead of exiting 130 after publishing. A stop arriving during an error exit also keeps
  exit 1 and completes cleanup.
