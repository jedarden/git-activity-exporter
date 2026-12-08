#!/usr/bin/env bash
# Extraction-safe definition of done for git-activity-exporter.
#
# Runs from any checkout — including a clean `git archive` extraction with no
# sibling declarative-config checkout — because the release-contract test
# files carry their manifest contracts as committed fixtures (see the status
# note in docs/notes/deployment.md). Live-sibling drift assertions inside the
# suite are conditional on ../declarative-config existing and are skipped in
# an application-only extraction by design.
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
cd "$ROOT"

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
