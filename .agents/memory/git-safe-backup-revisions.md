---
name: Git-safe backup revisions
description: Replit may create Git-safe backup commits during a task, advancing HEAD between tool calls.
---

Treat the current Git revision as mutable during a task. A Git-safe backup may commit working changes without an explicit shell commit, so a new file can become tracked and `HEAD` can advance while work continues.

**Why:** During audit-scope writing, a documentation-only backup commit advanced `HEAD` after the source baseline had been recorded. The scope needed to distinguish its code target from the later document commit.

**How to apply:** Before writing or finalizing any document that names the current revision, recheck `git rev-parse HEAD`, `git status`, and `git show --stat HEAD`. If the new commit is documentation-only, state the source baseline separately from the document commit.