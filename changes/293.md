- **`init`, `register` and `update` on a `dir` store now clean up when stopped by `INT`, `TERM` or `HUP`.** Before, a
  stop signal partway through left behind the folders and `.keep` files the command had just made.
