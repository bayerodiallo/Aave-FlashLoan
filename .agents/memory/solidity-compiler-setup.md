---
name: Solidity compiler setup
description: A workspace-root pnpm guard can block one-off compiler installs; use the system compiler when no project dependency is needed.
---

For one-off Solidity compilation in this pnpm monorepo, the package installer attempted `pnpm add solc` at the workspace root and pnpm rejected it with `ERR_PNPM_ADDING_TO_ROOT`. Installing the Nix system dependency `solc` succeeded without changing the workspace dependency files.

**Why:** Avoid adding a root package dependency solely to validate an isolated Solidity source file, while respecting pnpm's workspace-root guard.

**How to apply:** Prefer the Nix `solc` system dependency for standalone contract compilation. Add tracked Solidity tooling to a dedicated package only when it becomes a project-level build requirement.