#!/usr/bin/env bash
# One-time setup for a fresh clone. OWNER-PROTECTED.
set -euo pipefail
cd "$(dirname "$0")"

# Verifier-integrity guard as a git commit-msg hook.
git config core.hooksPath .githooks
chmod +x .githooks/commit-msg scripts/guard.sh scripts/mem-gate.sh scripts/ci/*.py 2>/dev/null || true
echo "hooks: core.hooksPath = .githooks (commit-msg runs scripts/guard.sh)"

# Signing: personal values stay out of the repo.
if [ ! -f Config/Signing.local.xcconfig ]; then
  echo "signing: copy Config/Signing.local.xcconfig.example to Config/Signing.local.xcconfig and set DEVELOPMENT_TEAM"
fi

command -v xcodegen >/dev/null || echo "missing: xcodegen (ask the owner before installing)"
