# kvm-unit-tests

Runs the upstream [kvm-unit-tests](https://gitlab.com/kvm-unit-tests/kvm-unit-tests)
suite against the guest's KVM hypervisor. Intended to run on an EC2 instance
with **nested virtualization enabled** (c8i/c7i and related Intel families,
handled automatically by `_supports_nested_virtualization()` in `launch_vm.py`).

## What it does

The test runs in two stages (two `run-*.sh` scripts, with a reboot between them
handled by the pipeline client):

**run-01 -- install the target kernel.** Records the running kernel, then
installs the kernel under test from the pipeline's shared `kernel-rpms` area
(using the shared helpers in `vm-tests/lib/`) and makes it the default
boot target; the client then reboots into it. If no kernel RPMs are provided,
the current kernel is kept.

**run-02 -- run and evaluate.** After the reboot it prepares, runs two
checks, then evaluates both:

1. Confirms the running kernel is the one run-01 installed (when applicable),
   checks for x86_64, Intel VT-x and `/dev/kvm` (a missing `/dev/kvm` on a
   supported family means nested virtualization was not enabled at launch),
   installs `dependencies.txt` with the shared `package_helpers.sh`, and builds
   kvm-unit-tests at the pinned `KVMUT_REF`. QEMU is the AL2023
   `qemu-system-x86-core` package, pinned to one build in `dependencies.txt`.
2. Runs kvm-unit-tests: a **curated stable subset** by default (see
   `KVMUT_TESTS`) with `ACCEL=kvm ./run_tests.sh -v`. Set `KVMUT_TESTS=""` for
   the full suite.
3. Runs the **L2 guest boot**: QEMU with `-accel kvm -cpu host` boots the
   running `/boot/vmlinuz-$(uname -r)` with a small initramfs whose `/init` is
   the static `l2-init.c` program. The guest prints one result line on the
   serial console (online CPUs, memory, kernel release, after writing and
   reading back 64 MB) and powers off. This covers what kvm-unit-tests does
   not: a full Linux kernel booting as a guest, which is how nested
   virtualization is used in practice. One run checks the kernel both as KVM
   host and as guest.
4. Evaluates both: counts the kvm-unit-tests results, checks that the guest
   reported `L2_CPUS` CPUs and the same kernel release, and writes
   `results_kvm-unit-tests.txt` (summary) and `results_kvm-unit-tests.csv`
   (`test_name,status,kernel_version,arch`, with an `l2_linux_boot` row) for
   KCIDB ingestion. Both use the `results_` prefix so `test-vm-client.sh`
   uploads them; the pass/fail verdict is the script's exit code, which the
   client records as `SUCCESS`/`FAILED` in `result.txt`.

This is a **functional** test (pass/fail per sub-test), not a benchmark, so it
produces no `benchmark-*.csv` and is not part of the performance-regression
analysis.

## Two-tier model

- **Default = stable gate.** `KVMUT_TESTS` runs the proven-stable subset and
  `KVMUT_OBSERVE_ONLY=false` gates on it. A regression that breaks one of these
  tests fails the pipeline.
- **L2 boot = always a gate.** A failed L2 boot fails the test also in
  observe-only mode, because it does not depend on the kvm-unit-tests subset.
  Set `L2_BOOT=false` to skip it.
- **Full suite = tracking.** Set `KVMUT_TESTS=""`. `KVMUT_IGNORE_FAILURES` is
  pre-seeded with the tests that fail under nested virtualization on c8i (see
  `kvm_unit_tests_lib.sh`), so a full run still gates on the stable core; set
  `KVMUT_OBSERVE_ONLY=true` to only report.

## Configuration (environment overrides)

| Variable | Default | Purpose |
|---|---|---|
| `KVMUT_TESTS` | `intel_iommu lam vmx_init_signal_test vmx_sipi_signal_test hyperv_clock` | Space-separated test names to run. Empty = full suite. |
| `KVMUT_OBSERVE_ONLY` | `false` | Report counts but never fail. Set `true` for full-suite tracking runs. |
| `KVMUT_IGNORE_FAILURES` | *(11 nested-virt-sensitive tests)* | Test names excluded from the pass/fail decision. |
| `KVMUT_REF` | *(pinned commit `f20b0b8d`)* | Full 40-character commit ID to pin a revision, or a branch or tag name (e.g. `master`) to follow upstream. Cloned with depth 1. |
| `KVMUT_GROUP` | *(empty)* | Run only a specific `run_tests.sh -g` group. |
| `L2_BOOT` | `true` | Boot the kernel under test as an L2 Linux guest. |
| `L2_CPUS` | `2` | vCPUs given to the L2 guest; the guest must report this many. |
| `L2_MEM_MB` | `1024` | Memory given to the L2 guest. |
| `L2_BOOT_TIMEOUT` | `300` | Seconds before a hung L2 boot is stopped and counted as a failure. |

## Requirements

- x86_64 instance from a nested-virt-capable family (e.g. `c8i.4xlarge`),
  with an AL2023 AMI whose repositories carry the pinned QEMU build.
- Kernel RPMs for the kernel under test, supplied by the pipeline
  (`external_requirements.json` sets `kernel-rpms/binary: true`). Without them
  run-01 keeps the current kernel.
