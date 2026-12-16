- **A file name holding `*`, `?` or `[` now says that commands take exact names, not globs, and points at `list`; `read` also points at bare `read` for all mail.**
  `help` and the README now give the everyday loop (read, act, then `reply`, `send --consume` or `later`), and
  `watch --except` points at `later` for setting mail aside across restarts.
