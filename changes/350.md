- **`update` now rewrites a registry record whose body contains a NUL byte identically across `awk` implementations.**
  Before, `awk` implementations differed on a NUL byte below the header (`original-awk` and `busybox awk` truncated the
  rest of the line while `gawk` and `mawk` kept it until shell substitution dropped the NUL byte), so the rewritten
  record varied by machine. `update` now reads the record through `tr '\000' '\015'`, matching the header readers and
  keeping all other headers and body text.
