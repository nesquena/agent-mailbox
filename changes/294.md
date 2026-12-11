- **The CLI and its hooks now run in the `C` locale, so names, topics, contexts, hold items and message file names are
  checked byte by byte.** Before, under a locale whose collation puts uppercase letters or other bytes inside `[a-z]`
  (such as `en_US.ISO8859-1` or `en_US.US-ASCII` on macOS), values such as `Ab` passed those checks. Messages from tools
  the CLI runs (such as `git` and `ssh-keygen`) now come in English.
