- **`read` now hints at bare `read` and `list` when given an unexpanded glob pattern, and `help`/docs summarize the everyday loop and cross-reference `later` beside `watch --except`.**
  Passing a glob such as `read '*.md'` now tells you that `read` takes exact names and suggests `agent-mailbox read`
  or `agent-mailbox list`.
