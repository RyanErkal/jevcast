#!/bin/bash
# Prints `key` and `tested` for the CI workflow. The key names the committed content the tests can
# depend on: every file except the ones below. `tested` is true when a run in this repository already
# passed with the same key. Any doubt, such as a failed request, means false, so the tests run.
#   GITHUB_REPOSITORY  owner/name
#   GH_TOKEN           a token that can read Actions
set -euo pipefail
cd "$(dirname "$0")/.."
UNTESTED='^(docs/|site/|packaging/|[.]github/ISSUE_TEMPLATE/|[.]github/pull_request_template[.]md$|[^/]+[.]md$|LICENSE$|scripts/version[.]env$)'
KEY="$(git ls-tree -r HEAD | awk -F'\t' -v skip="$UNTESTED" '$2 !~ skip' | git hash-object --stdin)"
# A fork's run can upload any name, so only this repository's own runs count.
FOUND="$(gh api "repos/$GITHUB_REPOSITORY/actions/artifacts?name=tested-$KEY&per_page=100" \
  --jq '[.artifacts[] | select((.expired | not) and .workflow_run.head_repository_id == .workflow_run.repository_id)] | length' || echo 0)"
echo "key=$KEY"
if [[ "$FOUND" =~ ^[1-9][0-9]*$ ]]; then echo "tested=true"; else echo "tested=false"; fi
