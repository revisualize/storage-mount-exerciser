#!/usr/bin/env bash
#
# ---------------------------------------------------------------------
# Path:         storage_mount_exerciser.sh
# Filename:     storage_mount_exerciser.sh
# Project:      storage_mount_exerciser
# Description:  Data-path canary for NFS exports and SMB shares. Mounts,
#               writes, reads back, verifies, deletes, and unmounts,
#               timing every phase in milliseconds into a CSV history.
# Status:       experimental
# Revision:     8
# Updated:      December 2026
# Requires:     Bash 4.2 or newer, root (mount and umount), coreutils
#               (GNU or uutils: date with +%s%N and --iso-8601, dd with
#               the nofollow flags, timeout with --kill-after, mktemp,
#               stat, rm, rmdir, mkdir, dirname), diffutils (cmp), util-linux (flock,
#               mountpoint, findmnt, mount, umount), mount.nfs or
#               mount.cifs; hostname is optional
# Included by:  standalone command line tool; sourceable for testing
# Provides:     single_line, log_message, warn, current_time_milliseconds,
#               bounded, stop_active_command, remove_remote_test_file,
#               cleanup_on_exit, handle_exit, build_csv_row,
#               build_report_line, append_history_row, finish_run,
#               refuse_run, validate_output_paths, validate_whole_number,
#               validate_target_value, validate_configuration,
#               check_capabilities, validate_scratch_relative_path,
#               verify_scratch_marker, verify_scratch_containment,
#               run_timed_phase, exercise_data_path, main
# ---------------------------------------------------------------------
#
# Portability
#   Target shells:  bash 4.2+ (declare -g needs 4.2).
#   Tested on:      bash 5.3 on Ubuntu 26.04 (uutils coreutils) and bash
#                   5.2 on Ubuntu 24.04 (GNU coreutils), in the test
#                   suite. Data-path phases are exercised against a local
#                   directory, and whole scheduled runs against a
#                   stand-in share; the real mount and unmount commands
#                   need real storage and are not covered.
#   date +%s%N is not available in BSD date.
#
# Run it as:  bash -p storage_mount_exerciser.sh
#   -p (privileged mode) stops Bash from reading SHELLOPTS, BASHOPTS,
#   BASH_ENV, and exported functions at startup. Settings such as
#   SHELLOPTS=noexec act before the first line of this file runs, so
#   only the interpreter can refuse them.
#
# Exit codes:
#   0  every phase passed
#   1  a phase failed (mount, write, read, verify, delete, unmount), or
#      cleanup could not detach the mount or remove what the run created
#   2  configuration, dependency, lock, or safety refusal; nothing was
#      written to the share, and stderr says why
#   3  INTEGRITY MISMATCH: bytes read back differ from bytes written
#   128 plus a signal number when a signal ends the run (143 for SIGTERM)
#
#   Exit 3 is deliberately distinct. A latency problem and a corruption
#   problem are not the same finding and must not share an exit code,
#   because the alerting that routes them should not be the same either.
#
# Environment (all optional; defaults shown; set but empty is refused):
#   EXERCISER_PROTOCOL          nfs
#   EXERCISER_NFS_SERVER        storage01.example.net
#   EXERCISER_NFS_EXPORT        /export/data
#   EXERCISER_SMB_SERVER        storage01.example.net
#   EXERCISER_SMB_SHARE         data
#   EXERCISER_SMB_CREDENTIALS   /etc/storage_mount_exerciser/smb_credentials
#   EXERCISER_SCRATCH_RELATIVE  monitoring/exerciser_scratch
#   EXERCISER_PAYLOAD_KB        1024 (1 to 1048576)
#   EXERCISER_WARN_MS           2000 (0 to 3600000)
#   EXERCISER_HISTORY_FILE      /var/lib/storage_mount_exerciser/history.csv
#   EXERCISER_LOG_FILE          /var/log/storage_mount_exerciser.log
#   EXERCISER_LOCK_FILE         /var/lock/storage_mount_exerciser.lock
#   EXERCISER_PHASE_TIMEOUT     30 (1 to 3600 seconds)
#   EXERCISER_LIB_ONLY          for tests that source this file; an
#                               executed run with it set to anything
#                               other than empty or 0 refuses (exit 2)
#

# ---------------------------------------------------------------------
# Executed or sourced
#
# Sourced (how the tests load it), the file defines functions and sets
# the configuration variables below in the caller's shell; it runs
# nothing and leaves the caller's options and umask alone. Executed, it
# does not trust inherited shell functions or options: before running
# any other command it removes every inherited shell function named
# like a command or builtin it uses, resets the shell options that would
# change its logic, and sets nounset, the umask, the locale, and IFS. In
# POSIX mode, set here by assignment, unset is found before any function
# of that name. The subshell test detects sourcing the way a function or
# alias named return cannot fake.
# ---------------------------------------------------------------------
if ( POSIXLY_CORRECT=1; \return 0 2>/dev/null ); then
    exerciser_was_sourced=1
