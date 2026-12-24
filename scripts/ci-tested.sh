#!/bin/bash
# Prints `key` and `tested` for the CI workflow. The key names the committed content the tests can
# depend on: every file except the ones below. `tested` is true when a run in this repository already
# passed with the same key. Any doubt, such as a failed request, means false, so the tests run.
# A push counts only passes of its own branch: pull requests build on a cache, and main must not.
#   GITHUB_REPOSITORY  owner/name
#   GH_TOKEN           a token that can read Actions
set -euo pipefail
BRANCH=""
if [ "${GITHUB_EVENT_NAME:-}" = push ]; then BRANCH="$GITHUB_REF_NAME"; fi
export BRANCH
cd "$(dirname "$0")/.."
UNTESTED='^(docs/|site/|packaging/|[.]github/ISSUE_TEMPLATE/|[.]github/pull_request_template[.]md$|[^/]+[.]md$|LICENSE$|scripts/version[.]env$)'
KEY="$(git ls-tree -r HEAD | awk -F'\t' -v skip="$UNTESTED" '$2 !~ skip' | git hash-object --stdin)"
# A fork's run can upload any name, so only this repository's own runs count.
FOUND="$(gh api "repos/$GITHUB_REPOSITORY/actions/artifacts?name=tested-$KEY&per_page=100" \
  --jq '[.artifacts[] | select((.expired | not) and .workflow_run.head_repository_id == .workflow_run.repository_id and (env.BRANCH == "" or .workflow_run.head_branch == env.BRANCH))] | length' || echo 0)"
echo "key=$KEY"
if [[ "$FOUND" =~ ^[1-9][0-9]*$ ]]; then echo "tested=true"; else echo "tested=false"; fi
