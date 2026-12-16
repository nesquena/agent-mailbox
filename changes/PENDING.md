- **`watch` now exits promptly when stopped by `INT`, `TERM` or `HUP` during its sleep interval.**
  Before, a signal sent to the watcher's PID waited until the current `sleep` finished (up to the full interval); now
  `watch` waits on the backgrounded `sleep` so the signal interrupts it immediately, kills the `sleep` child, cleans up
  its pid files, and exits 130.
