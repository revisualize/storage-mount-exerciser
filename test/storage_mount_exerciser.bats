#!/usr/bin/env bats
#
# ---------------------------------------------------------------------
# Path:         test/storage_mount_exerciser.bats
# Filename:     storage_mount_exerciser.bats
# Project:      storage_mount_exerciser
# Description:  Behavioural tests for the safety contract, the data-path
#               phases, exit-code selection, CSV history recording, and
#               whole scheduled runs against a stand-in share.
# Status:       experimental
# Revision:     7
# Updated:      December 2026
# Requires:     bats, bash 4.2 or newer
# Included by:  test/run_all_tests.sh
# Provides:     test coverage for storage_mount_exerciser.sh
# ---------------------------------------------------------------------
#
# Run with:  bash test/run_all_tests.sh
#
# The data path is exercised against a local directory, and whole runs
# against a stand-in share whose mount, umount, mountpoint, and findmnt
# are scripts in the test's own directory. That covers everything except
# the real mount and unmount commands, which need real storage and are
# called out as untested in the project writeup.
#

setup() {
  export EXERCISER_LIB_ONLY=1
  WORK="$(mktemp -d)"
  export WORK
  mkdir -p "${WORK}/bin" "${WORK}/marked" "${WORK}/unmarked"
  touch "${WORK}/marked/.mount_exerciser_scratch_area"
  dd if=/dev/urandom of="${WORK}/payload.bin" bs=1024 count=32 status=none

  export EXERCISER_HISTORY_FILE="${WORK}/history.csv"
  export EXERCISER_LOG_FILE="${WORK}/exerciser.log"
  source "${BATS_TEST_DIRNAME}/../storage_mount_exerciser.sh"
  csv_history_file="${WORK}/history.csv"
  log_file="${WORK}/exerciser.log"
  unset measured_milliseconds
  declare -gA measured_milliseconds=()
  exerciser_failed_phase=""
}

teardown() {
  rm -rf "${WORK}"
}

# ---------------------------------------------------------------------
# Safety contract
# ---------------------------------------------------------------------

@test "an unmarked scratch directory is refused" {
  run verify_scratch_marker "${WORK}/unmarked"
  [ "${status}" -ne 0 ]
}

@test "a marked scratch directory is accepted" {
  run verify_scratch_marker "${WORK}/marked"
  [ "${status}" -eq 0 ]
}

@test "a nonexistent scratch directory is refused" {
  run verify_scratch_marker "${WORK}/no_such_directory"
  [ "${status}" -ne 0 ]
}

# ---------------------------------------------------------------------
# Data path
# ---------------------------------------------------------------------

@test "a clean round trip through the data path succeeds" {
  run exercise_data_path "${WORK}/marked" "${WORK}/payload.bin" "${WORK}/readback.bin"
  [ "${status}" -eq 0 ]
}

@test "the round trip returns the bytes that were written" {
  exercise_data_path "${WORK}/marked" "${WORK}/payload.bin" "${WORK}/readback.bin"
  cmp "${WORK}/payload.bin" "${WORK}/readback.bin"
}

@test "every data-path phase records a duration" {
  exercise_data_path "${WORK}/marked" "${WORK}/payload.bin" "${WORK}/readback.bin"
  for phase in write read verify delete; do
    [ -n "${measured_milliseconds[${phase}]:-}" ]
  done
}

@test "the test file is removed from the scratch area afterwards" {
  exercise_data_path "${WORK}/marked" "${WORK}/payload.bin" "${WORK}/readback.bin"
  [ -f "${WORK}/marked/.mount_exerciser_scratch_area" ]
  [ -z "$(find "${WORK}/marked" -name 'exerciser_*' -print -quit)" ]
}

@test "a write that fails names the write phase" {
  mkdir -p "${WORK}/failing_bin"
  printf '#!/usr/bin/env bash\nexit 1\n' > "${WORK}/failing_bin/dd"
  chmod +x "${WORK}/failing_bin/dd"
  local data_path_status=0
  PATH="${WORK}/failing_bin:${PATH}" exercise_data_path \
    "${WORK}/marked" "${WORK}/payload.bin" "${WORK}/readback.bin" || data_path_status=$?
  [ "${data_path_status}" -eq 1 ]
  [ "${exerciser_failed_phase}" = "write" ]
}

@test "a scratch directory that does not exist fails the write phase" {
  local data_path_status=0
  exercise_data_path "${WORK}/no_such_directory" "${WORK}/payload.bin" "${WORK}/readback.bin" || data_path_status=$?
  [ "${data_path_status}" -eq 1 ]
  [ "${exerciser_failed_phase}" = "write" ]
}

# ---------------------------------------------------------------------
# Regression: integrity mismatch gets its own exit code
# ---------------------------------------------------------------------

@test "REGRESSION an integrity mismatch returns 3, not the generic 1" {
  printf '#!/usr/bin/env bash\nexit 1\n' > "${WORK}/bin/cmp"
  chmod +x "${WORK}/bin/cmp"
  PATH="${WORK}/bin:${PATH}" run exercise_data_path \
    "${WORK}/marked" "${WORK}/payload.bin" "${WORK}/readback.bin"
  [ "${status}" -eq 3 ]
}

@test "an integrity mismatch still removes the test file" {
  printf '#!/usr/bin/env bash\nexit 1\n' > "${WORK}/bin/cmp"
  chmod +x "${WORK}/bin/cmp"
  PATH="${WORK}/bin:${PATH}" exercise_data_path \
    "${WORK}/marked" "${WORK}/payload.bin" "${WORK}/readback.bin" || true
  [ -f "${WORK}/marked/.mount_exerciser_scratch_area" ]
  [ -z "$(find "${WORK}/marked" -name 'exerciser_*' -print -quit)" ]
}

# ---------------------------------------------------------------------
# CSV history
# ---------------------------------------------------------------------

@test "the history file is created with a header on first write" {
  append_history_row "row"
  head -n 1 "${csv_history_file}" | grep -q "^timestamp,protocol,outcome,failed_phase,"
}

@test "REGRESSION a failed run still records a history row" {
  declare -gA measured_milliseconds=([mount]=12 [write]=340)
  finish_run 1 FAIL read || true
  grep -q ",FAIL,read," "${csv_history_file}"
}

@test "an integrity mismatch is recorded as its own outcome" {
  declare -gA measured_milliseconds=([mount]=11 [write]=201 [read]=180)
  finish_run 3 INTEGRITY_MISMATCH verify || true
  grep -q ",INTEGRITY_MISMATCH,verify," "${csv_history_file}"
}

@test "a passing run is recorded as PASS with no failed phase" {
  declare -gA measured_milliseconds=([mount]=10 [write]=20 [read]=15 [verify]=5 [delete]=3 [unmount]=8)
  finish_run 0 PASS ""
  grep -q ",PASS,," "${csv_history_file}"
}

@test "unmeasured phases are empty fields, never a fabricated zero" {
  declare -gA measured_milliseconds=([mount]=12)
  run build_csv_row "2026-08-05T00:00:00Z" "nfs" "FAIL" "write"
  [[ "${output}" == "2026-08-05T00:00:00Z,nfs,FAIL,write,12,,,,," ]]
}

