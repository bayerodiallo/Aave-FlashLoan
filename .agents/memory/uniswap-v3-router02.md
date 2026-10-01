---
name: Sepolia SwapRouter02 ABI
description: The ABI and deadline behavior to preserve when calling Uniswap V3 SwapRouter02 on Sepolia.
---

The official Uniswap Sepolia deployment is SwapRouter02. Its `IV3SwapRouter.ExactInputParams` contains `path`, `recipient`, `amountIn`, and `amountOutMinimum`; unlike the legacy SwapRouter tuple, it has no router-side `deadline`.

**Why:** A mock using the legacy five-field tuple passed local tests but the real Sepolia router rejected the selector during simulation. The mismatch was only visible against the deployed router.

**How to apply:** Match the official SwapRouter02 ABI exactly, validate the transaction deadline in the caller before the flash loan and again in the callback, and keep a fork or selector-level integration check alongside mock tests.