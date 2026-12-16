- **The Claude Code wake hook now silently hands off to a fresh watcher at a later turn end once the running one is past 4 hours old, and clarifies the daily-limit wake.**
  Active sessions no longer get an empty once-a-day wake; the daily-limit notice now fires only for sessions with no
  turn end all day and states that there is nothing to do except end the turn so a new watcher starts.