@test "the CSV column count matches the header column count" {
  declare -gA measured_milliseconds=([mount]=1 [write]=2 [read]=3 [verify]=4 [delete]=5 [unmount]=6)
  local row; row="$(build_csv_row "2026-08-05T00:00:00Z" "nfs" "PASS" "")"
  local header_fields row_fields
  header_fields="$(printf '%s' "${csv_header_line}" | awk -F, '{print NF}')"
  row_fields="$(printf '%s' "${row}" | awk -F, '{print NF}')"
  [ "${header_fields}" -eq "${row_fields}" ]
}

@test "history rows append rather than overwrite" {
  append_history_row "row_one"
  append_history_row "row_two"
  [ "$(wc -l < "${csv_history_file}")" -eq 3 ]
}

# ---------------------------------------------------------------------
# Timing and reporting
# ---------------------------------------------------------------------

@test "the millisecond clock gives a later reading after a pause" {
  local first_reading
  local second_reading
  first_reading="$(current_time_milliseconds)"
  sleep 0.1
  second_reading="$(current_time_milliseconds)"
  [ "${second_reading}" -gt "${first_reading}" ]
}

@test "the millisecond clock returns a bare integer" {
  run current_time_milliseconds
  [[ "${output}" =~ ^[0-9]+$ ]]
}

@test "the report line names only the phases that were measured" {
  declare -gA measured_milliseconds=([mount]=10 [write]=20)
  run build_report_line PASS
  [[ "${output}" == *"mount=10ms"* ]]
  [[ "${output}" == *"write=20ms"* ]]
  [[ "${output}" != *"verify="* ]]
}

@test "a timed phase records a duration on success" {
  run_timed_phase "probe" true
  [ -n "${measured_milliseconds[probe]:-}" ]
}

@test "a timed phase reports failure without exiting the shell" {
  local reached_after_failure=0
  run_timed_phase "probe" false || reached_after_failure=1
  [ "${reached_after_failure}" -eq 1 ]
  [ "${exerciser_failed_phase}" = "probe" ]
}

@test "sourcing with EXERCISER_LIB_ONLY does not execute a run" {
  run bash -c "EXERCISER_LIB_ONLY=1 source '${BATS_TEST_DIRNAME}/../storage_mount_exerciser.sh' && echo sourced_clean"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"sourced_clean"* ]]
}

# ---------------------------------------------------------------------
# Scheduled runs against a stand-in share
#
# These run the script the way cron does, with stand-in commands first
# on PATH for mount, umount, mountpoint, and findmnt. The stand-in mount
# builds a share tree inside its target directory and never mounts
# anything, so these tests are safe to run as root.
# ---------------------------------------------------------------------

make_stand_in_share() {
  mkdir -p "${WORK}/tmp" "${WORK}/outside"
  cat > "${WORK}/bin/mount" <<'STAND_IN'
#!/usr/bin/env bash
for mount_target; do :; done
scratch_relative="${EXERCISER_SCRATCH_RELATIVE:-monitoring/exerciser_scratch}"
touch "${mount_target}/.stand_in_mounted"
[ -z "${STAND_IN_CALL_LOG:-}" ] || printf 'mount\n' >> "${STAND_IN_CALL_LOG}"
if [ -n "${STAND_IN_SCRATCH_LINK:-}" ]; then
  ln -s "${STAND_IN_SCRATCH_LINK}" "${mount_target}/monitoring"
elif [ -n "${STAND_IN_INSIDE_LINK:-}" ]; then
  mkdir -p "${mount_target}/monitoring_real/exerciser_scratch"
  touch "${mount_target}/monitoring_real/exerciser_scratch/.mount_exerciser_scratch_area"
  ln -s monitoring_real "${mount_target}/monitoring"
else
  mkdir -p "${mount_target}/${scratch_relative}"
  touch "${mount_target}/${scratch_relative}/.mount_exerciser_scratch_area"
fi
exit "${STAND_IN_MOUNT_STATUS:-0}"
STAND_IN
  cat > "${WORK}/bin/umount" <<'STAND_IN'
#!/usr/bin/env bash
for mount_target; do :; done
[ -z "${STAND_IN_CALL_LOG:-}" ] || printf 'umount %s\n' "${*}" >> "${STAND_IN_CALL_LOG}"
if [ "${STAND_IN_UMOUNT_STATUS:-0}" -ne 0 ]; then
  exit "${STAND_IN_UMOUNT_STATUS}"
fi
if [ -n "${STAND_IN_PLAIN_UMOUNT_FAILS:-}" ] && [ "${1}" != "-l" ]; then
  exit 32
fi
find "${mount_target}" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
exit 0
STAND_IN
  cat > "${WORK}/bin/mountpoint" <<'STAND_IN'
#!/usr/bin/env bash
for mount_target; do :; done
if [ -n "${STAND_IN_MOUNTPOINT_STATUS:-}" ]; then
  exit "${STAND_IN_MOUNTPOINT_STATUS}"
fi
[ -e "${mount_target}/.stand_in_mounted" ] || exit 32
STAND_IN
  cat > "${WORK}/bin/findmnt" <<'STAND_IN'
#!/usr/bin/env bash
queried_path=""
while [ "${#}" -gt 0 ]; do
  if [ "${1}" = "-T" ]; then
    queried_path="${2}"
    shift
  fi
  shift
done
if [ -n "${STAND_IN_FINDMNT_TARGET:-}" ]; then
  printf '%s\n' "${STAND_IN_FINDMNT_TARGET}"
else
  printf '%s\n' "${queried_path%/"${EXERCISER_SCRATCH_RELATIVE:-monitoring/exerciser_scratch}"}"
fi
STAND_IN
  if [ -z "${STAND_IN_NO_HELPERS:-}" ]; then
    printf '#!/usr/bin/env bash\nexit 0\n' > "${WORK}/bin/mount.nfs"
    printf '#!/usr/bin/env bash\nexit 0\n' > "${WORK}/bin/mount.cifs"
    chmod +x "${WORK}/bin/mount.nfs" "${WORK}/bin/mount.cifs"
  fi
  chmod +x "${WORK}/bin/mount" "${WORK}/bin/umount" "${WORK}/bin/mountpoint" "${WORK}/bin/findmnt"
}

# extra_environment holds NAME=value entries that a test adds to the
# scheduled run's environment, such as an exported function.
extra_environment=()

run_as_scheduled() {
  make_stand_in_share
  run env -u EXERCISER_LIB_ONLY "${extra_environment[@]}" TMPDIR="${WORK}/tmp" PATH="${WORK}/bin:${PATH}" \
    EXERCISER_LOCK_FILE="${EXERCISER_LOCK_FILE:-${WORK}/exerciser.lock}" \
    EXERCISER_PAYLOAD_KB="${EXERCISER_PAYLOAD_KB:-16}" \
    EXERCISER_PHASE_TIMEOUT="${EXERCISER_PHASE_TIMEOUT:-10}" \
    bash "${BATS_TEST_DIRNAME}/../storage_mount_exerciser.sh" "$@"
}