else
    exerciser_was_sourced=0
    POSIXLY_CORRECT=1
    unset -f mount umount mountpoint findmnt dd cmp timeout flock mktemp \
        date hostname rm rmdir mkdir dirname stat test true printf \
        command trap exec cd pwd read set shopt declare local shift \
        unset builtin unalias exit return umask export type kill wait
    unset POSIXLY_CORRECT
    unalias -a 2>/dev/null
    set +o errexit +o noglob +o xtrace +o noclobber +o pipefail +o posix
    # Outside POSIX mode only: up to Bash 5.0, unset -f in POSIX mode refuses
    # the name [ and leaves the function in place.
    unset -f '['
    shopt -u nocasematch nocaseglob nullglob failglob expand_aliases 2>/dev/null
    IFS=$' \t\n'
    LC_ALL=C
    export LC_ALL
    umask 022
    set -u
    if [ -n "${EXERCISER_LIB_ONLY:-}" ] && [ "${EXERCISER_LIB_ONLY}" != "0" ]; then
        printf 'FAIL: EXERCISER_LIB_ONLY is only for sourcing this file in tests; an executed run with it set would check nothing\n' >&2
        exit 2
    fi
fi

# ---------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------
# Unset selects the default. Set but empty is refused by the checks below,
# so a blank template variable cannot pick a different server or directory.
storage_protocol="${EXERCISER_PROTOCOL-nfs}"
nfs_server="${EXERCISER_NFS_SERVER-storage01.example.net}"
nfs_export_path="${EXERCISER_NFS_EXPORT-/export/data}"
smb_server="${EXERCISER_SMB_SERVER-storage01.example.net}"
smb_share_name="${EXERCISER_SMB_SHARE-data}"
smb_credentials_file="${EXERCISER_SMB_CREDENTIALS-/etc/storage_mount_exerciser/smb_credentials}"
scratch_relative_path="${EXERCISER_SCRATCH_RELATIVE-monitoring/exerciser_scratch}"
scratch_marker_filename=".mount_exerciser_scratch_area"
payload_size_kilobytes="${EXERCISER_PAYLOAD_KB-1024}"
latency_warning_milliseconds="${EXERCISER_WARN_MS-2000}"

csv_history_file="${EXERCISER_HISTORY_FILE-/var/lib/storage_mount_exerciser/history.csv}"
log_file="${EXERCISER_LOG_FILE-/var/log/storage_mount_exerciser.log}"
lock_file="${EXERCISER_LOCK_FILE-/var/lock/storage_mount_exerciser.lock}"
phase_timeout_seconds="${EXERCISER_PHASE_TIMEOUT-30}"

# Seconds a timed-out command gets after TERM before it is killed.
kill_grace_seconds=5

exerciser_phase_names=(mount write read verify delete unmount)
csv_header_line="timestamp,protocol,outcome,failed_phase,mount_ms,write_ms,read_ms,verify_ms,delete_ms,unmount_ms"

# Every external command the script runs by name, checked before a run.
# The unset list at the top of the file names each of these too.
exerciser_helper_commands=(mount umount mountpoint findmnt dd cmp timeout
    flock mktemp date hostname rm rmdir mkdir dirname stat)

# Declared global so the script can be sourced from inside a shell
# function (which is how bats loads it) without the array becoming
# function-local and vanishing before any test runs.
declare -gA measured_milliseconds=()
mount_point_directory=""
local_staging_directory=""
remote_test_file_path=""
exerciser_failed_phase=""
exerciser_phase_status=0
active_timeout_pid=""

# ---------------------------------------------------------------------
# Infrastructure
# ---------------------------------------------------------------------

# single_line <text>
# Values from the environment and the command line reach stderr and the
# log. Control characters, line breaks included, are replaced so a value
# can never add a line of its own, and the text is cut at 300 bytes.
single_line() {
    local text="${1}"
    text="${text//[[:cntrl:]]/?}"
    printf '%s' "${text:0:300}"
}

# Logging is best effort: the result a caller acts on is the exit code,
# the line on stdout or stderr, and the history row, never the log. An
# empty log_file means the configured path was refused: nothing is logged.
log_message() {
    local log_directory
    [ -n "${log_file}" ] || return 0
    log_directory="$(dirname -- "${log_file}")"
    [ -d "${log_directory}" ] || mkdir -p -- "${log_directory}" 2>/dev/null || return 0
    printf '%s %s\n' "$(date --iso-8601=seconds)" "$(single_line "${1}")" >> "${log_file}" 2>/dev/null || true
}

# warn <message>
# One line on stderr, and the same line in the log.
warn() {
    printf 'WARN: %s\n' "$(single_line "${1}")" >&2
    log_message "WARN: ${1}"
}

