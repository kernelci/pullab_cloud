# Authors: Norbert Manthey <nmanthey@amazon.de>
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0

# Functions for the kvm-unit-tests test: run the upstream kvm-unit-tests suite
# and an L2 Linux guest boot against the KVM of the kernel under test, on an
# EC2 instance with nested virtualization enabled.

# ---------------------------------------------------------------------------
# Tunables (overridable via environment for experimentation)
# ---------------------------------------------------------------------------
KVMUT_REPO="${KVMUT_REPO:-https://gitlab.com/kvm-unit-tests/kvm-unit-tests.git}"
# What to test: a full 40-character commit ID pins one revision, so a daily
# run reflects kernel changes only; a branch or tag name (e.g. master) follows
# upstream. AmiTests vendors the same revision for its nested variant.
KVMUT_REF="${KVMUT_REF:-f20b0b8d3373ab489ef3ed9f2ebdf6839bcddd9c}"
KVMUT_DIR="${KVMUT_DIR:-${PWD}/kvm-unit-tests}"
# "true" reports results without failing, for characterising the full suite.
KVMUT_OBSERVE_ONLY="${KVMUT_OBSERVE_ONLY:-false}"
# Tests that fail on c8i because of nested virtualization or the platform, not
# the kernel under test (timeouts, MSR/PMU emulation, nested VMX, and debug's
# DR6 bus-lock bit). They do not gate a full-suite run.
KVMUT_IGNORE_FAILURES="${KVMUT_IGNORE_FAILURES-xapic access vmx_apicv_test vmx_posted_intr_test vmx_pf_exception_test msr msr64 pmu vmx la57 debug}"
# Optional run_tests.sh -g group.
KVMUT_GROUP="${KVMUT_GROUP:-}"
# The default subset passes reliably on c8i, so it can gate. Empty runs the
# full suite.
KVMUT_TESTS="${KVMUT_TESTS-intel_iommu lam vmx_init_signal_test vmx_sipi_signal_test hyperv_clock}"

# The L2 boot checks the kernel under test as a KVM guest too.
L2_BOOT="${L2_BOOT:-true}"
L2_CPUS="${L2_CPUS:-2}"
L2_MEM_MB="${L2_MEM_MB:-1024}"
L2_BOOT_TIMEOUT="${L2_BOOT_TIMEOUT:-300}"

# QEMU comes from the pinned qemu-system-x86-core package in dependencies.txt.
QEMU="/usr/bin/qemu-system-x86_64"

# Shared helpers: error trap and shared-area downloads (common_helpers.sh),
# package installs (package_helpers.sh) and kernel install and reboot checks
# (kernel_helpers.sh, which sources the other two). SOURCE_DIR must already be
# set by the run script.
source "${SOURCE_DIR}/kernel_helpers.sh"

# ---------------------------------------------------------------------------
# QEMU and kvm-unit-tests (test-specific)
# ---------------------------------------------------------------------------
# Check that the QEMU from dependencies.txt is installed and can use KVM.
check_qemu()
{
    if [ ! -x "$QEMU" ]; then
        echo "ERROR: $QEMU is missing; is qemu-system-x86-core installed?" >&2
        return 1
    fi
    if ! "$QEMU" -accel help | grep -qx kvm; then
        echo "ERROR: $QEMU has no KVM accelerator" >&2
        return 1
    fi
    export QEMU
    echo "Using QEMU: $QEMU ($("$QEMU" --version | head -1))"
}

