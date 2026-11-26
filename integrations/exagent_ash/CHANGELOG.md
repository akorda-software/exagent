# Changelog

## 0.1.0

- Build candidate ExAgent tools for public Ash 3 actions with schemas derived
  from their arguments and accepted attributes.
- Take actor and tenant from the host run context. Authorize each action and
  record lookup, classify reads and writes, and preserve uncertain write outcomes.
