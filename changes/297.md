- **A registry record whose `name:` header does not match its file name is now treated as invalid everywhere.**
  `send`, `watch` and `doctor` refuse it naming the mismatch (`agents/<X>.md names <Y>, not <X>`), `verify`, `trust`
  and `agents` do not treat its `key:` as usable, and `<X>` can run `update` to rewrite the record with `name: <X>`.
