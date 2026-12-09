- **`doctor` no longer reports a running watcher's health record as stale after a second watcher for the same name and
  store exits.** When a second watcher stops while the earlier watcher still runs, it now restores the earlier watcher's
  health record alongside its pid files (keeping any newer `last_mail` report).