# Hardware gate: this test profile targets x86_64 with Intel VT-x (VMX) and a
# usable /dev/kvm -- the only configuration AWS EC2 nested virtualization
# supports (Intel C8i/M8i/R8i/C7i/... families). Fail fast and clearly on
# anything else, before installing anything. /dev/kvm missing on a supported
# family means nested virtualization was not enabled at launch.
verify_hardware()
{
    echo "=== Hardware gate ==="
    local arch; arch="$(uname -m)"
    if [ "$arch" != "x86_64" ]; then
        echo "ERROR: unsupported architecture '$arch'." >&2
        echo "      This kvm-unit-tests profile supports x86_64 (Intel) only. EC2 nested" >&2
        echo "      virtualization is Intel-VT-x only (C8i/M8i/R8i/C7i/... families)." >&2
        echo "      aarch64/Graviton and AMD KVM require a bare-metal instance plus an arch-" >&2
        echo "      generalized qemu build (aarch64-softmmu / SVM test set), not yet implemented." >&2
        return 1
    fi
    if [ ! -e /dev/kvm ]; then
        echo "ERROR: /dev/kvm is missing -- hardware virtualization is not available." >&2
        echo "      Launch a nested-virt-capable Intel family (C8i/C7i/...) with" >&2
        echo "      CpuOptions={NestedVirtualization:enabled}, or use a bare-metal host." >&2
        return 1
    fi
    if grep -qw vmx /proc/cpuinfo; then
        echo "OK: x86_64 + Intel VT-x (vmx) + /dev/kvm present ($(ls -l /dev/kvm))."
        return 0
    elif grep -qw svm /proc/cpuinfo; then
        echo "ERROR: AMD SVM detected, but this profile targets Intel VMX." >&2
        echo "      The default subset exercises Intel vmx_* tests. Running on AMD needs the" >&2
        echo "      SVM test set on a bare-metal AMD host (EC2 nested virt is Intel-only)." >&2
        return 1
    else
        echo "ERROR: no CPU virtualization flag (vmx/svm) exposed to the guest CPU." >&2
        return 1
    fi
}

# Clone KVMUT_REF into a fresh KVMUT_DIR with depth 1, to keep network traffic
# low. A commit is fetched by ID, which GitLab supports; if that fails, fall
# back to a full clone.
fetch_kvm_unit_tests()
{
    echo "=== Cloning kvm-unit-tests ${KVMUT_REF} ==="
    rm -rf "${KVMUT_DIR}"
    if ! [[ "${KVMUT_REF}" =~ ^[0-9a-f]{40}$ ]]; then
        git clone -q --depth 1 --branch "${KVMUT_REF}" "${KVMUT_REPO}" "${KVMUT_DIR}" || return 1
    elif ! { git init -q "${KVMUT_DIR}" &&
             git -C "${KVMUT_DIR}" fetch -q --depth 1 "${KVMUT_REPO}" "${KVMUT_REF}" &&
             git -C "${KVMUT_DIR}" checkout -q --detach FETCH_HEAD; }; then
        rm -rf "${KVMUT_DIR}"
        git clone -q "${KVMUT_REPO}" "${KVMUT_DIR}" || return 1
        git -C "${KVMUT_DIR}" checkout -q --detach "${KVMUT_REF}" || return 1
    fi
    echo "kvm-unit-tests revision: $(git -C "${KVMUT_DIR}" rev-parse --short HEAD)"
}

# Configure + build the test binaries.
build_kvm_unit_tests()
{
    echo "=== Building kvm-unit-tests ==="
    ( cd "${KVMUT_DIR}" && ./configure && make -j"$(nproc)" )
}

