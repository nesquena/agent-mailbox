- **Invalid registry `name:` messages and repair hints now handle leading whitespace, invisible Unicode characters, strict
  stores with keyless records, and passphrase-protected keys missing `.pub`.** Extra spaces or tabs (leading or
  trailing) now say `(extra spaces or tabs)` instead of blaming a trailing space or carriage return; no-break and
  zero-width spaces say `(extra spaces or invisible characters)` instead of printing an apparent self-contradiction; a
  keyless mismatched record in a strict store tells you to remove it and run `register` with a key instead of suggesting
  `update` (which refuses); and a passphrase-protected key missing `.pub` tells you how to restore `.pub` with
  `ssh-keygen -y` before running `update`.
