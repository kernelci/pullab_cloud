# Authors: Norbert Manthey <nmanthey@amazon.de>
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0

# Shared helpers for all vm-tests: the error trap and access to the files the
# pipeline stages under s3://${S3_BUCKET}/${RUN_PREFIX}/shared/.
#
# Sourced by a test's lib (which sets SOURCE_DIR first) via a
# common_helpers.sh symlink -> ../lib/common_helpers.sh in the test directory.
# The payload zip stores the symlink target's content as a real file.

# Error trap handler to show the line where an error occurred.
error_trap()
{
    local exit_code=$?
    local line_number=$1
    echo "$(date): ERROR: Script failed at line $line_number with exit code $exit_code"
    echo "$(date): ERROR: Command that failed: $(sed -n "${line_number}p" "$0")"
    exit $exit_code
}
trap 'error_trap $LINENO' ERR

# Fail unless the variables the pipeline client exports are set.
require_pipeline_env()
{
    if [ -z "${S3_BUCKET:-}" ] || [ -z "${RUN_PREFIX:-}" ] || [ -z "${TEST_NAME:-}" ]; then
        echo "ERROR: Missing required environment variables (S3_BUCKET, RUN_PREFIX, TEST_NAME)" >&2
        return 1
    fi
}

# Print the S3 URL of a directory below this run's shared/ area.
shared_s3_url()
{
    local subdir="$1"
    echo "s3://${S3_BUCKET}/${RUN_PREFIX}/shared/${subdir}/"
}

# List the files with a given suffix in a directory of the shared area.
list_shared_files()
{
    local subdir="$1"
    local suffix="${2:-}"
    aws s3 ls "$(shared_s3_url "$subdir")" | awk '{print $4}' | grep "${suffix//./\\.}$"
}

# Download one file from the shared area into dest_dir and print its local
# path. A file that is already present is not downloaded again.
download_shared_file()
{
    local subdir="$1"
    local name="$2"
    local dest_dir="$3"
    if [ -z "$subdir" ] || [ -z "$name" ] || [ -z "$dest_dir" ]; then
        echo "ERROR: download_shared_file requires subdir, file name and destination" >&2
        return 1
    fi
    local local_path="${dest_dir}/${name}"
    mkdir -p "$dest_dir"
    if [ -f "$local_path" ]; then
        echo "$local_path"
        return 0
    fi
    if aws s3 cp "$(shared_s3_url "$subdir")${name}" "$local_path" --no-progress >&2; then
        echo "$local_path"
        return 0
    fi
    echo "ERROR: Failed to download ${subdir}/${name}" >&2
    return 1
}
