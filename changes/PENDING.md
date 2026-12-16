- **The wake hook now records its CLI path (`rewake/<name>/cli`) only after acquiring the lock.**
  Before, a second hook copy that declined or stepped aside could still overwrite the record read by `doctor`, making
  its "last ran" CLI path flip between installs.