@test "a scheduled run against a stand-in share passes and records one row" {
  run_as_scheduled
  [ "${status}" -eq 0 ]
  [ "$(grep -c ',PASS,,' "${WORK}/history.csv")" -eq 1 ]
}

@test "a scheduled run leaves no mount point or staging directory behind" {
  run_as_scheduled
  [ "${status}" -eq 0 ]
  [ -z "$(find "${WORK}/tmp" -mindepth 1 -print -quit)" ]
}

# ---------------------------------------------------------------------
# Scratch path containment
# ---------------------------------------------------------------------

@test "a scratch path that climbs out with .. is refused before mounting" {
  EXERCISER_SCRATCH_RELATIVE="../escaped" STAND_IN_CALL_LOG="${WORK}/calls.log" run_as_scheduled
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"EXERCISER_SCRATCH_RELATIVE"* ]]
  [ ! -e "${WORK}/calls.log" ]
  [ ! -e "${WORK}/history.csv" ]
}

@test "an absolute scratch path is refused" {
  EXERCISER_SCRATCH_RELATIVE="/etc" run_as_scheduled
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"EXERCISER_SCRATCH_RELATIVE"* ]]
}

@test "a scratch path with an empty segment, a dot segment, or a space is refused" {
  local refused_value
  for refused_value in "monitoring//exerciser_scratch" "monitoring/./exerciser_scratch" "monitoring/exerciser scratch"; do
    EXERCISER_SCRATCH_RELATIVE="${refused_value}" run_as_scheduled
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"EXERCISER_SCRATCH_RELATIVE"* ]]
  done
}

@test "an ordinary nested scratch path is accepted" {
  run validate_scratch_relative_path "monitoring/exerciser_scratch"
  [ "${status}" -eq 0 ]
}

@test "a scratch directory reached through a link out of the share is refused" {
  mkdir -p "${WORK}/outside/exerciser_scratch"
  touch "${WORK}/outside/exerciser_scratch/.mount_exerciser_scratch_area"
  STAND_IN_SCRATCH_LINK="${WORK}/outside" run_as_scheduled
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"goes through a link"* ]]
  [ -z "$(find "${WORK}/outside/exerciser_scratch" -type f -name 'exerciser_*' -print -quit)" ]
}

@test "a scratch directory on a filesystem other than the exerciser's mount is refused" {
  STAND_IN_FINDMNT_TARGET="/" run_as_scheduled
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"on a filesystem other than"* ]]
}

@test "a marker that is a link to a file elsewhere is refused" {
  rm -f "${WORK}/marked/.mount_exerciser_scratch_area"
  touch "${WORK}/elsewhere_marker"
  ln -s "${WORK}/elsewhere_marker" "${WORK}/marked/.mount_exerciser_scratch_area"
  run verify_scratch_marker "${WORK}/marked"
  [ "${status}" -ne 0 ]
}

# ---------------------------------------------------------------------
# The remote test file
# ---------------------------------------------------------------------

@test "a link planted at the old predictable test file name is never written through" {
  mkdir -p "${WORK}/outside"
  printf 'original\n' > "${WORK}/outside/precious"
  ln -s "${WORK}/outside/precious" "${WORK}/marked/exerciser_$(hostname -s)_$$.bin"
  exercise_data_path "${WORK}/marked" "${WORK}/payload.bin" "${WORK}/readback.bin"
  [ "$(cat "${WORK}/outside/precious")" = "original" ]
}

@test "a test file that is a link when the write starts is refused" {
  mkdir -p "${WORK}/outside" "${WORK}/link_bin"
  printf 'original\n' > "${WORK}/outside/precious"
  cat > "${WORK}/link_bin/mktemp" <<STAND_IN
#!/usr/bin/env bash
ln -s "${WORK}/outside/precious" "${WORK}/marked/exerciser_stand_in.bin"
printf '%s\n' "${WORK}/marked/exerciser_stand_in.bin"
STAND_IN
  chmod +x "${WORK}/link_bin/mktemp"
  PATH="${WORK}/link_bin:${PATH}" run exercise_data_path \
    "${WORK}/marked" "${WORK}/payload.bin" "${WORK}/readback.bin"
  [ "${status}" -eq 1 ]
  [ "$(cat "${WORK}/outside/precious")" = "original" ]
}

@test "a failed read removes the test file from the scratch area" {
  run exercise_data_path "${WORK}/marked" "${WORK}/payload.bin" "${WORK}/no_such_directory/readback.bin"
  [ "${status}" -eq 1 ]
  [ -z "$(find "${WORK}/marked" -name 'exerciser_*' -print -quit)" ]
}

@test "a failed write removes the partial test file from the scratch area" {
  mkdir -p "${WORK}/failing_bin"
  cat > "${WORK}/failing_bin/dd" <<'STAND_IN'
#!/usr/bin/env bash
for argument; do
  case "${argument}" in
    of=*) printf 'partial' > "${argument#of=}" ;;
  esac
done
exit 1
STAND_IN
  chmod +x "${WORK}/failing_bin/dd"
  PATH="${WORK}/failing_bin:${PATH}" run exercise_data_path \
    "${WORK}/marked" "${WORK}/payload.bin" "${WORK}/readback.bin"
  [ "${status}" -eq 1 ]
  [ -z "$(find "${WORK}/marked" -name 'exerciser_*' -print -quit)" ]
}

# ---------------------------------------------------------------------
# Runs that would check nothing exit 2 and say so
# ---------------------------------------------------------------------

@test "a payload of zero kilobytes is refused as a run that compares nothing" {
  EXERCISER_PAYLOAD_KB=0 run_as_scheduled
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"nothing"* ]]
}

@test "a phase timeout that is not a whole number is a configuration error" {
  EXERCISER_PHASE_TIMEOUT="ten" run_as_scheduled
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"EXERCISER_PHASE_TIMEOUT"* ]]
}

@test "a run that finds the lock held exits 2 and says nothing was checked" {
  exec 9> "${WORK}/exerciser.lock"
  flock -n 9
  run_as_scheduled
  exec 9>&-
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"another run holds the lock"* ]]
}

@test "an executed run with the library switch set refuses instead of exiting 0" {
  make_stand_in_share
  run env EXERCISER_LIB_ONLY=1 PATH="${WORK}/bin:${PATH}" \
    bash "${BATS_TEST_DIRNAME}/../storage_mount_exerciser.sh"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"EXERCISER_LIB_ONLY"* ]]
}

@test "a command line argument is refused" {
  run_as_scheduled --protocol smb
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"takes no arguments"* ]]
}

# ---------------------------------------------------------------------
# Lock file, cleanup, and history results
# ---------------------------------------------------------------------

@test "a lock file path that is a link is refused and its target is untouched" {
  mkdir -p "${WORK}/outside"
  printf 'original\n' > "${WORK}/outside/precious"
  ln -s "${WORK}/outside/precious" "${WORK}/linked.lock"
  EXERCISER_LOCK_FILE="${WORK}/linked.lock" run_as_scheduled
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"regular file"* ]]
  [ "$(cat "${WORK}/outside/precious")" = "original" ]
}

