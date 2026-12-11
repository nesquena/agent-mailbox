- **`init`, `register` and `update` on a `dir` store now ignore `INT`, `TERM` and `HUP` from their commit rename through exit.**
  A stop before that rename undoes what the run wrote and exits 130; once the rename starts (including `register --key`'s
  config update), stop signals are ignored so the command finishes with exit 0 instead of splitting the store or exiting
  130 after publishing.
