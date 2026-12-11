- **Name, topic, context, hold/release, message file name, and header checks now run in the `C` locale (`LC_ALL=C`).**
  Before, under non-UTF-8 locales whose collation order puts uppercase letters or high bytes inside `[a-z]` or `[A-Za-z]`
  (such as `en_US.ISO8859-1` or `en_US.US-ASCII` with BSD `grep`), invalid names and topics like `Ab` or Latin-1 bytes
  were accepted, and under `en_US.UTF-8` a non-UTF-8 byte in an option value could trigger `tr: Illegal byte sequence`
  before validation.
