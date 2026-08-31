# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: Apache-2.0

# Shared package-installation helpers for vm-tests.
#
# Kept separate from kernel_helpers.sh (which carries S3/kernel-RPM logic and
# its environment requirements) so that non-kernel tests — e.g. simple-unixbench
# — can reuse the dependency-install logic without pulling in kernel machinery.
#
# Sourced by a test's common_lib.sh (which sets SOURCE_DIR first) via a
# package_helpers.sh symlink -> ../lib/package_helpers.sh in the test directory.
# The payload zip stores the symlink target's content as a real file, so on the
# VM this is a normal file in the flat test dir.

# Wait for the system package manager lock to be free. On a fresh AL2023 boot,
# update-motd.service (triggered by update-motd.timer) runs `dnf updateinfo` to
# build the MOTD, holding the RPM/DNF lock for ~50-55s. dnf-makecache and other
# jobs can do the same. A test's `dnf install` started in that window blocks on
# the lock indefinitely (dnf waits by default) — observed hanging simple-unixbench
# for a whole run. Poll until the RPM lock is actually free (and the known
# offenders are done) or a timeout (PKG_LOCK_WAIT_SEC, default 300s) elapses.
wait_for_package_lock()
{
    local timeout_sec="${PKG_LOCK_WAIT_SEC:-300}"
    local waited=0
    local lock
    while [ "$waited" -lt "$timeout_sec" ]; do
        local busy=0
        # The authoritative signal: is anything holding the RPM/DNF lock?
        for lock in /var/lib/rpm/.rpm.lock /var/cache/dnf/metadata_lock.pid /run/dnf.pid; do
            if [ -e "$lock" ] && sudo fuser "$lock" >/dev/null 2>&1; then
                busy=1
                break
            fi
        done
        # Also treat the AL2023 boot-time MOTD/makecache jobs as busy — these
        # run `dnf updateinfo`/makecache and are the usual lock holders.
        if [ "$busy" -eq 0 ]; then
            local unit
            for unit in update-motd.service dnf-makecache.service packagekit.service; do
                if systemctl is-active --quiet "$unit" 2>/dev/null; then
                    busy=1
                    break
                fi
            done
        fi
        if [ "$busy" -eq 0 ]; then
            return 0
        fi
        echo "Waiting for package manager lock to clear (${waited}s/${timeout_sec}s)..."
        sleep 5
        waited=$((waited + 5))
    done
    echo "WARNING: package lock still held after ${timeout_sec}s; proceeding anyway" >&2
    return 0
}

# Install one or more packages in a SINGLE package-manager transaction. Waits
# for the boot-time lock first, then installs all packages at once (one
# `dnf install pkg1 pkg2 ...`, not N serial calls) to minimise lock contention
# and time. The actual install work is fast (~8s for the unixbench deps incl.
# gcc); the timeout is only a safety net for a genuinely stuck mirror. On
# AL2023 `yum` is a symlink to dnf, so there is no separate fallback to try.
install_packages()
{
    if [ "$#" -eq 0 ]; then
        return 0
    fi
    echo "Installing packages: $*"
    local attempt
    for attempt in 1 2; do
        wait_for_package_lock
        if sudo timeout 300 dnf install -y --setopt=retries=10 "$@" 2>&1; then
            return 0
        fi
        echo "Package install attempt $attempt failed; re-checking lock and retrying..." >&2
    done
    echo "ERROR: failed to install packages: $*" >&2
    return 1
}

# Backwards-compatible single-package wrapper.
install_package()
{
    install_packages "$@"
}

# Install all dependencies for this test in a single transaction, read from
# ${SOURCE_DIR}/dependencies.txt (one package per line; # comments and blank
# lines ignored). Falls back to a minimal build set when none are declared.
install_test_dependencies()
{
    local deps_file="${SOURCE_DIR}/dependencies.txt"
    local pkgs=()
    if [ -f "$deps_file" ]; then
        local pkg
        while IFS= read -r pkg || [ -n "$pkg" ]; do
            [[ -z "$pkg" || "$pkg" =~ ^[[:space:]]*# ]] && continue
            pkg=$(echo "$pkg" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
            [ -n "$pkg" ] && pkgs+=("$pkg")
        done <"$deps_file"
    fi
    if [ "${#pkgs[@]}" -eq 0 ]; then
        # No dependencies.txt (or empty): fall back to the historical minimal
        # build set so out-of-tree tests that relied on it keep working.
        echo "WARNING: no dependencies.txt entries; installing default gcc make tar" >&2
        pkgs=(gcc make tar)
    fi
    install_packages "${pkgs[@]}"
}
