#!/bin/sh
# lint: the one lint entrypoint, the same command CI runs.
#
# Runs shellcheck (config: the root .shellcheckrc) on every shell script under images/base and
# scripts, node --check on every .js file, and jq on every .json file that must parse. A file's
# shell is the one its first line declares: a shebang, or `# shellcheck shell=<sh|bash>` for a
# file that is sourced. Without shellcheck on PATH it falls back to `sh -n` / `bash -n` and says
# so (LINT_REQUIRE_SHELLCHECK=1, set in CI, makes that a failure).
#
# Quiet on success but for one summary line. On failure prints each failing file with the tool's
# output and exits 1.
set -u

cd "$(dirname "$0")/.." || exit 1

have_shellcheck=1
command -v shellcheck > /dev/null 2>&1 || have_shellcheck=0
if [ "$have_shellcheck" = 0 ] && [ "${LINT_REQUIRE_SHELLCHECK:-}" = 1 ]; then
  echo "lint: FAIL shellcheck is not on PATH" >&2
  exit 1
fi

checked=0
failed=0
list=$(mktemp) || exit 1
trap 'rm -f "$list"' EXIT

check() { # check <label> <file> <command...>
  label=$1
  file=$2
  shift 2
  checked=$((checked + 1))
  if out=$("$@" 2>&1); then return 0; fi
  failed=$((failed + 1))
  echo "lint: FAIL $file ($label)" >&2
  printf '%s\n' "$out" >&2
}

find images/base scripts -type f | sort > "$list"
while IFS= read -r file; do
  case "$file" in
    *.js)
      check "node --check" "$file" node --check "$file"
      continue
      ;;
    *.json)
      # devcontainer.example.json is JSONC: comments are allowed there.
      case "$file" in *devcontainer.example.json) continue ;; esac
      check "jq" "$file" jq -e . "$file"
      continue
      ;;
  esac
  first=$(head -n 1 "$file")
  case "$first" in
    '#!/bin/sh' | '#!/bin/sh '* | '#!/usr/bin/env sh' | '# shellcheck shell=sh') kind="sh" ;;
    '#!/bin/bash' | '#!/bin/bash '* | '#!/usr/bin/env bash' | '# shellcheck shell=bash') kind="bash" ;;
    '#!'*sh | '#!'*sh' '*)
      checked=$((checked + 1))
      failed=$((failed + 1))
      echo "lint: FAIL $file: unrecognised shebang '$first'" >&2
      continue
      ;;
    *) continue ;;
  esac
  if [ "$have_shellcheck" = 1 ]; then
    check "shellcheck -s $kind" "$file" shellcheck -x -s "$kind" "$file"
  else
    check "$kind -n" "$file" "$kind" -n "$file"
  fi
done < "$list"

find tests -type f -name '*.js' 2> /dev/null | sort > "$list"
while IFS= read -r file; do
  check "node --check" "$file" node --check "$file"
done < "$list"

if [ "$failed" -gt 0 ]; then
  echo "lint: $failed of $checked file(s) failed" >&2
  exit 1
fi
if [ "$have_shellcheck" = 1 ]; then
  echo "lint: $checked file(s) ok"
else
  echo "lint: $checked file(s) ok (shellcheck not on PATH: syntax checks only; CI runs shellcheck)"
fi
