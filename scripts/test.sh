#!/bin/sh
# test: the one test entrypoint for everything that needs no container, the same command CI runs.
#
# Runs every images/base/test/*.test.sh suite and the node tests in tests/, each with a clean
# environment: the settings that would point a test at a real service (the agentsview and
# transcript secrets, the Hindsight address) are unset, and the directories a script writes by
# default are temporary. The container tests (images/base/test/test.sh <image>) need Docker and
# run in the publish workflow, not here.
#
# usage: sh scripts/test.sh [<suite path or tests/<name>.test.js>...]
#   With no argument everything runs. With arguments only the named files run.
#
# Quiet on success but for one summary line. On failure prints each failing suite's output and
# exits 1.
set -u

cd "$(dirname "$0")/.." || exit 1

sandbox=$(mktemp -d) || exit 1
trap 'rm -rf "$sandbox"' EXIT
mkdir -p "$sandbox/agentsview" "$sandbox/tmp"
unset AGENTSVIEW_PG_URL TRANSCRIPTS_URL TRANSCRIPTS_TOKEN HINDSIGHT_API_URL HINDSIGHT_CONFIG \
  OTEL_EXPORTER_OTLP_ENDPOINT DEV_DEFAULT_PLUGINS DEV_REPO_URL DEV_WORKSPACE
AGENTSVIEW_DATA_DIR="$sandbox/agentsview"
DEV_SECRETS_DIR="$sandbox/no-secrets"
TMPDIR="$sandbox/tmp"
export AGENTSVIEW_DATA_DIR DEV_SECRETS_DIR TMPDIR

if [ "$#" -gt 0 ]; then
  suites=""
  nodes=""
  for arg in "$@"; do
    [ -f "$arg" ] || {
      echo "test: no such test file: $arg" >&2
      exit 2
    }
    case "$arg" in
      *.test.js) nodes="$nodes $arg" ;;
      *.test.sh) suites="$suites $arg" ;;
      *)
        echo "test: not a test file (*.test.sh or *.test.js): $arg" >&2
        exit 2
        ;;
    esac
  done
else
  suites=$(find images/base/test -maxdepth 1 -name '*.test.sh' | sort)
  nodes=$(find tests -maxdepth 1 -name '*.test.js' | sort)
fi

ran=0
failed=0
for suite in $suites; do
  ran=$((ran + 1))
  if out=$(sh "$suite" 2>&1); then continue; fi
  failed=$((failed + 1))
  echo "FAIL $suite"
  printf '%s\n' "$out" | sed 's/^/    /'
done
if [ -n "$nodes" ]; then
  ran=$((ran + 1))
  # shellcheck disable=SC2086 # the list of node test files is split on purpose
  if ! out=$(node --test $nodes 2>&1); then
    failed=$((failed + 1))
    echo "FAIL node tests"
    printf '%s\n' "$out" | grep -vE '^(# (tests|suites|pass|cancelled|skipped|todo|duration_ms)|✔)' | sed 's/^/    /'
  fi
fi

if [ "$failed" -gt 0 ]; then
  echo "test: $failed of $ran job(s) failed"
  exit 1
fi
echo "test: $ran job(s) ok"
