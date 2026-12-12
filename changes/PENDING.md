- **Refusals of a bad `root`, `adapter` or `branch` now name where the value came from and how to fix it.**
  Both `setup` and commands loading the store now say whether a refused value came from `--root`/`--adapter`/`--branch`,
  `AGENT_MAILBOX_ROOT`/`AGENT_MAILBOX_ADAPTER`/`AGENT_MAILBOX_BRANCH`, the config file, or the default, and name the
  flag or variable to change or unset.
