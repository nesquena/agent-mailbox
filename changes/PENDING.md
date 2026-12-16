- **Refusals of a bad `root`, `adapter` or `branch` now name where the value came from and how to fix it.**
  `setup` and commands loading the store now name the source of a refused `root` or `adapter` (`--root`/`--adapter`,
  `AGENT_MAILBOX_ROOT`/`AGENT_MAILBOX_ADAPTER`, the config file, or the default for `adapter`), and `setup` now names
  the source for a refused `branch` too (commands loading the store already did). Each refusal now includes a fix hint
  (`--root`/`--adapter`/`--branch`, `unset AGENT_MAILBOX_*`, `agent-mailbox [--config <file>] setup ...`, or the
  install/`AGENT_MAILBOX_LIB` hint when no adapters exist in the adapter folder), and `doctor` now mentions unsetting
  `AGENT_MAILBOX_ROOT` when it is set.