# current_time_milliseconds
# Prints wall-clock milliseconds, or nothing and returns 1 when the clock
# does not give a whole number of nanoseconds. The last six digits are cut
# off as text, so no reading is too long for Bash arithmetic.
current_time_milliseconds() {
    local nanosecond_timestamp
    nanosecond_timestamp="$(date +%s%N 2>/dev/null)" || return 1
    [[ "${nanosecond_timestamp}" =~ ^[0-9]{10,19}$ ]] || return 1
    printf '%s' "$((10#${nanosecond_timestamp%??????}))"
}

# bounded <command...>
# Runs a command under the phase timeout, kills it if it ignores TERM,
# and keeps the lock descriptor out of it so no leftover child can hold
# the lock after the run ends. timeout runs in its own process group,
# whose id is its process id. When it reports a timeout (124) or a kill
# (137), whatever is left in that group is killed too: uutils timeout
# 0.10.0 sends its kill only to the command it started, and GNU timeout
# returns as soon as that command ends, so a child that ignored TERM
# could otherwise keep running. active_timeout_pid names the group while
# the command runs, so the exit trap can stop it. A trapped signal ends
# wait early with a status above 128 while the command is still running;
# the wait is then repeated.
bounded() {
    local bounded_status
    timeout -k "${kill_grace_seconds}" "${phase_timeout_seconds}" "$@" 200>&- &
    active_timeout_pid=$!
    while true; do
        bounded_status=0
        wait "${active_timeout_pid}" || bounded_status=$?
        if [ "${bounded_status}" -le 128 ] || ! kill -0 "${active_timeout_pid}" 2>/dev/null; then
            break
        fi
    done
    if [ "${bounded_status}" -eq 124 ] || [ "${bounded_status}" -eq 137 ]; then
        kill -KILL -- "-${active_timeout_pid}" 2>/dev/null
    fi
    active_timeout_pid=""
    return "${bounded_status}"
}

# stop_active_command
# Kills the command that was running when a signal ended the run, so
# cleanup never removes a file or detaches a mount under a live writer.
stop_active_command() {
    [ -n "${active_timeout_pid}" ] || return 0
    kill -KILL -- "-${active_timeout_pid}" 2>/dev/null || kill -KILL "${active_timeout_pid}" 2>/dev/null
    wait "${active_timeout_pid}" 2>/dev/null
    active_timeout_pid=""
}

# remove_remote_test_file
# Removes the test file this run created on the share, if any. A removal
# that fails, or a file that is still there afterwards, is reported and
# the path stays tracked, so cleanup tries again. rm on a link removes
# the link, not the file it points at.
remove_remote_test_file() {
    [ -n "${remote_test_file_path}" ] || return 0
    if bounded rm -f -- "${remote_test_file_path}" 2>/dev/null \
        && [ ! -e "${remote_test_file_path}" ] && [ ! -L "${remote_test_file_path}" ]; then
        remote_test_file_path=""
        return 0
    fi
    warn "could not remove test file ${remote_test_file_path}"
    return 1
}

# cleanup_on_exit
# Removes the test file, detaches the mount, and removes the mount point
# and the local staging directory. Every command here runs under the
# phase timeout. A mount point check that errors or times out counts as
# possibly mounted, so the detach is still tried. A plain unmount that
# only a lazy detach recovers is reported as a warning; every other
# failure is reported and makes this return 1.
cleanup_on_exit() {
    local cleanup_status=0
    local mount_check_status=0
    if [ -n "${mount_point_directory}" ] && [ -d "${mount_point_directory}" ]; then
        bounded mountpoint -q -- "${mount_point_directory}" 2>/dev/null || mount_check_status=$?
        if [ "${mount_check_status}" -ne 32 ]; then
            remove_remote_test_file || cleanup_status=1
            if ! bounded umount -- "${mount_point_directory}" 2>/dev/null; then
                if bounded umount -l -- "${mount_point_directory}" 2>/dev/null; then
                    warn "plain unmount of ${mount_point_directory} failed; a lazy detach recovered it"
                else
                    warn "could not detach the mount at ${mount_point_directory}"
                    cleanup_status=1
                fi
            fi
        fi
        if ! bounded rmdir -- "${mount_point_directory}" 2>/dev/null; then
            warn "could not remove mount point ${mount_point_directory}"
            cleanup_status=1
        fi
    fi
    if [ -n "${local_staging_directory}" ] && [ -d "${local_staging_directory}" ]; then
        if ! bounded rm -rf -- "${local_staging_directory}"; then
            warn "could not remove staging directory ${local_staging_directory}"
            cleanup_status=1
        fi
    fi
    return "${cleanup_status}"
}

# handle_exit
# The EXIT trap. A failed cleanup turns a pass (0) or a refusal (2) into
# exit 1, because the run left something behind; exits 1 and 3 and
# signal exits are kept. A command a signal interrupted is stopped first,
# and a second signal does not cut the cleanup short.
handle_exit() {
    local exit_status="${?}"
    trap - EXIT
    trap ':' HUP INT TERM
    stop_active_command
    if ! cleanup_on_exit; then
        case "${exit_status}" in
            0)
                printf 'FAIL: the run passed but cleanup did not finish; see the lines above\n' >&2
                exit_status=1
                ;;
            2)
                printf 'FAIL: the run refused, and cleanup did not finish; see the lines above\n' >&2
                exit_status=1
                ;;
        esac
    fi
    exit "${exit_status}"
}