@test "cleanup reports a mount it could not detach" {
  make_stand_in_share
  mkdir -p "${WORK}/mount_point"
  touch "${WORK}/mount_point/.stand_in_mounted"
  mount_point_directory="${WORK}/mount_point"
  STAND_IN_UMOUNT_STATUS=1 PATH="${WORK}/bin:${PATH}" run cleanup_on_exit
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"${WORK}/mount_point"* ]]
}

@test "a history row that cannot be written is reported on stderr" {
  csv_history_file="${WORK}"
  run finish_run 1 FAIL read
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"could not append"* ]]
}

# ---------------------------------------------------------------------
# Inherited shell state
# ---------------------------------------------------------------------

@test "an exported function named like a helper does not answer for it" {
  local helper_name
  for helper_name in date mkdir dd rm mktemp flock findmnt timeout umask printf kill wait \
    cmp stat mount umount mountpoint rmdir dirname hostname; do
    rm -f "${WORK}/history.csv" "${WORK}/exerciser.log"
    extra_environment=("BASH_FUNC_${helper_name}%%=() { echo IMPOSTOR_${helper_name}; command ${helper_name} \"\$@\"; }")
    run_as_scheduled
    extra_environment=()
    [ "${status}" -eq 0 ]
    [[ "${output}" != *"IMPOSTOR"* ]]
    [ -f "${WORK}/history.csv" ]
    ! grep -q IMPOSTOR "${WORK}/history.csv" "${WORK}/exerciser.log"
  done
}

@test "sourcing the script does not turn on nounset in the caller" {
  run bash -c 'EXERCISER_LIB_ONLY=1 source "${1}"; printf "%s" "${never_set_variable}"; echo reached' \
    bash "${BATS_TEST_DIRNAME}/../storage_mount_exerciser.sh"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"reached"* ]]
}

# ---------------------------------------------------------------------
# The rest of the exit code contract
# ---------------------------------------------------------------------

@test "a failed mount exits 1 and records a FAIL row for the mount phase" {
  STAND_IN_MOUNT_STATUS=1 run_as_scheduled
  [ "${status}" -eq 1 ]
  grep -q ',FAIL,mount,' "${WORK}/history.csv"
}

@test "a failed unmount exits 1 and records a FAIL row for the unmount phase" {
  STAND_IN_UMOUNT_STATUS=1 run_as_scheduled
  [ "${status}" -eq 1 ]
  grep -q ',FAIL,unmount,' "${WORK}/history.csv"
}

@test "a passing run whose cleanup fails keeps its PASS row and exits 1" {
  mkdir -p "${WORK}/failing_rmdir_bin"
  printf '#!/usr/bin/env bash\nexit 1\n' > "${WORK}/failing_rmdir_bin/rmdir"
  chmod +x "${WORK}/failing_rmdir_bin/rmdir"
  PATH="${WORK}/failing_rmdir_bin:${PATH}" run_as_scheduled
  [ "${status}" -eq 1 ]
  grep -q ',PASS,,' "${WORK}/history.csv"
  [[ "${output}" == *"could not remove mount point"* ]]
}

@test "an unreadable SMB credentials file is a configuration error" {
  EXERCISER_PROTOCOL=smb EXERCISER_SMB_CREDENTIALS="${WORK}/no_such_credentials" run_as_scheduled
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"no_such_credentials"* ]]
}

@test "an SMB credentials path with a comma is refused before it reaches mount options" {
  printf 'username=lab\n' > "${WORK}/credentials,vers=1.0"
  EXERCISER_PROTOCOL=smb EXERCISER_SMB_CREDENTIALS="${WORK}/credentials,vers=1.0" run_as_scheduled
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"comma"* ]]
}

@test "an unknown protocol is a configuration error" {
  EXERCISER_PROTOCOL=ftp run_as_scheduled
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"ftp"* ]]
}

@test "a latency threshold that is not a whole number is a configuration error" {
  EXERCISER_WARN_MS="fast" run_as_scheduled
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"EXERCISER_WARN_MS"* ]]
}

# ---------------------------------------------------------------------
# Verify phase: only a byte difference is an integrity mismatch
# ---------------------------------------------------------------------

@test "a comparison that cannot run is a verify failure, not an integrity mismatch" {
  printf '#!/usr/bin/env bash\nexit 2\n' > "${WORK}/bin/cmp"
  chmod +x "${WORK}/bin/cmp"
  local data_path_status=0
  PATH="${WORK}/bin:${PATH}" exercise_data_path \
    "${WORK}/marked" "${WORK}/payload.bin" "${WORK}/readback.bin" || data_path_status=$?
  [ "${data_path_status}" -eq 1 ]
  [ "${exerciser_failed_phase}" = "verify" ]
  [ -z "$(find "${WORK}/marked" -name 'exerciser_*' -print -quit)" ]
}

@test "a comparison cut off by the phase timeout is a verify failure, not an integrity mismatch" {
  printf '#!/usr/bin/env bash\nsleep 20\n' > "${WORK}/bin/cmp"
  chmod +x "${WORK}/bin/cmp"
  phase_timeout_seconds=1
  local data_path_status=0
  PATH="${WORK}/bin:${PATH}" exercise_data_path \
    "${WORK}/marked" "${WORK}/payload.bin" "${WORK}/readback.bin" || data_path_status=$?
  [ "${data_path_status}" -eq 1 ]
  [ "${exerciser_failed_phase}" = "verify" ]
}

@test "a scheduled run whose comparison cannot run exits 1 and records a FAIL verify row" {
  printf '#!/usr/bin/env bash\nexit 2\n' > "${WORK}/bin/cmp"
  chmod +x "${WORK}/bin/cmp"
  run_as_scheduled
  [ "${status}" -eq 1 ]
  grep -q ',FAIL,verify,' "${WORK}/history.csv"
  ! grep -q 'INTEGRITY_MISMATCH' "${WORK}/history.csv"
}

# ---------------------------------------------------------------------
# Clock and timing
# ---------------------------------------------------------------------

@test "a clock that cannot give nanoseconds is refused before anything is mounted" {
  real_date="$(type -P date)"
  cat > "${WORK}/bin/date" <<STAND_IN
#!/usr/bin/env bash
if [ "\${1:-}" = "+%s%N" ]; then
  printf 'broken\n'
  exit 0
fi
exec "${real_date}" "\$@"
STAND_IN
  chmod +x "${WORK}/bin/date"
  STAND_IN_CALL_LOG="${WORK}/calls.log" run_as_scheduled
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"+%s%N"* ]]
  [ ! -e "${WORK}/calls.log" ]
}

@test "a clock reading that fails during a phase leaves its field empty and says so" {
  current_time_milliseconds() { printf 'broken'; return 1; }
  run run_timed_phase "probe" true
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"no usable clock reading"* ]]
  run_timed_phase "probe" true 2>/dev/null
  [ -z "${measured_milliseconds[probe]:-}" ]
}

