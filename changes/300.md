- **`setup` now refuses a symlinked or non-regular config file instead of replacing it.**
  Before, running `setup` against a symlinked config replaced the link with a regular file and left its target stale,
  and a FIFO at the config path was overwritten. Both `setup` and `register --key` now refuse symlinks and tell
  dotfiles users to pass the target with `--config` (or `AGENT_MAILBOX_CONFIG`), or replace the link with a copy of its
  target.