# ---------------------------------------------------------------------
# Reporting helpers. Kept pure so they can be tested without storage.
# ---------------------------------------------------------------------

# build_csv_row <timestamp> <protocol> <outcome> <failed_phase>
# A failed run still produces a row. A history that only records
# successes cannot answer "how often does this break," which is half
# the question the CSV exists to answer. A phase that was never attempted,
# or whose clock reading was unusable, is an empty field, never zero,
# because zero is a latency claim and empty is not.
build_csv_row() {
    local row="${1},${2},${3},${4}"
    local phase_name
    for phase_name in "${exerciser_phase_names[@]}"; do
        row+=",${measured_milliseconds[${phase_name}]:-}"
    done
    printf '%s' "${row}"
}

build_report_line() {
    local outcome="${1}"
    local line="${outcome} ${storage_protocol}"
    local phase_name
    for phase_name in "${exerciser_phase_names[@]}"; do
        if [ -n "${measured_milliseconds[${phase_name}]:-}" ]; then
            line+=" ${phase_name}=${measured_milliseconds[${phase_name}]}ms"
        fi
    done
    printf '%s' "${line}"
}

# append_history_row <row>
# Writes the header first when the history file is missing or empty (a
# log rotation can leave an empty file behind).
append_history_row() {
    local row="${1}"
    local history_directory
    history_directory="$(dirname -- "${csv_history_file}")"
    mkdir -p -- "${history_directory}" 2>/dev/null || return 2
    if [ ! -s "${csv_history_file}" ]; then
        printf '%s\n' "${csv_header_line}" > "${csv_history_file}" || return 2
    fi
    printf '%s\n' "${row}" >> "${csv_history_file}" || return 2
    return 0
}

# finish_run <exit_code> <outcome> <failed_phase>
# Every phase result records a row and a log line, pass or fail, so the
# history is a record of what was measured rather than a highlight reel.
# A refusal after the mount phase records a REFUSED row carrying the
# mount duration. Refusals before any phase print a line on stderr and
# in the log, because they have no phase result to record.
finish_run() {
    local exit_code="${1}"
    local outcome="${2}"
    local failed_phase="${3:-}"
    local row
    row="$(build_csv_row "$(date --iso-8601=seconds)" "${storage_protocol}" \
        "${outcome}" "${failed_phase}")"
    if ! append_history_row "${row}" 2>/dev/null; then
        warn "could not append to ${csv_history_file}; this result is not in the history"
    fi
    local report_line
    report_line="$(build_report_line "${outcome}")"
    log_message "${report_line}"
    if [ "${exit_code}" -eq 0 ]; then
        printf '%s\n' "${report_line}"
    else
        printf '%s%s\n' "${report_line}" \
            "${failed_phase:+ failed_phase=${failed_phase}}" >&2
    fi
    return "${exit_code}"
}

# refuse_run <message>
# A refusal prints why on stderr and logs it; the caller returns 2.
refuse_run() {
    printf 'FAIL: %s\n' "$(single_line "${1}")" >&2
    log_message "REFUSED: ${1}"
}

# ---------------------------------------------------------------------
# Configuration and safety contract
# ---------------------------------------------------------------------

# validate_output_paths
# The log, history, and lock are three different regular files on the
# client. Each path is refused if it is empty, holds control characters,
# is a link, or exists as anything but a regular file: root would write
# through a link, opening a named pipe can block for good, and a log line
# in the history would break its columns. Runs before anything is logged,
# and a refused log path is never written to.
validate_output_paths() {
    local path_entry
    local variable_name
    local output_path
    local log_path="${log_file}"
    for path_entry in "EXERCISER_LOG_FILE=${log_path}" "EXERCISER_HISTORY_FILE=${csv_history_file}" \
        "EXERCISER_LOCK_FILE=${lock_file}"; do
        variable_name="${path_entry%%=*}"
        output_path="${path_entry#*=}"
        if [ -z "${output_path}" ] || [[ "${output_path}" == *[[:cntrl:]]* ]] || [ -L "${output_path}" ] \
            || { [ -e "${output_path}" ] && [ ! -f "${output_path}" ]; }; then
            [ "${variable_name}" = "EXERCISER_LOG_FILE" ] && log_file=""
            refuse_run "${variable_name} must name a regular file or one that does not exist yet, not a link, with no control characters (got '${output_path}')"
            return 2
        fi
    done
    if [ "${log_path}" = "${csv_history_file}" ] || [ "${log_path}" -ef "${csv_history_file}" ] \
        || [ "${log_path}" = "${lock_file}" ] || [ "${log_path}" -ef "${lock_file}" ] \
        || [ "${csv_history_file}" = "${lock_file}" ] || [ "${csv_history_file}" -ef "${lock_file}" ]; then
        log_file=""
        refuse_run "EXERCISER_LOG_FILE, EXERCISER_HISTORY_FILE, and EXERCISER_LOCK_FILE must name three different files"
        return 2
    fi
    return 0
}

