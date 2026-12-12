- **`doctor` now reports a transient lock taken during its registration check as `busy` (exiting 0) instead of `FAIL`
  (exiting 1), matching its initial store check.** Non-lock store failures during the registration check still print
  `FAIL` (`the store can't be reached; run doctor again`) and exit 1.