@test "a clock that steps backward during a phase records no duration" {
  : > "${WORK}/clock_readings"
  current_time_milliseconds() {
    printf 'reading\n' >> "${WORK}/clock_readings"
    if [ "$(grep -c '' "${WORK}/clock_readings")" -eq 1 ]; then printf '5000'; else printf '4000'; fi
  }
  run_timed_phase "probe" true 2>/dev/null
  [ -z "${measured_milliseconds[probe]:-}" ]
}

@test "a phase that fails still records how long it ran" {
  run_timed_phase "probe" false || true
  [ -n "${measured_milliseconds[probe]:-}" ]
}

@test "a failed mount records its duration in the history row" {
  STAND_IN_MOUNT_STATUS=1 run_as_scheduled
  [ "${status}" -eq 1 ]
  grep -E -q ',FAIL,mount,[0-9]+,' "${WORK}/history.csv"
}

@test "a phase command that ignores the timeout signal is killed" {
  cat > "${WORK}/bin/stubborn" <<'STAND_IN'
#!/usr/bin/env bash
trap '' TERM
sleep 30
STAND_IN
  chmod +x "${WORK}/bin/stubborn"
  phase_timeout_seconds=1
  local started_at="${SECONDS}"
  local phase_result=0
  PATH="${WORK}/bin:${PATH}" run_timed_phase "probe" stubborn || phase_result=$?
  [ "${phase_result}" -eq 1 ]
  [ "${exerciser_phase_status}" -eq 124 ] || [ "${exerciser_phase_status}" -eq 137 ]
  [ $((SECONDS - started_at)) -ge 1 ]
  [ $((SECONDS - started_at)) -lt 15 ]
}

# ---------------------------------------------------------------------
# Removal and delete
# ---------------------------------------------------------------------

@test "a removal that fails keeps the test file tracked and warns" {
  printf '#!/usr/bin/env bash\nexit 1\n' > "${WORK}/bin/rm"
  chmod +x "${WORK}/bin/rm"
  remote_test_file_path="${WORK}/marked/exerciser_unreachable.bin"
  touch "${remote_test_file_path}"
  PATH="${WORK}/bin:${PATH}" run remove_remote_test_file
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"could not remove test file"* ]]
  PATH="${WORK}/bin:${PATH}" remove_remote_test_file 2>/dev/null || true
  [ "${remote_test_file_path}" = "${WORK}/marked/exerciser_unreachable.bin" ]
  [ -f "${remote_test_file_path}" ]
  remove_remote_test_file
  [ -z "${remote_test_file_path}" ]
  [ ! -e "${WORK}/marked/exerciser_unreachable.bin" ]
}

@test "a delete that reports success but leaves the file is a delete failure" {
  real_rm="$(type -P rm)"
  cat > "${WORK}/bin/rm" <<STAND_IN
#!/usr/bin/env bash
for argument; do
  case "\${argument}" in
    "${WORK}/marked/"*) exit 0 ;;
  esac
done
exec "${real_rm}" "\$@"
STAND_IN
  chmod +x "${WORK}/bin/rm"
  local data_path_status=0
  PATH="${WORK}/bin:${PATH}" exercise_data_path \
    "${WORK}/marked" "${WORK}/payload.bin" "${WORK}/readback.bin" 2>/dev/null || data_path_status=$?
  [ "${data_path_status}" -eq 1 ]
  [ "${exerciser_failed_phase}" = "delete" ]
  [ -f "${remote_test_file_path}" ]
  local kept_test_file="${remote_test_file_path}"
  remove_remote_test_file
  [ ! -e "${kept_test_file}" ]
  [ -z "${remote_test_file_path}" ]
}

@test "a test file that has a second hard link when the write starts is refused" {
  mkdir -p "${WORK}/link_bin"
  printf 'original\n' > "${WORK}/marked/precious_neighbour"
  cat > "${WORK}/link_bin/mktemp" <<STAND_IN
#!/usr/bin/env bash
ln "${WORK}/marked/precious_neighbour" "${WORK}/marked/exerciser_stand_in.bin"
printf '%s\n' "${WORK}/marked/exerciser_stand_in.bin"
STAND_IN
  chmod +x "${WORK}/link_bin/mktemp"
  local data_path_status=0
  PATH="${WORK}/link_bin:${PATH}" exercise_data_path \
    "${WORK}/marked" "${WORK}/payload.bin" "${WORK}/readback.bin" 2>/dev/null || data_path_status=$?
  [ "${data_path_status}" -eq 1 ]
  [ "$(cat "${WORK}/marked/precious_neighbour")" = "original" ]
}

@test "the write and read open the test file without following a link, and the write is flushed" {
  real_dd="$(type -P dd)"
  mkdir -p "${WORK}/logging_bin"
  cat > "${WORK}/logging_bin/dd" <<STAND_IN
#!/usr/bin/env bash
printf '%s\n' "\${*}" >> "${WORK}/dd_calls.log"
exec "${real_dd}" "\$@"
STAND_IN
  chmod +x "${WORK}/logging_bin/dd"
  PATH="${WORK}/logging_bin:${PATH}" exercise_data_path \
    "${WORK}/marked" "${WORK}/payload.bin" "${WORK}/readback.bin"
  grep -q 'oflag=nofollow' "${WORK}/dd_calls.log"
  grep -q 'conv=fsync' "${WORK}/dd_calls.log"
  grep -q 'iflag=nofollow' "${WORK}/dd_calls.log"
}

# ---------------------------------------------------------------------
# Cleanup
# ---------------------------------------------------------------------

@test "a refusal after mounting whose cleanup cannot detach exits 1" {
  STAND_IN_FINDMNT_TARGET="/" STAND_IN_UMOUNT_STATUS=1 run_as_scheduled
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"could not detach"* ]]
}

@test "cleanup still detaches when the mount point check itself errors" {
  make_stand_in_share
  mkdir -p "${WORK}/mount_point"
  touch "${WORK}/mount_point/.stand_in_mounted"
  mount_point_directory="${WORK}/mount_point"
  STAND_IN_MOUNTPOINT_STATUS=1 STAND_IN_CALL_LOG="${WORK}/calls.log" PATH="${WORK}/bin:${PATH}" cleanup_on_exit 2>/dev/null || true
  grep -q '^umount' "${WORK}/calls.log"
}

@test "cleanup that needs a lazy detach says so" {
  make_stand_in_share
  mkdir -p "${WORK}/mount_point"
  touch "${WORK}/mount_point/.stand_in_mounted"
  mount_point_directory="${WORK}/mount_point"
  STAND_IN_PLAIN_UMOUNT_FAILS=1 PATH="${WORK}/bin:${PATH}" run cleanup_on_exit
  [[ "${output}" == *"lazy"* ]]
}

@test "a cleanup check that hangs is cut off by the timeout" {
  make_stand_in_share
  printf '#!/usr/bin/env bash\nsleep 30\n' > "${WORK}/bin/mountpoint"
  chmod +x "${WORK}/bin/mountpoint"
  mkdir -p "${WORK}/mount_point"
  mount_point_directory="${WORK}/mount_point"
  phase_timeout_seconds=1
  local started_at="${SECONDS}"
  PATH="${WORK}/bin:${PATH}" cleanup_on_exit 2>/dev/null || true
  [ $((SECONDS - started_at)) -lt 15 ]
}

