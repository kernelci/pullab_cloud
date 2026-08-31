# Authors: Max Hubmann <mxhbm@amazon.de>, Norbert Manthey <nmanthey@amazon.de>
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0

# Lib with functions required in multiple test steps

UNIXBENCH_VERSION=byte-unixbench-6.0.0
UNIXBENCH_TAR_FILE="$UNIXBENCH_VERSION.tar.gz"
KERNEL_BENCH_DIR="kernel-bench"

# Error trap handler to show line where error occurred
error_trap()
{
    local exit_code=$?
    local line_number=$1
    echo "$(date): ERROR: Script failed at line $line_number with exit code $exit_code"
    echo "$(date): ERROR: Command that failed: $(sed -n "${line_number}p" "$0")"
    exit $exit_code
}
trap 'error_trap $LINENO' ERR

#Return current kernel
get_running_kernel()
{
    uname -r
}

# Package-installation helpers (install_test_dependencies / install_packages
# with boot-time dnf-lock handling and single-transaction install) are shared
# via package_helpers.sh so this test uses the same lock-safe logic as the
# kernel tests. SOURCE_DIR is set by the run script before sourcing this lib.
source "${SOURCE_DIR}/package_helpers.sh"

# Extract unixbench
prepare_unixbench()
{
    if [ ! -r "$UNIXBENCH_TAR_FILE" ]; then
        echo "ERROR: cannot read unixbench archive $UNIXBENCH_TAR_FILE" >&2
        exit 2
    fi
    tar xzf "$UNIXBENCH_TAR_FILE"
}

# Run unixbench speed fs tests
run_unixbench()
{
    local output_dir="$1"
    local UB_PARALLEL=${2:-$(nproc)}
    local UB_COUNT=${3:-1}

    export UB_RESULTDIR="$output_dir"/results
    mkdir -p "$UB_RESULTDIR"

    echo "Debug: Current directory: $(pwd)"
    echo "Debug: Looking for UnixBench directory:"
    find . -name "*UnixBench*" -type d
    echo "Debug: Contents of extracted directory:"
    ls -la ./"$UNIXBENCH_VERSION"/ || echo "Directory $UNIXBENCH_VERSION not found"

    # Change to UnixBench directory and run test
    pushd ./"$UNIXBENCH_VERSION"/UnixBench
    echo "Debug: Inside UnixBench directory: $(pwd)"
    echo "Debug: Contents:"
    ls -la

    ./Run -q -c $UB_PARALLEL -i $UB_COUNT speed fs 2>&1 | tee "$output_dir"/unixbench.log
    local run_exit_code=${PIPESTATUS[0]}

    popd

    return $run_exit_code
}

# Turn benchmark log into structured format
summarize_unixbench_log()
{
    local unixbench_log="$1"
    local output_csv_file="$2"

    # Get kernel version
    local kernel_version=$(uname -r)
    local instance_id=$(ec2-metadata --instance-id | cut -d" " -f2 || hostname || echo "unknown")
    local instance_type=$(ec2-metadata --instance-type | cut -d" " -f2 || echo "unknown")
    local arch=$(uname -m)

    # Write CSV header
    echo "metric,unit,value,more_is_better,kernel_version,instance_id,instance_type,arch" >"$output_csv_file"

    # Parse the benchmark results section
    awk -v kernel_version="$kernel_version" -v instance_id="$instance_id" -v instance_type="$instance_type" -v arch="$arch" -v benchmark_version="$UNIXBENCH_VERSION" '
    BEGIN { in_results = 0; in_index = 0 }

    # Start parsing when we hit the results section
    /^Arithmetic Test \(double\)/ { in_results = 1 }

    # Start parsing index section
    /^System Benchmarks (Partial Index|Index Values)/ { in_results = 0; in_index = 1; next }

    # Stop parsing at the final score line
    /^System Benchmarks Index Score/ { in_index = 0 }

    # Parse result lines (first section) - use 6th last as value, 5th last as unit
    in_results && NF >= 6 {
        # Extract metric name (everything except last 6 fields: value unit (timing info))
        metric = ""
        for (i = 1; i <= NF-6; i++) {
            if (metric == "") {
                metric = $i
            } else {
                metric = metric "_" $i
            }
        }

        # Use 6th last field as value, 5th last as unit
        value = $(NF-5)
        unit = $(NF-4)

        # Clean up metric name
        gsub(/^\s+|\s+$/, "", metric)

        # All UnixBench results in this section are throughput rates
        # (lps/lpm/KBps), so higher is better — including "System Call
        # Overhead", whose value is syscall round-trips per second (lps).
        more_is_better = "true"

        printf "%s.%s,%s,%s,%s,%s,%s,%s,%s\n", benchmark_version, metric, unit, value, more_is_better, kernel_version, instance_id, instance_type, arch
    }

    # Skip index section entirely - do not parse it
    ' "$unixbench_log" >>"$output_csv_file"
}
