#!/usr/bin/env bash
# Did the pull request behind this merge already run CI on exactly this tree?
#
#   scripts/ci-already-tested.sh <owner/repo> <merge-commit>
#
# Exit 0 only when it can show all of it: the commit is a merge, its content is the
# PR head's content, and CI passed on that head. Anything else, including an API that
# does not answer, exits 1 and the caller runs the full build.
#
# The last check keeps the caches alive. A cache saved by one PR is invisible to the
# others; only main's is shared. So when the newest SwiftPM cache is not on main, main
# has to run once to save it.
set -euo pipefail
repo="$1"; commit="$2"
no() { echo "$1 -> running the full build"; exit 1; }

head="$(git rev-parse --verify --quiet "$commit^2")" || no "not a merge commit"
[ "$(git rev-parse "$commit^{tree}")" = "$(git rev-parse "$head^{tree}")" ] || no "main moved under the PR"

runs="$(gh api "repos/$repo/actions/workflows/ci.yml/runs?head_sha=$head&event=pull_request&status=success" -q .total_count)" \
  || no "cannot read the PR's runs"
[ "$runs" -gt 0 ] || no "no passing CI run on $head"

caches="$(gh api "repos/$repo/actions/caches?key=swiftpm-&sort=created_at&direction=desc" \
  -q '.actions_caches[] | "\(.key) \(.ref)"')" || no "cannot read the caches"
newest="${caches%% *}"
grep -qxF "$newest refs/heads/main" <<<"$caches" || no "main has no copy of the newest SwiftPM cache"

echo "CI passed on $head, which has the same content -> skipping the macOS build"
