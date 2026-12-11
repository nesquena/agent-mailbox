- **`init`, `register` and `update` on a `dir` store now clean up newly created folders and `.keep` files when stopped
  by `INT`, `TERM` or `HUP` under `dash` and BusyBox `ash`.** Before, those shells exited without running the cleanup
  `EXIT` trap on an untrapped stop signal, leaving newly created folders and `.keep` files behind.