# validate_whole_number <variable_name> <value> <minimum> <maximum>
# Digits only, compared as text length before any arithmetic, so a value
# too long for Bash arithmetic is refused instead of wrapping to another
# number.
validate_whole_number() {
    local variable_name="${1}"
    local value="${2}"
    local minimum="${3}"
    local maximum="${4}"
    local digits="${value}"
    if [[ "${value}" =~ ^[0-9]+$ ]]; then
        digits="${value#"${value%%[!0]*}"}"
        [ -n "${digits}" ] || digits=0
        if [ "${#digits}" -le 12 ] && [ "${digits}" -ge "${minimum}" ] \
            && [ "${digits}" -le "${maximum}" ]; then
            return 0
        fi
    fi
    refuse_run "${variable_name} must be a whole number from ${minimum} to ${maximum} (got '${value}')"
    return 2
}

# validate_target_value <variable_name> <value>
# A server, export, or share name may not be empty, start with a hyphen
# (mount would read it as an option), or hold control characters.
validate_target_value() {
    local variable_name="${1}"
    local value="${2}"
    if [ -z "${value}" ] || [[ "${value}" == -* ]] || [[ "${value}" == *[[:cntrl:]]* ]]; then
        refuse_run "${variable_name} must be non-empty, must not start with a hyphen, and must not hold control characters (got '${value}')"
        return 2
    fi
    return 0
}

# validate_configuration
# Everything that can be refused from the configuration alone is refused
# here, before a mount point or staging directory is created. A
# payload of zero would compare zero bytes and report PASS, so the
# smallest payload is 1 KB.
validate_configuration() {
    if [[ "${payload_size_kilobytes}" =~ ^0+$ ]]; then
        refuse_run "EXERCISER_PAYLOAD_KB of 0 would compare nothing; it must be a whole number from 1 to 1048576"
        return 2
    fi
    validate_whole_number EXERCISER_PAYLOAD_KB "${payload_size_kilobytes}" 1 1048576 || return 2
    validate_whole_number EXERCISER_PHASE_TIMEOUT "${phase_timeout_seconds}" 1 3600 || return 2
    validate_whole_number EXERCISER_WARN_MS "${latency_warning_milliseconds}" 0 3600000 || return 2
    payload_size_kilobytes="$((10#${payload_size_kilobytes}))"
    phase_timeout_seconds="$((10#${phase_timeout_seconds}))"
    latency_warning_milliseconds="$((10#${latency_warning_milliseconds}))"
    case "${storage_protocol}" in
        nfs)
            validate_target_value EXERCISER_NFS_SERVER "${nfs_server}" || return 2
            validate_target_value EXERCISER_NFS_EXPORT "${nfs_export_path}" || return 2
            if [[ "${nfs_export_path}" != /* ]]; then
                refuse_run "EXERCISER_NFS_EXPORT must be an absolute path (got '${nfs_export_path}')"
                return 2
            fi
            ;;
        smb)
            validate_target_value EXERCISER_SMB_SERVER "${smb_server}" || return 2
            validate_target_value EXERCISER_SMB_SHARE "${smb_share_name}" || return 2
            # mount -o splits its option string on commas, so a comma in the
            # credentials path would turn the rest of the path into options.
            if [[ "${smb_credentials_file}" == *,* ]] || [[ "${smb_credentials_file}" == *[[:cntrl:]]* ]]; then
                refuse_run "EXERCISER_SMB_CREDENTIALS must not contain a comma or control characters (got '${smb_credentials_file}'); mount would read the rest after a comma as options"
                return 2
            fi
            if [ ! -f "${smb_credentials_file}" ] || [ ! -r "${smb_credentials_file}" ]; then
                refuse_run "EXERCISER_SMB_CREDENTIALS is not a readable file: '${smb_credentials_file}'"
                return 2
            fi
            ;;
        *)
            refuse_run "EXERCISER_PROTOCOL must be nfs or smb (got '${storage_protocol}')"
            return 2
            ;;
    esac
    return 0
}

# check_capabilities
# The behavior the run depends on, checked by trying it: the protocol's
# mount helper, a clock with nanoseconds and ISO 8601 output, dd that
# refuses links, and timeout that can kill. GNU and uutils coreutils both
# qualify today; this check, not the vendor, is the requirement.
check_capabilities() {
    local mount_helper="mount.nfs"
    [ "${storage_protocol}" = "smb" ] && mount_helper="mount.cifs"
    if ! command -v "${mount_helper}" > /dev/null 2>&1 \
        && [ ! -x "/sbin/${mount_helper}" ] && [ ! -x "/usr/sbin/${mount_helper}" ]; then
        refuse_run "missing required command: ${mount_helper}"
        return 2
    fi
    if ! current_time_milliseconds > /dev/null; then
        refuse_run "date does not give a whole number for +%s%N; the phase clock needs it"
        return 2
    fi
    if ! [[ "$(date --iso-8601=seconds 2>/dev/null)" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}[+-][0-9]{2}:[0-9]{2}$ ]]; then
        refuse_run "date does not support --iso-8601=seconds; the history timestamp needs it"
        return 2
    fi
    if ! dd if=/dev/null of=/dev/null bs=1 count=0 oflag=nofollow status=none 2>/dev/null \
        || ! dd if=/dev/null iflag=nofollow of=/dev/null bs=1 count=0 status=none 2>/dev/null; then
        refuse_run "dd does not support oflag=nofollow and iflag=nofollow"
        return 2
    fi
    if ! timeout -k 1 5 true 2>/dev/null; then
        refuse_run "timeout does not support --kill-after"
        return 2
    fi
    return 0
}

# validate_scratch_relative_path <relative_path>
# The scratch path is relative to the mount and stays inside it: one or
# more segments of letters, digits, dot, underscore, and hyphen, with no
# empty, "." or ".." segment and no leading or trailing slash.
validate_scratch_relative_path() {
    local relative_path="${1}"
    local path_segment
    local path_segments=()
    [ -n "${relative_path}" ] || return 1
    case "${relative_path}" in
        /*|*/)
            return 1
            ;;
    esac
    IFS='/' read -r -a path_segments <<< "${relative_path}"
    [ "${#path_segments[@]}" -gt 0 ] || return 1
    for path_segment in "${path_segments[@]}"; do
        [[ "${path_segment}" =~ ^[A-Za-z0-9._-]+$ ]] || return 1
        [ "${path_segment}" != "." ] && [ "${path_segment}" != ".." ] || return 1
    done
    [ "${relative_path}" = "$(IFS='/'; printf '%s' "${path_segments[*]}")" ] || return 1
    return 0
}

