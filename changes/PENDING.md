- **`read`, `list`, `sent`, and `holds` now remove their temporary folders (`tmp.<cmd>.<pid>`) when stopped by `INT`,
  `TERM`, or `HUP`.** Before, interrupting those commands part-way could leave temporary directories behind in the
  state folder; now they clean up on every exit while keeping existing signal exit codes and releasing the git clone
  lock.
