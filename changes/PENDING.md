- **`setup` now keeps the config's `key =` line when the agent name is unchanged.**
  Before, re-running `setup` rewrote the config without `key =`, causing agents registered with `register --key` to send
  unsigned mail (or fail on a strict store); changing or clearing the name still drops `key =`, and `AGENT_MAILBOX_KEY`
  is never written into the config.
