- **`register --key` now refuses an unreadable or symlinked config file instead of overwriting it.**
  Before, updating a config that could not be read dropped its existing settings and wrote only the `key =` line, and
  updating a symlinked config replaced the symlink with a regular file without updating its target. Both now fail
  without registering or modifying the config.
