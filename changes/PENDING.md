- **`read`, `list --long`, `sent` and `holds` now remove their temporary folders when stopped by `INT`, `TERM` or `HUP`.**
  Before, stopping one of these commands part-way left `tmp.<cmd>.<pid>` (and `tmp.allowed.<pid>` during signature checks)
  behind in the state folder; now they remove them on any of these signals, and exit codes are unchanged.