@test "phase commands do not inherit the lock descriptor" {
  real_dd="$(type -P dd)"
  mkdir -p "${WORK}/probe_bin"
  cat > "${WORK}/probe_bin/dd" <<STAND_IN
#!/usr/bin/env bash
if [ -e /proc/self/fd/200 ]; then printf 'inherited\n' >> "${WORK}/fd_probe.log"; fi
exec "${real_dd}" "\$@"
STAND_IN
  chmod +x "${WORK}/probe_bin/dd"
  PATH="${WORK}/probe_bin:${PATH}" run_as_scheduled
  [ "${status}" -eq 0 ]
  [ ! -e "${WORK}/fd_probe.log" ]
}

# ---------------------------------------------------------------------
# Configuration bounds and refusals
# ---------------------------------------------------------------------

@test "a payload above the ceiling is refused before anything is staged" {
  local refused_value
  for refused_value in 1048577 18446744073709551617 999999999999999999999999; do
    EXERCISER_PAYLOAD_KB="${refused_value}" STAND_IN_CALL_LOG="${WORK}/calls.log" run_as_scheduled
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"EXERCISER_PAYLOAD_KB"* ]]
  done
  [ ! -e "${WORK}/calls.log" ]
}

@test "a phase timeout or latency threshold above its ceiling is refused" {
  EXERCISER_PHASE_TIMEOUT=18446744073709551617 run_as_scheduled
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"EXERCISER_PHASE_TIMEOUT"* ]]
  EXERCISER_WARN_MS=99999999999999999999 run_as_scheduled
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"EXERCISER_WARN_MS"* ]]
}

@test "an explicitly empty scratch path is refused, not replaced by the default" {
  EXERCISER_SCRATCH_RELATIVE="" run_as_scheduled
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"EXERCISER_SCRATCH_RELATIVE"* ]]
}

@test "a server name that starts with a hyphen is refused" {
  EXERCISER_NFS_SERVER="-oinjected" STAND_IN_CALL_LOG="${WORK}/calls.log" run_as_scheduled
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"EXERCISER_NFS_SERVER"* ]]
  [ ! -e "${WORK}/calls.log" ]
}

@test "an unknown protocol is refused before anything is staged" {
  real_dd="$(type -P dd)"
  mkdir -p "${WORK}/logging_bin"
  cat > "${WORK}/logging_bin/dd" <<STAND_IN
#!/usr/bin/env bash
case "\${*}" in *urandom*) printf 'staged\n' >> "${WORK}/staging.log" ;; esac
exec "${real_dd}" "\$@"
STAND_IN
  chmod +x "${WORK}/logging_bin/dd"
  EXERCISER_PROTOCOL=ftp PATH="${WORK}/logging_bin:${PATH}" run_as_scheduled
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"ftp"* ]]
  [ ! -e "${WORK}/staging.log" ]
}

@test "a missing mount helper for the protocol is refused, not reported as a mount failure" {
  if command -v mount.nfs > /dev/null 2>&1 || [ -x /sbin/mount.nfs ] || [ -x /usr/sbin/mount.nfs ]; then
    skip "this host has mount.nfs installed"
  fi
  STAND_IN_NO_HELPERS=1 run_as_scheduled
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"mount.nfs"* ]]
}

@test "the library switch set to any value but 0 refuses an executed run" {
  make_stand_in_share
  local switch_value
  for switch_value in true yes 01; do
    run env EXERCISER_LIB_ONLY="${switch_value}" PATH="${WORK}/bin:${PATH}" \
      bash "${BATS_TEST_DIRNAME}/../storage_mount_exerciser.sh"
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"EXERCISER_LIB_ONLY"* ]]
  done
}

@test "a line break in a refused argument cannot add a line to the log" {
  run_as_scheduled $'x\n2026-12-19T00:00:00-08:00 PASS nfs'
  [ "${status}" -eq 2 ]
  [ "$(grep -c '' "${WORK}/exerciser.log")" -eq 1 ]
}

# ---------------------------------------------------------------------
# Scratch refusals after mounting
# ---------------------------------------------------------------------

@test "a link that stays inside the share is refused and the message names the link" {
  STAND_IN_INSIDE_LINK=1 EXERCISER_SCRATCH_RELATIVE="monitoring/exerciser_scratch" run_as_scheduled
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"link"* ]]
}

@test "a refusal after mounting records a REFUSED row with the mount duration" {
  STAND_IN_FINDMNT_TARGET="/" run_as_scheduled
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"on a filesystem other than"* ]]
  grep -E -q ',REFUSED,scratch,[0-9]+,' "${WORK}/history.csv"
}

# ---------------------------------------------------------------------
# History, modes, and invocation
# ---------------------------------------------------------------------

@test "an existing empty history file gets the header before the first row" {
  : > "${WORK}/history.csv"
  run_as_scheduled
  [ "${status}" -eq 0 ]
  [ "$(head -n 1 "${WORK}/history.csv")" = "timestamp,protocol,outcome,failed_phase,mount_ms,write_ms,read_ms,verify_ms,delete_ms,unmount_ms" ]
}

@test "files a run creates are not writable by other users, and the lock is private" {
  export EXERCISER_HISTORY_FILE="${WORK}/state/history.csv"
  export EXERCISER_LOG_FILE="${WORK}/logs/exerciser.log"
  export EXERCISER_LOCK_FILE="${WORK}/locks/exerciser.lock"
  local saved_umask
  saved_umask="$(umask)"
  umask 000
  run_as_scheduled
  umask "${saved_umask}"
  [ "${status}" -eq 0 ]
  [ "$(stat -c '%a' "${WORK}/state/history.csv")" = "644" ]
  [ "$(stat -c '%a' "${WORK}/state")" = "755" ]
  [ "$(stat -c '%a' "${WORK}/logs/exerciser.log")" = "644" ]
  [ "$(stat -c '%a' "${WORK}/locks/exerciser.lock")" = "600" ]
}

@test "the documented invocation ignores inherited shell options that would stop the script" {
  extra_environment=("SHELLOPTS=noexec")
  make_stand_in_share
  run env -u EXERCISER_LIB_ONLY "${extra_environment[@]}" TMPDIR="${WORK}/tmp" PATH="${WORK}/bin:${PATH}" \
    EXERCISER_LOCK_FILE="${WORK}/exerciser.lock" EXERCISER_PAYLOAD_KB=16 \
    bash -p "${BATS_TEST_DIRNAME}/../storage_mount_exerciser.sh"
  extra_environment=()
  [ "${status}" -eq 0 ]
  [ "$(grep -c ',PASS,,' "${WORK}/history.csv")" -eq 1 ]
}

@test "the full history header is the documented one" {
  append_history_row "row"
  [ "$(head -n 1 "${WORK}/history.csv")" = "timestamp,protocol,outcome,failed_phase,mount_ms,write_ms,read_ms,verify_ms,delete_ms,unmount_ms" ]
}

