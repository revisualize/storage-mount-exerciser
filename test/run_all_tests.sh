#!/usr/bin/env bash
# Path:     test/run_all_tests.sh
# Project:  storage-mount-exerciser
# Revision: 3
# Updated:  2026-12-12
# Purpose:  The single test entry point for this repository. CI runs exactly
#           this command, and so can you, from any directory:
#
#               bash test/run_all_tests.sh;
#
#           Exits 0 only when every suite below passed. Each suite reports
#           how many tests it executed (a skipped test is not counted as
#           executed), and a suite that executed none fails
#           the run, here and in CI alike. When TESTS_EXECUTED_FILE is set, as
#           CI sets it, each suite also appends "<label><TAB><count>" to that
#           file. Scratch output goes to one temporary directory, removed on
#           exit.
#
# Suites:
#           bats test/, run with TAP output; executed = ok or not ok lines
#           that are not marked # skip.
set -euo pipefail;

project_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)";
cd "${project_root}";
work_directory="$(mktemp -d "${TMPDIR:-/tmp}/revisualized_tests.XXXXXX")";
trap 'rm -rf -- "${work_directory}"' EXIT;

fail() {
  echo "FAIL: ${1}" >&2;
  exit 1;
};

# Refuses a count of zero or a count that is not a number. A suite that ran
# nothing has not passed.
record_tests_executed() {
  local label="${1}";
  local count="${2}";
  if ! [[ "${count}" =~ ^[0-9]+$ ]] || [ "${count}" -eq 0 ]; then
    fail "suite '${label}' reported '${count}' tests executed";
  fi;
  echo "  executed: ${label}: ${count}";
  if [ -n "${TESTS_EXECUTED_FILE:-}" ]; then
    printf '%s\t%s\n' "${label}" "${count}" >> "${TESTS_EXECUTED_FILE}";
  fi;
};

run_bats_suite() {
  local planned_count;
  local executed_count;
  local skipped_count;
  local tap_file="${work_directory}/bats.tap";
  command -v bats > /dev/null 2>&1 || fail "bats is not installed; this repository's suite is written for bats";
  echo "== bats test/ ($(bats --version))";
  planned_count="$(bats --count test/)";
  bats --tap test/ | tee "${tap_file}";
  executed_count="$(grep -E -c '^(not )?ok [0-9]+' "${tap_file}" || true)";
  skipped_count="$(grep -E -c '^ok [0-9]+ .*# skip' "${tap_file}" || true)";
  executed_count=$((executed_count - skipped_count));
  echo "  planned: ${planned_count}, skipped: ${skipped_count}";
  record_tests_executed "bats test/" "${executed_count}";
};

run_bats_suite;

echo "All suites passed.";
