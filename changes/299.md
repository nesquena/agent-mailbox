- **Registry record diagnostics and `update` no longer suggest or allow adopting an unconfirmed key on a mismatched record.**
  `doctor`, `send` and `watch` now suggest `update` for a mismatched `name:` only when the record has no key or matches
  this machine's own key, and `update` refuses to rewrite a mismatched `name:` when the record names a key this machine
  cannot confirm. Records with CRLF or unclosed headers now report that the header cannot be read (instead of
  `names <none>`), and a `name:` line differing only by whitespace or a carriage return says so directly.