@test "a child that ignores the timeout signal does not hold a phase open after its parent ends" {
  cat > "${WORK}/bin/parent_of_stubborn" <<'STAND_IN'
#!/usr/bin/env bash
( trap '' TERM; exec sleep 30 ) &
printf '%s' "$!" > "${STAND_IN_CHILD_PID_FILE}"
wait
STAND_IN
  chmod +x "${WORK}/bin/parent_of_stubborn"
  phase_timeout_seconds=1
  local started_at="${SECONDS}"
  STAND_IN_CHILD_PID_FILE="${WORK}/child.pid" PATH="${WORK}/bin:${PATH}" run_timed_phase "probe" parent_of_stubborn || true
  [ $((SECONDS - started_at)) -lt 15 ]
  local child_pid
  child_pid="$(cat "${WORK}/child.pid")"
  [ -n "${child_pid}" ]
  local remaining_checks=20
  while kill -0 "${child_pid}" 2>/dev/null && [ "${remaining_checks}" -gt 0 ]; do
    sleep 0.1
    remaining_checks=$((remaining_checks - 1))
  done
  ! kill -0 "${child_pid}" 2>/dev/null
}

# ---------------------------------------------------------------------
# Set but empty, and where the run writes on the client
# ---------------------------------------------------------------------

@test "a setting that is set but empty is refused, never replaced by its default" {
  local empty_setting
  for empty_setting in EXERCISER_PROTOCOL EXERCISER_NFS_SERVER EXERCISER_NFS_EXPORT \
    EXERCISER_PAYLOAD_KB EXERCISER_PHASE_TIMEOUT EXERCISER_WARN_MS \
    EXERCISER_HISTORY_FILE EXERCISER_LOG_FILE EXERCISER_LOCK_FILE; do
    make_stand_in_share
    run env -u EXERCISER_LIB_ONLY TMPDIR="${WORK}/tmp" PATH="${WORK}/bin:${PATH}" \
      EXERCISER_LOCK_FILE="${WORK}/exerciser.lock" STAND_IN_CALL_LOG="${WORK}/calls.log" "${empty_setting}=" \
      bash "${BATS_TEST_DIRNAME}/../storage_mount_exerciser.sh"
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"${empty_setting}"* ]]
  done
  [ ! -e "${WORK}/calls.log" ]
}

@test "an SMB server or share that is set but empty is refused before mounting" {
  printf 'username=lab\n' > "${WORK}/credentials"
  local empty_setting
  for empty_setting in EXERCISER_SMB_SERVER EXERCISER_SMB_SHARE EXERCISER_SMB_CREDENTIALS; do
    extra_environment=("EXERCISER_PROTOCOL=smb" "EXERCISER_SMB_CREDENTIALS=${WORK}/credentials" "${empty_setting}=")
    STAND_IN_CALL_LOG="${WORK}/calls.log" run_as_scheduled
    extra_environment=()
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"${empty_setting}"* ]]
  done
  [ ! -e "${WORK}/calls.log" ]
}

@test "an SMB credentials path that is a directory is refused before mounting" {
  mkdir -p "${WORK}/credentials_directory"
  EXERCISER_PROTOCOL=smb EXERCISER_SMB_CREDENTIALS="${WORK}/credentials_directory" \
    STAND_IN_CALL_LOG="${WORK}/calls.log" run_as_scheduled
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"not a readable file"* ]]
  [ ! -e "${WORK}/calls.log" ]
}

@test "a history or log path that is a link is refused and its target is untouched" {
  local linked_setting
  printf 'original\n' > "${WORK}/precious"
  ln -s "${WORK}/precious" "${WORK}/linked"
  for linked_setting in EXERCISER_HISTORY_FILE EXERCISER_LOG_FILE; do
    extra_environment=("${linked_setting}=${WORK}/linked")
    run_as_scheduled
    extra_environment=()
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"${linked_setting}"* ]]
    [ "$(cat "${WORK}/precious")" = "original" ]
  done
}

@test "a log path that is a named pipe is refused instead of blocking the run" {
  mkfifo "${WORK}/log_pipe"
  make_stand_in_share
  run env -u EXERCISER_LIB_ONLY TMPDIR="${WORK}/tmp" PATH="${WORK}/bin:${PATH}" \
    EXERCISER_LOCK_FILE="${WORK}/exerciser.lock" EXERCISER_LOG_FILE="${WORK}/log_pipe" \
    timeout 10 bash "${BATS_TEST_DIRNAME}/../storage_mount_exerciser.sh"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"EXERCISER_LOG_FILE"* ]]
}

@test "the log, history, and lock must be three different files" {
  extra_environment=("EXERCISER_LOG_FILE=${WORK}/history.csv")
  run_as_scheduled
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"three different files"* ]]
  [ ! -e "${WORK}/history.csv" ]
  printf 'original\n' > "${WORK}/history.csv"
  ln "${WORK}/history.csv" "${WORK}/second_name"
  extra_environment=("EXERCISER_LOG_FILE=${WORK}/second_name")
  run_as_scheduled
  extra_environment=()
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"three different files"* ]]
  [ "$(cat "${WORK}/history.csv")" = "original" ]
}

@test "a line break in the history path cannot add a line to stderr" {
  extra_environment=("EXERCISER_HISTORY_FILE=${WORK}"$'/history\nPASS nfs')
  run_as_scheduled
  extra_environment=()
  [ "${status}" -eq 2 ]
  [ "$(printf '%s\n' "${output}" | grep -c '')" -eq 1 ]
}

# ---------------------------------------------------------------------
# Clock range and timestamp
# ---------------------------------------------------------------------

@test "the longest clock reading accepted does not wrap to a negative number" {
  printf '#!/usr/bin/env bash\nprintf "9999999999999999999\\n"\n' > "${WORK}/bin/date"
  chmod +x "${WORK}/bin/date"
  PATH="${WORK}/bin:${PATH}" run current_time_milliseconds
  [ "${status}" -eq 0 ]
  [ "${output}" = "9999999999999" ]
}

@test "a date command without ISO 8601 output is refused before anything is mounted" {
  real_date="$(type -P date)"
  cat > "${WORK}/bin/date" <<STAND_IN
#!/usr/bin/env bash
case "\${1:-}" in --iso-8601=*) exit 1 ;; esac
exec "${real_date}" "\$@"
STAND_IN
  chmod +x "${WORK}/bin/date"
  STAND_IN_CALL_LOG="${WORK}/calls.log" run_as_scheduled
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"--iso-8601=seconds"* ]]
  [ ! -e "${WORK}/calls.log" ]
}

@test "a passing row starts with a local ISO 8601 timestamp" {
  run_as_scheduled
  [ "${status}" -eq 0 ]
  tail -n 1 "${WORK}/history.csv" | grep -E -q '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}[+-][0-9]{2}:[0-9]{2},nfs,PASS,,'
}

# ---------------------------------------------------------------------
# What the phase timeout covers
# ---------------------------------------------------------------------