# Run the suite, tee-ing full output to a log. Uses standalone tests so a single
# invocation runs the whole set. Returns run_tests.sh's own exit code.
run_kvm_unit_tests()
{
    local logfile="$1"
    echo "=== Running kvm-unit-tests ==="
    local args=(-v)
    [ -n "${KVMUT_GROUP}" ] && args+=(-g "${KVMUT_GROUP}")
    # Optional explicit subset of test names (positional args to run_tests.sh).
    local tests=()
    [ -n "${KVMUT_TESTS}" ] && read -r -a tests <<< "${KVMUT_TESTS}"
    [ ${#tests[@]} -gt 0 ] && echo "Running subset: ${tests[*]}"
    # ACCEL=kvm forces hardware acceleration; the run fails loudly if KVM is
    # unavailable rather than silently falling back to slow TCG emulation.
    ( cd "${KVMUT_DIR}" && ACCEL=kvm ./run_tests.sh "${args[@]}" "${tests[@]}" ) 2>&1 | tee "$logfile"
    return "${PIPESTATUS[0]}"
}

# Parse run_tests.sh output into PASS/FAIL/SKIP counts and write one CSV row
# per test (test_name,status,kernel_version,arch) for KCIDB ingestion.
# Sets globals: KVMUT_PASS KVMUT_FAIL KVMUT_SKIP KVMUT_REAL_FAIL
evaluate_kvm_unit_tests()
{
    local logfile="$1"
    local csv="$2"
    local kver arch clean
    kver="$(uname -r)"
    arch="$(uname -m)"

    # run_tests.sh emits ANSI colour codes (e.g. \e[32mPASS\e[0m), so strip them
    # to a clean copy before matching line-anchored PASS/FAIL/SKIP.
    clean="$(mktemp)"
    sed -E 's/\x1b\[[0-9;]*m//g' "$logfile" >"$clean"

    KVMUT_PASS=$(grep -cE '^PASS ' "$clean" || true)
    KVMUT_FAIL=$(grep -cE '^FAIL ' "$clean" || true)
    KVMUT_SKIP=$(grep -cE '^SKIP ' "$clean" || true)

    # Per-test CSV, KCIDB-friendly: test_name,status,kernel_version,arch
    echo "test_name,status,kernel_version,arch" >"$csv"
    # Guard against pipefail when there are zero matches.
    grep -E '^(PASS|FAIL|SKIP) ' "$clean" | while read -r status name _rest; do
        echo "${name},${status},${kver},${arch}" >>"$csv"
    done || true

    # Count "real" failures excluding the ignore list.
    KVMUT_REAL_FAIL=0
    local name
    while read -r _status name _rest; do
        [ -z "$name" ] && continue
        local ignored=0
        for ig in ${KVMUT_IGNORE_FAILURES}; do
            [ "$name" = "$ig" ] && ignored=1 && break
        done
        [ "$ignored" -eq 0 ] && KVMUT_REAL_FAIL=$((KVMUT_REAL_FAIL + 1))
    done < <(grep -E '^FAIL ' "$clean" || true)

    # On failure the client uploads only this script's output, so print the
    # tail of each failed test's own log to keep the reason with the result.
    while read -r _status name _rest; do
        [ -f "${KVMUT_DIR}/logs/${name}.log" ] || continue
        echo "=== Last 60 lines of logs/${name}.log ==="
        tail -n 60 "${KVMUT_DIR}/logs/${name}.log" | sed -E 's/\x1b\[[0-9;]*m//g'
    done < <(grep -E '^FAIL ' "$clean" || true)

    rm -f "$clean"
    echo "kvm-unit-tests summary: PASS=${KVMUT_PASS} FAIL=${KVMUT_FAIL} SKIP=${KVMUT_SKIP} (real failures after ignore list: ${KVMUT_REAL_FAIL})"
}

# ---------------------------------------------------------------------------
# L2 Linux guest boot
# ---------------------------------------------------------------------------
# kvm-unit-tests boots tiny test kernels. This step boots a full Linux kernel
# as an L2 guest, which is how nested virtualization is used in practice. It
# reuses the kernel under test (the running L1 kernel) as the L2 kernel, so one
# run checks that kernel both as KVM host and as KVM guest.

# Build an initramfs whose /init is the static l2-init.c program.
# Prints the path of the gzip-compressed cpio archive.
build_l2_initramfs()
{
    local work="${PWD}/l2-initramfs"
    rm -rf "$work"
    mkdir -p "$work/root/dev" "$work/root/proc" "$work/root/sys"
    # Callers run this in a condition, where set -e does not apply, so every
    # step checks its own exit code.
    gcc -static -O2 -o "$work/root/init" "${SOURCE_DIR}/l2-init.c" >&2 || return 1
    ( cd "$work/root" && find . | cpio -o -H newc --quiet ) | gzip -9 >"$work/initramfs.gz" || return 1
    echo "$work/initramfs.gz"
}

# Boot the running kernel as an L2 guest; its console goes to logfile.
# Sets globals: L2_QEMU_RC L2_BOOT_SECONDS
run_l2_boot()
{
    local logfile="$1"
    local kernel="/boot/vmlinuz-$(uname -r)"
    local initrd start end

    L2_QEMU_RC=""
    L2_BOOT_SECONDS=""
    : >"$logfile"
    if [ "${L2_BOOT}" != "true" ]; then
        return 0
    fi
    echo "=== Running L2 guest boot ==="
    if [ ! -r "$kernel" ]; then
        echo "ERROR: kernel image ${kernel} not readable" >&2
        return 1
    fi
    if ! initrd="$(build_l2_initramfs)"; then
        echo "ERROR: building the L2 initramfs failed" >&2
        return 1
    fi

    # -cpu host passes the L1 CPU model through, -no-reboot plus panic=-1 make
    # a guest panic end QEMU instead of looping, and the timeout bounds a hang.
    start="$(date +%s.%N)"
    L2_QEMU_RC=0
    timeout "${L2_BOOT_TIMEOUT}" "${QEMU}" \
        -accel kvm -cpu host -machine q35 \
        -smp "${L2_CPUS}" -m "${L2_MEM_MB}" \
        -nographic -no-reboot -nic none \
        -kernel "$kernel" -initrd "$initrd" \
        -append "console=ttyS0 panic=-1 rdinit=/init" \
        </dev/null >"$logfile" 2>&1 || L2_QEMU_RC=$?
    end="$(date +%s.%N)"
    L2_BOOT_SECONDS="$(awk -v s="$start" -v e="$end" 'BEGIN { printf "%.1f", e - s }')"
}

# Check what the L2 guest reported in its console log.
# Sets globals: L2_RESULT (PASS/FAIL/SKIP) L2_DETAIL
evaluate_l2_boot()
{
    local logfile="$1"
    local line cpus kver

    if [ "${L2_BOOT}" != "true" ]; then
        L2_RESULT="SKIP"
        L2_DETAIL="disabled via L2_BOOT=${L2_BOOT}"
        return 0
    fi
    L2_RESULT="FAIL"
    line="$(tr -d '\r' <"$logfile" | grep -m1 -E '^L2-BOOT-(OK|FAIL)' || true)"
    if [ -z "$line" ]; then
        L2_DETAIL="no result line from the guest (qemu rc ${L2_QEMU_RC:-not run}); see ${logfile}"
        tail -n 40 "$logfile" || true
        return 1
    fi
    cpus="$(sed -nE 's/.* cpus=([0-9]+).*/\1/p' <<<"$line")"
    kver="$(sed -nE 's/.* kernel=([^ ]+).*/\1/p' <<<"$line")"
    case "$line" in
        L2-BOOT-FAIL*) L2_DETAIL="$line" ;;
        *)
            if [ "$cpus" != "${L2_CPUS}" ]; then
                L2_DETAIL="guest saw ${cpus} CPUs, expected ${L2_CPUS}"
            elif [ "$kver" != "$(uname -r)" ]; then
                L2_DETAIL="guest booted ${kver}, expected $(uname -r)"
            elif [ "${L2_QEMU_RC:-0}" -ne 0 ]; then
                # A guest that does not power off after reporting is a defect too.
                L2_DETAIL="guest reported OK but QEMU exited ${L2_QEMU_RC} (124: timeout)"
            else
                L2_RESULT="PASS"
                L2_DETAIL="$line"
            fi
            ;;
    esac
    echo "l2-boot summary: ${L2_RESULT} after ${L2_BOOT_SECONDS}s (${L2_DETAIL})"
    [ "$L2_RESULT" = "PASS" ]
}