# verify_scratch_marker <scratch_directory>
# Writes happen only inside a directory a human deliberately blessed by
# placing a marker file. A typo in the scratch path fails closed rather
# than scattering test files through a production tree. The directory
# and the marker are each refused if they are links.
verify_scratch_marker() {
    local scratch_directory="${1}"
    local marker_path="${scratch_directory}/${scratch_marker_filename}"
    [ -d "${scratch_directory}" ] && [ ! -L "${scratch_directory}" ] || return 1
    [ -f "${marker_path}" ] && [ ! -L "${marker_path}" ]
}

# verify_scratch_containment <mount_point> <relative_path>
# Proves by resolution that the scratch directory is where its path says,
# inside the exerciser's own mount. Returns 1 when the path is not a
# directory that can be entered, 2 when a link along it resolves
# somewhere else (inside the share or not), 3 when findmnt names a
# filesystem other than the exerciser's mount or cannot name one.
verify_scratch_containment() {
    local mount_point="${1}"
    local relative_path="${2}"
    local resolved_mount_point
    local resolved_scratch_directory
    local holding_mount_target
    resolved_mount_point="$(cd -P -- "${mount_point}" 2>/dev/null && pwd -P)" || return 1
    resolved_scratch_directory="$(cd -P -- "${mount_point}/${relative_path}" 2>/dev/null && pwd -P)" || return 1
    [ "${resolved_scratch_directory}" = "${resolved_mount_point}/${relative_path}" ] || return 2
    holding_mount_target="$(bounded findmnt -n -o TARGET -T "${resolved_scratch_directory}" 2>/dev/null)" || return 3
    [ "${holding_mount_target}" = "${resolved_mount_point}" ] || return 3
    return 0
}

# ---------------------------------------------------------------------
# Timed phases
# ---------------------------------------------------------------------

# run_timed_phase <phase_name> <command...>
# Runs the command under the phase timeout and records how long it ran,
# whether it passed or failed. Its exit status is kept in
# exerciser_phase_status for callers that must tell failures apart. A
# clock reading that is unusable, or that steps backward, records no
# duration and says so. The command's output goes to a file in the staging
# directory, not a pipe, so a child it leaves behind cannot hold the phase
# open; the start of it is logged when the phase fails. Returns 0 or 1 and
# never exits, so the caller owns the exit path and every failure still
# gets a row.
run_timed_phase() {
    local phase_name="${1}"
    shift
    local phase_start_milliseconds=""
    local phase_end_milliseconds=""
    local phase_output=""
    local phase_output_file="/dev/null"
    [ -z "${local_staging_directory}" ] || phase_output_file="${local_staging_directory}/phase_output"
    exerciser_phase_status=0
    phase_start_milliseconds="$(current_time_milliseconds)" || phase_start_milliseconds=""
    bounded "$@" > "${phase_output_file}" 2>&1 || exerciser_phase_status=$?
    phase_end_milliseconds="$(current_time_milliseconds)" || phase_end_milliseconds=""
    if [ -n "${phase_start_milliseconds}" ] && [ -n "${phase_end_milliseconds}" ] \
        && [ "${phase_end_milliseconds}" -ge "${phase_start_milliseconds}" ]; then
        measured_milliseconds["${phase_name}"]=$((phase_end_milliseconds - phase_start_milliseconds))
    else
        warn "no usable clock reading for phase ${phase_name}; its duration is not recorded"
    fi
    if [ "${exerciser_phase_status}" -ne 0 ]; then
        exerciser_failed_phase="${phase_name}"
        IFS= read -r -d '' -n 300 phase_output < "${phase_output_file}"
        log_message "FAIL: phase ${phase_name} failed or exceeded ${phase_timeout_seconds}s (status ${exerciser_phase_status}): ${phase_output}"
        return 1
    fi
    if [ -n "${measured_milliseconds[${phase_name}]:-}" ] \
        && [ "${measured_milliseconds[${phase_name}]}" -gt "${latency_warning_milliseconds}" ]; then
        log_message "WARN: phase ${phase_name} took ${measured_milliseconds[${phase_name}]}ms (threshold ${latency_warning_milliseconds}ms)"
    fi
    return 0
}