@test "a link count check that hangs is cut off and nothing is written" {
  printf '#!/usr/bin/env bash\nsleep 30\n' > "${WORK}/bin/stat"
  real_dd="$(type -P dd)"
  cat > "${WORK}/bin/dd" <<STAND_IN
#!/usr/bin/env bash
printf '%s\n' "\${*}" >> "${WORK}/dd_calls.log"
exec "${real_dd}" "\$@"
STAND_IN
  chmod +x "${WORK}/bin/stat" "${WORK}/bin/dd"
  phase_timeout_seconds=1
  local started_at="${SECONDS}"
  local data_path_status=0
  PATH="${WORK}/bin:${PATH}" exercise_data_path \
    "${WORK}/marked" "${WORK}/payload.bin" "${WORK}/readback.bin" || data_path_status=$?
  [ "${data_path_status}" -eq 1 ]
  [ "${exerciser_failed_phase}" = "write" ]
  [ $((SECONDS - started_at)) -lt 15 ]
  [ ! -e "${WORK}/dd_calls.log" ]
  [ -z "$(find "${WORK}/marked" -name 'exerciser_*' -print -quit)" ]
}

@test "a child left behind by a command that finished does not hold the phase open" {
  printf '#!/usr/bin/env bash\nsleep 8 &\nexit 0\n' > "${WORK}/bin/leaves_child"
  chmod +x "${WORK}/bin/leaves_child"
  local started_at="${SECONDS}"
  PATH="${WORK}/bin:${PATH}" run_timed_phase "probe" leaves_child 3>&-
  [ $((SECONDS - started_at)) -lt 6 ]
}

@test "the error output of a failed phase reaches the log" {
  local_staging_directory="${WORK}"
  printf '#!/usr/bin/env bash\necho "server said no" >&2\nexit 1\n' > "${WORK}/bin/complains"
  chmod +x "${WORK}/bin/complains"
  PATH="${WORK}/bin:${PATH}" run_timed_phase "probe" complains || true
  grep -q 'server said no' "${WORK}/exerciser.log"
}

# ---------------------------------------------------------------------
# Signals
#
# The stand-in dd reports when the write starts and holds it open; a
# helper in the background then signals the run. The stand-in umount
# records what was still on the share, and whether the write was still
# running, at the moment of the detach.
# ---------------------------------------------------------------------

run_with_signal_during_write() {
  make_stand_in_share
  real_dd="$(type -P dd)"
  cat > "${WORK}/bin/dd" <<STAND_IN
#!/usr/bin/env bash
case "\${*}" in
  *conv=fsync*)
    printf '%s' "\$\$" > "${WORK}/writer.pid"
    sleep 6
    ;;
esac
exec "${real_dd}" "\$@"
STAND_IN
  cat > "${WORK}/bin/umount" <<STAND_IN
#!/usr/bin/env bash
for mount_target; do :; done
if [ ! -e "${WORK}/detach.log" ]; then
  writer_state="\$(sed 's/.*) //' "/proc/\$(cat "${WORK}/writer.pid")/stat" 2>/dev/null | cut -c1)"
  case "\${writer_state}" in ''|Z|X) printf 'writer stopped\n' ;; *) printf 'writer running\n' ;; esac > "${WORK}/detach.log"
  find "\${mount_target}" -name 'exerciser_*.bin' >> "${WORK}/detach.log"
fi
find "\${mount_target}" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
STAND_IN
  chmod +x "${WORK}/bin/dd" "${WORK}/bin/umount"
  (
    exec 3>&-
    checks_left=100
    while [ ! -s "${WORK}/writer.pid" ] && [ "${checks_left}" -gt 0 ]; do
      sleep 0.1
      checks_left=$((checks_left - 1))
    done
    kill -s "${1}" "$(cat "${WORK}/run.pid")"
  ) > /dev/null 2>&1 &
  run env -u EXERCISER_LIB_ONLY TMPDIR="${WORK}/tmp" PATH="${WORK}/bin:${PATH}" \
    EXERCISER_LOCK_FILE="${WORK}/exerciser.lock" EXERCISER_PAYLOAD_KB=16 EXERCISER_PHASE_TIMEOUT=20 \
    bash -c 'printf "%s" "$$" > "${1}"; exec bash "${2}"' bash "${WORK}/run.pid" \
    "${BATS_TEST_DIRNAME}/../storage_mount_exerciser.sh"
}

@test "SIGTERM during a write stops the writer, then cleans up, and exits 143" {
  run_with_signal_during_write TERM
  [ "${status}" -eq 143 ]
  [ "$(cat "${WORK}/detach.log")" = "writer stopped" ]
  [ -z "$(find "${WORK}/tmp" -mindepth 1 -print -quit)" ]
  [[ "${output}" != *"passed"* ]]
}

@test "SIGINT during a write stops the writer, then cleans up, and exits 130" {
  # Bash cannot trap a signal that was ignored when it started, which is
  # how a script's background jobs inherit SIGINT.
  if ! bash -c 'trap "exit 0" INT; kill -s INT "$$"; exit 1'; then
    skip "this suite was started with SIGINT ignored"
  fi
  run_with_signal_during_write INT
  [ "${status}" -eq 130 ]
  [ "$(cat "${WORK}/detach.log")" = "writer stopped" ]
  [ -z "$(find "${WORK}/tmp" -mindepth 1 -print -quit)" ]
}

# ---------------------------------------------------------------------
# Whole runs that pin the contract
# ---------------------------------------------------------------------

@test "a passing run prints its one report line and nothing else" {
  run_as_scheduled
  [ "${status}" -eq 0 ]
  [ "$(printf '%s\n' "${output}" | grep -c '')" -eq 1 ]
  [[ "${output}" == "PASS nfs mount="* ]]
}

@test "an exported function named [ cannot turn a run into one that checks nothing" {
  if [ "$(env 'BASH_FUNC_[%%=() { return 1; }' bash -c 'type -t [')" != "function" ]; then
    skip "this Bash does not import a function named ["
  fi
  extra_environment=('BASH_FUNC_[%%=() { return 1; }')
  run_as_scheduled
  extra_environment=()
  [ "${status}" -eq 0 ]
  [ "$(grep -c ',PASS,,' "${WORK}/history.csv")" -eq 1 ]
}

@test "a byte changed on the way back is an integrity mismatch with its own exit code and row" {
  real_dd="$(type -P dd)"
  cat > "${WORK}/bin/dd" <<STAND_IN
#!/usr/bin/env bash
"${real_dd}" "\$@" || exit 1
for argument; do
  case "\${argument}" in
    of=*readback.bin)
      printf 'changed' | "${real_dd}" of="\${argument#of=}" bs=1 seek=100 conv=notrunc status=none
      ;;
  esac
done
STAND_IN
  chmod +x "${WORK}/bin/dd"
  run_as_scheduled
  [ "${status}" -eq 3 ]
  grep -E -q ',INTEGRITY_MISMATCH,verify,[0-9]+,[0-9]+,[0-9]+,[0-9]+,,$' "${WORK}/history.csv"
}

@test "an executed run accepts the library switch set to 0" {
  extra_environment=("EXERCISER_LIB_ONLY=0")
  run_as_scheduled
  extra_environment=()
  [ "${status}" -eq 0 ]
}
