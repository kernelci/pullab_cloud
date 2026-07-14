#!/bin/bash

# Authors: Norbert Manthey <nmanthey@amazon.de>
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0

# Second stage, after run-01 installed the target kernel and the client rebooted
# into it: run kvm-unit-tests and boot the kernel as an L2 guest under its own
# KVM, then evaluate both.

set -euxo pipefail

SOURCE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SOURCE_DIR}/kvm_unit_tests_lib.sh"

# When run-01 installed no kernel (no kernel RPMs provided), test the current one.
if [ -f "${KERNEL_FILE}" ]; then
    kernel_before="$(load_kernel_version "${KERNEL_FILE}")"
    assert_kernel_changed "${kernel_before}" "$(get_running_kernel_id)"
else
    echo "No recorded pre-install kernel; testing the current kernel ($(get_running_kernel))."
fi

verify_hardware
install_test_dependencies
check_qemu
fetch_kvm_unit_tests
build_kvm_unit_tests

# The || keeps a failing step from tripping the ERR trap, so both steps run and
# the evaluation below reports them.
LOG="${PWD}/kvm-unit-tests.log"
L2_LOG="${PWD}/l2-boot.log"
RUN_RC=0
run_kvm_unit_tests "$LOG" || RUN_RC=$?
run_l2_boot "$L2_LOG" || true

echo "=== Evaluating results ==="
# The results_ prefix makes test-vm-client.sh upload both files. The client
# writes the SUCCESS/FAILED verdict from this script's exit code.
CSV="${PWD}/results_kvm-unit-tests.csv"
evaluate_kvm_unit_tests "$LOG" "$CSV"
L2_RC=0
evaluate_l2_boot "$L2_LOG" || L2_RC=$?
echo "l2_linux_boot,${L2_RESULT},$(uname -r),$(uname -m)" >>"$CSV"

{
    echo "kvm-unit-tests result"
    echo "kernel: $(uname -r)  arch: $(uname -m)"
    echo "PASS=${KVMUT_PASS} FAIL=${KVMUT_FAIL} SKIP=${KVMUT_SKIP}"
    echo "real_failures=${KVMUT_REAL_FAIL} (ignore list: ${KVMUT_IGNORE_FAILURES:-<none>})"
    echo "run_tests.sh exit code: ${RUN_RC}"
    echo "l2_linux_boot=${L2_RESULT} seconds=${L2_BOOT_SECONDS:-n/a} (${L2_DETAIL})"
} >"${PWD}/results_kvm-unit-tests.txt"
cat "${PWD}/results_kvm-unit-tests.txt"

# The L2 boot always gates: it does not depend on the kvm-unit-tests subset.
if [ "${L2_RC}" -ne 0 ]; then
    echo "ERROR: L2 Linux guest boot failed: ${L2_DETAIL}" >&2
    exit 1
fi

# Observe-only mode reports but never fails the pipeline.
if [ "${KVMUT_OBSERVE_ONLY}" = "true" ]; then
    echo "OBSERVE-ONLY mode: not gating on failures (real_failures=${KVMUT_REAL_FAIL})."
    exit 0
fi

# Zero results or a requested test without a result means the suite did not
# run as asked (e.g. a typo in KVMUT_TESTS).
if [ $((KVMUT_PASS + KVMUT_FAIL + KVMUT_SKIP)) -eq 0 ]; then
    echo "ERROR: run_tests.sh produced no results (rc=${RUN_RC}); nothing ran." >&2
    exit 1
fi
for t in ${KVMUT_TESTS}; do
    if ! grep -q "^${t}," "$CSV"; then
        echo "ERROR: requested test '${t}' has no result." >&2
        exit 1
    fi
done
# run_tests.sh exits 0 even when tests fail, so a nonzero code is a harness error.
if [ "${RUN_RC}" -ne 0 ]; then
    echo "ERROR: run_tests.sh exited with ${RUN_RC}." >&2
    exit 1
fi
if [ "${KVMUT_REAL_FAIL}" -gt 0 ]; then
    echo "ERROR: ${KVMUT_REAL_FAIL} kvm-unit-tests failed (after ignore list)." >&2
    exit 1
fi

echo "kvm-unit-tests passed: no unexpected failures."