# exercise_data_path <scratch_directory> <payload_file> <readback_file>
# The write, read, verify, and delete phases against an already-mounted
# path. Separated from mounting so the data-path logic is testable
# against a local directory without any storage at all.
#
# The test file gets a fresh unpredictable name from mktemp, which
# creates it exclusively, so a link planted in the scratch area under a
# guessed name is never written through. A test file that is a link, is
# not a regular file, or has a second hard link when the write starts is
# refused, and dd opens it without following a link. Every handled
# failure path tries to remove the test file. Only cmp's own "files differ"
# result (status 1) is an integrity mismatch; a comparison that cannot
# run or is cut off is a verify failure.
#
# Returns: 0 success, 1 phase failure, 3 integrity mismatch.
exercise_data_path() {
    local scratch_directory="${1}"
    local payload_file="${2}"
    local readback_file="${3}"
    local short_host_name
    local link_count
    short_host_name="$(bounded hostname -s 2>/dev/null)" || short_host_name=""
    short_host_name="${short_host_name//[^A-Za-z0-9._-]/_}"
    [ -n "${short_host_name}" ] || short_host_name="host"

    if ! remote_test_file_path="$(bounded mktemp -p "${scratch_directory}" \
        "exerciser_${short_host_name}_XXXXXXXXXX.bin" 2>/dev/null)" \
        || [ -z "${remote_test_file_path}" ]; then
        remote_test_file_path=""
        exerciser_failed_phase="write"
        log_message "FAIL: phase write could not create a test file in ${scratch_directory}"
        return 1
    fi
    link_count="$(bounded stat -c '%h' -- "${remote_test_file_path}" 2>/dev/null)" || link_count=""
    if [ -L "${remote_test_file_path}" ] || [ ! -f "${remote_test_file_path}" ] \
        || [ "${link_count}" != "1" ]; then
        exerciser_failed_phase="write"
        log_message "SAFETY: test file ${remote_test_file_path} is a link, not a regular file, or has another hard link; refused to write"
        remove_remote_test_file
        return 1
    fi

    if ! run_timed_phase "write" dd if="${payload_file}" of="${remote_test_file_path}" \
        bs=1024 conv=fsync oflag=nofollow status=none; then
        remove_remote_test_file
        return 1
    fi

    if ! run_timed_phase "read" dd if="${remote_test_file_path}" iflag=nofollow \
        of="${readback_file}" bs=1024 status=none; then
        remove_remote_test_file
        return 1
    fi

    # An integrity mismatch outranks every latency number in this run and
    # gets its own exit code so alert routing can treat it differently.
    if ! run_timed_phase "verify" cmp -- "${payload_file}" "${readback_file}"; then
        remove_remote_test_file
        if [ "${exerciser_phase_status}" -eq 1 ]; then
            log_message "INTEGRITY MISMATCH: bytes read back differ from bytes written"
            return 3
        fi
        log_message "FAIL: phase verify could not complete (status ${exerciser_phase_status}); this is not an integrity finding"
        return 1
    fi

    if ! run_timed_phase "delete" rm -f -- "${remote_test_file_path}"; then
        remove_remote_test_file
        return 1
    fi
    if [ -e "${remote_test_file_path}" ] || [ -L "${remote_test_file_path}" ]; then
        exerciser_failed_phase="delete"
        warn "delete reported success but ${remote_test_file_path} is still present"
        remove_remote_test_file
        return 1
    fi
    remote_test_file_path=""
    return 0
}

# ---------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------

