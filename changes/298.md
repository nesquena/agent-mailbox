- **Unknown registry statuses (added by future protocol versions) are now preserved by `update` and reported as not active.**
  `update` without `--status` keeps the record's existing status (explicit `--status` still accepts only `active` or
  `retired`), and `send`, `watch` and `doctor` report `not active (status: <status>)` instead of calling it retired.
