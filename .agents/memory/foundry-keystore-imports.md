---
name: Foundry interactive keystore imports
description: Safely automating Cast's interactive key import in non-interactive workflows.
---

`cast wallet import --interactive` can wait for a controlling terminal even when stdin is piped. In non-interactive workflows, use a short-lived pseudo-terminal to feed the key and password, and discard the terminal transcript and stdout/stderr. Continue with the encrypted keystore and a password file rather than passing raw key material to Foundry commands.

**Why:** Cast's interactive prompt may read from `/dev/tty`, and the pseudo-terminal can echo entered text; hiding its transcript prevents key material from reaching logs.

**How to apply:** When creating an ephemeral Foundry keystore in CI, verify the PTY and timeout utilities are available, use a mode-restricted temporary directory and password file, and clean them up on exit.