main() {
    validate_output_paths || return 2
    if [ "${#}" -gt 0 ]; then
        refuse_run "this tool takes no arguments (got '${1}'); configure it with the EXERCISER_ environment variables"
        return 2
    fi

    trap handle_exit EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM

    local required_command
    local missing_commands=()
    for required_command in "${exerciser_helper_commands[@]}"; do
        [ "${required_command}" = "hostname" ] && continue
        command -v "${required_command}" > /dev/null 2>&1 \
            || missing_commands+=("${required_command}")
    done
    if [ "${#missing_commands[@]}" -gt 0 ]; then
        refuse_run "missing required command(s): ${missing_commands[*]}"
        return 2
    fi

    validate_configuration || return 2
    if ! validate_scratch_relative_path "${scratch_relative_path}"; then
        refuse_run "EXERCISER_SCRATCH_RELATIVE '${scratch_relative_path}' must be a relative path of segments made of letters, digits, dot, underscore, or hyphen, with no empty, '.' or '..' segment"
        return 2
    fi
    check_capabilities || return 2

    # A lock file that cannot be opened is a configuration error, not a
    # phase failure, and must not be reported as one. It is created private
    # (0600) and opened for append, so an existing file is never truncated;
    # and the opened descriptor is checked against the path, so a swap
    # between the path check above and the open is caught.
    if ! mkdir -p -- "$(dirname -- "${lock_file}")" 2>/dev/null; then
        refuse_run "cannot create the directory for lock file ${lock_file}"
        return 2
    fi
    umask 077
    if ! exec 200>>"${lock_file}"; then
        umask 022
        refuse_run "cannot open lock file ${lock_file}"
        return 2
    fi
    umask 022
    if [ -L "${lock_file}" ] || [ ! -f "${lock_file}" ] || [ ! /dev/fd/200 -ef "${lock_file}" ]; then
        refuse_run "lock file ${lock_file} changed while it was being opened"
        return 2
    fi
    if ! flock -n 200; then
        refuse_run "another run holds the lock ${lock_file}; this run checked nothing"
        return 2
    fi

    mount_point_directory="$(mktemp -d)" || { mount_point_directory=""; refuse_run "cannot create mount point"; return 2; }
    local_staging_directory="$(mktemp -d)" || { local_staging_directory=""; refuse_run "cannot create staging directory"; return 2; }

    # Stage the payload locally before any clock starts, so entropy
    # generation is never billed to the storage.
    local local_payload_file="${local_staging_directory}/payload.bin"
    bounded dd if=/dev/urandom of="${local_payload_file}" bs=1024 \
        count="${payload_size_kilobytes}" status=none \
        || { refuse_run "payload staging failed or exceeded ${phase_timeout_seconds}s"; return 2; }

    local mount_status=0
    if [ "${storage_protocol}" = "smb" ]; then
        run_timed_phase "mount" mount -t cifs \
            -o "credentials=${smb_credentials_file},soft" \
            -- "//${smb_server}/${smb_share_name}" "${mount_point_directory}" \
            || mount_status=1
    else
        run_timed_phase "mount" mount -t nfs -o rw,soft,timeo=30,retrans=2 \
            -- "${nfs_server}:${nfs_export_path}" "${mount_point_directory}" \
            || mount_status=1
    fi
    if [ "${mount_status}" -ne 0 ]; then
        finish_run 1 FAIL mount
        return 1
    fi

    # A refusal here comes after the mount phase ran, so it records a
    # REFUSED row with that phase's duration; nothing was written to the
    # share.
    local scratch_directory="${mount_point_directory}/${scratch_relative_path}"
    local containment_status=0
    verify_scratch_containment "${mount_point_directory}" "${scratch_relative_path}" || containment_status=$?
    case "${containment_status}" in
        0)
            ;;
        1)
            refuse_run "scratch path ${scratch_relative_path} is not a directory that can be entered inside the mount; refusing to write"
            ;;
        2)
            refuse_run "scratch path ${scratch_relative_path} goes through a link (links are refused even inside the share); refusing to write"
            ;;
        *)
            refuse_run "scratch path ${scratch_relative_path} is on a filesystem other than the exerciser's own mount; refusing to write"
            ;;
    esac
    if [ "${containment_status}" -ne 0 ]; then
        finish_run 2 REFUSED scratch
        return 2
    fi
    if ! verify_scratch_marker "${scratch_directory}"; then
        refuse_run "scratch marker ${scratch_marker_filename} not found in ${scratch_relative_path}, or it is a link; refusing to write"
        finish_run 2 REFUSED scratch
        return 2
    fi

    local data_path_status=0
    exercise_data_path "${scratch_directory}" "${local_payload_file}" \
        "${local_staging_directory}/readback.bin" || data_path_status=$?

    if [ "${data_path_status}" -eq 3 ]; then
        finish_run 3 INTEGRITY_MISMATCH verify
        return 3
    fi
    if [ "${data_path_status}" -ne 0 ]; then
        finish_run 1 FAIL "${exerciser_failed_phase}"
        return 1
    fi

    run_timed_phase "unmount" umount -- "${mount_point_directory}" || {
        finish_run 1 FAIL unmount
        return 1
    }

    finish_run 0 PASS ""
    return 0
}

if [ "${exerciser_was_sourced}" -eq 0 ]; then
    main "$@"
    exit "${?}"
fi
