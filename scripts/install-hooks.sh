#!/bin/bash
# Installs the pre-push check for this clone and all its worktrees.
set -euo pipefail
cd "$(dirname "$0")/.."
hooks="$(git rev-parse --path-format=absolute --git-common-dir)/hooks"
mkdir -p "$hooks"
install -m 755 .githooks/pre-push "$hooks/pre-push"
git config core.hooksPath "$hooks"
echo "Installed the pre-push check in $hooks."
