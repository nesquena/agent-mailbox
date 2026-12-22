- **`verify -` and `--config -` now read a file named `-` instead of standard input.** `verify -` checks a file with that
  name in the current folder, and says `no such message -` when there isn't one. An unsearchable pins folder, or a state
  or config folder that can't be written, now gives only `agent-mailbox`'s own error, without extra lines from `rm` or
  `mv`.
