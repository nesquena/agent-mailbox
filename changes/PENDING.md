- **`docs/listening.md` now matches recovery and signal behavior after a restart or interrupted leftover push.** It
  notes that losing the state folder also drops the git clone (and any unpublished commits), the strict-signature pin
  and `later` marks, that losing the config folder requires running `setup` again as well as replacing the key, and
  that a one-shot command stopped during a leftover push exits 4 if the push is cut off or 130 if it already finished.
