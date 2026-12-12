- **`update` without `--status` no longer writes an empty `status: ` line into a record that had none, and `doctor` now
  gives key-aware next-step advice for non-active unknown statuses.** Before, updating another field on a record with no
  `status:` line inserted a blank `status: ` line, and `doctor` reported `not active (status: <S>)` without telling the
  owner how to recover; now a missing `status:` line stays absent until `--status` is given, and `doctor` prints the
  same key-aware next step it gives for retired records.
