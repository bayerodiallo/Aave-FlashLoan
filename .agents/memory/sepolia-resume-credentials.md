---
name: Sepolia resume credentials
description: Keep signer credentials out of child-process environments when a deployment run resumes without signing.
---

Recovery paths that only need RPC verification must completely unset the signer environment variables before invoking external tools. Assigning an empty string is not equivalent: the variable remains present and is inherited by child processes.

**Why:** Shell checks can treat a set-but-empty secret differently from an unset secret, and child programs inherit both forms.

**How to apply:** When a Sepolia deployment resumes a saved transaction, remove signer variables before any RPC call; keep signing material only on the path that actually broadcasts a new deployment.
