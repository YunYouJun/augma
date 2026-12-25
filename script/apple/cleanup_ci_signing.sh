#!/usr/bin/env bash
set -euo pipefail

if [[ -n "${RUNNER_TEMP:-}" ]]; then
  security delete-keychain "$RUNNER_TEMP/signing/ci.keychain-db" >/dev/null 2>&1 || true
  rm -rf "$RUNNER_TEMP/signing"
fi
