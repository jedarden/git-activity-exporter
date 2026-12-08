#!/usr/bin/env bash
# Extraction-safe definition of done for git-activity-exporter.
#
# Runs from any checkout — including a shared working tree and a clean
# `git archive` extraction. The release-contract test files carry their
# manifest contracts as committed fixtures (see the status note in
# docs/notes/deployment.md), while live-sibling drift assertions are only
# useful when the sibling checkout is the exact intended revision. Isolate the
# test root so ambient sibling checkouts and uncommitted WIP cannot change the
# result. In a Git checkout, archive HEAD; in an archive-only checkout, copy
# the already extracted files.
#
# Scope: the release-contract and documentation surface
# (tests/test_release_workflow.py, tests/test_credential_rotation.py,
# tests/test_docs.py) plus the release-drift gate the contract's own test step
# runs. The wider tests/ suite contains additional live-sibling drift tests
# and environment-bound failures outside this contract; those are tracked on
# their own beads and are not part of this script's gate.
#
# Usage: scripts/definition-of-done.sh [--fast] [extra pytest args]
# --fast is accepted as a no-op alias so dispatch checklists can call this
# script uniformly; the selected surface already runs in tens of seconds.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

VERIFY_ROOT=$(mktemp -d)
trap 'rm -rf -- "$VERIFY_ROOT"' EXIT

if git -C "$ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    git -C "$ROOT" archive HEAD | tar -x -C "$VERIFY_ROOT"
else
    tar -C "$ROOT" -cf - . | tar -x -C "$VERIFY_ROOT"
fi

cd "$VERIFY_ROOT"

ARGS=()
for arg in "$@"; do
    if [ "$arg" = "--fast" ]; then
        continue
    fi
    ARGS+=("$arg")
done

# Deterministic interpreter behavior: no host pytest plugins.
export PYTEST_DISABLE_PLUGIN_AUTOLOAD=1

exec python3 -m pytest \
    tests/test_release_workflow.py \
    tests/test_credential_rotation.py \
    tests/test_docs.py \
    -q "${ARGS[@]}"
